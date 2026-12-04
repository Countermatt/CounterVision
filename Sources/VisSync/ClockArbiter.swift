import Foundation  // exp, log2
import VisCore

/// State of the audio tempo filter (see `ClockSettings` "Audio tempo filter").
public enum AudioTempoPending: UInt8, Sendable, Equatable, BitwiseCopyable {
    case none
    /// Tracker tempo far from the clock tempo (hard cut / tempo change), waiting `audioTempoStepHoldSeconds`.
    case step
    /// Tracker tempo at ×2 / ×½ of the clock tempo (octave flip), folded back, waiting `audioOctaveHoldSeconds`.
    case octave
}

/// Why the audio beat is not (yet) driving the clock, for the operator UI. `.none` when audio drives the clock
/// (or Link does), or when only the short health hold is still counting.
public enum AudioEntryBlock: UInt8, Sendable, Equatable, BitwiseCopyable {
    case none
    /// No fresh features, or silence.
    case stale
    /// The tracker is coasting (≥ 2 missed beats: breakdown, gap).
    case coasting
    /// No locked grid / confidence below the thresholds / no tempo yet.
    case notLocked
    /// A large tempo change (hard cut) is waiting for confirmation.
    case step
    /// A ×2 octave flip is pending (anchors may be off-beats).
    case octave
    /// The grid is new (re-seed / tempo jump) and the entry gate is still counting.
    case grid
    /// Grid locked and stable, but not kick-confirmed yet (the unconfirmed safety valve is counting, or, if no
    /// kick-shaped hit ever landed on this grid, e.g. an off-beat bassline, waiting for one).
    case kick
}

/// Why rkbx_link isn't driving the clock (or `.none` when it is), for the operator UI.
public enum RkbxBlock: UInt8, Sendable, Equatable, BitwiseCopyable {
    case none
    /// Profile doesn't use rkbx (Ableton) or no receiver is attached.
    case disabled
    /// Receiver running but no rkbx_link packet yet / for > 1 s (not installed, not running, rekordbox paused).
    case notReceiving
    /// The receiver could not bind its UDP port (another app uses it).
    case portInUse
    /// Beat packets older than `rkbxStaleSeconds` (deck paused / stopped, track without beatgrid, rkbx_link died).
    case stale
    /// BPM unknown, non-finite or outside 40–300 / no usable beat position.
    case badData
    /// Reported BPM and the beat positions' own tempo disagree (garbage: rekordbox version mismatch?).
    case bpmMismatch
    /// ≥ 2 beat-position jumps within 2 s (garbage, scratching, repeated beat jumps).
    case unstable
    /// Healthy, waiting for `rkbxHealthHoldSeconds`.
    case settling
    /// Healthy; the audio grid is kick-confirmed and rkbx has not yet agreed with it for `rkbxAgreeBeats` anchors.
    case verifying
    /// Rejected: rkbx tempo disagreed with the confirmed audio grid for `rkbxDisagreeBeats` anchors. WARNING.
    case disagreeTempo
    /// Rejected: rkbx beat phase disagreed with the confirmed audio grid (badly gridded track?). WARNING.
    case disagreePhase
}

/// Extra per-frame health info for the operator UI (L4) beyond `ClockState`. Published every frame through a
/// `TripleBuffer`; read it with `ClockArbiter.latestDiagnostics()` on the main actor.
public struct ClockDiagnostics: Sendable, Equatable, BitwiseCopyable {
    /// Remaining fractional phase error being slewed away (target − visual, in beats, wrapped).
    public var phaseErrorBeats: Double = 0
    /// Whole beats skipped forward this frame (bar re-alignment at a beat boundary, Link only), 0 = none.
    public var skippedBeats: Double = 0
    /// Total whole beats skipped since start.
    public var skippedBeatsTotal: Double = 0
    public var linkUsable = false
    public var audioHealthy = false
    /// A kick was detected recently enough to count as beat evidence (always true when the gate is off).
    public var audioKickEvidence = false
    /// Seconds since the tracker's grid was last (re)seeded (epoch change or > 3 % tempo jump), 0 = no grid.
    /// Entering audio needs ≥ `audioEnterGridBeats` of it.
    public var audioGridStableSeconds: Double = 0
    /// Last `AudioFeatures.audioGridEpoch` seen.
    public var audioGridEpoch: UInt32 = 0
    /// `AudioFeatures.audioGridKickConfirmed` of the latest features.
    public var audioKickConfirmed = false
    /// `AudioFeatures.audioGridKickShapedSinceSeed` of the latest features (the valve needs it).
    public var audioKickShaped = false
    /// Why audio isn't driving the clock (`.none` = it is, or nothing blocks it).
    public var audioEntryBlocked: AudioEntryBlock = .none
    /// Seconds entry has been blocked (any reason other than `.none`) while the tracker reports a locked grid,
    /// 0 otherwise. UI: warn "Beat found but not confirmed — tap to sync" when this exceeds ~8 s.
    public var audioEntryBlockedSeconds: Double = 0
    /// Tracker judged to run at ×2 for good (octave give-up): its anchors are followed modulo ½ beat.
    public var audioTrackerDouble = false
    /// Follow-tempo-only (user decision 2026-11-20): the clock is on the internal clock (`ClockState.source ==
    /// .freeRun`, `coasting == false`) but runs at the tracker's filtered tempo, keeping its own phase, because the
    /// tracker's grid isn't kick-backed. UI: "Following tempo (beat not confirmed) — tap to sync".
    public var audioTempoOnly = false
    /// Count of times audio was dropped because the tracker re-seeded its grid while audio was healthy and the new
    /// grid had no kick backing yet (rt-review pass 13 MJ-1). Legitimate re-seeds count too (they re-enter through
    /// the normal entry gate once their kicks confirm). Counted on audio health, which is tracked whatever the active
    /// source: with `linkDrivesClock` and `audioRequireKickConfirmed` both on it also counts while Link drives (the
    /// stock `.ableton` profile has the kick gate off and never counts).
    public var audioReseedDrops: Int = 0
    public var tapActive = false
    /// Tracker tempo of the latest features (unfiltered), 0 = unknown.
    public var rawAudioBPM: Double = 0
    /// Accepted, smoothed audio tempo (what the audio clock runs at), 0 = none yet.
    public var smoothedAudioBPM: Double = 0
    /// Tempo change waiting for confirmation, and the tracker tempo it is waiting on.
    public var audioTempoPending: AudioTempoPending = .none
    public var pendingAudioBPM: Double = 0
    public var userOffsetMs: Double = 0
    public var tapBPM: Double? = nil
    /// Count of frames where the non-finite guard had to restore the clock (should stay 0).
    public var nonFiniteRecoveries: Int = 0

    // MARK: rkbx_link (all zero / false / .disabled when no receiver is attached or the profile doesn't use it)
    /// Why rkbx isn't driving (`.none` = it is, `ClockState.source == .rkbx`).
    public var rkbxBlock: RkbxBlock = .disabled
    /// Receiver status as published by `RkbxReceiver`.
    public var rkbxReceiver: RkbxReceiverStatus = .off
    /// Beat packets fresh and data sane (before the health hold and the agreement check).
    public var rkbxHealthy = false
    /// Latest agreement check against a kick-confirmed audio grid passed (tempo and phase). false when no check ran.
    public var rkbxAgreeing = false
    /// The audio tracker currently has a kick-confirmed grid to check rkbx against.
    public var rkbxAudioReference = false
    /// rkbx drives the clock without audio confirmation (no confirmed audio grid: tempo-only, coasting, quiet
    /// kicks). UI note: "Following rekordbox grid (not confirmed by audio)".
    public var rkbxUnverified = false
    /// Show a warning: rkbx is receiving but rejected (`.disagreeTempo` / `.disagreePhase` / `.bpmMismatch` /
    /// `.unstable`); the clock uses audio / internal instead.
    public var rkbxWarning = false
    /// rkbx drives (trusted) while it disagrees with a kick-confirmed audio grid: the visuals follow rekordbox's
    /// grid, which may be off if the track's beatgrid is wrong. Informational.
    public var rkbxDisagreesWithAudio = false
    /// Seconds since the last beat packet (−1 = none).
    public var rkbxPacketAgeSeconds: Double = -1
    public var rkbxPacketRateHz: Double = 0
    /// rkbx tempo (beat-position slope) and the smoothed tempo the clock runs at while on rkbx. 0 = unknown.
    public var rkbxBPM: Double = 0
    public var rkbxSmoothedBPM: Double = 0
    /// Latest rkbx-vs-audio-anchor phase residual (ms, positive = rkbx ahead), after the offset compensation.
    public var rkbxPhaseErrorMs: Double = 0
    /// Learned rkbx-vs-audio offset (ms, positive = rkbx ahead of the heard audio) + `rkbxOffsetMs`: what is applied.
    public var rkbxAudioOffsetMs: Double = 0
    public var rkbxAgreeStreak: Int = 0
    public var rkbxDisagreeStreak: Int = 0
    /// Times rkbx was dropped while driving because it disagreed with audio.
    public var rkbxDrops: Int = 0
    /// Master deck (0-based, −1 unknown) and master / track change count, from the receiver.
    public var rkbxMasterDeck: Int8 = -1
    public var rkbxMasterChanges: UInt32 = 0
    /// rkbx sends the bar phase and the clock aligns bars to rekordbox's grid (`rkbxAlignBars`).
    public var rkbxBarAligned = false
    public init() {}
}

