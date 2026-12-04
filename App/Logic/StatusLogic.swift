// Status-bar logic (H4, L4, A2): turns app-owned snapshots into short, high-contrast messages. Pure.
// VisAudio types are converted into `AudioInputSnapshot` in Runtime/AudioAdapter.swift (the only file that
// knows VisAudio), so this logic and its tests don't depend on VisAudio.
import Foundation
import VisCore

enum Severity: Int, Comparable, Sendable {
    case ok = 0, info, warn, fail
    static func < (a: Severity, b: Severity) -> Bool { a.rawValue < b.rawValue }
}

struct StatusLine: Equatable, Sendable {
    var severity: Severity
    var text: String
}

/// Mirror of VisAudio.CaptureStatus.
enum AudioStatus: Equatable, Sendable {
    case stopped, starting, running, silentNoPermission, startBlocked, targetNotRunning, deviceMissing, notConfigured
    case failed(Int32)
}

enum AudioPath: Equatable, Sendable { case none, tap, input }

struct AudioInputSnapshot: Equatable, Sendable {
    var status: AudioStatus = .stopped
    var fallbackStatus: AudioStatus = .stopped
    var fallbackEnabled = false
    var active: AudioPath = .none
    var primarySilent = false
    /// Seconds since the capture controller's last health pass; nil = never.
    var heartbeatAge: Double?
    var levelDBFS: Float = -120
    var silent = true
    var sampleRate: Double = 0
    var deviceName = ""
    /// The audio engine could not hand out a reader (features unavailable).
    var readerMissing = false
    /// Rolling kick pitch-drop stats (for tuning the kick-shape thresholds against the user's real kicks).
    var kickDrop = KickDropStats()
}

/// Mirror of the `AudioFeatures.kickDrop*` stats plus the `VisAudio.KickShapeThresholds` constants
/// (filled in Runtime/AudioAdapter.swift, so this logic stays free of VisAudio).
struct KickDropStats: Equatable, Sendable {
    var medianDB: Float = 0
    var p10DB: Float = 0
    /// 0–1 share of hits at or above the shaped threshold.
    var shapedShare: Float = 0
    /// 0–32 measured kick-band hits; 0 = none yet.
    var samples: Int = 0
    var shapedThresholdDB: Float = 0
    var strongThresholdDB: Float = 0
}

enum AudioHealth: Equatable, Sendable {
    case ok
    case noPermission
    case startBlocked
    case rekordboxNotRunning
    case flx4Missing
    case silent
    case onFallback
    case wedged
    case failed(Int32)
    case starting
    case stopped
    case noReader

    /// Profile-aware wording (Listening has no rekordbox / FLX4).
    func line(_ profile: RigKind) -> StatusLine {
        guard profile == .listening else { return line }
        switch self {
        case .noPermission: return StatusLine(severity: .warn, text: Self.notVerifiedListeningText)
        case .rekordboxNotRunning: return StatusLine(severity: .warn, text: "No browser / Spotify audio yet: press play")
        case .flx4Missing: return StatusLine(severity: .fail, text: "No sound output device")
        case .silent: return StatusLine(severity: .warn, text: "Browser / Spotify silent (if music is playing: check System Audio Recording permission)")
        default: return line
        }
    }

    var line: StatusLine {
        switch self {
        case .ok: StatusLine(severity: .ok, text: "Audio OK")
        // Review U1: silence-derived (exact zeros since the session started), not proof: WARN like the checklist.
        case .noPermission: StatusLine(severity: .warn, text: Self.notVerifiedText)
        case .startBlocked: StatusLine(severity: .fail, text: "macOS is waiting for a permission answer — relaunch may be required")
        case .rekordboxNotRunning: StatusLine(severity: .warn, text: "rekordbox not running (or not playing yet)")
        case .flx4Missing: StatusLine(severity: .fail, text: "DDJ-FLX4 not found — check USB")
        case .silent: StatusLine(severity: .warn, text: "rekordbox silent (if music is playing: check System Audio Recording permission)")
        case .onFallback: StatusLine(severity: .warn, text: "On backup input (tap silent)")
        case .wedged: StatusLine(severity: .fail, text: "Audio controller not responding")
        case .failed(let s): StatusLine(severity: .fail, text: "Audio capture failed (\(s))")
        case .starting: StatusLine(severity: .info, text: "Starting audio capture…")
        case .stopped: StatusLine(severity: .warn, text: "Audio stopped")
        case .noReader: StatusLine(severity: .fail, text: "Audio features unavailable (reader slots full)")
        }
    }

