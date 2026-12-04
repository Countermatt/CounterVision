import Foundation
import Testing
import Metal
import QuartzCore
import Synchronization
@testable import VisEngine

/// rt-review H1: `stop(completion:)` reports `clean == true` only if no render thread can still encode.
/// Drives the locked lifecycle steps of `DisplayRenderer` (the same methods the render thread / watchdog /
/// stop call) in the interleavings that used to race, without a display link or window.
@Suite(.serialized) struct DisplayStopOrderingReviewFixTests {
    private func makeRenderer() throws -> DisplayRenderer {
        let h = try GPUHarness(internal: [32, 18], bpm: 120)
        return try DisplayRenderer(engine: h.engine, layer: CAMetalLayer())
    }

    private func state(_ gen: UInt64) -> RenderThreadState {
        RenderThreadState(loop: CFRunLoopGetMain(), generation: gen)
    }

    private final class Fired: Sendable {
        let count = Atomic<Int>(0)
        var waiter: @Sendable (Bool) -> Void { { [self] _ in count.add(1, ordering: .relaxed) } }
    }

    /// The H1 race: a watchdog tick obtained a generation before stop, its thread registers after stop's
    /// snapshot. It must be refused (so the empty snapshot's `clean` is exact).
    @Test func threadSpawnedBeforeStopCannotRegisterAfterIt() throws {
        let r = try makeRenderer()
        let s = r.beginSession()
        let g1 = try #require(r.beginSpawn(session: s))
        #expect(r.registerRenderThread(state(g1)))
        let g2 = try #require(r.beginSpawn(session: s))   // watchdog .restartThread, thread still starting
        let f = Fired()
        let stop = r.beginStop(waiter: f.waiter)
        #expect(stop.wasRunning && stop.waiting)
        #expect(!r.registerRenderThread(state(g2)))         // late registration refused
        #expect(!r.isRunning)
        // The waiter only waits for g1, and fires once it exits.
        #expect(r.unregisterRenderThread(state(g1)).count == 1)
    }

    /// Nothing alive at stop (thread still starting): no waiter queued (caller fences now) and the starting
    /// thread never registers.
    @Test func emptyLiveAtStopRefusesStartingThread() throws {
        let r = try makeRenderer()
        let s = r.beginSession()
        let g = try #require(r.beginSpawn(session: s))      // launch's thread not yet registered
        let stop = r.beginStop(waiter: Fired().waiter)
        #expect(stop.wasRunning && !stop.waiting)
        #expect(!r.registerRenderThread(state(g)))
    }

    /// Current + watchdog-orphaned threads: the waiter fires only after the LAST of the snapshot exits.
    @Test func waiterWaitsForEverySnapshottedThread() throws {
        let r = try makeRenderer()
        let s = r.beginSession()
        let g1 = try #require(r.beginSpawn(session: s))
        let st1 = state(g1)
        #expect(r.registerRenderThread(st1))
        let g2 = try #require(r.beginSpawn(session: s))     // restart: g1 is orphaned but still alive
        let st2 = state(g2)
        #expect(r.registerRenderThread(st2))
        #expect(r.beginStop(waiter: Fired().waiter).waiting)
        #expect(r.unregisterRenderThread(st2).isEmpty)
        #expect(r.unregisterRenderThread(st1).count == 1)
    }

    /// A watchdog tick in flight at stop (or of an old session after stop → start) never spawns.
    @Test func staleWatchdogSessionCannotSpawn() throws {
        let r = try makeRenderer()
        let s1 = r.beginSession()
        _ = r.beginStop(waiter: nil)
        #expect(r.beginSpawn(session: s1) == nil)           // after stop
        let s2 = r.beginSession()                           // quick restart (HDMI replug)
        #expect(r.beginSpawn(session: s1) == nil)           // old timer's in-flight tick
        let g = try #require(r.beginSpawn(session: s2))
        #expect(r.registerRenderThread(state(g)))
        _ = r.beginStop(waiter: nil)
    }

    /// Plain `stop()` semantics kept: a second stop isn't "running", and only the first bumps the generation.
    @Test func secondStopIsNotRunning() throws {
        let r = try makeRenderer()
        _ = r.beginSession()
        #expect(r.beginStop(waiter: nil).wasRunning)
        let again = r.beginStop(waiter: nil)
        #expect(!again.wasRunning && !again.waiting)
    }
}