// RT-SAFE
/// The visual clock. Called once per frame on the render thread with the frame's **presentation** host time.
///
/// Lifetime: the app keeps **one** `ClockArbiter` for its whole lifetime. Rig-profile changes go through
/// `ClockCommand.setSettings(profile.clockSettings)` (and enabling / disabling the `LinkSession`), never by
/// replacing the arbiter. `handover(from:at:)` exists for the rare case where a new instance must continue an
/// old one's beat.
///
/// Sources, in priority order (per rig profile, `ClockSettings.linkDrivesClock`):
/// - Ableton: Link → audio beat tracker → tap tempo → internal.
/// - rekordbox: rkbx_link (optional `RkbxSource`; with `rkbxTrusted` (default) whenever healthy, else only when
///   agreeing with a kick-confirmed audio grid, or alone when there is no such grid) → audio beat tracker (master channel) → tap tempo → internal (coasting). Link is
///   never captured. rkbx phase is aligned modulo the bar (rekordbox's downbeat, `rkbxAlignBars`) or 1 beat.
///
/// - Link is usable while it has peers (plus `linkPeerGraceSeconds`).
/// - Audio is usable while features are fresh, not silent, the tracker is confident and kicks keep coming (beat
///   evidence), all with hysteresis. Entry needs a kick-backed grid; a tracker re-seed (`audioGridEpoch` change)
///   whose new grid no kick backs yet leaves audio at once (rt-review pass 13 MJ-1). Its tempo goes through a filter: small changes are smoothed (EMA), large
///   ones (hard cut) are held briefly and then taken directly, octave flips are folded back unless they persist.
///   While a large change is pending the beat anchors are not followed (the clock carries on as before).
/// - Tap only counts when tapped after the last frame a real source (Link / audio) drove the clock, so a stale
///   tap never replaces coasting.
/// - Internal: continues the visual beat at the last real tempo (`ClockState.coasting`), e.g. through a
///   breakdown; when the beat returns the audio grid is slewed in.
/// - The visual `beat` is never set from a source: each frame it advances at the source tempo plus a phase
///   correction clamped to ±`maxRateDeviation`, so it is monotonic and every source change, Link join, nudge or
///   tap is slewed. Link phase is aligned modulo the quantum (bars); audio and tap phase modulo 1 beat.
/// - Bar alignment (Link): when the remaining error (mod quantum) contains whole beats, only the **fractional**
///   part is slewed; the whole beats are applied as a forward-only skip exactly when the visual beat crosses a beat
///   boundary (a backward difference of n beats becomes a forward skip of quantum − n). Beat-fraction continuity
///   is preserved, so pulses stay on the kicks. Consumers counting beats via `floor(beat)` may see one frame
///   advance by more than one integer: treat that as a single beat event (`diagnostics.skippedBeats` > 0).
///   The audio chain never skips (modulus 1).
///
/// Convergence: a fractional error f needs about |f| / maxRateDeviation beats (≤ 0.5 / 0.08 ≈ 6.25 beats).
///
/// Threading: all state is owned by the render thread (`state(at:audio:)`, `step`, `apply`, `handover`,
/// `attachRecorder` before the first frame). Other code talks to it only through the `@MainActor` producer API
/// (`post`, `postTap`, `postNudge`), which feeds a single-producer queue, and reads `latestDiagnostics()` on the
/// main actor. No locks, no allocation per frame.
public final class ClockArbiter: @unchecked Sendable {
    /// Main actor → render thread (single producer, single consumer).
    let commands = SPSCQueue<ClockCommand>(minimumCapacity: 256, filler: .none)
    /// Render-thread owned.
    private(set) var settings: ClockSettings
    /// Render-thread owned working copy; the UI reads `latestDiagnostics()`.
    private(set) var diagnostics = ClockDiagnostics()
    private let diagnosticsBuffer = TripleBuffer(ClockDiagnostics())
    /// Optional dev recorder (L12), render-thread owned.
    private(set) var recorder: ClockRecorder?

    private let link: (any LinkSource)?
    private let rkbxSource: (any RkbxSource)?

    // Visual clock
    private var started = false
    private var pendingHandover = false
    private var lastT: UInt64 = 0
    private var visualBeat = 0.0
    private var lastState = ClockState()
    private var source: ClockSource = .freeRun
    private var lastFracErr = 0.0

    // Free-run timeline (re-anchored whenever we enter freeRun)
    private var freeAnchorT: UInt64 = 0
    private var freeAnchorBeat = 0.0
    private var freeBPM: Double

    // Coasting
    private var everTracked = false          // a real source (Link / audio) has driven the clock
    private var lastRealSourceT: UInt64 = 0  // last frame driven by Link / audio
    private var coastStartT: UInt64 = 0

    // Manual
    private var userOffsetMs = 0.0
    private var tap = TapTempo()

    // Link health
    private var linkHadPeers = false
    private var lastPeersT: UInt64 = 0

    // Audio health
    private var audioHealthy = false
    private var audioPendingSince: UInt64 = 0  // 0 = no pending health flip
    private var lastAudioBeatT: UInt64 = 0      // accepted beat anchor (phase reference)
    private var lastRawBeatT: UInt64 = 0        // any valid (non-zero) audioBeatHostTime (freshness)
    private var lastKickCount: UInt32 = 0
    private var lastKickEvidenceT: UInt64 = 0   // frame at which kickCount last advanced, 0 = never

    // Audio tempo filter
    private var audioSmoothedBPM = 0.0
    private(set) var audioCoastBPM = 0.0  // slow average of the accepted tempo (coasting tempo when steady)
    private var tempoPending: AudioTempoPending = .none
    private var tempoPendingBPM = 0.0
    private var tempoPendingSince: UInt64 = 0
    private var tempoPendingMultiple = 1.0      // octave: 2 or 0.5 (new / current)
    private var tempoPendingUpdates = 0         // distinct tracker updates agreeing with the pending value
    private var stepPendingFirstSince: UInt64 = 0  // start of an uninterrupted run of step pendings (give-up)
    private var lastTempoUpdateT: UInt64 = 0
    private var lastRawBPM = 0.0
    private var belowRangeSince: UInt64 = 0     // tracker continuously below the preferred range since

    // Grid stability for entering (tracker re-seeds show up as audioBPM jumps > reseedRatio)
    private var lastFeatBPM = 0.0
    private var gridStableSince: UInt64 = 0     // audioBPM present and without a re-seed jump since, 0 = none
    private var beatLockedSince: UInt64 = 0     // audioBeatLocked continuously true since, 0 = not locked
    private var lastGridEpoch: UInt32 = 0
    private var lastRawFolded = false           // latest tracker tempo was below range and doubled
    private var trackerDouble = false           // octave give-up: tracker at ×2 for good, anchors mod ½
    private var octavePendingFirstSince: UInt64 = 0
    private var entryBlockedLockedSince: UInt64 = 0
    // Valve arming (rt-review pass 13): `audioGridKickShapedSinceSeed` is sticky through coasting, so after a coast
    // it may only describe the previous track. The valve needs shaped evidence seen since the last coast.
    private var valveArmed = false
    private var lastKickShaped = false
    private var coastedSinceEpoch = false       // the tracker coasted since the last epoch change (pass 14 MJ-1)
    private var kickConfirmedSince: UInt64 = 0  // audioGridKickConfirmed continuously true since, 0 = not (m4)

    // Enter-confidence peak hold (two buckets: max over the last 1–2 windows)
    private var confBucketCur: Float = 0
    private var confBucketPrev: Float = 0
    private var confBucketStart: UInt64 = 0

    // rkbx_link
    private var rkbxHealthySince: UInt64 = 0     // healthy (fresh + sane) continuously since, 0 = not
    private var rkbxLastDisc: UInt32 = 0
    private var rkbxDiscT: UInt64 = 0            // frame of the latest discontinuity
    private var rkbxPrevDiscT: UInt64 = 0        // and the one before
    private var rkbxLastMasterChanges: UInt32 = 0
    private var rkbxLastBeatPackets: UInt32 = 0
    private var rkbxSeen = false                 // counters above initialised from a snapshot
    private var rkbxCheckedAnchorT: UInt64 = 0   // audio anchor of the last agreement check
    private var rkbxAgree = 0
    private var rkbxDisagree = 0
    private var rkbxAgreeingNow = false
    private var rkbxRejected: RkbxBlock = .none  // .disagreeTempo / .disagreePhase while rejected
    /// `rkbxRejected` was set by the unconfirmed-report guard (review S2): it applies in trusted mode too. A
    /// rejection from verified mode does not apply after a switch to trusted (as before).
    private var rkbxRejectedUnconfirmed = false
    /// Review S2: consecutive disagreeing anchors that are not a clean ×2 / ×½ grid (counted only for the trusted
    /// unconfirmed-report guard; reset like `rkbxDisagree` and by a clean-octave anchor).
    private var rkbxUnconfirmedBad = 0
    private var rkbxLearnedOffsetMs = 0.0
    private var rkbxLastResidualMs = 0.0
    private var rkbxSmoothedBPM = 0.0
    private var rkbxTempoMismatchSince: UInt64 = 0  // tempo check failing (phase OK) continuously since
    // Octave fold, latched per grid: effective beat = raw beat × fold + foldC (bpm × fold). 0 = undecided.
    private var rkbxFold = 0.0
    private var rkbxFoldC = 0.0
    private var rkbxFoldBarOK = true            // false after a mid-grid re-latch (re-anchored: bars no longer aligned)
    // Verification gating (rt-review M1)
    private var rkbxRefLostSince: UInt64 = 0     // no audio reference continuously since (0 = there is one)
    private var rkbxDisagreedSinceMaster = false // any disagreeing anchor since the last master / track change
    private var rkbxBaselineOffsetMs = 0.0       // learned offset of the last well-verified grid
    private var rkbxLongHold = false             // rkbx dropped while driving because unhealthy: longer re-entry hold

    /// - Parameter rkbx: optional rkbx_link receiver (rekordbox profile). nil = exactly the behaviour without it.
    public init(link: (any LinkSource)?, settings: ClockSettings = .rekordbox, rkbx: (any RkbxSource)? = nil) {
        self.link = link
        self.rkbxSource = rkbx
        let s = settings.sanitized(fallback: .rekordbox)
        self.settings = s
        self.freeBPM = s.initialBPM
    }

    /// Render thread (or before the first frame), never in Show Mode. The recorder stores the current settings
    /// as the replay start state, so attach it before the first frame for a replayable recording.
    public func attachRecorder(_ r: ClockRecorder?) {
        r?.initialSettings = settings
        recorder = r
    }

