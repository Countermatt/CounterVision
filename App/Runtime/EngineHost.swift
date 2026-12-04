// Owns the render side for the app's lifetime: ONE LinkSession, ONE ClockArbiter, ONE RenderEngine,
// the prepared-scene cache and the post chain. The single place where intents (`LiveState`) become engine
// writes (`apply`), so UI, MIDI, keyboard and auto-pilot all go through the same path.
//
// Threads
//   build(): background (Link init touches the network stack; RenderEngine compiles shaders, may throw).
//   render thread: the FrameInputs closures (arbiter.state + clock publication + audio reader). RT-safe:
//       no locks, no allocation (TripleBuffer publish, atomics).
//   prepare queue (engine-owned + `prepareQueue` here): scene/post-chain compilation.
//   main actor: everything else (apply, arbiter producer API, stats/preview reads).
import Foundation
import IOSurface
import Metal
import VisCore
import VisEngine
import VisSync

/// One published frame clock: presentation host time + the arbiter's state for it.
struct ClockSample: Sendable, Equatable, BitwiseCopyable {
    var host: UInt64 = 0
    var state = ClockState()
}

/// Built off the main thread, then handed to the main actor.
struct EngineCore: @unchecked Sendable {
    let link: LinkSession
    /// rkbx_link OSC receiver (optional clock source, rekordbox profile; UDP 127.0.0.1:4460 only).
    let rkbx: RkbxReceiver
    let arbiter: ClockArbiter
    let engine: RenderEngine
    /// Slides (M1.5). nil if the media engine could not start (reported; scenes still run).
    let media: MediaEngine?
    let mediaError: String?
    /// Rig the core was built for (clock settings + Link enabled state).
    let rig: RigKind
    /// Render thread → main (single writer: render thread; single reader: main tick).
    let clockOut: TripleBuffer<ClockSample>
}

enum EngineBuild {
    static func frameInputs(arbiter: ClockArbiter, clockOut: TripleBuffer<ClockSample>, audio: RenderAudioTap) -> FrameInputs {
        FrameInputs(clock: { host, features in
            // RENDER THREAD. RT-SAFE: arbiter.state is lock/alloc-free; TripleBuffer.publish is a POD copy + atomic.
            let s = arbiter.state(at: host, audio: features)
            clockOut.publish(ClockSample(host: host, state: s))
            return s
        }, audio: { audio.latest() })
    }

    /// Background thread. Throws if Metal / shaders are unavailable (the UI stays up and reports it).
    /// - Parameter rig: from `AppModel.rig` (the single source of truth). rekordbox: the clock comes from the
    ///   master audio and Link stays disabled (never joins the network, no Local Network prompt). Ableton enables it.
    static func build(audio: RenderAudioTap, rig: RigKind) throws -> EngineCore {
        let profile = rig.profile
        let link = LinkSession(initialBPM: profile.clockSettings.initialBPM, enabled: profile.usesLink)
        let rkbx = RkbxReceiver()
        let arbiter = ClockArbiter(link: link, settings: profile.clockSettings, rkbx: rkbx)
        let clockOut = TripleBuffer(ClockSample())
        guard let device = MTLCreateSystemDefaultDevice() else { throw VisEngineError.noDevice }
        var cfg = EngineConfiguration()
        cfg.layerCount = 2   // layer 0: slides, layer 1: generative scenes (Glitch may read layer 0 as input)
        let engine = try RenderEngine(device: device, configuration: cfg,
                                      inputs: frameInputs(arbiter: arbiter, clockOut: clockOut, audio: audio))
        var mcfg = MediaConfiguration()
        mcfg.maxRenderSize = cfg.maxInternalSize
        let media: MediaEngine?, mediaError: String?
        do { media = try MediaEngine(device: device, configuration: mcfg); mediaError = nil } catch {
            media = nil; mediaError = "Slides unavailable: \(error)"
        }
        if profile.usesRkbx { rkbx.start() }  // only once the core exists; loopback bind needs no permission
        return EngineCore(link: link, rkbx: rkbx, arbiter: arbiter, engine: engine, media: media, mediaError: mediaError, rig: rig, clockOut: clockOut)
    }
}

