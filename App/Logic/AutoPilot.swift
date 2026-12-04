// Auto-pilot (C6) + per-aspect manual override (C11) + energy/chaos dials (C12).
//
// Pure, deterministic state machine: fed once per UI tick (main actor, ~30 Hz) with the published clock
// (beat, quantum) and audio features; returns actions for the single apply step. No clocks, no randomness
// outside the seeded generator, no engine access, so it is unit-tested with simulated input.
//
// Timing: phrase changes are decided during the LAST beat of the phrase and scheduled with `.bar`
// quantisation, so the engine lands them exactly on the phrase line even though the main tick sees the
// bar line late. Drops cut on the next beat and restart the phrase count from the drop bar (Link carries
// no phrase position; rekordbox shares no structure).
import Foundation
import VisCore
import VisEngine

struct AutoPilotSettings: Codable, Equatable, Sendable {
    var enabled = true
    /// 0 = calm … 1 = wild (scene/FX/palette choice).
    var energy = 0.6
    /// 0 = rarely, small changes … 1 = often, big changes.
    var chaos = 0.4
    /// Manual takeover returns to auto after this many bars without a touch. 0 = never (Resume button only).
    var overrideTimeoutBars = 32
    /// Phrase length at medium chaos. Low chaos doubles it, high chaos halves it.
    var phraseBars = 16
    /// What auto-pilot may NOT use (user request 2026-11-30). Stored as exclusions so new content is allowed by default.
    /// Manual picks are never limited by these.
    var excludedScenes: Set<String> = []
    var excludedEffects: Set<String> = []
    var excludedPalettes: Set<Int> = []

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let def = AutoPilotSettings()
        enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? def.enabled
        energy = Self.unit((try? c.decodeIfPresent(Double.self, forKey: .energy)) ?? nil, def.energy)
        chaos = Self.unit((try? c.decodeIfPresent(Double.self, forKey: .chaos)) ?? nil, def.chaos)
        let t = (try? c.decodeIfPresent(Int.self, forKey: .overrideTimeoutBars)) ?? nil
        overrideTimeoutBars = t.map { min(max($0, 0), 512) } ?? def.overrideTimeoutBars
        let p = (try? c.decodeIfPresent(Int.self, forKey: .phraseBars)) ?? nil
        phraseBars = p.flatMap { [4, 8, 16, 32, 64].contains($0) ? $0 : nil } ?? def.phraseBars
        excludedScenes = ((try? c.decodeIfPresent(Set<String>.self, forKey: .excludedScenes)) ?? nil) ?? []
        excludedEffects = ((try? c.decodeIfPresent(Set<String>.self, forKey: .excludedEffects)) ?? nil) ?? []
        excludedPalettes = ((try? c.decodeIfPresent(Set<Int>.self, forKey: .excludedPalettes)) ?? nil) ?? []
    }
    private static func unit(_ v: Double?, _ d: Double) -> Double {
        guard let v, v.isFinite else { return d }
        return min(max(v, 0), 1)
    }

    /// Effective phrase length for the current chaos.
    var effectivePhraseBars: Int {
        if chaos >= 0.75 { return max(phraseBars / 2, 4) }
        if chaos <= 0.25 { return min(phraseBars * 2, 64) }
        return phraseBars
    }
}

/// Something the operator can take over individually.
enum Aspect: Hashable, Sendable, CustomStringConvertible {
    case scene
    case palette
    case effects
    /// Slide deck + cut mode.
    case slides
    /// A scene parameter, by "scene/param".
    case sceneParam(scene: String, param: String)

    var description: String {
        switch self {
        case .scene: "Scene"
        case .palette: "Palette"
        case .effects: "FX"
        case .slides: "Slides"
        case .sceneParam(let s, let p): "\(s) · \(p)"
        }
    }
}