    // MARK: Producer API (main actor only — the single producer of `commands`)
    // MIDI / controller taps: hop to the main actor carrying the MIDI packet's own host time, e.g.
    // `Task { @MainActor in arbiter.postTap(at: packetHostTime) }`. The tap time, not the arrival time, counts.

    @MainActor @discardableResult public func post(_ c: ClockCommand) -> Bool { commands.push(c) }
    @MainActor @discardableResult public func postTap(at hostTime: UInt64) -> Bool { commands.push(.tap(hostTime: hostTime)) }
    @MainActor @discardableResult public func postNudge(ms: Double) -> Bool { commands.push(.nudge(ms: ms)) }

    /// Tests only (render-thread state; read between frames on the test's single thread).
    var lastStateForTests: ClockState { lastState }
    /// Tests only (pass 16 m6): inject a bad slow coast average (NaN / 0 / −∞). Call between frames.
    func setAudioCoastBPMForTests(_ v: Double) { audioCoastBPM = v }

    /// Main actor: newest diagnostics published by the render thread (single reader).
    @MainActor public func latestDiagnostics() -> ClockDiagnostics { diagnosticsBuffer.latest() }

    // MARK: Render thread

    /// Main entry point. Drains commands, captures Link at `presentationHostTime` (only when the profile lets
    /// Link drive the clock), returns the frame's clock.
    public func state(at presentationHostTime: UInt64, audio: AudioFeatures) -> ClockState {
        while let c = commands.pop() {
            recorder?.record(.command(c))
            apply(c)
        }
        let snap = settings.linkDrivesClock ? link?.capture(atHostTime: presentationHostTime, quantum: settings.quantum) : nil
        let rk = settings.rkbxEnabled ? rkbxSource?.latestSnapshot() : nil
        recorder?.record(.frame(hostTime: presentationHostTime, link: snap, audio: audio, rkbx: rk))
        return step(at: presentationHostTime, link: snap, audio: audio, rkbx: rk)
    }

    /// Render thread. Continue from another clock's last state (seed the visual beat, tempo and quantum and
    /// re-anchor free-run there). `hostTime` = that state's presentation time; nil = continue from the next frame
    /// (the beat holds for that one frame). Recorded like a command.
    public func handover(from last: ClockState, at hostTime: UInt64? = nil) {
        let c = ClockCommand.handover(last, hostTime: hostTime ?? 0)
        recorder?.record(.command(c))
        apply(c)
    }

    /// Apply one command (render thread; also used by replay).
    public func apply(_ c: ClockCommand) {
        switch c {
        case .none: break
        case .tap(let t): if t != 0 { tap.tap(at: t) }
        case .resetTap: tap.reset()
        case .nudge(let ms):
            if ms.isFinite { userOffsetMs = clamp(userOffsetMs + ms, -settings.maxNudgeMs, settings.maxNudgeMs) }
        case .resetNudge: userOffsetMs = 0
        case .setQuantum(let q):
            var s = settings; s.quantum = q
            settings = s.sanitized(fallback: settings)
        case .setSettings(let s):
            settings = s.sanitized(fallback: settings)
            userOffsetMs = clamp(userOffsetMs, -settings.maxNudgeMs, settings.maxNudgeMs)
            if !settings.linkDrivesClock { linkHadPeers = false }
        case .resetGuard: break  // no-op since the Link-vs-audio guard was removed (kept for App compatibility)
        case .handover(let last, let h): seed(from: last, hostTime: h)
        }
    }

    private func seed(from last: ClockState, hostTime h: UInt64) {
        guard last.beat.isFinite else { return }
        visualBeat = last.beat
        if last.bpm.isFinite, last.bpm >= 20, last.bpm <= 400 { freeBPM = last.bpm }
        var s = settings; s.quantum = last.quantum
        settings = s.sanitized(fallback: settings)
        source = .freeRun
        freeAnchorBeat = visualBeat - offsetBeats(bpm: freeBPM)
        lastFracErr = 0
        lastState = last
        lastState.source = .freeRun
        started = true
        everTracked = everTracked || last.source == .link || last.source == .audio || last.source == .rkbx || last.coasting
        // pass 15 m3: no grid evidence survives a handover (a recreated analyzer may reuse epoch numbers). With
        // lastGridEpoch = 0 the next features count as a new epoch: gates and arming restart from scratch.
        valveArmed = false; coastedSinceEpoch = false; kickConfirmedSince = 0; lastKickShaped = false; lastGridEpoch = 0
        audioHealthy = false; audioPendingSince = 0
        if h != 0 {
            lastT = h
            freeAnchorT = h
            coastStartT = h
            pendingHandover = false
        } else {
            pendingHandover = true
        }
    }

