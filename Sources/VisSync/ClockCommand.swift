import VisCore

/// Commands from the main actor to the render-thread-owned `ClockArbiter` (MIDI taps hop to main first). POD, recorded by `ClockRecorder`.
public enum ClockCommand: Sendable, Equatable, BitwiseCopyable {
    case none
    /// Tap tempo: host time of the tap (use the MIDI packet timestamp or the event timestamp, not "now" at handling).
    case tap(hostTime: UInt64)
    case resetTap
    /// Manual nudge: positive = visuals earlier (ahead), in ms. Accumulates; slewed like any phase change.
    case nudge(ms: Double)
    case resetNudge
    case setQuantum(Double)
    /// Also how a rig-profile switch reaches the clock: `.setSettings(profile.clockSettings)` (phase-continuous).
    case setSettings(ClockSettings)
    /// No-op. The Link-vs-audio guard it reset was removed (2026-11-17: rekordbox clocks from audio only).
    /// Kept so existing callers (PANIC) compile; remove together with them.
    case resetGuard
    /// Continue from another clock's last state (render thread only, via `ClockArbiter.handover`).
    /// hostTime = that state's presentation time, 0 = unknown (continue from the next frame).
    case handover(ClockState, hostTime: UInt64)
}