/// Manual overrides with expiry, in beats (the visual clock is monotonic, so beats are a safe timebase
/// even when the source changes).
struct OverrideTable: Equatable, Sendable {
    /// Aspect → beat at which auto-pilot takes it back (`.infinity` = only via Resume).
    private(set) var expiries: [Aspect: Double] = [:]

    mutating func touch(_ a: Aspect, beat: Double, quantum: Double, timeoutBars: Int) {
        let q = quantum.isFinite && quantum >= 1 ? quantum : 4
        expiries[a] = timeoutBars > 0 && beat.isFinite ? beat + Double(timeoutBars) * q : .infinity
    }
    func isManual(_ a: Aspect) -> Bool { expiries[a] != nil }
    /// Any parameter of `scene` manual?
    func hasManualParams(scene: String) -> Bool {
        expiries.keys.contains { if case .sceneParam(let s, _) = $0 { return s == scene }; return false }
    }
    /// Releases aspects whose time is up. Returns them (sorted for determinism).
    mutating func expire(beat: Double) -> [Aspect] {
        let due = expiries.filter { beat >= $0.value }.map(\.key)
        for a in due { expiries[a] = nil }
        return due.sorted { $0.description < $1.description }
    }
    mutating func resume(_ a: Aspect) { expiries[a] = nil }
    mutating func resumeAll() { expiries.removeAll() }
    var manualAspects: [Aspect] { expiries.keys.sorted { $0.description < $1.description } }
    /// Bars left before `a` returns to auto (nil = auto or never).
    func barsLeft(_ a: Aspect, beat: Double, quantum: Double) -> Double? {
        guard let e = expiries[a], e.isFinite else { return nil }
        return max(0, (e - beat) / max(quantum, 1))
    }
}

/// Input for one auto-pilot tick.
struct AutoPilotInput: Sendable {
    var beat: Double
    var quantum: Double = 4
    var bpm: Double = 175
    /// Seconds, monotonic (host time). Only used for silence timing.
    var time: Double
    var low: Float = 0
    var rms: Float = 0
    var silent = true
    /// Monotonic kick counter (AudioFeatures.kickCount). nil = unknown (energy from bands only).
    /// Kicks matter because the analyser's AGC (τ ≈ 3 s) normalises a quiet breakdown back up within
    /// seconds; kick presence survives AGC: no kicks = breakdown, kicks back = drop.
    var kickCount: UInt32? = nil
    /// Capture is running and delivering from a source (tap or backup). When false, "silent" means
    /// "unknown", never "the music stopped": the auto-pilot holds instead of fading to Idle.
    var captureHealthy = true
    /// Link peers (Ableton profile only; always 0 in rekordbox, where Link is disabled). With a dead capture but
    /// a live Link session the phrase clock is still meaningful, so phrase changes continue (without audio-energy decisions).
    var linkPeers = 0
}

enum AutoPilotAction: Equatable, Sendable {
    case scene(String, SceneTransition)
    case palette(Int)
    case effects(Set<String>)
    case sceneParam(scene: String, param: String, value: Float)
    case slideDeck(String)
    case slideCut(SlideCut)
}

enum AutoPilotEvent: Equatable, Sendable {
    case phrase(bar: Int)
    case drop
    case breakdown
    case silence
    case signalBack
    /// Capture went unhealthy / came back (UI warning: "Auto-pilot holding: no audio").
    case captureLost
    case captureRestored
}

/// SplitMix64: tiny, seedable, deterministic.
struct SeededRandom: Sendable, Equatable {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    /// Weighted index; nil if all weights are 0 / empty.
    mutating func pick(weights: [Double]) -> Int? {
        let total = weights.reduce(0) { $0 + max($1, 0) }
        guard total > 0 else { return nil }
        var r = unit() * total
        for (i, w) in weights.enumerated() where w > 0 {
            r -= w
            if r < 0 { return i }
        }
        return weights.lastIndex { $0 > 0 }
    }
}

struct AutoPilot: Sendable {
    var settings = AutoPilotSettings()
    var overrides = OverrideTable()
    let catalog: Catalog
    private(set) var rng: SeededRandom

