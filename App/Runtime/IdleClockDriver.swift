// Keeps the ClockArbiter alive while NO output is placed (HDMI unplugged at soundcheck): Link peers,
// the checklist, tap/nudge commands and the clock all keep working. One dedicated thread at ~20 Hz calls the
// same clock closure the render thread uses.
//
// Single-consumer rule (ClockArbiter / LinkSession.capture / the render audio reader): the idle thread and
// the render thread are NEVER active together (review S3/E3). Enforced by the hand-over, not by timing:
// - the idle clock starts only from `DisplayRenderer.stop(timeout:completion:)` reporting `clean` (every render
//   thread has left its loop), see `OutputController.stopRenderer` / `RendererHandover`;
// - the renderer starts only once `stop()` / `pollStopped()` confirmed this thread has EXITED its loop
//   (bounded retries otherwise, never a start on a failed stop);
// - `start` refuses while a previous idle thread has not exited yet (no two idle threads after a restart).
// `startDelay` is kept as extra margin only; correctness no longer depends on it.
import Foundation
import Synchronization

final class IdleClockDriver: @unchecked Sendable {
    private final class Run: @unchecked Sendable {
        let running = Atomic<Bool>(true)
        /// Set (release) by the thread right after it left its loop: no `step()` runs after this.
        let exited = Atomic<Bool>(false)
        let wake = DispatchSemaphore(value: 0)
        let exitSignal = DispatchSemaphore(value: 0)
    }
    private var run: Run?        // main actor only: the active thread
    private var stopping: Run?   // main actor only: asked to stop, exit not confirmed yet
    let interval: Double
    let startDelay: Double

    init(interval: Double = 0.05, startDelay: Double = 0.1) {
        self.interval = interval
        self.startDelay = startDelay
    }

    @MainActor var isRunning: Bool { run != nil }

    /// Starts the idle thread. Returns false (and starts nothing) while a previous idle thread has not
    /// confirmed its exit: the caller retries later. Returns true if a thread is running afterwards.
    @MainActor @discardableResult func start(step: @escaping @Sendable () -> Void) -> Bool {
        guard run == nil else { return true }
        guard pollStopped() else { return false }
        let r = Run()
        run = r
        let interval = interval, delay = startDelay
        let t = Thread {
            _ = r.wake.wait(timeout: .now() + delay)
            while r.running.load(ordering: .acquiring) {
                step()
                _ = r.wake.wait(timeout: .now() + interval)
            }
            r.exited.store(true, ordering: .releasing)
            r.exitSignal.signal()
        }
        t.name = "vis.idle-clock"
        t.qualityOfService = .userInitiated
        t.start()
        return true
    }

    /// Stops and waits (bounded, `timeout` may be 0 = no wait) for the thread to leave its loop.
    /// Returns true only once no idle thread can call `step()` any more; false = still exiting (call
    /// `pollStopped()` / `stop(timeout: 0)` later, never start the renderer meanwhile).
    @MainActor @discardableResult func stop(timeout: Double = 0.5) -> Bool {
        if let r = run {
            run = nil
            stopping = r
            r.running.store(false, ordering: .releasing)
            r.wake.signal()
        }
        guard let s = stopping else { return true }
        if !s.exited.load(ordering: .acquiring), timeout > 0 { _ = s.exitSignal.wait(timeout: .now() + timeout) }
        return pollStopped()
    }

    /// Non-blocking: true if no idle thread is running or exiting.
    @MainActor func pollStopped() -> Bool {
        guard run == nil else { return false }
        guard let s = stopping else { return true }
        guard s.exited.load(ordering: .acquiring) else { return false }
        stopping = nil
        return true
    }
}