    /// Pure core: no clock reads, no Link access. Deterministic given the same inputs (used by replay).
    public func step(at t: UInt64, link rawSnap: LinkSnapshot?, audio: AudioFeatures, rkbx: RkbxSnapshot? = nil) -> ClockState {
        let s = settings
        let q = s.quantum
        let useLink = s.linkDrivesClock

        if pendingHandover {
            pendingHandover = false
            lastT = t
            freeAnchorT = t
            coastStartT = t
        } else if started && t <= lastT {
            return lastState  // same or earlier presentation time: never go back
        }
        let dt = started ? HostTime.delta(t, lastT) : 0

        // --- Link health (a snapshot with non-finite values is treated as absent; ignored unless Link drives the clock)
        let snap: LinkSnapshot? = useLink ? rawSnap.flatMap { $0.bpm.isFinite && $0.bpm > 0 && $0.beat.isFinite ? $0 : nil } : nil
        let peers = snap?.peers ?? 0
        let linkEnabled = snap?.enabled ?? false
        if peers > 0 {
            linkHadPeers = true
            lastPeersT = t
        } else if linkHadPeers && (!useLink || HostTime.delta(t, lastPeersT) >= s.linkPeerGraceSeconds) {
            linkHadPeers = false  // grace expired: the next peer is a fresh join
        }
        let linkUsable = linkEnabled && snap != nil && (peers > 0 || linkHadPeers)
        let linkBPM = snap?.bpm ?? 0

        // --- Audio inputs
        let audioFresh = audio.hostTime != 0 && abs(HostTime.delta(t, audio.hostTime)) < s.audioStaleSeconds
        let bpmOK = audio.audioBPM >= 40 && audio.audioBPM <= 300  // false for NaN
        let confident = audio.audioTempoConfidence >= s.audioExitConfidence  // false for NaN
        let usableUpdate = audioFresh && bpmOK && !audio.silent && confident
        let conf: Float = audio.audioTempoConfidence.isFinite ? audio.audioTempoConfidence : 0
        if audio.audioBeatHostTime != 0 { lastRawBeatT = audio.audioBeatHostTime }
        // Re-seed detection: any audioBPM jump > `audioReseedRatio` (or the tempo appearing) restarts both timers.
        if audioFresh && bpmOK {
            if lastFeatBPM <= 0 || abs(audio.audioBPM / lastFeatBPM - 1) > s.audioReseedRatio {
                gridStableSince = t
                beatLockedSince = 0
            }
            lastFeatBPM = audio.audioBPM
        } else {
            lastFeatBPM = 0; gridStableSince = 0
        }
        // Every tracker (re)seed (first lock, phase jump, monitor re-seed, re-acquire) restarts both timers too.
        // The epoch doesn't move on a smooth pull onto new kicks, hence the BPM-jump check above as well.
        let epochChanged = audio.audioGridEpoch != lastGridEpoch
        if epochChanged {
            lastGridEpoch = audio.audioGridEpoch
            if bpmOK && audioFresh { gridStableSince = t }
            beatLockedSince = 0
        }
        // Valve arming: per epoch, disarmed by coasting, re-armed by kick evidence seen after it.
        // - A confirmation that held for 1 beat (pass 14 m4: a one-hop `audioGridKickConfirmed` blip must not latch
        //   the valve for the rest of the epoch).
        // - The shaped flag rising, but only if the tracker hasn't coasted since the last epoch change (pass 14
        //   MJ-1). The flag is a ratio over every kick-band hit since the seed, so within one epoch it can go
        //   true → false → true: after a cut the old grid coasts, re-locks on the new track's off-beats in the SAME
        //   epoch, the ratio sinks and one shaped bass+hat hit at the crossing would re-arm the valve ½ beat off.
        //   After a coast only a held confirmation re-arms.
        if audio.audioCoasting { coastedSinceEpoch = true }
        if audio.audioGridKickConfirmed && audioFresh {
            if kickConfirmedSince == 0 { kickConfirmedSince = t }
        } else {
            kickConfirmedSince = 0
        }
        let armBeatSec = bpmOK ? 60 / audio.audioBPM : 0.3
        let confirmedFor = kickConfirmedSince == 0 ? -1 : HostTime.delta(t, kickConfirmedSince)
        let confirmationHeld = confirmedFor >= armBeatSec
        // pass 16 MJ-A: entering through the kick path needs the confirmation held for `audioEnterConfirmBeats`
        // (1), and the health hold (0.5 s) then needs it to stay up: ≥ 2.2 beats continuous in 150–260 BPM. A ~2-beat
        // confirmation blip on an off-beat grid can no longer latch audio ½ beat off.
        let confirmationHeldForEntry = confirmedFor >= max(armBeatSec, s.audioEnterConfirmBeats * armBeatSec)
        if epochChanged {
            // pass 15 MAJOR-2: a new grid arms the valve only if it is kick-CONFIRMED now. A shaped flag carried into
            // the new epoch (tracker phase jump inheriting it) says nothing about the new grid's phase.
            valveArmed = audio.audioGridKickConfirmed
            coastedSinceEpoch = audio.audioCoasting
        }
        if audio.audioCoasting {
            valveArmed = false
        } else if confirmationHeld || (audio.audioGridKickShapedSinceSeed && !lastKickShaped && !coastedSinceEpoch) {
            valveArmed = true
        }
        lastKickShaped = audio.audioGridKickShapedSinceSeed
        if audio.audioBeatLocked && audioFresh {
            if beatLockedSince == 0 { beatLockedSince = t }
        } else {
            beatLockedSince = 0
        }
        if audio.kickCount != lastKickCount {
            lastKickCount = audio.kickCount
            lastKickEvidenceT = t
        }

        // --- Audio tempo filter (EMA for small changes, held steps, folded octave flips)
        if audio.audioCoasting || !audioFresh || audio.silent { belowRangeSince = 0 }  // the range timer never spans a gap
        if usableUpdate {
            let newUpdate = audio.audioBPM != lastRawBPM
            lastRawBPM = audio.audioBPM
            filterAudioTempo(raw: audio.audioBPM, newUpdate: newUpdate, t: t, dt: dt)
        }
        // Phase anchors are followed only while no large tempo change is pending (a double-time tracker can
        // put its anchors on off-beats; a cut in progress has anchors on the old grid). A half-time (×½) tracker's
        // anchors are true beats (every other one): still followed, modulo 1 at the folded tempo.
        let anchorsValid = tempoPending == .none || (tempoPending == .octave && tempoPendingMultiple < 1)
            // (with `trackerDouble` there is no pending: ×2 anchors are followed modulo ½ beat, see the target)
        if usableUpdate && anchorsValid && audio.audioBeatHostTime != 0 {
            lastAudioBeatT = audio.audioBeatHostTime
        }

        // Enter-confidence peak hold.
        if confBucketStart == 0 || HostTime.delta(t, confBucketStart) >= s.audioConfidenceWindowSeconds {
            confBucketPrev = confBucketStart == 0 ? 0 : confBucketCur
            confBucketCur = conf
            confBucketStart = t
        } else {
            confBucketCur = max(confBucketCur, conf)
        }
        let confHeld = max(confBucketCur, confBucketPrev)

        // --- Audio health (hysteresis)
        let beatAge = lastRawBeatT == 0 ? Double.infinity : HostTime.delta(t, lastRawBeatT)
        let beatFresh = bpmOK && beatAge < max(2.0, 4 * 60 / audio.audioBPM)
        let kickEvidence: Bool
        if s.audioKickEvidenceBeats <= 0 {
            kickEvidence = true
        } else {
            let tempo = audioSmoothedBPM > 0 ? audioSmoothedBPM : (bpmOK ? audio.audioBPM : freeBPM)
            let window = max(s.audioKickEvidenceMinSeconds, s.audioKickEvidenceBeats * 60 / max(40, tempo))
            kickEvidence = lastKickEvidenceT != 0 && HostTime.delta(t, lastKickEvidenceT) < window
        }
        // Stay: confidence ≥ exit and the tracker isn't coasting. Enter: confidence ≥ exit and either the tracker
        // is locked or the enter value was reached recently (peak hold: half-time presence alternates per beat).
        let baseOK = audioFresh && !audio.silent && bpmOK && beatFresh && kickEvidence && lastAudioBeatT != 0
            && conf >= s.audioExitConfidence && !audio.audioCoasting
        // A fresh grid (any re-seed: first lock, phase jump, monitor re-seed after a cut) starts locked at 0.55,
        // so both entry paths need the grid to have stood for `audioEnterGridBeats` without a re-seed jump; the
        // lock path additionally needs `audioBeatLocked` continuously for that long (it flickers in breakdowns).
        // A tempo that only exists as a doubled below-range report (half-time, or a 2/3-tempo seed doubled to
        // 4/3) must stand longer: the tracker's monitor re-seeds a wrong seed within ~1 s.
        let gridBeats = s.audioEnterGridBeats > 0 && lastRawFolded ? max(s.audioEnterGridBeats, s.audioEnterFoldedBeats)
                                                                     : s.audioEnterGridBeats
        let beatSec = 60 / (lastRawFolded ? 2 * audio.audioBPM : audio.audioBPM)  // music beats; bpmOK is in baseOK
        let gridAge = gridStableSince == 0 ? -1 : HostTime.delta(t, gridStableSince)
        let lockAge = beatLockedSince == 0 ? -1 : HostTime.delta(t, beatLockedSince)
        let gridStable = gridBeats <= 0 || gridAge >= gridBeats * beatSec
        let lockHeld = lockAge >= 0 && lockAge >= gridBeats * beatSec
        // Safety valve: a grid that stayed locked, stable and confident for `audioEnterUnconfirmedBeats` is taken
        // even without kick confirmation (tight / clean kicks or rolling bass can fail the tracker's check), but
        // only if a kick-shaped hit has landed on it since its seed (pass 11 M3): a grid seeded on an off-beat
        // bassline in a bass-only intro / breakdown can stay locked and confident, and would enter on the off-beat.
        let unconf = s.audioEnterUnconfirmedBeats * beatSec
        // The shaped flag survives coasting (pass 13): after a coast it may only say that the PREVIOUS track's kicks
        // backed this grid (hard cut / mix into material without kick-shaped hits: the old grid re-locks on the new
        // track's off-beats). `valveArmed` additionally needs kick evidence seen since the last coast.
        let valve = s.audioEnterUnconfirmedBeats > 0 && gridAge >= unconf && lockAge >= unconf
            && confHeld >= s.audioEnterConfidence && audio.audioGridKickShapedSinceSeed && valveArmed
        let kickOK = !s.audioRequireKickConfirmed || confirmationHeldForEntry || valve
        let enterOK = gridStable && kickOK && (lockHeld || confHeld >= s.audioEnterConfidence)
        let audioGoodNow = baseOK && (audioHealthy || enterOK)
        if !started {
            audioHealthy = audioGoodNow
        } else if audioHealthy && audio.audioCoasting {
            audioHealthy = false  // the tracker already waited ≥ 2 missed beats: coast now, with it
            audioPendingSince = 0
        } else if audioHealthy && epochChanged && s.audioRequireKickConfirmed && !audio.audioGridKickConfirmed {
            // rt-review pass 13 MJ-1: the tracker re-seeded its grid (monitor re-seed after a cut, or a phase jump
            // not made of kick-shaped hits) and no kick backs the new grid yet. The kick gate applies to every grid
            // the clock follows, not only at entry: leave audio now (no health hold — the new anchors are never
            // followed: the source switches to free-run in this same frame, before the target is computed) and re-enter only through `enterOK` on later frames (grid gate + kick confirmation / armed
            // valve + health hold). The free-run re-anchor at the visual beat below makes this phase-continuous.
            // pass 15 MAJOR-2 (defence in depth): only a kick CONFIRMATION on the new grid keeps audio — a phase jump
            // whose shaped flag was inherited from the old grid is dropped like any re-seed (follow tempo only until
            // confirmed). The real tracker resets its on-grid confirmed-kick count on a phase jump (and bumps the
            // epoch), so EVERY real phase jump while on audio drops to free-run / tempo-only and re-enters through
            // the gate once its kicks confirm: accepted cost (user 2026-11-20, "1.1–1.7 s per re-seed").
            audioHealthy = false
            audioPendingSince = 0
            diagnostics.audioReseedDrops &+= 1
        } else if audioGoodNow != audioHealthy {
            if audioPendingSince == 0 { audioPendingSince = t }
            if HostTime.delta(t, audioPendingSince) >= s.audioHoldSeconds {
                audioHealthy = audioGoodNow
                audioPendingSince = 0
            }
        } else {
            audioPendingSince = 0
        }

        // --- rkbx_link (optional): healthy + (agreeing with a kick-confirmed audio grid, or no such grid at all)
        let rkbxEval = evaluateRkbx(s.rkbxEnabled ? rkbx : nil, t: t, confirmationHeld: confirmationHeld,
                                    audioCoasting: audio.audioCoasting)
        let rk = rkbxEval.snap  // folded to the latched octave (nil = no rkbx)

        // Audio tempo as a clock: fold to the Link octave when Link is around (×2 / ×½ = same music).
        var audioBPMEff = audioSmoothedBPM
        if useLink, peers > 0, linkBPM > 0, audioBPMEff > 0 {
            audioBPMEff /= foldMultiple(audioBPMEff / linkBPM)
        }

        // --- Source selection
        let tapBPM = tap.bpm
        // A pending hard cut doesn't start an audio lock (stay coasting until the new tempo is accepted); if
        // audio is already the source it stays (anchors frozen), so a single bad update never flips the source.
        // Same for a pending ×2 octave flip (its anchors may be off-beats). A ×½ flip may enter (true-beat anchors).
        let entryBlocked = tempoPending == .step || (tempoPending == .octave && tempoPendingMultiple > 1)
        let audioUsable = audioHealthy && audioBPMEff > 0 && !(entryBlocked && source != .audio)
        let tapUsable = tapBPM != nil && tap.anchorHostTime > lastRealSourceT
        let newSource: ClockSource
        if useLink && linkUsable { newSource = .link }
        else if rkbxEval.usable { newSource = .rkbx }
        else if audioUsable { newSource = .audio }
        else if tapUsable { newSource = .tap }
        else { newSource = .freeRun }

        // --- Why audio isn't driving (UI)
        var block = AudioEntryBlock.none
        if newSource != .audio && newSource != .link && newSource != .rkbx {
            if !audioFresh || audio.silent { block = .stale }
            else if audio.audioCoasting { block = .coasting }
            else if !baseOK || !(audio.audioBeatLocked || confHeld >= s.audioEnterConfidence) { block = .notLocked }
            else if tempoPending == .step { block = .step }
            else if tempoPending == .octave && tempoPendingMultiple > 1 { block = .octave }
            else if !gridStable || !(lockHeld || confHeld >= s.audioEnterConfidence) { block = .grid }
            else if !kickOK { block = .kick }
        }
        if block != .none && audio.audioBeatLocked && audioFresh {
            if entryBlockedLockedSince == 0 { entryBlockedLockedSince = t }
        } else {
            entryBlockedLockedSince = 0
        }

        if newSource == .freeRun && (source != .freeRun || !started) {
            // Leaving audio with a steady tempo: coast at the slow average (less drift over a long breakdown).
            if source == .audio, s.coastTempoAveragingSeconds > 0, audioCoastBPM > 0, audioSmoothedBPM > 0,
               abs(freeBPM / audioSmoothedBPM - 1) < 0.002,  // not folded to a Link octave
               abs(audioCoastBPM / freeBPM - 1) < 0.005 {
                freeBPM = audioCoastBPM
            }
            freeAnchorT = started ? lastT : t
            freeAnchorBeat = visualBeat - offsetBeats(bpm: freeBPM)
            coastStartT = started ? lastT : t
        }
        // --- Follow tempo only (user decision 2026-11-20): the tracker is locked on a grid the kick gate won't let
        // the clock follow (not kick-backed / valve not armed, e.g. kicks masked by a louder off-beat bass). Adopt
        // its filtered TEMPO, never its phase: the free-run timeline keeps its phase and only changes rate, at most
        // `audioTempoOnlySlewPerSecond` (relative) per second, so the visual rate never jumps (≤ the ±8 % cap).
        // Needs a stable grid (no epoch change / tempo jump for ≥ 2 beats), locked continuously for ≥ 2 beats (the
        // lock flickers in breakdowns), confidence ≥ exit, not coasting (coasting keeps the last tempo, as before).
        // Deliberately NOT required (pass 15 m2): kick evidence (that is the point: unconfirmed grids), and no
        // pending tempo change — during a `.step` / `.octave` pending it follows the filter's accepted tempo
        // (the old one for a step, the folded one for an octave flip), which is what the filter holds anyway.
        let tempoOnly = s.audioTempoOnly && started && newSource == .freeRun
            && audioFresh && !audio.silent && bpmOK && audio.audioBeatLocked && !audio.audioCoasting
            && conf >= s.audioExitConfidence && gridAge >= 2 * beatSec && lockAge >= 2 * beatSec && audioBPMEff > 0
        if tempoOnly {
            // Steady tempo: the slow average (no drift from per-kick jitter over a long tempo-only stretch).
            let steady = audioCoastBPM.isFinite && audioCoastBPM > 0 && abs(audioCoastBPM / audioBPMEff - 1) < 0.005
            let goal = steady ? audioCoastBPM : audioBPMEff  // audioBPMEff > 0 (finite) is a precondition
            // dt clamped (pass 15 m1): a render hitch must not allow a bigger tempo step (0.5 s would allow 4 %).
            let maxStep = freeBPM * s.audioTempoOnlySlewPerSecond * min(max(0, dt), 0.05)
            let newBPM = freeBPM + clamp(goal - freeBPM, -maxStep, maxStep)
            if newBPM != freeBPM, newBPM.isFinite, newBPM > 0 {
                // Re-anchor at the last frame so the timeline continues from where it is, at the new rate.
                freeAnchorBeat += HostTime.delta(lastT, freeAnchorT) * freeBPM / 60
                freeAnchorT = lastT
                freeBPM = newBPM
            }
            coastStartT = t  // "coasting" (at an old tempo) restarts when tempo-only ends
            everTracked = true  // the tracker's tempo was followed: losing it afterwards is coasting
        }
        // rkbx tempo: entering starts from the current clock tempo when it is within `maxRateDeviation` of rkbx (no
        // BPM step; the phase loop absorbs the difference). Further away it seeds with rkbx's tempo: a tempo step with
        // the phase still slewed, as on the audio path (rt-review pass 2 NM1: slewing a large difference at 10 %/s
        // would show seconds of wrong-rate visuals the ±8 % phase loop can't catch up with). Then EMA + slew limit.
        if newSource == .rkbx, let r = rk {
            if source != .rkbx || !(rkbxSmoothedBPM > 0) {
                let last = lastState.bpm
                let near = started && last.isFinite && last > 0 && abs(r.bpm / last - 1) <= s.maxRateDeviation
                rkbxSmoothedBPM = near ? last : r.bpm
            } else {
                let ema = 1 - exp(-max(0, dt) / s.rkbxTempoSmoothingSeconds)
                let maxStep = rkbxSmoothedBPM * s.rkbxTempoSlewPerSecond * min(max(0, dt), 0.05)
                let nb = rkbxSmoothedBPM + clamp(ema * (r.bpm - rkbxSmoothedBPM), -maxStep, maxStep)
                if nb.isFinite, nb > 0 { rkbxSmoothedBPM = nb }
            }
        }
        source = newSource
        if newSource == .link || newSource == .audio || newSource == .rkbx {
            everTracked = true
            lastRealSourceT = t
        }

        // --- Target timeline at t: (target beat, tempo, wrap modulus)
        var targetBeat: Double
        var targetBPM: Double
        var modulus: Double
        switch newSource {
        case .link:
            targetBPM = linkBPM
            targetBeat = (snap?.beat ?? 0) + offsetBeats(bpm: linkBPM)
            modulus = q
        case .audio:
            targetBPM = audioBPMEff
            targetBeat = HostTime.delta(t, lastAudioBeatT) * audioBPMEff / 60 + offsetBeats(bpm: audioBPMEff)
            modulus = trackerDouble ? 0.5 : 1  // ×2 anchors: on beats or half-beats, keep the nearest (no 0.5 jump)
        case .rkbx:
            let r = rk ?? RkbxSnapshot()
            targetBPM = rkbxSmoothedBPM
            targetBeat = rkbxBeat(r, at: t) + offsetBeats(bpm: rkbxSmoothedBPM)
            modulus = rkbxEval.barAligned ? 4 : 1
        case .tap:
            let b = tapBPM ?? freeBPM
            targetBPM = b
            targetBeat = HostTime.delta(t, tap.anchorHostTime) * b / 60 + offsetBeats(bpm: b)
            modulus = 1
        case .freeRun:
            targetBPM = freeBPM
            targetBeat = freeAnchorBeat + HostTime.delta(t, freeAnchorT) * freeBPM / 60 + offsetBeats(bpm: freeBPM)
            modulus = q
        }
        if !(targetBPM > 0) || !targetBPM.isFinite || !targetBeat.isFinite {
            targetBPM = freeBPM; targetBeat = visualBeat; modulus = q
        }
        if newSource != .freeRun { freeBPM = targetBPM }  // free-run continues at the last real tempo

        // --- Advance the visual beat
        let prevBeat = visualBeat
        var err = 0.0
        var skipped = 0.0
        if !started {
            visualBeat = newSource == .freeRun ? 0 : wrapPositive(targetBeat, modulus)  // nothing shown yet: lock
            if newSource == .freeRun { freeAnchorT = t; freeAnchorBeat = -offsetBeats(bpm: freeBPM) }
            started = true
        } else {
            let nominal = targetBPM / 60 * dt
            let predicted = visualBeat + nominal
            err = wrap(targetBeat - predicted, modulus)
            if dt > s.relockAfterGapSeconds {
                visualBeat = predicted + (err < 0 ? err + modulus : err)  // unseen gap: re-lock, forwards only
                err = 0
            } else {
                // Split whole beats (bar alignment) from the fraction when the quantum is a whole number of beats.
                var skip = 0.0
                if modulus > 1, modulus == modulus.rounded() {
                    var f = wrap(err, 1)
                    // Near ±0.5 keep the previous correction direction (no dithering between the two choices).
                    if abs(f) > 0.45, lastFracErr != 0, (f > 0) != (lastFracErr > 0) { f += f > 0 ? -1 : 1 }
                    let n = (err - f).rounded()
                    if n != 0 { skip = wrapPositive(n, modulus) }  // forward-only: −n → quantum − n
                    err = f
                } else if abs(err) > 0.45 * modulus, lastFracErr != 0, (err > 0) != (lastFracErr > 0) {
                    err += err > 0 ? -modulus : modulus  // modulus ≤ 1: same no-dithering rule near ±modulus/2
                }
                let k = 1 - exp(-nominal / s.slewTimeConstantBeats)
                let limit = s.maxRateDeviation * nominal
                let corr = clamp(err * k, -limit, limit)
                visualBeat = predicted + corr
                err -= corr
                if skip > 0, visualBeat.rounded(.down) > prevBeat.rounded(.down) {
                    visualBeat += skip  // exactly at the beat boundary crossed this frame
                    skipped = skip
                }
            }
        }
        lastFracErr = err
        lastT = t

        // --- Last-resort guard: never output a non-finite clock.
        if !visualBeat.isFinite || !targetBPM.isFinite {
            visualBeat = prevBeat.isFinite ? prevBeat : (lastState.beat.isFinite ? lastState.beat : 0)
            if !freeBPM.isFinite || freeBPM <= 0 { freeBPM = s.initialBPM }
            targetBPM = freeBPM
            source = .freeRun
            freeAnchorT = t
            freeAnchorBeat = visualBeat - (userOffsetMs.isFinite ? offsetBeats(bpm: freeBPM) : 0)
            coastStartT = t
            err = 0; skipped = 0; lastFracErr = 0
            diagnostics.nonFiniteRecoveries += 1
        }

        // --- Output
        var out = ClockState()
        out.source = source
        out.bpm = targetBPM
        out.beat = visualBeat
        out.quantum = q
        out.linkPeers = peers
        out.linkAudioOffsetMs = nil
        if useLink && linkEnabled && peers == 0 { out.warning = .noLinkPeers }
        else if audio.silent || !audioFresh { out.warning = .audioSilent }
        else { out.warning = .none }
        switch source {
        case .link: out.confidence = audioHealthy ? 1.0 : 0.8
        case .rkbx: out.confidence = rkbxEval.unverified ? 0.7 : 1.0
        case .audio: out.confidence = audio.audioTempoConfidence.isFinite ? min(1, max(0, audio.audioTempoConfidence)) : 0
        case .tap: out.confidence = 0.5
        case .freeRun: out.confidence = 0.2
        }
        let errMs = abs(err) * 60_000 / targetBPM
        out.locked = (source == .link || source == .rkbx || (source == .audio && tempoPending == .none && !audio.audioCoasting))
            && errMs < s.lockedPhaseErrorMs
        out.coasting = source == .freeRun && everTracked && !tempoOnly
        out.coastingSeconds = out.coasting ? max(0, HostTime.delta(t, coastStartT)) : 0
        lastState = out

        diagnostics.phaseErrorBeats = err
        diagnostics.skippedBeats = skipped
        diagnostics.skippedBeatsTotal += skipped
        diagnostics.linkUsable = linkUsable
        diagnostics.audioHealthy = audioHealthy
        diagnostics.audioKickEvidence = kickEvidence
        diagnostics.audioGridStableSeconds = gridStableSince == 0 ? 0 : max(0, HostTime.delta(t, gridStableSince))
        diagnostics.audioGridEpoch = lastGridEpoch
        diagnostics.audioKickConfirmed = audio.audioGridKickConfirmed
        diagnostics.audioKickShaped = audio.audioGridKickShapedSinceSeed
        diagnostics.audioEntryBlocked = block
        diagnostics.audioEntryBlockedSeconds = entryBlockedLockedSince == 0 ? 0 : max(0, HostTime.delta(t, entryBlockedLockedSince))
        diagnostics.audioTrackerDouble = trackerDouble
        diagnostics.audioTempoOnly = tempoOnly && source == .freeRun
        diagnostics.tapActive = source == .tap
        diagnostics.rawAudioBPM = bpmOK ? audio.audioBPM : 0
        diagnostics.smoothedAudioBPM = audioSmoothedBPM
        diagnostics.audioTempoPending = tempoPending
        diagnostics.pendingAudioBPM = tempoPending == .none ? 0 : tempoPendingBPM
        diagnostics.userOffsetMs = userOffsetMs
        diagnostics.tapBPM = tapBPM
        diagnostics.rkbxBlock = source == .rkbx ? .none : rkbxEval.block
        diagnostics.rkbxReceiver = rk?.status ?? .off
        diagnostics.rkbxHealthy = rkbxEval.healthy
        diagnostics.rkbxAgreeing = rkbxAgreeingNow
        diagnostics.rkbxAudioReference = rkbxEval.audioReference
        diagnostics.rkbxUnverified = source == .rkbx && rkbxEval.unverified
        diagnostics.rkbxWarning = source != .rkbx && rkbxEval.warning
        diagnostics.rkbxDisagreesWithAudio = source == .rkbx && rkbxEval.disagreeing
        diagnostics.rkbxPacketAgeSeconds = rkbxEval.packetAge
        diagnostics.rkbxPacketRateHz = rk.map { $0.packetRateHz.isFinite ? $0.packetRateHz : 0 } ?? 0
        diagnostics.rkbxBPM = rk.map { $0.bpm.isFinite ? $0.bpm : 0 } ?? 0
        diagnostics.rkbxSmoothedBPM = source == .rkbx ? rkbxSmoothedBPM : 0
        diagnostics.rkbxPhaseErrorMs = rkbxLastResidualMs
        diagnostics.rkbxAudioOffsetMs = rkbxOffsetTotalMs
        diagnostics.rkbxAgreeStreak = rkbxAgree
        diagnostics.rkbxDisagreeStreak = rkbxDisagree
        diagnostics.rkbxMasterDeck = rk?.masterDeck ?? -1
        diagnostics.rkbxMasterChanges = rk?.masterChanges ?? 0
        diagnostics.rkbxBarAligned = rkbxEval.barAligned
        diagnosticsBuffer.publish(diagnostics)
        return out
    }