    // What the auto-pilot believes is on screen (kept in sync by the app via `observe`).
    private(set) var currentScene: String
    private(set) var currentPalette = 0
    private(set) var currentEffects: Set<String> = []
    // Slides (the operator turns the slides layer on; the auto-pilot then picks decks and cut modes).
    private(set) var slidesEnabled = false
    private(set) var decks: [String] = []
    private(set) var currentDeck: String?
    private(set) var currentCut: SlideCut = .beat

    // Music tracking
    /// Short (≈ 1 bar) and long (≈ 8 bars) energy EMAs, 0–1.
    private(set) var shortEnergy = 0.0
    private(set) var longEnergy = 0.0
    private var lastTime: Double?
    private var lastKickCount: UInt32?
    private var lastKickBeat = -Double.infinity
    private var silentSince: Double?
    private(set) var inSilence = false
    private(set) var captureLost = false
    private var breakdownSince: Double?   // beat
    private var preBreakEnergy = 0.0
    private var lastDropBeat = -Double.infinity

    // Phrase tracking
    private(set) var phraseStartBeat: Double?
    private var decidedForPhraseEnd: Double?
    private(set) var lastEvent: AutoPilotEvent?
    /// Non-scene phrase changes (palette, FX, params) wait for the phrase line: only the scene switch is
    /// quantised by the engine; these are plain atomic writes and would otherwise land up to a beat early.
    private var deferred: (beat: Double, actions: [AutoPilotAction], prevPalette: Int, prevEffects: Set<String>, prevDeck: String?, prevCut: SlideCut)?

    /// Silence this long → Idle scene.
    var silenceSeconds = 6.0
    /// Minimum beats between two drops.
    var dropCooldownBeats = 32.0

    init(catalog: Catalog, seed: UInt64 = 0x5EED, scene: String? = nil) {
        self.catalog = catalog
        rng = SeededRandom(seed: seed)
        currentScene = scene ?? catalog.defaultScene
    }

    /// Keep the model in sync with what is actually live (manual changes, restore, panic).
    mutating func observe(scene: String, palette: Int, effects: Set<String>) {
        currentScene = scene
        currentPalette = palette
        currentEffects = effects
    }

    mutating func observeSlides(enabled: Bool, decks: [String], deck: String?, cut: SlideCut) {
        slidesEnabled = enabled
        self.decks = decks
        currentDeck = deck
        currentCut = cut
    }

    /// Operator touched `aspect` (UI, MIDI or keyboard): it becomes manual until the timeout.
    mutating func touch(_ a: Aspect, beat: Double, quantum: Double) {
        overrides.touch(a, beat: beat, quantum: quantum, timeoutBars: settings.overrideTimeoutBars)
    }

    func isAuto(_ a: Aspect) -> Bool { settings.enabled && !overrides.isManual(a) }

    /// Music energy estimate 0–1 from post-AGC features.
    static func energySample(low: Float, rms: Float) -> Double {
        let l = Double(low.isFinite ? low : 0), r = Double(rms.isFinite ? rms : 0)
        return min(max(0.6 * l + 0.4 * r, 0), 1)
    }

    /// Target energy for choices: the dial, nudged by the music.
    var targetEnergy: Double { min(max(0.6 * settings.energy + 0.4 * min(shortEnergy * 1.4, 1), 0), 1) }

    // MARK: Tick