    static let notVerifiedText = "No audio yet, permission not verified — play a track in rekordbox (if it stays silent while music plays: Privacy & Security › Screen & System Audio Recording)"
    static let notVerifiedListeningText = "No audio yet, permission not verified — play something in the browser / Spotify (if it stays silent while music plays: Privacy & Security › Screen & System Audio Recording)"

    /// Needs the "Open System Settings" button.
    var needsPermissionButton: Bool { self == .noPermission || self == .startBlocked || self == .silent }
}

/// Display debounce for `ClockState.locked` (rt-review pass 8, minor 6). The raw flag (phase error < 10 ms) can
/// flicker during tempo ramps; the UI shows a change only after it has held for `holdSeconds`.
/// Pure value type: fed by the main-thread tick with host seconds; never touches the frame path.
struct LockDebouncer: Equatable, Sendable {
    var holdSeconds: Double = 1.0
    /// Debounced value shown by the status line and the checklist.
    private(set) var locked = false
    /// When the raw value started to disagree with `locked`; nil = agrees.
    private var pendingSince: Double?

    init(holdSeconds: Double = 1.0) { self.holdSeconds = holdSeconds }

    /// - Parameters: raw state from the published clock; `now` in seconds (monotonic host time).
    /// Not following a live reference (internal clock / coasting) drops the lock at once: the coast line shows then.
    @discardableResult mutating func update(_ c: ClockState, now: Double) -> Bool {
        let rawLocked = c.locked && (c.source == .audio || c.source == .link || c.source == .rkbx)
        guard now.isFinite else { return locked }
        if c.source == .freeRun { locked = false; pendingSince = nil; return false }
        if rawLocked == locked { pendingSince = nil; return locked }
        guard let since = pendingSince, now >= since else { pendingSince = now; return locked }  // also: time went back
        if now - since >= holdSeconds { locked = rawLocked; pendingSince = nil }
        return locked
    }

    /// `c` with `locked` replaced by the debounced value.
    func applied(to c: ClockState) -> ClockState { var o = c; o.locked = locked; return o }
}

/// Generic display debounce: `value` changes only after a different raw value has held for `holdSeconds`.
/// Pure; fed from the main-thread tick with host seconds.
struct HoldDebouncer<Value: Equatable & Sendable>: Equatable, Sendable {
    var holdSeconds: Double
    private(set) var value: Value
    private var candidate: Value
    private var since: Double?

    init(_ initial: Value, holdSeconds: Double = 1.0) {
        value = initial; candidate = initial; self.holdSeconds = holdSeconds
    }

    @discardableResult mutating func update(_ raw: Value, now: Double) -> Value {
        guard now.isFinite else { return value }
        if raw == value { since = nil; candidate = raw; return value }
        // A different candidate (or time going backwards) restarts the hold.
        if raw != candidate || since == nil || now < (since ?? now) { candidate = raw; since = now; return value }
        if let t = since, now - t >= holdSeconds { value = raw; since = nil }
        return value
    }
}

/// Display debounce for short engine flags (flash-limiter recovery, held resolution change): shows a raised
/// flag at once and clears it only after it has stayed down for `holdSeconds`. Unlike `HoldDebouncer`, the
/// rise is not delayed: a recovery lasts ≤ 1.1 s and the operator must see it while the screen is dimmed.
/// Pure; fed from the main-thread status tick (~4 Hz) with host seconds.
struct ReleaseDebouncer: Equatable, Sendable {
    var holdSeconds: Double
    private(set) var value = false
    private var lowSince: Double?

    init(holdSeconds: Double = 1.0) { self.holdSeconds = holdSeconds }

    @discardableResult mutating func update(_ raw: Bool, now: Double) -> Bool {
        guard now.isFinite else { return value }
        if raw { value = true; lowSince = nil; return true }
        guard value else { return false }
        guard let t = lowSince, now >= t else { lowSince = now; return true }   // also: time went back
        if now - t >= holdSeconds { value = false; lowSince = nil }
        return value
    }
}

/// Mirror of `VisSync.AudioEntryBlock` (why the audio beat isn't driving the clock). Converted in Runtime.
enum EntryBlock: UInt8, Sendable, Equatable {
    case none, stale, coasting, notLocked, step, octave, grid, kick
}