    // MARK: rkbx_link

    private struct RkbxEval {
        var usable = false
        var healthy = false
        var block = RkbxBlock.disabled
        var unverified = false
        var warning = false
        var audioReference = false
        var packetAge = -1.0
        var barAligned = false
        /// Trusted rkbx disagrees with a kick-confirmed audio grid (still driving; informational).
        var disagreeing = false
        /// The snapshot folded to the latched octave (nil = no rkbx this frame).
        var snap: RkbxSnapshot? = nil
    }

    /// Octave fold of the rkbx grid, latched per grid (rt-review B1). A track rekordbox gridded at half tempo (e.g.
    /// 115 for 230 BPM hardcore, depending on its analysis BPM range) runs ×2.
    /// - Decided once per grid (reset by a master / track change, a discontinuity, a receiver restart): to the octave
    ///   of the audio tempo when audio is healthy, else of the current clock tempo once a real source drove it, else
    ///   the genre rule on the grid BPM (`originalBPM` when known, else the slope): × 2 below `audioPreferredMinBPM`
    ///   if the double stays ≤ `audioPreferredMaxBPM` (+1 %). Trusted mode: always 1 (rekordbox's BPM as is). Never re-evaluated per packet, so BPM jitter around a threshold can't flip it.
    /// - Never changed mid-grid: a grid in the wrong octave is rejected by the agreement check instead.
    private func latchRkbxFold(_ r: RkbxSnapshot) {
        let s = settings
        guard r.bpm.isFinite, r.bpm > 0, r.anchorBeat.isFinite else { return }
        let audioRef = audioHealthy && audioSmoothedBPM > 0 ? audioSmoothedBPM : 0
        if rkbxFold == 0, s.rkbxTrusted {
            // Trusted rkbx (user decision 2026-11-28): rekordbox's BPM exactly as rekordbox shows it, never folded
            // (130 stays 130; a track gridded at 115 runs at 115).
            rkbxFold = 1; rkbxFoldC = 0; rkbxFoldBarOK = true
        }
        if rkbxFold == 0 {
            var f: Double? = audioRef > 0 ? Self.octave(of: audioRef, raw: r.bpm) : nil
            if f == nil, everTracked, source != .freeRun || lastState.coasting, lastState.bpm > 0 {
                f = Self.octave(of: lastState.bpm, raw: r.bpm)
            }
            if f == nil {
                // Grid BPM: the track's original BPM when known, else rekordbox's reported deck BPM (steady, unlike
                // the beat-position slope, which jitters by a few BPM), else the slope.
                let grid = r.originalBPM > 0 && abs(r.bpm / r.originalBPM - 1) < 0.2 ? r.originalBPM
                    : (r.reportedBPM.isFinite && r.reportedBPM > 0 && abs(r.bpm / r.reportedBPM - 1) < 0.05 ? r.reportedBPM : r.bpm)
                // Double only grids whose double stays in the genre range (+1 % jitter margin): a real ~131.3–149
                // BPM grid stays at 1× instead of becoming 262–298 (rt-review 2026-11-28 M1).
                f = s.audioPreferredMinBPM > 0 && grid < s.audioPreferredMinBPM
                    && grid * 2 <= s.audioPreferredMaxBPM * 1.01 ? 2 : 1
            }
            rkbxFold = f ?? 1
            rkbxFoldC = 0
            rkbxFoldBarOK = true
        }
        // No mid-grid re-latch (rt-review pass 2 NB1): re-anchoring a continuous beat onto another octave lands the
        // new integers a random fraction of a beat off. A wrong-octave grid instead fails the (non-folding) tempo
        // check and is rejected; the fold is decided again at the next master change / discontinuity / restart.
    }