struct DeckStatus: Equatable, Sendable {
    var loading = true
    var items = 0
    var videos = 0
    var skipped: [String] = []
    var error: String?
}

@MainActor
final class EngineHost {
    static let slidesLayer = 0
    static let sceneLayer = 1

    let core: EngineCore
    let catalog: Catalog
    var engine: RenderEngine { core.engine }
    var arbiter: ClockArbiter { core.arbiter }

    /// Error sink → status bar.
    var onError: ((String) -> Void)?
    /// A scene finished preparing (re-run apply so a pending switch can happen).
    var onSceneReady: ((String) -> Void)?
    /// Face on Kick photos after a post-chain prepare: (photos loaded, files skipped). Main thread.
    var onFacePhotos: ((Int, [String]) -> Void)?

    private(set) var prepared: [String: PreparedScene] = [:]
    private var chain: PreparedPostChain?
    private var chainNames: [String] = []
    private let prepareQueue = DispatchQueue(label: "vis.app.prepare", qos: .userInitiated)

    // What has been written to the engine (only changes are written).
    private(set) var sceneTracker = SceneSwitchTracker()
    private var currentTap: RenderAudioTap?
    private var appliedMaster: MasterState?
    private var appliedEffects: Set<String>?
    private var written: [ObjectIdentifier: [Int: Float]] = [:]

    // Slides
    private var slideScene: SlideScene?
    private var slidePrepared: PreparedScene?
    private(set) var decks: [String: MediaDeck] = [:]
    private var appliedDeck: String??
    private var appliedLayers: LayerSetup?
    var onDeckStatus: ((String, DeckStatus) -> Void)?

    private struct LayerSetup: Equatable {
        var slidesOn: Bool
        var sceneOn: Bool
        var blend: BlendMode
        var glitchInput: Bool
    }

    init(core: EngineCore, catalog: Catalog) {
        self.core = core
        self.catalog = catalog
        rig = core.rig
    }

    // MARK: Preparation (all PSOs built here, never per frame)