/// Mirror of `VisSync.AudioTempoPending`.
enum TempoPendingKind: UInt8, Sendable, Equatable { case none, step, octave }

/// Raw entry diagnostics for the status line (from `ClockDiagnostics`, converted in Runtime).
struct ClockEntryRaw: Equatable, Sendable {
    var block: EntryBlock = .none
    /// Seconds entry has been blocked while the tracker reports a locked grid (0 otherwise).
    var blockedSeconds: Double = 0
    /// Tempo change pending on the audio source itself (source == .audio, not locked meanwhile).
    var tempoPending: TempoPendingKind = .none
    /// Follow-tempo-only (user decision 2026-11-20): internal clock at the tracker's tempo, own phase, because the
    /// tracker's grid isn't kick-backed. Mirror of `ClockDiagnostics.audioTempoOnly`.
    var tempoOnly = false
}

/// Short operator-facing reason for "still locking". Only reasons where the tracker has found a beat; stale /
/// silent / no grid are "no beat", not "locking".
enum LockingReason: Equatable, Sendable {
    case tempoChange, octave, newGrid, confirmingKicks

    var text: String {
        switch self {
        case .tempoChange: "tempo change"
        case .octave: "double/half tempo"
        case .newGrid: "new beat grid"
        case .confirmingKicks: "confirming kicks"
        }
    }

    static func from(_ r: ClockEntryRaw) -> LockingReason? {
        switch r.block {
        case .step: return .tempoChange
        case .octave: return .octave
        case .grid: return .newGrid
        case .kick: return .confirmingKicks
        case .none:
            switch r.tempoPending {
            case .step: return .tempoChange
            case .octave: return .octave
            case .none: return nil
            }
        case .stale, .coasting, .notLocked: return nil
        }
    }
}

/// What the status line gets: the debounced reason plus the raw stuck-entry facts.
struct ClockEntryStatus: Equatable, Sendable {
    /// Debounced (`HoldDebouncer`, 1 s) so the text doesn't flicker.
    var reason: LockingReason?
    var raw = ClockEntryRaw()
    /// Debounced (`HoldDebouncer<Bool>`, 1 s) `raw.tempoOnly`.
    var tempoOnly = false

    /// rkbx_link display state (debounced in AppModel; see `RkbxDisplay`).
    var rkbx = RkbxDisplay()

    /// The clock is in follow-tempo-only right now (debounced flag, and the clock state agrees).
    func followsTempoOnly(_ c: ClockState) -> Bool { tempoOnly && c.source == .freeRun && !c.coasting }

    /// Grid locked and stable but kicks never confirmed for longer than the safety valve (≈ 8 beats) should take.
    var kickStuck: Bool {
        raw.block == .kick && raw.blockedSeconds.isFinite && raw.blockedSeconds > StatusLogic.kickStuckSeconds
    }
}

/// Mirror of `VisSync.RkbxBlock` (why rkbx_link isn't driving). Converted in Runtime/RigKind+Profile.swift.
enum RkbxBlockKind: UInt8, Sendable, Equatable {
    case none, disabled, notReceiving, portInUse, stale, badData, bpmMismatch, unstable, settling, verifying
    case disagreeTempo, disagreePhase
}

/// Mirror of `VisSync.RkbxReceiverStatus`.
enum RkbxReceiverKind: UInt8, Sendable, Equatable { case off, listening, receiving, bindFailed }

/// Raw rkbx_link facts from `ClockDiagnostics` (converted in Runtime; doubles already finite).
struct RkbxRaw: Equatable, Sendable {
    var block: RkbxBlockKind = .disabled
    var receiver: RkbxReceiverKind = .off
    var healthy = false
    var agreeing = false
    var audioReference = false
    /// rkbx drives without a kick-confirmed audio grid to check it against.
    var unverified = false
    /// rkbx receiving but rejected (disagrees / garbage); the clock uses audio or internal.
    var warning = false
    /// Trusted rkbx drives while disagreeing with a kick-confirmed audio grid (user decision 2026-11-28).
    var disagreesWithAudio = false
    var packetAgeSeconds: Double = -1
    var packetRateHz: Double = 0
    var bpm: Double = 0
    var smoothedBPM: Double = 0
    var phaseErrorMs: Double = 0
    var audioOffsetMs: Double = 0
    /// 0-based master deck; nil = unknown.
    var masterDeck: Int?
    var masterChanges: UInt32 = 0
    var barAligned = false
    /// UDP port the receiver listens on (for the port-in-use text).
    var port: UInt16 = 4460
}