    /// 1, 2 or ½: the multiple of `raw` within 10 % of `ref`, or nil (allocation-free).
    @inline(__always) private static func octave(of ref: Double, raw: Double) -> Double? {
        if abs(ref / raw - 1) <= 0.1 { return 1 }
        if abs(ref / (raw * 2) - 1) <= 0.1 { return 2 }
        if abs(ref / (raw * 0.5) - 1) <= 0.1 { return 0.5 }
        return nil
    }

    private func resetRkbxFold() { rkbxFold = 0; rkbxFoldC = 0; rkbxFoldBarOK = true }

    @inline(__always) private func applyRkbxFold(_ r: RkbxSnapshot) -> RkbxSnapshot {
        guard rkbxFold > 0, rkbxFold != 1 || rkbxFoldC != 0 else { return r }
        var o = r
        o.bpm *= rkbxFold
        o.anchorBeat = r.anchorBeat * rkbxFold + rkbxFoldC
        return o
    }

    /// Offset applied to the rkbx timeline (ms, positive = rkbx ahead of the heard audio).
    private var rkbxOffsetTotalMs: Double { settings.rkbxOffsetMs + rkbxLearnedOffsetMs }

    /// rkbx beat at host time `x`, delayed by the offset compensation. NaN without a timeline.
    @inline(__always) private func rkbxBeat(_ r: RkbxSnapshot, at x: UInt64) -> Double {
        guard r.anchorHostTime != 0 else { return .nan }
        return r.anchorBeat + (HostTime.delta(x, r.anchorHostTime) - rkbxOffsetTotalMs / 1000) * r.bpm / 60
    }