    /// Prepares `first` (the restored scene) first, then the rest of the catalog, then the post chain.
    func prepareAll(first: String, effectsEnabled: Set<String>, facePhotoFolder: URL?) {
        let engine = core.engine
        let order = [first] + catalog.scenes.map(\.name).filter { $0 != first }
        let factories = Dictionary(FXContent.sceneFactories.map { ($0.name, $0.make) }, uniquingKeysWith: { a, _ in a })
        let effectFactories = FXContent.effectFactories
        let enabled = effectsEnabled
        let media = core.media
        prepareQueue.async { [weak self] in
            for name in order {
                guard let make = factories[name] else { continue }
                let result = Result { try engine.prepare(make()) }
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.sceneDidPrepare(name, result) }
                }
                if name == first {
                    // Post chain right after the first scene so FX are live early too.
                    // Without Face on Kick photos first: their loading (iCloud downloads, a folder-access prompt,
                    // many large files) must never delay the post FX, the other scenes or the slides on a relaunch.
                    Self.preparePostChain(engine: engine, names: effectFactories.map(\.name), enabled: enabled,
                                          facePhotoFolder: nil) { [weak self] r, names, faces in
                        self?.chainDidPrepare(r, names: names)
                        if let faces { self?.onFacePhotos?(faces.0, faces.1) }
                    }
                    if let media {
                        let scene = SlideScene(media: media)
                        let r = Result { try engine.prepare(scene) }
                        DispatchQueue.main.async { [weak self] in
                            MainActor.assumeIsolated { self?.slidesDidPrepare(scene, r) }
                        }
                    }
                }
            }
            // Last: the post chain again, now with the Face on Kick photos (swapped in when ready).
            if facePhotoFolder != nil {
                Self.preparePostChain(engine: engine, names: effectFactories.map(\.name), enabled: enabled,
                                      facePhotoFolder: facePhotoFolder) { [weak self] r, names, faces in
                    self?.chainDidPrepare(r, names: names)
                    if let faces { self?.onFacePhotos?(faces.0, faces.1) }
                }
            }
        }
    }

    /// Builds and prepares the post chain (prepare queue), then hands it to `done` on the main thread together with
    /// Face on Kick's load result (read here, on the queue that prepared it).
    private nonisolated static func preparePostChain(
        engine: RenderEngine, names: [String], enabled: Set<String>, facePhotoFolder: URL?,
        done: @escaping @MainActor (Result<PreparedPostChain, Error>, [String], (Int, [String])?) -> Void
    ) {
        let effects = FXContent.makeEffects(facePhotoFolder: facePhotoFolder)
        let chainResult = Result { try engine.preparePostChain(effects) }
        if case .success(let ch) = chainResult {
            for (i, n) in names.enumerated() { ch.setEnabled(i, enabled.contains(n)) }
        }
        let face = effects.compactMap { $0 as? FaceOnKickEffect }.first
        let faces: (Int, [String])? = face.map { ($0.loadedCount, $0.skipped) }
        DispatchQueue.main.async { MainActor.assumeIsolated { done(chainResult, names, faces) } }
    }

    /// Re-prepares the post chain with another Face on Kick photo folder (off the frame path; the engine swaps the
    /// chain atomically at a frame boundary, effect states restart). Setup action, not for mid-song use.
    func reloadPostChain(effectsEnabled: Set<String>, facePhotoFolder: URL?) {
        let engine = core.engine
        let names = FXContent.effectFactories.map(\.name)
        prepareQueue.async { [weak self] in
            guard self != nil else { return }
            Self.preparePostChain(engine: engine, names: names, enabled: effectsEnabled,
                                  facePhotoFolder: facePhotoFolder) { [weak self] r, names, faces in
                self?.chainDidPrepare(r, names: names)
                if let faces { self?.onFacePhotos?(faces.0, faces.1) }
            }
        }
    }

    private func sceneDidPrepare(_ name: String, _ r: Result<PreparedScene, Error>) {
        switch r {
        case .success(let p):
            prepared[name] = p
            onSceneReady?(name)
        case .failure(let e):
            onError?("Scene \(name) failed to load: \(e)")
        }
    }

    private func chainDidPrepare(_ r: Result<PreparedPostChain, Error>, names: [String]) {
        switch r {
        case .success(let c):
            // A replaced chain's holders are freed; their addresses can be reused by the new chain's holders, so drop
            // their write cache (else a stale "already written" entry could skip the operator's value).
            if let old = chain {
                for i in old.effects.indices { if let h = old.parameters(of: i) { written[ObjectIdentifier(h)] = nil } }
            }
            for i in c.effects.indices { if let h = c.parameters(of: i) { written[ObjectIdentifier(h)] = nil } }
            chain = c
            chainNames = names
            appliedEffects = nil   // force a full write next apply
            core.engine.setPostChain(c)
            onSceneReady?("")
        case .failure(let e):
            onError?("Post-FX failed to load: \(e)")
        }
    }

    private func slidesDidPrepare(_ scene: SlideScene, _ r: Result<PreparedScene, Error>) {
        switch r {
        case .success(let p):
            slideScene = scene
            slidePrepared = p
            appliedDeck = nil
            appliedLayers = nil
            core.engine.schedule(p, layer: Self.slidesLayer, transition: .immediateCut)
            onSceneReady?("")
        case .failure(let e):
            onError?("Slides failed to load: \(e)")
        }
    }

    // MARK: Decks

    /// Loads (or reloads) a deck folder on the media load queue.
    func loadDeck(_ ref: DeckRef) {
        guard let media = core.media else { onDeckStatus?(ref.path, DeckStatus(loading: false, error: core.mediaError)); return }
        onDeckStatus?(ref.path, DeckStatus())
        media.loadDeck(at: URL(fileURLWithPath: ref.path), name: ref.name, replacing: decks[ref.path]) { [weak self] result in
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated { self?.deckDidLoad(ref, result) }
            }
        }
    }

    private func deckDidLoad(_ ref: DeckRef, _ r: Result<MediaDeck, Error>) {
        switch r {
        case .success(let d):
            if let old = decks[ref.path], old !== d { core.media?.unload(old) }
            decks[ref.path] = d
            appliedDeck = nil
            onDeckStatus?(ref.path, DeckStatus(loading: false, items: d.items.count, videos: d.items.filter(\.isVideo).count,
                                               skipped: d.skipped.map { "\($0.file): \($0.reason)" }))
            onSceneReady?("")
        case .failure(let e):
            onDeckStatus?(ref.path, DeckStatus(loading: false, error: "\(e)"))
        }
    }

    func unloadDeck(_ path: String) {
        guard let d = decks.removeValue(forKey: path) else { return }
        if appliedDeck == .some(path) { slideScene?.setDeck(nil); appliedDeck = .some(nil) }
        core.media?.unload(d)
    }

    var loadedDeckPaths: [String] { decks.keys.sorted() }
    var slideStats: SlideStats? { slideScene?.stats }

    private func applySlides(_ state: LiveState) {
        let sl = state.slides
        let deck = sl.deck.flatMap { decks[$0] != nil ? $0 : nil }
        if let scene = slideScene, appliedDeck != .some(deck) {
            scene.setDeck(deck.flatMap { decks[$0] })
            appliedDeck = .some(deck)
        }
        if let p = slidePrepared { write(p, SlideScene.Param.cut.rawValue, sl.cut.normalized, force: false) }
        let slidesOn = sl.enabled && deck != nil && slidePrepared != nil
        let setup = LayerSetup(
            slidesOn: slidesOn,
            sceneOn: !(slidesOn && sl.mix == .slidesOnly),
            blend: !slidesOn ? .alpha : (sl.mix == .add ? .add : sl.mix == .multiply ? .multiply : .screen),
            glitchInput: slidesOn && state.scene == "Glitch")
        guard setup != appliedLayers else { return }
        let c = core.engine.controls
        c.setLayer(Self.slidesLayer, enabled: setup.slidesOn)
        c.setLayer(Self.sceneLayer, enabled: setup.sceneOn)
        c.setLayer(Self.sceneLayer, blend: setup.blend)
        c.setLayer(Self.sceneLayer, input: setup.glitchInput ? Self.slidesLayer : nil)
        appliedLayers = setup
    }

    var isChainReady: Bool { chain != nil }
    func isPrepared(_ scene: String) -> Bool { prepared[scene] != nil }

    // MARK: Apply (the single writer)

    /// Writes the differences between `state` and what the engine has. `transition` is used if the scene
    /// changes. Returns true if the scene switch was scheduled (false = still preparing; call again later).
    @discardableResult
    func apply(_ state: LiveState, transition: SceneTransition = .cutOnBeat, beat: Double = .nan, quantum: Double = 4,
               time: Double = 0) -> Bool {
        let c = core.engine.controls
        let m = state.master
        if appliedMaster?.brightness != m.brightness { c.brightness = m.brightness }
        if appliedMaster?.blackout != m.blackout { c.blackout = m.blackout }
        if appliedMaster?.freeze != m.freeze { c.freeze = m.freeze }
        if appliedMaster?.strobeAllowed != m.strobeAllowed { c.strobeAllowed = m.strobeAllowed }
        let macrosChanged = appliedMaster?.intensity != m.intensity || appliedMaster?.speed != m.speed
        appliedMaster = m

        // Post-FX
        if let chain {
            if appliedEffects != state.effects {
                for (i, n) in chainNames.enumerated() { chain.setEnabled(i, state.effects.contains(n)) }
                appliedEffects = state.effects
            }
            for (i, n) in chainNames.enumerated() {
                guard let holder = chain.parameters(of: i), let info = catalog.effect(n) else { continue }
                for (pi, p) in info.params.enumerated() {
                    let v = Macros.effective(state.effectParam(n, p.name, catalog: catalog), param: p.name, master: m)
                    write(holder, pi, v, force: macrosChanged)
                }
            }
        }

        applySlides(state)

        // Scene (layer 1). Never re-schedule what is on screen (see SceneSwitchTracker).
        var scheduled = true
        if let target = prepared[state.scene] {
            writeSceneParams(target, sceneName: state.scene, state: state, force: macrosChanged)
            switch sceneTracker.request(state.scene, transition: transition, beat: beat, quantum: quantum, time: time) {
            case .none: break
            case .schedule(let t): core.engine.schedule(target, layer: Self.sceneLayer, transition: t)
            case .cancelPending:
                core.engine.schedule(target, layer: Self.sceneLayer, transition: .immediateCut)
            }
        } else if sceneTracker.active != state.scene && sceneTracker.pending != state.scene {
            scheduled = false
        }
        return scheduled
    }

    private func writeSceneParams(_ p: PreparedScene, sceneName: String, state: LiveState, force: Bool) {
        guard let info = catalog.scene(sceneName) else { return }
        for (i, param) in info.params.enumerated() {
            let base: Float = param.name == "palette" && info.hasPalette
                ? catalog.paletteNormalized(state.palette)
                : state.sceneParam(sceneName, param.name, catalog: catalog)
            write(p, i, Macros.effective(base, param: param.name, master: state.master), force: force)
        }
    }

    private func write(_ p: PreparedScene, _ i: Int, _ v: Float, force: Bool) {
        let id = ObjectIdentifier(p)
        if !force, written[id]?[i] == v { return }
        p.set(i, v)
        written[id, default: [:]][i] = v
    }

    // MARK: Reads (main)

    func latestClock() -> ClockSample { core.clockOut.latest() }
    func diagnostics() -> ClockDiagnostics { core.arbiter.latestDiagnostics() }

    /// Operator preview (engine-rendered, downscaled IOSurface). nil = engine has no preview output.
    func previewSurface() -> (surface: IOSurface, frame: UInt64)? {
        guard let f = core.engine.preview?.acquireLatest() else { return nil }
        return (f.surface, f.frameIndex)
    }

    /// Re-wire audio after a capture reconfiguration (same arbiter → beat stays monotonic).
    func rewireAudio(_ tap: RenderAudioTap) {
        currentTap = tap
        core.engine.setInputs(EngineBuild.frameInputs(arbiter: core.arbiter, clockOut: core.clockOut, audio: tap))
        onAudioRewired?()
    }
    var onAudioRewired: (() -> Void)?

    func setInitialTap(_ tap: RenderAudioTap) { if currentTap == nil { currentTap = tap } }

    /// The clock step the idle thread runs while no output is placed (same closure as the render thread).
    func idleClockStep() -> (@Sendable () -> Void)? {
        guard let tap = currentTap else { return nil }
        let inputs = EngineBuild.frameInputs(arbiter: core.arbiter, clockOut: core.clockOut, audio: tap)
        return { let a = inputs.audio(); _ = inputs.clock(HostTime.now(), a) }
    }

    // MARK: Clock producer API (main actor). false = command queue full (dropped).

    @discardableResult func tap(at host: UInt64) -> Bool { core.arbiter.postTap(at: host) }
    @discardableResult func nudge(ms: Double) -> Bool { core.arbiter.postNudge(ms: ms) }
    @discardableResult func resetGuard() -> Bool { core.arbiter.post(.resetGuard) }
    /// App shutdown: stop the rkbx_link receiver thread (closes its UDP socket within ~200 ms).
    func stopRkbx() { core.rkbx.stop() }

    // MARK: Rig profile switch (main actor; soundcheck action, never in the frame path)

    private(set) var rig: RigKind
    /// Serial so enable/disable requests apply in order. `abl_link_enable` joins/leaves the network: not on main.
    private let linkQueue = DispatchQueue(label: "visualiser.link-enable", qos: .utility)

    /// Switches the clock to `newRig`: posts `.setSettings(profile.clockSettings)` to the one long-lived arbiter
    /// (phase-continuous; the arbiter slews onto the new source) and enables/disables the one `LinkSession` off
    /// the main thread. While Link is still joining, the arbiter keeps following audio / coasting.
    /// false = clock command queue full (nothing changed; call again).
    @discardableResult func setRig(_ newRig: RigKind) -> Bool {
        guard newRig != rig else { return true }
        let profile = newRig.profile
        guard core.arbiter.post(.setSettings(profile.clockSettings)) else { return false }
        rig = newRig
        let link = core.link
        let on = profile.usesLink
        linkQueue.async { link.setEnabled(on) }
        if profile.usesRkbx { core.rkbx.start() } else { core.rkbx.stop() }  // spawn / flag a thread only
        return true
    }
}
