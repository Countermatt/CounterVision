import Foundation
import Testing
import Metal
import Synchronization
@testable import VisEngine

/// GPU cost of the fixed per-frame engine work at 1080p with nothing on the layers:
/// composite clear + flash limiter (reduction + state machine) + final pass. Run alone for clean numbers.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["VIS_PERF"] == "1")) struct LimiterCostTests {
    @Test(arguments: [SIMD2(1920, 1080), SIMD2(3840, 2160)])
    func emptyFrameGPUCost1080p(output: SIMD2<Int>) throws {
        let h = try GPUHarness(internal: [1920, 1080], output: output)
        let times = Mutex<[Double]>([])
        for i in 0..<330 {
            guard let cb = h.queue.makeCommandBuffer() else { return }
            h.engine.encodeFrame(commandBuffer: cb, output: h.output, presentationHostTime: h.hostTime(frame: i))
            cb.addCompletedHandler { cb in if i >= 30 { times.withLock { $0.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) } } }
            cb.commit()
            cb.waitUntilCompleted()
        }
        let t = times.withLock { $0 }.sorted()
        print(String(format: "[limiter-cost] empty 1080p → %dx%d frame GPU p50 %.3f ms p99 %.3f ms", output.x, output.y,
                     t[t.count / 2], t[Int(Double(t.count) * 0.99)]))
        #expect(t[t.count / 2] < 3)
    }

    /// Worst case for the per-sample limiter at 1080p: full-screen 0↔1 strobe every frame, cap exhausted,
    /// so every sample is flagged and all of them land in the same histogram bin (atomic contention).
    /// Also 1080p internal → 2160p output (nearest-texel upscale, footprint weights): the limiter still runs at
    /// 1080p; the final pass writes 4× the pixels.
    @Test(arguments: [SIMD2(1920, 1080), SIMD2(3840, 2160)])
    func fullScreenStrobeGPUCost1080p(output: SIMD2<Int>) throws {
        let h = try GPUHarness(internal: [1920, 1080], output: output)
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(0, 0, 0, 1)))
        let times = Mutex<[Double]>([])
        var clamped = 0
        for i in 0..<330 {
            s.setGray(i % 2 == 0 ? 0 : 1)
            guard let cb = h.queue.makeCommandBuffer() else { return }
            h.engine.encodeFrame(commandBuffer: cb, output: h.output, presentationHostTime: h.hostTime(frame: i))
            cb.addCompletedHandler { cb in if i >= 30 { times.withLock { $0.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) } } }
            cb.commit()
            cb.waitUntilCompleted()
            if h.engine.limiterGain < 0.9999 { clamped += 1 }
        }
        let t = times.withLock { $0 }.sorted()
        print(String(format: "[limiter-cost] full-screen strobe 1080p → %dx%d frame GPU p50 %.3f ms p99 %.3f ms max %.3f ms (clamped %d/330)",
                     output.x, output.y, t[t.count / 2], t[Int(Double(t.count) * 0.99)], t.last ?? 0, clamped))
        #expect(clamped > 140, "every white frame after the first 3 per second is dimmed (black frames need no gain)")
        #expect(t[t.count / 2] < 3)
    }
}