/// What the operator sees about rkbx_link, worst first within the problem cases.
enum RkbxState: Equatable, Sendable {
    /// Not started (Ableton profile).
    case off
    /// Port could not be bound.
    case portInUse
    /// Receiving but rejected (`RkbxRaw.warning`).
    case disagree
    /// Driving the clock.
    case driving
    /// Receiving, healthy and agreeing with the audio grid, not (yet) driving.
    case agreeing
    /// Receiving, not driving, no verdict (settling / verifying / stale / no audio reference).
    case receiving
    /// Listening, nothing received (rkbx_link not running, rekordbox paused). Never a warning: rkbx is optional.
    case absent

    /// - Parameter driving: the published clock's source is `.rkbx`.
    static func from(_ r: RkbxRaw, driving: Bool) -> RkbxState {
        if r.receiver == .bindFailed || r.block == .portInUse { return .portInUse }
        if driving { return .driving }
        if r.warning { return .disagree }
        switch r.receiver {
        case .off: return .off
        case .listening, .bindFailed: return .absent
        case .receiving: return r.healthy && r.agreeing ? .agreeing : .receiving
        }
    }
}

/// Debounced rkbx display state fed from the main-thread tick (30 Hz) with host seconds. Pure value type.
/// - `state`: `HoldDebouncer` (changes after holding 1 s), so warnings don't flicker.
/// - `unverified`: shown at once, cleared after 1 s verified (`ReleaseDebouncer`): "verified" must be earned.
struct RkbxDisplay: Equatable, Sendable {
    private var stateDebounce = HoldDebouncer<RkbxState>(.off)
    private var unverifiedDebounce = ReleaseDebouncer()
    private var disagreeDebounce = HoldDebouncer<Bool>(false)
    private(set) var raw = RkbxRaw()

    init() {}

    var state: RkbxState { stateDebounce.value }
    var unverified: Bool { unverifiedDebounce.value }
    /// Driving while disagreeing with the audio beat (held 1 s, so a single odd beat doesn't flash a line).
    var disagreesWithAudio: Bool { disagreeDebounce.value }
    var port: UInt16 { raw.port }

    mutating func update(_ r: RkbxRaw, driving: Bool, now: Double) {
        raw = r
        stateDebounce.update(RkbxState.from(r, driving: driving), now: now)
        unverifiedDebounce.update(driving && r.unverified, now: now)
        disagreeDebounce.update(driving && r.disagreesWithAudio, now: now)
    }
}

enum StatusLogic {
    static func audioHealth(_ a: AudioInputSnapshot) -> AudioHealth {
        if a.readerMissing { return .noReader }
        if let age = a.heartbeatAge, age > 3, a.status != .stopped { return .wedged }
        if a.active == .input, a.fallbackStatus == .running { return .onFallback }
        switch a.status {
        case .startBlocked: return .startBlocked
        case .silentNoPermission: return .noPermission
        case .deviceMissing: return .flx4Missing
        case .targetNotRunning: return .rekordboxNotRunning
        case .failed(let s): return .failed(s)
        case .starting: return .starting
        case .stopped: return .stopped
        case .notConfigured: return .stopped
        case .running: return a.primarySilent ? .silent : .ok
        }
    }

    /// Capture running and delivering from a source: only then does "silent" mean the music stopped.
    static func captureHealthy(_ a: AudioInputSnapshot) -> Bool {
        if a.readerMissing { return false }
        if let age = a.heartbeatAge, age > 3 { return false }
        switch a.active {
        case .none: return false
        case .tap: return a.status == .running
        case .input: return a.fallbackStatus == .running
        }
    }

    static func fallbackLine(_ a: AudioInputSnapshot) -> StatusLine? {
        guard a.fallbackEnabled else { return nil }
        switch a.fallbackStatus {
        case .notConfigured: return StatusLine(severity: .warn, text: "Backup input enabled but no device chosen")
        case .deviceMissing: return StatusLine(severity: .warn, text: "Backup input device missing")
        case .silentNoPermission: return StatusLine(severity: .warn, text: "Backup input silent (Microphone permission?)")
        default: return nil
        }
    }