    /// Health, agreement with a kick-confirmed audio grid, and whether rkbx may drive this frame. Render thread,
    /// no allocation. Called once per frame (after the audio health update, before source selection).
    ///
    /// - Healthy: beat packets fresh (< `rkbxStaleSeconds`), BPM finite in 40–300, a beat position, no BPM mismatch,
    ///   < 2 beat-position jumps within 2 s.
    /// - Audio reference: audio healthy with a kick confirmation held ≥ 1 beat, no pending tempo change, not
    ///   coasting. A valve-entered (unconfirmed) grid is NOT a reference: there rkbx runs alone.
    /// - At each new audio beat anchor (while there is a reference): tempo within `rkbxTempoTolerance` (×2 / ×½
    ///   folded) and rkbx's beat within `rkbxPhaseToleranceMs` of the anchor (mod 1 beat, mod ½ for a ×2 tracker).
    ///   `rkbxDisagreeBeats` failures in a row reject rkbx (sticky until a master / track change or 2 × `rkbxAgreeBeats`
    ///   agreeing anchors). Entering over a confirmed audio grid needs `rkbxAgreeBeats` agreeing anchors; with no
    ///   reference rkbx enters alone (unverified) after the health hold. `rkbxTrusted`: enters after the health hold
    ///   whatever the audio says, and disagreement is only reported (`disagreeing`), never a rejection — EXCEPT
    ///   (review S2, user decision 2026-12-04) while no `/master/bpm/current` has been received (`reportedBPM` ≤ 0,
    ///   so `bpmMismatch` can't protect): then `rkbxDisagreeBeats` disagreeing anchors in a row that are not a clean
    ///   ×2 / ×½ grid reject it like in verified mode (same block, sticky, `rkbxDrops`, offset rollback). A reported
    ///   BPM arriving later prevents new rejections but does not lift an existing one.
    ///   Once driving it stays until unhealthy or
    ///   rejected (a reference appearing doesn't push it out before it could disagree).
    private func evaluateRkbx(_ raw: RkbxSnapshot?, t: UInt64, confirmationHeld: Bool, audioCoasting: Bool) -> RkbxEval {
        var e = RkbxEval()
        guard let rawSnap = raw else {
            rkbxHealthySince = 0; rkbxAgreeingNow = false
            rkbxSeen = false  // re-baseline the counters when rkbx comes back (profile switch / receiver restart)
            resetRkbxFold()
            return e
        }
        let s = settings
        if rkbxSeen, rawSnap.beatPackets < rkbxLastBeatPackets { rkbxSeen = false }  // receiver restarted: counters reset
        rkbxLastBeatPackets = rawSnap.beatPackets
        if !rkbxSeen {
            rkbxSeen = true
            rkbxUnconfirmedBad = 0
            rkbxLastDisc = rawSnap.discontinuities
            rkbxLastMasterChanges = rawSnap.masterChanges
            resetRkbxFold()
        }
        if rawSnap.discontinuities != rkbxLastDisc {
            rkbxLastDisc = rawSnap.discontinuities
            rkbxPrevDiscT = rkbxDiscT
            rkbxDiscT = t
            if s.rkbxTrusted {
                // Same track (hot cue / loop / jump): keep its octave (nothing would correct a flipped fold in
                // trusted mode); the disagreement streak belongs to the old position.
                rkbxDisagree = 0; rkbxAgree = 0; rkbxUnconfirmedBad = 0
            } else {
                resetRkbxFold()
            }
        }
        if rawSnap.masterChanges != rkbxLastMasterChanges {
            // New master deck / track: a new grid gets a fresh chance and must be verified again.
            rkbxLastMasterChanges = rawSnap.masterChanges
            rkbxRejected = .none; rkbxRejectedUnconfirmed = false
            rkbxAgree = 0; rkbxDisagree = 0; rkbxUnconfirmedBad = 0; rkbxAgreeingNow = false
            rkbxDisagreedSinceMaster = false
            rkbxLearnedOffsetMs = rkbxBaselineOffsetMs + 0.5 * (rkbxLearnedOffsetMs - rkbxBaselineOffsetMs)
            resetRkbxFold()
        }
        latchRkbxFold(rawSnap)
        let r = applyRkbxFold(rawSnap)
        e.snap = r
        let age = r.anchorHostTime == 0 ? -1.0 : max(0, HostTime.delta(t, r.anchorHostTime))
        e.packetAge = age
        let fresh = age >= 0 && age < s.rkbxStaleSeconds
        let dataOK = r.bpm.isFinite && r.bpm >= 40 && r.bpm <= 300 && r.anchorBeat.isFinite
            && (r.period == 1 || r.period == 2 || r.period == 4)
        let unstable = rkbxPrevDiscT != 0 && HostTime.delta(t, rkbxPrevDiscT) < 2
        e.barAligned = s.rkbxAlignBars && r.period == 4 && rkbxFoldBarOK
        let healthyNow = fresh && dataOK && !r.bpmMismatch && !unstable
        // Review S2 (user decision 2026-12-04): until rkbx_link has sent `/master/bpm/current` (only sent on change,
        // so possibly never since this receiver started) nothing cross-checks its slope (`bpmMismatch`). Meanwhile a
        // trusted rkbx that disagrees with a kick-confirmed audio grid counts as bad data and is rejected like in
        // verified mode. The fold never touches `reportedBPM`.
        let reportedSeen = r.reportedBPM.isFinite && r.reportedBPM > 0
        let unconfirmedGuard = s.rkbxTrusted && !reportedSeen
        if healthyNow {
            if rkbxHealthySince == 0 { rkbxHealthySince = t }
        } else {
            rkbxHealthySince = 0
        }
        e.healthy = healthyNow

        let ref = audioHealthy && confirmationHeld && tempoPending == .none && !audioCoasting
            && audioSmoothedBPM > 0 && lastAudioBeatT != 0
        e.audioReference = ref
        if !ref {
            rkbxAgreeingNow = false; rkbxTempoMismatchSince = 0
            if s.rkbxTrusted { rkbxDisagree = 0; rkbxUnconfirmedBad = 0 }  // a stale streak must not report "disagrees" when audio returns
            if rkbxRefLostSince == 0 { rkbxRefLostSince = t }
        } else {
            rkbxRefLostSince = 0
        }
        // Agreement check once per new audio anchor, never across an rkbx discontinuity (the old position is gone).
        if healthyNow && ref && lastAudioBeatT != rkbxCheckedAnchorT && lastAudioBeatT >= rkbxDiscT {
            rkbxCheckedAnchorT = lastAudioBeatT
            // rkbx is already folded to the audio octave (latch): no octave folding here, so a half-tempo grid
            // can't pass by being checked modulo ½ beat. Only a known ×2 tracker's anchors may sit on half-beats.
            let ratio = r.bpm / audioSmoothedBPM
            let tempoOK = abs(ratio - 1) <= s.rkbxTempoTolerance
            let mod = trackerDouble ? 0.5 : 1.0
            let ms = wrap(rkbxBeat(r, at: lastAudioBeatT), mod) * 60_000 / r.bpm
            rkbxLastResidualMs = ms.isFinite ? ms : 0
            let phaseOK = ms.isFinite && abs(ms) <= s.rkbxPhaseToleranceMs
            if tempoOK || !phaseOK { rkbxTempoMismatchSince = 0 } else if rkbxTempoMismatchSince == 0 { rkbxTempoMismatchSince = t }
            // The tracker's tempo lags real tempo moves (fader ramp, master switch) by ~1 s while its anchors don't:
            // a tempo-only mismatch with the phase still in agreement is neutral until it has lasted
            // `rkbxTempoDisagreeSeconds` (a real tempo error drifts the phase out of tolerance within a few beats).
            let tempoOnlyMismatch = !tempoOK && phaseOK
            let tempoMismatchHeld = rkbxTempoMismatchSince != 0 && HostTime.delta(t, rkbxTempoMismatchSince) >= s.rkbxTempoDisagreeSeconds
            if tempoOnlyMismatch && !tempoMismatchHeld {
                rkbxAgreeingNow = false  // neither agrees nor disagrees
            } else if tempoOK && phaseOK {
                rkbxAgree += 1; rkbxDisagree = 0; rkbxAgreeingNow = true
                // Learn only from small residuals (a drifting grid must not drag the offset along and delay its
                // rejection); a well-verified grid's value becomes the baseline restored on reject.
                if s.rkbxLearnOffset, abs(ms) < 15 {
                    rkbxLearnedOffsetMs = clamp(rkbxLearnedOffsetMs + 0.05 * ms, -s.rkbxMaxLearnedOffsetMs, s.rkbxMaxLearnedOffsetMs)
                }
                if Double(rkbxAgree) >= 2 * s.rkbxAgreeBeats && rkbxRejected == .none && !rkbxDisagreedSinceMaster {
                    rkbxBaselineOffsetMs = rkbxLearnedOffsetMs
                }
                rkbxUnconfirmedBad = 0
                if rkbxRejected != .none, Double(rkbxAgree) >= 2 * s.rkbxAgreeBeats {
                    rkbxRejected = .none; rkbxRejectedUnconfirmed = false
                }
            } else {
                rkbxDisagree += 1; rkbxAgree = 0; rkbxAgreeingNow = false
                rkbxDisagreedSinceMaster = true
                // S2 guard: a clean ×2 / ×½ grid (rekordbox gridded the track at half / double tempo, beats on the
                // kicks) is a trusted choice (2026-11-28: "gridded at 115 runs at 115"), not bad data: it resets the
                // guard's streak. Checked modulo the shorter of the two beat periods.
                let octave = ratio < 0.75 ? 0.5 : (ratio > 1.5 ? 2.0 : 1.0)
                // ×2 grid: the shorter period is one rkbx beat, whatever the tracker's octave (rt-review: `mod` would
                // check a ×2-tracker case modulo ¼ audio beat and let a 16th-off grid through forever).
                let octMod = octave < 1 ? mod * 0.5 : 1.0
                let octMs = wrap(rkbxBeat(r, at: lastAudioBeatT), octMod) * 60_000 / r.bpm
                let cleanOctave = octave != 1 && abs(ratio / octave - 1) <= s.rkbxTempoTolerance
                    && octMs.isFinite && abs(octMs) <= s.rkbxPhaseToleranceMs
                // Counted only while the guard is armed: a streak built while a reported BPM existed must not carry
                // over a receiver restart (rt-review).
                rkbxUnconfirmedBad = cleanOctave || !unconfirmedGuard ? 0 : rkbxUnconfirmedBad + 1
                if s.rkbxTrusted, Double(rkbxDisagree) >= s.rkbxDisagreeBeats, Double(rkbxDisagree - 1) < s.rkbxDisagreeBeats {
                    rkbxLearnedOffsetMs = rkbxBaselineOffsetMs  // trusted: keep driving, but forget what a drifting grid taught
                }
                let reject = !s.rkbxTrusted ? Double(rkbxDisagree) >= s.rkbxDisagreeBeats
                    : unconfirmedGuard && Double(rkbxUnconfirmedBad) >= s.rkbxDisagreeBeats
                if reject, rkbxRejected == .none {
                    rkbxRejected = tempoOK ? .disagreePhase : .disagreeTempo
                    rkbxRejectedUnconfirmed = s.rkbxTrusted
                    rkbxLearnedOffsetMs = rkbxBaselineOffsetMs  // roll back what this grid taught
                    if source == .rkbx { diagnostics.rkbxDrops += 1 }
                }
            }
        }

        // Verified mode: any rejection. Trusted: only one raised by the S2 guard. Sticky either way (until a master /
        // track change or 2 × `rkbxAgreeBeats` agreeing anchors): a reported BPM arriving later stops NEW guard
        // rejections but does not lift one that already happened.
        let rejectionApplies = rkbxRejected != .none && (!s.rkbxTrusted || rkbxRejectedUnconfirmed)
        if !healthyNow {
            if r.status == .off { e.block = .disabled }
            else if r.status == .bindFailed { e.block = .portInUse }
            else if r.lastPacketHostTime == 0 || r.status == .listening { e.block = .notReceiving }
            else if !fresh { e.block = .stale }
            else if !dataOK { e.block = .badData }
            else if r.bpmMismatch { e.block = .bpmMismatch }
            else { e.block = .unstable }
        } else if rejectionApplies {
            e.block = rkbxRejected
        } else if source == .rkbx && started {
            e.usable = true
        } else if HostTime.delta(t, rkbxHealthySince) < (rkbxLongHold ? s.rkbxReentryHoldSeconds : s.rkbxHealthHoldSeconds) {
            e.block = .settling
        } else if s.rkbxTrusted || Double(rkbxAgree) >= s.rkbxAgreeBeats {
            e.usable = true  // trusted (user decision 2026-11-28), or verified against the confirmed audio grid
        } else if !ref, !rkbxDisagreedSinceMaster, rkbxRefLostSince != 0,
                  HostTime.delta(t, rkbxRefLostSince) >= s.rkbxUnverifiedAfterSeconds {
            e.usable = true  // alone: no audio reference for a while and nothing ever disagreed on this grid
        } else {
            e.block = .verifying  // stays through short reference gaps (rt-review M1)
        }
        if e.usable { e.block = .none }
        // Dropped while driving because unhealthy (hot cue, stall, packets stopped): re-enter with the longer hold.
        if source == .rkbx && !healthyNow { rkbxLongHold = true }
        if source == .rkbx && healthyNow { rkbxLongHold = false }
        e.unverified = e.usable && Double(rkbxAgree) < s.rkbxAgreeBeats
        e.warning = fresh && (rejectionApplies || r.bpmMismatch || unstable)
        // Trusted: keeps driving through a disagreement; report it (the audio may be the one that is wrong).
        e.disagreeing = s.rkbxTrusted && !rejectionApplies && healthyNow && ref && Double(rkbxDisagree) >= s.rkbxDisagreeBeats
        return e
    }