    mutating func step(_ input: AutoPilotInput) -> (actions: [AutoPilotAction], events: [AutoPilotEvent]) {
        guard input.beat.isFinite, input.time.isFinite else { return ([], []) }
        let q = input.quantum.isFinite && input.quantum >= 1 ? input.quantum : 4
        var actions: [AutoPilotAction] = []
        var events: [AutoPilotEvent] = []

        _ = overrides.expire(beat: input.beat)
        // Capture health: an unhealthy capture's zeros are not silence and not a breakdown.
        if !input.captureHealthy && !captureLost {
            captureLost = true
            events.append(.captureLost)
            silentSince = nil
            breakdownSince = nil
        } else if input.captureHealthy && captureLost {
            captureLost = false
            events.append(.captureRestored)
            lastTime = nil   // don't integrate the gap into the energy EMAs
        }
        if !captureLost { updateEnergy(input) }
        if let d = deferred, input.beat >= d.beat {
            deferred = nil
            if settings.enabled { actions += d.actions.filter { stillAuto($0) } }
        }

        // Silence / signal back (only a healthy capture can confirm silence)
        if captureLost {
            silentSince = nil
        } else if input.silent {
            if silentSince == nil { silentSince = input.time }
        } else {
            silentSince = nil
        }
        let silentLong = silentSince.map { input.time - $0 >= silenceSeconds } ?? false
        if silentLong && !inSilence {
            discardDeferred()
            inSilence = true
            events.append(.silence)
            if isAuto(.scene), let idle = catalog.scene(Catalog.idleSceneName), currentScene != idle.name {
                actions.append(.scene(idle.name, .crossfade(beats: 4, quantize: .immediate)))
                currentScene = idle.name
            }
        } else if inSilence && !input.silent && !captureLost {
            inSilence = false
            events.append(.signalBack)
            if settings.enabled {
                actions += change(scene: true, palette: true, effects: true, params: true,
                                  transition: .cutOnBeat, beat: input.beat)
            }
            phraseStartBeat = (input.beat / q).rounded(.down) * q
            decidedForPhraseEnd = nil
        }
        // Hold everything while silent-idle, or while capture is dead and no Link session gives a phrase clock.
        guard settings.enabled, !inSilence, !(captureLost && input.linkPeers == 0) else {
            lastEvent = events.last ?? lastEvent
            return (actions, events)
        }

        // Drop / breakdown (needs audio)
        let beat = input.beat
        if !captureLost, shortEnergy < 0.65 * longEnergy, longEnergy > 0.15 {
            if breakdownSince == nil {
                breakdownSince = beat
                preBreakEnergy = longEnergy
                events.append(.breakdown)
                if isAuto(.effects), !currentEffects.isEmpty {
                    let calmer = Set(currentEffects.filter { (catalog.effect($0)?.energy ?? 0.5) < 0.5 })
                    if calmer != currentEffects { actions.append(.effects(calmer)); currentEffects = calmer }
                }
            }
        }
        if !captureLost, let since = breakdownSince {
            let recovered = shortEnergy > max(0.25, 0.8 * preBreakEnergy)
            if recovered, beat - since >= q, beat - lastDropBeat >= dropCooldownBeats {
                breakdownSince = nil
                lastDropBeat = beat
                discardDeferred()
                events.append(.drop)
                let chaosBoost = 0.5 + 0.5 * settings.chaos
                actions += change(scene: true, palette: rng.unit() < chaosBoost, effects: true, params: true,
                                  transition: .cutOnBeat, beat: beat, energyBias: 0.25)
                phraseStartBeat = (beat / q).rounded(.up) * q   // the drop bar starts a new phrase
                decidedForPhraseEnd = nil
            } else if shortEnergy > 0.9 * preBreakEnergy && beat - since >= 8 * q {
                breakdownSince = nil   // energy came back slowly: not a drop
            }
        }

        // Phrase boundary
        let phraseLen = Double(settings.effectivePhraseBars) * q
        if phraseStartBeat == nil { phraseStartBeat = (beat / phraseLen).rounded(.down) * phraseLen }
        if let start = phraseStartBeat {
            let end = start + phraseLen
            // One decision per phrase line, even if a clock skip / stall jumped over the decision window
            // (then it lands on the next bar line).
            if beat >= end - 1, decidedForPhraseEnd != end {
                decidedForPhraseEnd = end
                events.append(.phrase(bar: Int((end / q).rounded())))
                let prevPalette = currentPalette, prevEffects = currentEffects, prevDeck = currentDeck, prevCut = currentCut
                let all = phraseChange(beat: beat)
                let scene = all.filter { if case .scene = $0 { return true }; return false }
                let rest = all.filter { if case .scene = $0 { return false }; return true }
                actions += scene
                if !rest.isEmpty {
                    if beat >= end { actions += rest }   // already past the line (skip / late tick)
                    else { deferred = (end, rest, prevPalette, prevEffects, prevDeck, prevCut) }
                }
            }
            if beat >= end {
                // More than a bar late (skip, paused clock): realign phrases to the current bar.
                phraseStartBeat = beat >= end + q ? (beat / q).rounded(.down) * q : end
            }
        }
        lastEvent = events.last ?? lastEvent
        return (actions, events)
    }

