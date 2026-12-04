// Render thread ↔ idle clock hand-over (review S3/E3). Pure; owned by OutputController on the main actor.
//
// The ClockArbiter (and the SPSC command queue / triple buffers behind it) has ONE consumer at a time: the
// render thread while an output is placed, the idle clock thread otherwise. Exclusivity comes from these rules,
// not from a start delay:
// - Idle clock starts only after `DisplayRenderer.stop(timeout:completion:)` completed CLEAN (all render threads,
//   current and watchdog-orphaned, left their loops; their command buffers completed). A timeout (`clean ==
//   false`) means a render thread may still be inside `encodeFrame`: the idle clock stays off (the clock coasts:
//   the arbiter is time-based, so nothing is lost but UI updates), a status line is posted and the stop is
//   re-checked (a repeated `stop(timeout:completion:)` only waits for the threads still alive), bounded.
// - The renderer starts only once the idle thread confirmed its exit. Not yet → retry shortly (non-blocking
//   polls), FAIL after `idleFailAfter` attempts; slower retries continue so the output comes back by itself
//   if the thread ever exits.
// - Every start / stop request bumps `epoch`: a completion or retry from an older request does nothing.
import Foundation

struct RendererHandover: Equatable, Sendable {
    /// Re-check delay after an unclean renderer stop (each re-check waits up to the stop timeout as well).
    var stopRetryDelay = 1.0
    /// Unclean stop re-checks before giving up (≈ attempts × (timeout + delay) ≈ 30 s with the 2 s timeout).
    var stopMaxAttempts = 10
    /// Fast idle-stop polls, then FAIL, then slow polls.
    var idleFastDelay = 0.1
    var idleFailAfter = 20
    var idleSlowDelay = 1.0

    private(set) var epoch: UInt64 = 0

    /// A new start or stop request: older completions / retries become stale.
    mutating func newRequest() -> UInt64 {
        epoch &+= 1
        return epoch
    }

    func isCurrent(_ e: UInt64) -> Bool { e == epoch }

    enum StopOutcome: Equatable, Sendable {
        /// Stale request (renderer restarted meanwhile): do nothing.
        case ignore
        /// All render threads exited: the idle clock may drive the arbiter now.
        case startIdle(StatusLine?)
        /// Render thread may still encode: keep the idle clock off, re-check the stop after `after` seconds.
        case retry(after: Double, StatusLine?)
        /// Never confirmed: keep the idle clock off for good (no second consumer), tell the operator.
        case giveUp(StatusLine)
    }

    static let stopSlowText = "Render thread did not stop in time — clock coasting (no idle clock), re-checking…"
    static let stopGiveUpText = "Render thread never stopped — clock frozen while no output is placed. Relaunch when safe"
    static let stopRecoveredText = "Render thread stopped — clock running again"

    /// `DisplayRenderer.stop(timeout:completion:)` reported for request `e`, attempt 1…
    func stopFinished(epoch e: UInt64, clean: Bool, attempt: Int) -> StopOutcome {
        guard isCurrent(e) else { return .ignore }
        if clean { return .startIdle(attempt > 1 ? StatusLine(severity: .info, text: Self.stopRecoveredText) : nil) }
        if attempt >= stopMaxAttempts { return .giveUp(StatusLine(severity: .fail, text: Self.stopGiveUpText)) }
        return .retry(after: stopRetryDelay, attempt == 1 ? StatusLine(severity: .warn, text: Self.stopSlowText) : nil)
    }

    enum StartOutcome: Equatable, Sendable {
        case ignore
        /// Idle clock confirmed stopped: start the renderer.
        case start(StatusLine?)
        /// Idle clock still exiting: do NOT start the renderer; poll again after `after` seconds.
        case retry(after: Double, StatusLine?)
    }

    static let idleFailText = "Idle clock thread did not stop — output held back (retrying). Relaunch if it stays black"
    static let idleRecoveredText = "Idle clock stopped — output started"

    /// Result of stopping / polling the idle clock for start request `e`, attempt 1…
    func idleStopResult(epoch e: UInt64, stopped: Bool, attempt: Int) -> StartOutcome {
        guard isCurrent(e) else { return .ignore }
        if stopped { return .start(attempt > idleFailAfter ? StatusLine(severity: .info, text: Self.idleRecoveredText) : nil) }
        if attempt < idleFailAfter { return .retry(after: idleFastDelay, nil) }
        return .retry(after: idleSlowDelay, attempt == idleFailAfter ? StatusLine(severity: .fail, text: Self.idleFailText) : nil)
    }
}