    // MARK: Audio tempo filter

    /// One confident, fresh tracker value (`newUpdate`: it differs from the previous one, i.e. the tracker
    /// published again). Below the preferred range: read as a half-time report (×2). Small deviations: EMA.
    /// ×2 / ×½: folded into the EMA, accepted only after the octave hold (out-of-range targets: the longer hold).
    /// Other large deviations: held, then taken directly. Pending changes must be seen continuously (a gap in
    /// usable updates restarts the timer) and confirmed by several tracker updates.
    private func filterAudioTempo(raw rawIn: Double, newUpdate: Bool, t: UInt64, dt: Double) {
        let s = settings
        let gap = lastTempoUpdateT == 0 || HostTime.delta(t, lastTempoUpdateT) > s.audioStaleSeconds
        lastTempoUpdateT = t
        if gap { trackerDouble = false; octavePendingFirstSince = 0 }
        var raw = rawIn
        lastRawFolded = false
        if s.audioPreferredMinBPM > 0, raw < s.audioPreferredMinBPM, raw * 2 <= s.audioPreferredMaxBPM {
            if gap || belowRangeSince == 0 { belowRangeSince = t }
            // A half-time report of the accepted in-range tempo is the same music: it never serves the range timer.
            if audioSmoothedBPM > 0, inPreferredRange(audioSmoothedBPM),
               abs(raw * 2 / audioSmoothedBPM - 1) <= s.audioOctaveTolerance {
                belowRangeSince = t
            }
            if HostTime.delta(t, belowRangeSince) < s.audioOutOfRangeHoldSeconds { raw *= 2; lastRawFolded = true }
        } else {
            belowRangeSince = 0
        }
        defer {
            // Slow average follows the accepted tempo; restarts whenever the accepted tempo was replaced.
            if audioCoastBPM <= 0 || abs(audioSmoothedBPM / audioCoastBPM - 1) > s.audioTempoStepRatio
                || s.coastTempoAveragingSeconds <= 0 {
                audioCoastBPM = audioSmoothedBPM
            } else {
                audioCoastBPM += (1 - exp(-max(0, dt) / s.coastTempoAveragingSeconds)) * (audioSmoothedBPM - audioCoastBPM)
            }
        }
        guard audioSmoothedBPM > 0 else {
            audioSmoothedBPM = raw  // first acquisition
            clearTempoPending()
            return
        }
        let ratio = raw / audioSmoothedBPM
        let m = foldMultiple(ratio)
        let ema = 1 - exp(-max(0, dt) / s.audioTempoSmoothingSeconds)
        if m == 2, trackerDouble, abs(ratio / 2 - 1) <= s.audioOctaveTolerance {
            clearTempoPending()  // known ×2 tracker: same music, follow it folded
            audioSmoothedBPM += ema * (raw / 2 - audioSmoothedBPM)
            return
        }
        trackerDouble = false
        if m != 1, abs(ratio / m - 1) <= s.audioOctaveTolerance {
            stepPendingFirstSince = 0
            if tempoPending != .octave || gap { octavePendingFirstSince = t }
            // Octave give-up: a ×2 flip that keeps pending (never accepted, e.g. out of range) must not block entry
            // forever. The tracker is then taken as running at ×2: folded tempo, anchors modulo ½ beat.
            if m == 2, octavePendingFirstSince != 0, HostTime.delta(t, octavePendingFirstSince) >= s.audioOctaveGiveUpSeconds {
                clearTempoPending()
                trackerDouble = true
                audioSmoothedBPM += ema * (raw / 2 - audioSmoothedBPM)
                return
            }
            if tempoPending != .octave || gap || abs(raw / tempoPendingBPM - 1) > s.audioOctaveTolerance {
                tempoPending = .octave; tempoPendingBPM = raw; tempoPendingSince = t
                tempoPendingMultiple = m; tempoPendingUpdates = 1
            } else {
                if newUpdate { tempoPendingUpdates += 1 }
                // Out of the genre range: the long hold, unless it was already served below the range (pre-fold).
                let served = belowRangeSince != 0 && HostTime.delta(t, belowRangeSince) >= s.audioOutOfRangeHoldSeconds
                let hold = inPreferredRange(raw) || served ? s.audioOctaveHoldSeconds
                                                           : max(s.audioOctaveHoldSeconds, s.audioOutOfRangeHoldSeconds)
                if HostTime.delta(t, tempoPendingSince) >= hold && tempoPendingUpdates >= 3 {
                    audioSmoothedBPM = raw
                    clearTempoPending()
                    return
                }
            }
            audioSmoothedBPM += ema * (raw / m - audioSmoothedBPM)  // same music: keep following its tempo
        } else if abs(ratio - 1) <= s.audioTempoStepRatio {
            clearTempoPending()
            audioSmoothedBPM += ema * (raw - audioSmoothedBPM)
        } else {
            if tempoPending != .step || gap { stepPendingFirstSince = t }
            if tempoPending != .step || gap || abs(raw / tempoPendingBPM - 1) > s.audioTempoStepRatio {
                tempoPending = .step; tempoPendingBPM = raw; tempoPendingSince = t
                tempoPendingMultiple = 1; tempoPendingUpdates = 1
            } else if newUpdate {
                tempoPendingUpdates += 1
            }
            let held = HostTime.delta(t, tempoPendingSince)
            // A step that only exists as a doubled below-range report (e.g. a 2/3-tempo seed → 4/3) waits longer.
            let hold = lastRawFolded ? max(s.audioTempoStepHoldSeconds, s.audioFoldedStepHoldSeconds)
                                     : s.audioTempoStepHoldSeconds
            if (held >= hold && tempoPendingUpdates >= 2)
                || held >= 4 * hold
                || HostTime.delta(t, stepPendingFirstSince) >= max(s.audioStepGiveUpSeconds, hold) {
                audioSmoothedBPM = raw  // confirmed, or never settled: take the newest value
                clearTempoPending()
            }
        }
    }

    @inline(__always) private func inPreferredRange(_ bpm: Double) -> Bool {
        settings.audioPreferredMinBPM <= 0 || (bpm >= settings.audioPreferredMinBPM && bpm <= settings.audioPreferredMaxBPM)
    }

    @inline(__always) private func clearTempoPending() {
        tempoPending = .none; tempoPendingBPM = 0; tempoPendingSince = 0
        tempoPendingMultiple = 1; tempoPendingUpdates = 0; stepPendingFirstSince = 0; octavePendingFirstSince = 0
    }

    // MARK: Helpers

    @inline(__always) private func offsetBeats(bpm: Double) -> Double { userOffsetMs * bpm / 60_000 }
}

/// Picks 0.5, 1 or 2: the octave multiple closest to `ratio` (audio / Link, or new / current audio tempo).
@inline(__always) func foldMultiple(_ ratio: Double) -> Double {
    guard ratio > 0, ratio.isFinite else { return 1 }
    let l = log2(ratio)
    return l > 0.5 ? 2 : (l < -0.5 ? 0.5 : 1)
}

/// x wrapped into [-m/2, m/2].
@inline(__always) func wrap(_ x: Double, _ m: Double) -> Double { x - m * (x / m).rounded() }
/// x wrapped into [0, m).
@inline(__always) func wrapPositive(_ x: Double, _ m: Double) -> Double {
    let r = x.truncatingRemainder(dividingBy: m); return r < 0 ? r + m : r
}
@inline(__always) func clamp(_ x: Double, _ lo: Double, _ hi: Double) -> Double { min(hi, max(lo, x)) }