    private func stillAuto(_ a: AutoPilotAction) -> Bool {
        switch a {
        case .scene: isAuto(.scene)
        case .palette: isAuto(.palette)
        case .effects: isAuto(.effects)
        case .sceneParam(let s, let p, _): isAuto(.sceneParam(scene: s, param: p))
        case .slideDeck, .slideCut: isAuto(.slides)
        }
    }

    private mutating func discardDeferred() {
        guard let d = deferred else { return }
        deferred = nil
        currentPalette = d.prevPalette
        currentEffects = d.prevEffects
        currentDeck = d.prevDeck
        currentCut = d.prevCut
    }

    private mutating func updateEnergy(_ input: AutoPilotInput) {
        var e = input.silent ? 0 : Self.energySample(low: input.low, rms: input.rms)
        if let k = input.kickCount {
            if let last = lastKickCount, k != last { lastKickBeat = input.beat }
            lastKickCount = k
            // Kick within the last 1.5 beats → "kick on" (four-on-the-floor at 150–260 BPM).
            let kickOn: Double = input.beat - lastKickBeat <= 1.5 ? 1 : 0
            e = input.silent ? 0 : 0.5 * kickOn + 0.5 * e
        }
        let dt = lastTime.map { min(max(input.time - $0, 0), 1) } ?? 0
        lastTime = input.time
        let barSeconds = 60 / max(input.bpm.isFinite ? input.bpm : 175, 30) * max(input.quantum, 1)
        let aS = dt > 0 ? 1 - exp(-dt / barSeconds) : 1
        let aL = dt > 0 ? 1 - exp(-dt / (8 * barSeconds)) : 1
        shortEnergy += aS * (e - shortEnergy)
        longEnergy += aL * (e - longEnergy)
    }

    /// Phrase decision: how much changes depends on chaos; what is chosen depends on energy.
    private mutating func phraseChange(beat: Double) -> [AutoPilotAction] {
        let c = settings.chaos
        let sceneP = 0.2 + 0.7 * c
        let paletteP = 0.25 + 0.65 * c
        let fxP = 0.3 + 0.6 * c
        let paramP = 0.15 + 0.85 * c
        return change(scene: rng.unit() < sceneP, palette: rng.unit() < paletteP, effects: rng.unit() < fxP,
                      params: rng.unit() < paramP, transition: phraseTransition(), beat: beat)
    }

    private mutating func phraseTransition() -> SceneTransition {
        // Calm: crossfades over a bar or two; wild: hard cuts. Always lands on the bar line.
        if rng.unit() < settings.chaos * 0.8 + settings.energy * 0.2 { return SceneTransition(.cut, beats: 0, quantize: .bar) }
        if rng.unit() < 0.3 { return .wipe(beats: 2, quantize: .bar) }
        return .crossfade(beats: settings.energy > 0.6 ? 2 : 4, quantize: .bar)
    }