    // MARK: Clock

    /// Makes a published ClockState safe for the UI (no trapping conversions downstream): finite beat
    /// (else the previous one), bpm in 20…400, quantum a whole number in 1…16, finite offset.
    static func sanitized(_ c: ClockState, previous p: ClockState) -> ClockState {
        var o = c
        if !o.beat.isFinite { o.beat = p.beat.isFinite ? p.beat : 0 }
        if !o.bpm.isFinite || o.bpm < 20 || o.bpm > 400 { o.bpm = p.bpm.isFinite && p.bpm >= 20 && p.bpm <= 400 ? p.bpm : 120 }
        o.quantum = o.quantum.isFinite ? min(max(o.quantum.rounded(), 1), 16) : 4
        if let off = o.linkAudioOffsetMs, !off.isFinite { o.linkAudioOffsetMs = nil }
        if !o.confidence.isFinite { o.confidence = 0 }
        o.linkPeers = max(0, o.linkPeers)
        if !o.coastingSeconds.isFinite || o.coastingSeconds < 0 { o.coastingSeconds = 0 }
        return o
    }

    static func sourceName(_ s: ClockSource) -> String {
        switch s {
        case .link: "LINK"
        case .audio: "AUDIO"
        case .tap: "TAP"
        case .freeRun: "INTERNAL"
        case .rkbx: "RKBX"
        }
    }

    /// Coasting longer than this is no longer "a breakdown": probably silence (track stopped) or a lost tap.
    static let longCoastSeconds: Double = 60
    /// The unconfirmed-kick safety valve enters after 8 beats (≈ 2.6–3.7 s at 130–185 BPM); 8 s = really stuck.
    static let kickStuckSeconds: Double = 8

    /// Badge next to the BPM: the source, or COAST while the internal clock carries the last real tempo.
    static func clockBadge(_ c: ClockState, entry: ClockEntryStatus = ClockEntryStatus()) -> String {
        if entry.followsTempoOnly(c) { return "TEMPO" }
        return c.source == .freeRun && c.coasting ? "COAST" : sourceName(c.source)
    }

    /// - Parameter stale: no frame published the clock for a while (output stopped).
    /// - Parameter profile: rekordbox = clock from the master audio, Link never used (so no Link texts there).
    /// - Parameter entry: why audio isn't (yet) driving / locked; reason debounced by the caller.
    /// - Parameter captureHealthy: `captureHealthy(_:)` of the current audio snapshot. When false while coasting
    ///   with `.audioSilent`, the coast is a dead tap, not a breakdown, and the line says so at warning level.
    static func clockLine(_ c: ClockState, stale: Bool, profile: RigKind = .rekordbox,
                          entry: ClockEntryStatus = ClockEntryStatus(),
                          captureHealthy: Bool = true) -> StatusLine {
        if stale { return StatusLine(severity: .warn, text: "Clock paused (no output running)") }
        let bpm1 = String(format: "%.1f", c.bpm)
        let locking = entry.reason.map { " (locking: \($0.text))" } ?? ""
        // Follow tempo only: replaces "Internal clock" and the stuck-kick line in that state.
        if entry.followsTempoOnly(c) {
            return StatusLine(severity: .warn, text: "Following tempo \(bpm1) BPM (beat not confirmed) — tap to sync")
        }
        // Beat found but kick confirmation stuck: the operator can fix it with TAP.
        if entry.kickStuck && c.source != .audio && c.source != .link && c.source != .rkbx {
            return StatusLine(severity: .warn, text: "Beat found but not confirmed — tap to sync")
        }
        // Coasting first: the arbiter also flags `.audioSilent` while coasting after the music stops, and the
        // coast line says more (how long, at which tempo). Short coasts are normal (breakdowns).
        if c.source == .freeRun && c.coasting {
            let secs = c.coastingSeconds.isFinite ? Int(min(max(0, c.coastingSeconds), 1e9)) : 0  // never a trapping conversion
            let text = "Coasting \(secs) s at \(String(format: "%.0f", c.bpm)) BPM"
            // Dead/wedged/failed capture: same coast, but the operator must see the cause on the clock line too.
            if c.warning == .audioSilent && !captureHealthy {
                return StatusLine(severity: .warn, text: text + " — audio lost")
            }
            if c.coastingSeconds >= longCoastSeconds {
                // A beat is there but entry is held (tempo change / octave / kicks): not "music stopped".
                if let r = entry.reason {
                    return StatusLine(severity: .warn, text: text + " — beat found, \(r.text) not confirmed: tap to sync")
                }
                return StatusLine(severity: .warn, text: text + " — no beat: music stopped or audio tap lost?")
            }
            return StatusLine(severity: .info, text: text + locking)
        }
        // rkbx driving: its own line wins over `.audioSilent` (the clock is fine; the audio column shows the audio
        // problem, and "not confirmed by audio" already says the music isn't checking it).
        if c.source == .rkbx { return rkbxClockLine(c, unverified: entry.rkbx.unverified) }
        switch c.warning {
        case .noLinkPeers:
            // Only produced when Link drives the clock (Ableton profile).
            if profile == .ableton { return StatusLine(severity: .warn, text: "No Link peers — Ableton: turn Link on in Live") }
        case .audioSilent: return StatusLine(severity: .warn, text: "No audio for the beat tracker")
        case .linkAudioMismatch, .none: break  // mismatch is no longer produced
        }
        switch c.source {
        case .freeRun: return StatusLine(severity: .warn, text: "Internal clock" + locking)
        case .audio:
            return c.locked ? StatusLine(severity: .ok, text: "AUDIO \(bpm1) BPM")
                : StatusLine(severity: .info, text: "AUDIO \(bpm1) BPM" + (entry.reason == nil ? " (locking)" : locking))
        case .rkbx: return rkbxClockLine(c, unverified: entry.rkbx.unverified)
        case .link, .tap:
            return StatusLine(severity: .ok, text: "\(sourceName(c.source)) \(bpm1) BPM")
        }
    }

