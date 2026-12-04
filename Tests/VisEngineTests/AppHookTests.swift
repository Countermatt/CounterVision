import Foundation
import Testing
import Metal
import QuartzCore
@testable import VisEngine

/// Engine hooks requested by the app (show-control): per-layer scene state in the stats snapshot and
/// `DisplayRenderer.stop(completion:)`.
@Suite(.serialized) struct AppHookTests {
    @Test func statsMirrorWhatEachLayerShows() throws {
        let h = try GPUHarness(internal: [32, 18], bpm: 120)
        let a = try h.prepareAndShow(SolidColorScene(SIMD4(1, 0, 0, 1)))
        for _ in 0..<15 { h.render() }
        var l = h.engine.stats.layers[0]
        #expect(l.activeID == a.id && !l.transitioning && !l.hasPending && l.isShowing(a.id))
        #expect(h.engine.stats.layers[1] == LayerSceneState())

        // Crossfade over 4 beats, quantised to the next bar: pending first, then transitioning, then active.
        let b = try h.engine.prepare(SolidColorScene(SIMD4(0, 1, 0, 1)))
        h.engine.schedule(b, layer: 0, transition: .crossfade(beats: 4, quantize: .bar))
        for _ in 0..<15 { h.render() }      // beat ≈ 1.0 → waits for beat 4
        l = h.engine.stats.layers[0]
        #expect(l.hasPending && l.pendingID == b.id && l.activeID == a.id && !l.isShowing(b.id))
        while h.beat(frame: h.frame) < 5 { h.render() }
        for _ in 0..<15 { h.render() }
        l = h.engine.stats.layers[0]
        #expect(l.transitioning && l.activeID == a.id && l.incomingID == b.id && l.isShowing(b.id))
        #expect(l.transitionProgress > 0 && l.transitionProgress < 1)
        while h.beat(frame: h.frame) < 8.5 { h.render() }
        for _ in 0..<15 { h.render() }
        l = h.engine.stats.layers[0]
        #expect(l.activeID == b.id && !l.transitioning && !l.hasPending && !l.isShowing(a.id))
    }

    @MainActor @Test func stopCompletionRunsWhenNothingIsRunning() async throws {
        guard let d = MTLCreateSystemDefaultDevice() else { return }
        let engine = try RenderEngine(device: d)
        let r = try DisplayRenderer(engine: engine, layer: CAMetalLayer())
        let clean = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            r.stop(timeout: 5) { c.resume(returning: $0) }
        }
        #expect(clean)
        #expect(!r.isRunning)
    }
}
