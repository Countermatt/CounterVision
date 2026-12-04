import CLink
import VisCore

/// One captured view of the Link session, evaluated at a given host time (usually a frame's presentation time).
/// Plain value type: recorded as-is by `ClockRecorder`.
public struct LinkSnapshot: Sendable, Equatable, BitwiseCopyable {
    /// Host time the beat was evaluated at.
    public var hostTime: UInt64 = 0
    public var bpm: Double = 120
    /// Link beat at `hostTime` for the requested quantum. Its magnitude is local; its phase mod quantum is shared.
    public var beat: Double = 0
    public var peers: Int = 0
    public var enabled: Bool = false
    /// Link 3 start/stop. Recorded only: rekordbox never sends it (M0), so the clock never gates on it.
    public var isPlaying: Bool = false

    public init(hostTime: UInt64 = 0, bpm: Double = 120, beat: Double = 0, peers: Int = 0,
                enabled: Bool = false, isPlaying: Bool = false) {
        self.hostTime = hostTime; self.bpm = bpm; self.beat = beat
        self.peers = peers; self.enabled = enabled; self.isPlaying = isPlaying
    }
}

/// Anything that can answer "where is the Link timeline at host time t". `LinkSession` in the app,
/// a simulated timeline in tests. Called on the render thread: must not block or allocate.
public protocol LinkSource: AnyObject {
    func capture(atHostTime hostTime: UInt64, quantum: Double) -> LinkSnapshot
}

/// Thin wrapper over Ableton Link (`abl_link`). Follows the session; never commits tempo or beat changes.
///
/// Threading:
/// - `init`, `setEnabled`, `deinit`: any non-RT thread (they allocate / touch the network stack).
/// - `capture(atHostTime:quantum:)`: **exactly one thread for the session's lifetime** (the render thread).
/// - `peers`, `isEnabled`, `clockMicros()`: any thread (thread-safe and realtime-safe per `abl_link.h`).
///
/// RT note: capture uses `abl_link_capture_audio_session_state`, Link's realtime path: it reads the session
/// through a lock-free triple buffer (`clientStateRtSafe`, try-lock only, never blocks) and caches into a
/// mutable per-instance field, which is why it must have a single caller thread. That is valid here because
/// the render thread is the only caller and the app never commits (no `abl_link_commit_*`), so there is no
/// conflicting "audio thread" Link user. Don't call `capture` from a second thread (e.g. a UI meter).
public final class LinkSession: LinkSource, @unchecked Sendable {
    private let link: abl_link
    private let sessionState: abl_link_session_state  // owned by the single capture thread after init

    /// Local network permission: enabling Link triggers the macOS Local Network prompt
    /// (the app needs `NSLocalNetworkUsageDescription`, and `NSBonjourServices` is not required for Link).
    public init(initialBPM: Double = 120, enabled: Bool = true, startStopSync: Bool = true) {
        link = abl_link_create(initialBPM)
        sessionState = abl_link_create_session_state()
        abl_link_enable_start_stop_sync(link, startStopSync)
        if enabled { abl_link_enable(link, true) }
    }

    deinit {
        abl_link_enable(link, false)
        abl_link_destroy_session_state(sessionState)
        abl_link_destroy(link)
    }

    /// Non-RT. Joining / leaving the network session.
    public func setEnabled(_ on: Bool) { abl_link_enable(link, on) }
    public var isEnabled: Bool { abl_link_is_enabled(link) }
    public var peers: Int { Int(abl_link_num_peers(link)) }
    /// Link clock in microseconds (same clock as `mach_absolute_time` on macOS; see `HostTime.micros`).
    public func clockMicros() -> Int64 { abl_link_clock_micros(link) }

    // RT-SAFE (single caller thread: the render thread; see class note)
    public func capture(atHostTime hostTime: UInt64, quantum: Double) -> LinkSnapshot {
        abl_link_capture_audio_session_state(link, sessionState)
        let micros = HostTime.micros(hostTime)
        return LinkSnapshot(
            hostTime: hostTime,
            bpm: abl_link_tempo(sessionState),
            beat: abl_link_beat_at_time(sessionState, micros, quantum),
            peers: Int(abl_link_num_peers(link)),
            enabled: abl_link_is_enabled(link),
            isPlaying: abl_link_is_playing(sessionState))
    }
}