    // MARK: rkbx_link (optional clock source, rekordbox profile)

    /// Clock line while rkbx drives. `unverified` is the debounced flag (`RkbxDisplay.unverified`).
    static func rkbxClockLine(_ c: ClockState, unverified: Bool) -> StatusLine {
        let bpm1 = String(format: "%.1f", c.bpm)
        return unverified
            ? StatusLine(severity: .info, text: "REKORDBOX \(bpm1) BPM (master deck, not confirmed by audio)")
            : StatusLine(severity: .ok, text: "REKORDBOX \(bpm1) BPM (master deck, verified)")
    }

    static let rkbxDisagreeText = "rekordbox grid disagrees with the music, following the audio"
    static let rkbxDrivingDisagreeText = "rekordbox grid disagrees with the audio beat, following rekordbox (check the track's beatgrid)"
    static func rkbxPortInUseText(_ port: UInt16) -> String { "rkbx_link port \(port) in use" }

    /// Secondary clock-column line: only problems the operator can act on. rkbx is optional, so absence is never a
    /// warning (nil). Precedence: port in use, then disagreement. Ableton profile: always nil.
    static func rkbxLine(_ d: RkbxDisplay, profile: RigKind = .rekordbox) -> StatusLine? {
        guard profile == .rekordbox else { return nil }
        switch d.state {
        case .portInUse: return StatusLine(severity: .warn, text: rkbxPortInUseText(d.port))
        case .disagree: return StatusLine(severity: .warn, text: rkbxDisagreeText)
        case .driving:
            return d.disagreesWithAudio ? StatusLine(severity: .info, text: rkbxDrivingDisagreeText) : nil
        case .off, .absent, .receiving, .agreeing: return nil
        }
    }

    /// Compact diagnostics while packets arrive, e.g. "rkbx: 155.0 BPM · 60 Hz · offset +12 ms · deck 1".
    /// nil when not receiving. Unknown values show "—"; no trapping conversions.
    static func rkbxDetail(_ r: RkbxRaw) -> String? {
        guard r.receiver == .receiving else { return nil }
        let bpm = r.bpm.isFinite && r.bpm > 0 ? String(format: "%.1f BPM", r.bpm) : "— BPM"
        let hz = r.packetRateHz.isFinite && r.packetRateHz >= 0 ? String(format: "%.0f Hz", min(r.packetRateHz, 1e6)) : "— Hz"
        let off = r.audioOffsetMs.isFinite ? String(format: "offset %+.0f ms", min(max(r.audioOffsetMs, -1e6), 1e6)) : "offset —"
        let deck = r.masterDeck.map { "deck \($0 + 1)" } ?? "deck —"
        return "rkbx: " + [bpm, hz, off, deck].joined(separator: " · ")
    }