    private mutating func change(scene: Bool, palette: Bool, effects: Bool, params: Bool,
                                 transition: SceneTransition, beat: Double, energyBias: Double = 0) -> [AutoPilotAction] {
        var out: [AutoPilotAction] = []
        let target = min(max(targetEnergy + energyBias, 0), 1)
        let spread = 0.12 + 0.35 * settings.chaos
        if scene, isAuto(.scene) {
            let options = catalog.playableScenes.filter { $0.name != currentScene && !settings.excludedScenes.contains($0.name) }
            let w = options.map { gaussian($0.energy - target, spread) }
            if let i = rng.pick(weights: w) {
                currentScene = options[i].name
                out.append(.scene(currentScene, transition))
            } else if catalog.scene(currentScene)?.isIdle == true,
                      let first = catalog.playableScenes.first(where: { !settings.excludedScenes.contains($0.name) }) {
                currentScene = first.name
                out.append(.scene(currentScene, transition))
            }
        }
        if palette, isAuto(.palette) {
            let options = catalog.palettes.filter { $0.index != currentPalette && !settings.excludedPalettes.contains($0.index) }
            let w = options.map { gaussian($0.energy - target, spread + 0.1) }
            if let i = rng.pick(weights: w) {
                currentPalette = options[i].index
                out.append(.palette(currentPalette))
            }
        }
        if effects, isAuto(.effects) {
            let fx = chooseEffects(target: target, spread: spread)
            if fx != currentEffects { currentEffects = fx; out.append(.effects(fx)) }
        }
        if (effects || palette), slidesEnabled, isAuto(.slides) {
            let cuts = SlidePolicy.autoCuts(energy: target, chaos: settings.chaos)
            if !cuts.contains(currentCut) || rng.unit() < settings.chaos * 0.5 {
                let c = cuts[Int(rng.unit() * Double(cuts.count)) % cuts.count]
                if c != currentCut { currentCut = c; out.append(.slideCut(c)) }
            }
            let others = decks.filter { $0 != currentDeck }
            if !others.isEmpty, currentDeck == nil || rng.unit() < 0.15 + 0.5 * settings.chaos {
                let d = others[Int(rng.unit() * Double(others.count)) % others.count]
                currentDeck = d
                out.append(.slideDeck(d))
            }
        }
        if params, let info = catalog.scene(currentScene) {
            let candidates = info.params.filter { $0.name != "palette" && isAuto(.sceneParam(scene: info.name, param: $0.name)) }
            let count = min(candidates.count, Int((settings.chaos * 3).rounded()) + 1)
            var pool = candidates
            for _ in 0..<count where !pool.isEmpty {
                let i = Int(rng.unit() * Double(pool.count)) % pool.count
                let p = pool.remove(at: i)
                let amp = 0.15 + 0.35 * settings.chaos
                let v = min(max(p.defaultValue + Float((rng.unit() * 2 - 1) * amp), 0), 1)
                out.append(.sceneParam(scene: info.name, param: p.name, value: v))
            }
        }
        return out
    }

    private mutating func chooseEffects(target: Double, spread: Double) -> Set<String> {
        // 0…3 effects, more with energy; chaos adds ±1 jitter.
        var n = Int((target * 3).rounded())
        if rng.unit() < settings.chaos { n += rng.unit() < 0.5 ? -1 : 1 }
        var pool = catalog.effects.filter { !settings.excludedEffects.contains($0.name) }
        n = min(max(n, 0), min(3, pool.count))
        var chosen: Set<String> = []
        while chosen.count < n, !pool.isEmpty {
            guard let i = rng.pick(weights: pool.map { gaussian($0.energy - target, spread + 0.15) }) else { break }
            chosen.insert(pool[i].name)
            pool.remove(at: i)
        }
        return chosen
    }

    private func gaussian(_ d: Double, _ s: Double) -> Double { exp(-(d * d) / (2 * s * s)) + 1e-3 }

    /// "Next scene" (keyboard/MIDI): manual pick of the next playable scene in catalog order.
    func nextSceneName(after name: String) -> String {
        let list = catalog.playableScenes.map(\.name)
        guard !list.isEmpty else { return name }
        guard let i = list.firstIndex(of: name) else { return list[0] }
        return list[(i + 1) % list.count]
    }
}
