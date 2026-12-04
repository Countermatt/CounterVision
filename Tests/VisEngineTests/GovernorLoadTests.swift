import Foundation
import Testing
import Metal
import Synchronization
import VisCore
@testable import VisEngine

/// perf-reliability harness (opt-in: VIS_PERF=1). REAL GPU overload (no testGPUModel): a burner scene whose
/// per-pixel cost scales with scene quality (q2 = 1, q1 = 2/3, q0 = 1/3 of the iterations) and with the render
/// rect, plus optional 10 Hz high-contrast stripes on 24 % of the area (keeps the flash history busy so
/// `resolveStep` holds the resolution). Frames paced at 60 Hz, governor on, real GPU times. Reports per-frame
/// GPU time vs the 16.7 ms budget, level / step / rect trajectory, deferrals, recovery and limiter gain.
final class BurnScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    let name = "burn"
    var parameters: [SceneParameter] {
        [SceneParameter("iters", default: 0, range: 0...8192), SceneParameter("phase", default: 0),
         SceneParameter("width", default: 0.48)]
    }
    static let source = """
    fragment float4 burn_fragment(VisVertexOut in [[stage_in]], constant SceneParams& p [[buffer(1)]],
                                  constant float4& q [[buffer(3)]]) {
        float qf = q.x >= 2 ? 1.0 : (q.x >= 1 ? 0.6667 : 0.3333);
        int n = int(vis_param(p, 0) * qf);
        float v = in.uv.x * 1.37 + in.uv.y;
        for (int i = 0; i < n; i++) { v = fract(sin(v * 1.0001 + float(i) * 0.013) * 43758.5); }
        uint col = uint(in.uv.x * 128.0);
        bool lit = in.uv.x < vis_param(p, 2) && (col & 1u) == 1u && vis_param(p, 1) > 0.5;
        return float4(float3(lit ? 1.0 : 0.0) + v * 1e-6, 1.0);
    }
    """
    func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(source: Self.source, name: "burn")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "burn_fragment", pixelFormat: context.pixelFormat)
    }
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(cb, target: target) else { return }
        var q = SIMD4<Float>(Float(context.quality), 0, 0, 0)
        enc.setRenderPipelineState(pso)
        enc.setFragmentBytes(&q, length: 16, index: 3)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["VIS_PERF"] == "1"))
struct GovernorLoadTests {
    static func frameGPU(_ h: GPUHarness, _ i: Int) -> Double {
        let out = Mutex<Double>(0)
        guard let cb = h.queue.makeCommandBuffer() else { return -1 }
        h.engine.encodeFrame(commandBuffer: cb, output: h.output, presentationHostTime: h.hostTime(frame: i), refreshInterval: 1.0 / 60)
        cb.addCompletedHandler { cb in out.withLock { $0 = (cb.gpuEndTime - cb.gpuStartTime) * 1000 } }
        cb.commit()
        cb.waitUntilCompleted()
        return out.withLock { $0 }
    }

    /// Iterations giving ~`target` ms GPU at level 0 (forced, no flashing), paced.
    static func calibrate(target: Double, output: SIMD2<Int>) throws -> Float {
        var lo: Float = 0, hi: Float = 8192
        for _ in 0..<10 {
            let mid = (lo + hi) / 2
            let h = try GPUHarness(internal: [1920, 1080], output: output)
            h.engine.controls.autoQuality = false
            h.engine.controls.forcedQuality = 0
            let p = try h.prepareAndShow(BurnScene())
            p.set(0, mid / 8192)
            var t: [Double] = []
            for i in 0..<40 { let g = frameGPU(h, i); if i >= 10 { t.append(g) }; Thread.sleep(forTimeInterval: max(0, 1.0 / 60 - g / 1000)) }
            t.sort()
            if t[t.count / 2] < target { lo = mid } else { hi = mid }
        }
        return (lo + hi) / 2
    }

    @Test(arguments: [false, true])
    func realOverload(flashing: Bool) throws {
        let output = SIMD2(1920, 1080)
        let targetMs = Double(ProcessInfo.processInfo.environment["VIS_BURN_MS"] ?? "") ?? 20
        let iters = try Self.calibrate(target: targetMs, output: output)
        let h = try GPUHarness(internal: [1920, 1080], output: output)
        h.engine.controls.autoQuality = true
        let p = try h.prepareAndShow(BurnScene())
        let onset = 120, end = 120 + 600, total = end + 360
        var over = 0, overAfterSettle = 0, firstDegrade: Int?, lastOver = -1
        var log: [String] = []
        var lastSig = ""
        var minGain: Float = 1
        var gpuAll: [Double] = []
        var next = CFAbsoluteTimeGetCurrent()
        for i in 0..<total {
            p.set(0, i >= onset && i < end ? iters / 8192 : 0)
            p.set(1, flashing && i >= onset - 60 && i < end && (i / 3) % 2 == 0 ? 1 : 0)
            let out = Mutex<Double>(0)
            guard let cb = h.queue.makeCommandBuffer() else { return }
            let info = h.engine.encodeFrame(commandBuffer: cb, output: h.output, presentationHostTime: h.hostTime(frame: i),
                                            refreshInterval: 1.0 / 60)
            cb.addCompletedHandler { cb in out.withLock { $0 = (cb.gpuEndTime - cb.gpuStartTime) * 1000 } }
            cb.commit()
            cb.waitUntilCompleted()
            let g = out.withLock { $0 }
            if i >= onset && i < end {
                gpuAll.append(g)
                if g > 1000.0 / 60 { over += 1; lastOver = i; if i >= onset + 60 { overAfterSettle += 1 } }
            }
            minGain = min(minGain, h.engine.limiterGain)
            let sig = "L\(h.engine.governorLevel) s\(info.step.resolutionScale) q\(info.step.sceneQuality) fx\(info.step.postFX ? 1 : 0) \(info.renderSize.x)x\(info.renderSize.y)\(info.scaleChangePending ? " pending" : "")"
            if sig != lastSig {
                log.append(String(format: "f%d %@ gpu %.1f", i, sig, g))
                lastSig = sig
                if firstDegrade == nil && i >= onset && h.engine.governorLevel > 0 { firstDegrade = i }
            }
            next += 1.0 / 60
            let now = CFAbsoluteTimeGetCurrent()
            if next > now { Thread.sleep(forTimeInterval: next - now) } else { next = now }
        }
        gpuAll.sort()
        print(String(format: "[gov-load] %@ | burn iters %.0f (≈%.0f ms at L0) | overload frames %d: GPU p50 %.2f p99 %.2f max %.2f ms | over 16.7 ms: %d (last at f%d, onset f%d; %d after onset+60) | first degrade f%d | deferrals %d | recovery frames %u | min gain %.3f | unapproved %u",
                     flashing ? "flashing 24% 10 Hz" : "no flashing", iters, targetMs, gpuAll.count,
                     gpuAll[gpuAll.count / 2], gpuAll[Int(Double(gpuAll.count) * 0.99)], gpuAll.last ?? 0,
                     over, lastOver, onset, overAfterSettle, firstDegrade ?? -1, h.engine.scaleDeferrals,
                     h.engine.limiterRecoverFrames, minGain, h.engine.limiterUnapproved))
        print("[gov-load] trajectory: " + log.joined(separator: " | "))
    }
}