    // MARK: Kick diagnostics

    /// Stats cover every kick-band hit (bass notes too, not only kicks), so p10 is biased low for tuning.
    /// e.g. "Kick pitch drop (all kick-band hits): median 8.4 dB · p10 6.1 dB · 94 % shaped (32) · thresholds 2.5 / 4.0 dB".
    static let kickDropPrefix = "Kick pitch drop (all kick-band hits): "
    static func kickDropLine(_ k: KickDropStats) -> String {
        func db(_ v: Float) -> String { v.isFinite ? String(format: "%.1f", v) : "—" }
        let thresholds = "thresholds \(db(k.shapedThresholdDB)) / \(db(k.strongThresholdDB)) dB"
        guard k.samples > 0 else { return kickDropPrefix + "— · " + thresholds }
        let share = k.shapedShare.isFinite ? Int((min(max(k.shapedShare, 0), 1) * 100).rounded()) : 0
        return kickDropPrefix + "median \(db(k.medianDB)) dB · p10 \(db(k.p10DB)) dB · \(share) % shaped (\(k.samples)) · "
            + thresholds
    }

    // MARK: Render / system

    static func renderLine(fps: Double, frameP99: Float, gpuP99: Float, refreshHz: Float, stall: Bool, missed: UInt64, running: Bool) -> StatusLine {
        if !running { return StatusLine(severity: .warn, text: "Output not running") }
        if stall { return StatusLine(severity: .fail, text: "OUTPUT STALLED — recovering") }
        let budget = refreshHz > 0 ? 1000 / refreshHz : 16.7
        let sev: Severity = gpuP99 > budget * 0.9 || frameP99 > budget * 1.5 ? .warn : .ok
        return StatusLine(severity: sev, text: String(format: "%.0f fps · frame p99 %.1f ms · GPU p99 %.1f ms · missed %llu",
                                                      fps, frameP99, gpuP99, missed))
    }

    static let limiterRecoveringText = "Flash limiter dimming (recovering)"
    /// Message-log entry (past tense, info), posted when a recovery ENDS: the log line stays on screen.
    static let limiterRecoveredMessage = "Flash limiter dimmed the output briefly (recovery)"
    static let scaleChangePendingText = "Resolution change waits for flashing to settle"

    /// The flash limiter's area rule is recovering: over-budget rises are dimmed for ≤ 1.1 s (debounced flag).
    static func limiterLine(recovering: Bool) -> StatusLine? {
        recovering ? StatusLine(severity: .warn, text: limiterRecoveringText) : nil
    }

    /// A governor / forced-quality resolution change is held until flashing settles (debounced flag).
    static func scaleChangePendingLine(_ pending: Bool) -> StatusLine? {
        pending ? StatusLine(severity: .info, text: scaleChangePendingText) : nil
    }

    /// Secondary render line: the size actually rendered (not the governor's wanted quality level, which can be
    /// held back by the limiter), the flagged flash area when present, and the output name.
    /// e.g. "Render 1920×1080 · flash area 12 % · BenQ".
    static func renderDetail(width: Int32, height: Int32, flaggedArea: Float, output: String) -> String {
        let size = width > 0 && height > 0 ? "Render \(width)×\(height)" : "Render —"
        var parts = [size]
        if flaggedArea.isFinite, flaggedArea >= 0.01 {
            parts.append("flash area \(Int((min(flaggedArea, 1) * 100).rounded())) %")
        }
        parts.append(output)
        return parts.joined(separator: " · ")
    }

    static func thermalLine(_ t: ProcessInfo.ThermalState) -> StatusLine {
        switch t {
        case .nominal: StatusLine(severity: .ok, text: "Thermal OK")
        case .fair: StatusLine(severity: .info, text: "Thermal fair")
        case .serious: StatusLine(severity: .warn, text: "HOT: quality reduced")
        case .critical: StatusLine(severity: .fail, text: "CRITICAL HEAT")
        @unknown default: StatusLine(severity: .info, text: "Thermal ?")
        }
    }

    /// Meter fill 0–1 from dBFS (−60 … 0).
    static func meter(_ dbfs: Float) -> Double {
        guard dbfs.isFinite else { return 0 }
        return Double(min(max((dbfs + 60) / 60, 0), 1))
    }
}
