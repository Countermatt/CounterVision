import Foundation
import Testing
import Metal
import VisCore
@testable import VisEngine

/// Column scene with values above 1 (fp16 overshoot): over uv.x < `width`, odd columns (`col = floor(uv.x × cols)`)
/// show `value` (normalised param × 4, i.e. 0…4) in every channel; all else black.
final class OvershootColumnScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    let name = "overshoot-columns"
    let cols: Float, initial: Float
    init(cols: Float, value: Float) { self.cols = cols; initial = value }
    var parameters: [SceneParameter] {
        [SceneParameter("value", default: initial / 4, range: 0...4), SceneParameter("cols", default: cols / 4096, range: 0...4096)]
    }
    static let source = """
    fragment float4 overshoot_fragment(VisVertexOut in [[stage_in]], constant SceneParams& p [[buffer(1)]]) {
        uint col = uint(in.uv.x * vis_param(p, 1));
        return (col & 1u) == 1u ? float4(float3(vis_param(p, 0)), 1.0) : float4(0.0, 0.0, 0.0, 1.0);
    }
    """
    func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(source: Self.source, name: "overshoot")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "overshoot_fragment", pixelFormat: context.pixelFormat)
    }
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(cb, target: target) else { return }
        enc.setRenderPipelineState(pso)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

/// rt-review pass 5 B1: the upscale from the internal render rect to the output must not create WCAG transitions
/// the limiter never sees. Every case is judged with the independent `FlashCounter` on the OUTPUT readback
/// (exact WCAG thresholds), at an integer (64×36 → 128×72) and a non-integer (64×36 → 100×56) scale.
@Suite(.serialized) struct UpscaleFlashTests {
    typealias Frame = FlashFrequencyTests.Frame
    static let internalSize = SIMD2(64, 36)
    static let outputs: [SIMD2<Int>] = [[128, 72], [100, 56]]
    static func grey(_ v: Float) -> SIMD3<Float> { SIMD3(v, v, v) }

    /// The CPU mirror of the engine's nearest-texel upscale: output column `o` shows texel `((2o + 1)·rect) / (2·out)`.
    static func texel(_ o: Int, rect: Int, out: Int) -> Int { min((2 * o + 1) * rect / (2 * out), rect - 1) }
    /// Output pixels per texel column / row.
    static func footprint(rect: Int, out: Int) -> [Int] {
        var w = [Int](repeating: 0, count: rect)
        for o in 0..<out { w[texel(o, rect: rect, out: out)] += 1 }
        return w
    }

    /// Interleaved 1-texel column sets A and B (each 20 % of the screen, left 40 %), each flashing 0.5 ↔ 1 (sRGB;
    /// linear 0.21 ↔ 1) three times per 1.2 s cycle — A in the first half, B in the second — so no texel exceeds
    /// 3 flashes in any second and the full-field mean swing is 0.16 (< 0.25). A bilinear upscale blends A and B
    /// into every output pixel of the region (0.75 / 0.25 at 2×: the 0.25-weighted set still swings ΔY 0.13–0.26,
    /// in encoded or in linear-light blending) → 6 flashes/s on 40 % of the output although every texel has 3.
    @Test(arguments: outputs)
    func interleavedUnderBudgetColumnsDoNotAddUp(output: SIMD2<Int>) throws {
        let frame: Frame = { i, x, _ in
            guard x < 26 else { return .zero }
            let k = i % 72
            let local = x % 2 == 1 ? k : k - 36
            guard local >= 0, local < 30 else { return UpscaleFlashTests.grey(0.5) }
            return UpscaleFlashTests.grey((local / 5) % 2 == 0 ? 1 : 0.5)
        }
        let r = try FlashFrequencyTests.run(Self.internalSize, output: output, fps: 60, seconds: 3, frame)
        let native = try FlashFrequencyTests.run(Self.internalSize, fps: 60, seconds: 3, bypass: true, frame)
        print(String(format: "[upscale] interleaved A/B → %dx%d: native unlimited %.2f (max %d/s), output limited %.2f (max %d/s), dimmed %d, min gain %.3f",
                     output.x, output.y, native.fraction, native.maxRate, r.fraction, r.maxRate, r.dimmed, r.minGain))
        #expect(native.maxRate <= 6, "each texel stays within 3 flashes/s")
        #expect(r.fraction < 0.25, "\(output): \(r.fraction) of output pixels > 3 flashes/s")
        #expect(r.unapproved == 0)
    }

    /// (A) 1-texel columns: constant green 1.0 next to a texel flickering grey 0 ↔ 0.28 (ΔY 0.064, under the 0.09
    /// detection threshold) at 10 Hz. A bilinear blend 0.25 green / 0.75 grey swings ΔY ≈ 0.115 on the output.
    @Test(arguments: outputs)
    func caseA_subThresholdNextToBright(output: SIMD2<Int>) throws {
        let frame: Frame = { i, x, _ in
            x % 2 == 0 ? SIMD3(0, 1, 0) : UpscaleFlashTests.grey((i / 3) % 2 == 0 ? 0.28 : 0)
        }
        for bypass in [true, false] {
            let r = try FlashFrequencyTests.run(Self.internalSize, output: output, fps: 60, bypass: bypass, frame)
            print(String(format: "[upscale] (A) → %dx%d %@: output %.2f (max %d/s), dimmed %d, min gain %.3f",
                         output.x, output.y, bypass ? "unlimited" : "limited", r.fraction, r.maxRate, r.dimmed, r.minGain))
            #expect(r.fraction < 0.25, "\(output) bypass \(bypass): \(r.fraction)")
            #expect(r.maxRate == 0, "no output pixel makes a WCAG transition")
            #expect(r.unapproved == 0)
        }
    }

    /// (B) A texel flickering linear 0.81 ↔ 1.0 (exempt: darker state ≥ 0.8) next to black at 10 Hz. Bilinear
    /// weights 0.8–0.95 turn it into ΔY 0.11–0.16 with the darker state 0.49–0.72 (non-exempt) on the output.
    @Test(arguments: outputs)
    func caseB_brightExemptNextToBlack(output: SIMD2<Int>) throws {
        let hi: Float = 233 / 255          // linear 0.815: the 8-bit code just above the 0.81 detection limit
        let frame: Frame = { i, x, _ in
            x % 2 == 0 ? .zero : UpscaleFlashTests.grey((i / 3) % 2 == 0 ? 1 : hi)
        }
        for bypass in [true, false] {
            let r = try FlashFrequencyTests.run(Self.internalSize, output: output, fps: 60, bypass: bypass, frame)
            print(String(format: "[upscale] (B) → %dx%d %@: output %.2f (max %d/s), dimmed %d, min gain %.3f",
                         output.x, output.y, bypass ? "unlimited" : "limited", r.fraction, r.maxRate, r.dimmed, r.minGain))
            #expect(r.fraction < 0.25, "\(output) bypass \(bypass): \(r.fraction)")
            #expect(r.maxRate == 0, "exempt on the output too: every output pixel shows one texel")
            #expect(r.dimmed == 0, "exempt for the limiter (darker state ≥ 0.81)")
            #expect(r.unapproved == 0)
        }
    }

    /// (C) fp16 overshoot: layer 0 = odd columns at 1.0, layer 1 ADDITIVE = odd columns toggling 1 ↔ 3 at 10 Hz,
    /// so the composite is 2 ↔ 4 (measured as a constant 1). A bilinear neighbour weighted 0.25 swung ΔY 0.78.
    @Test(arguments: outputs)
    func caseC_additiveOvershoot(output: SIMD2<Int>) throws {
        for bypass in [true, false] {
            let h = try GPUHarness(internal: Self.internalSize, output: output, bpm: 175)
            h.engine.controls.limiterBypass = bypass
            _ = try h.prepareAndShow(OvershootColumnScene(cols: Float(Self.internalSize.x), value: 1), layer: 0)
            let top = try h.prepareAndShow(OvershootColumnScene(cols: Float(Self.internalSize.x), value: 1), layer: 1)
            h.engine.controls.setLayer(1, blend: .add)
            let counter = FlashCounter(fps: 60)
            var maxSeen: Float = 0
            for i in 0..<180 {
                top.set(0, ((i / 3) % 2 == 0 ? 3 : 1) / 4)
                h.render()
                counter.feed(h)
                maxSeen = max(maxSeen, h.meanY())
            }
            print(String(format: "[upscale] (C) additive 2↔4 → %dx%d %@: output %.2f (max %d/s), mean Y %.3f",
                         output.x, output.y, bypass ? "unlimited" : "limited", counter.maxFractionOver3PerSecond,
                         counter.maxEventsPerSecond, maxSeen))
            #expect(counter.maxEventsPerSecond == 0, "\(output) bypass \(bypass): saturated content can't flash")
            #expect(h.engine.limiterUnapproved == 0)
        }
    }

    /// Footprint weighting: at 64×36 → 100×56 texels cover 1 or 2 output columns / rows. Only texels with a 2×2
    /// footprint flash (10 Hz white), chosen so that they are < 25 % of the texels but ≥ 25 % of the output.
    /// Counting texels would let them all flash; the limiter counts output pixels.
    @Test func footprintWeightedArea() throws {
        let out = SIMD2(100, 56)
        let fx = Self.footprint(rect: Self.internalSize.x, out: out.x), fy = Self.footprint(rect: Self.internalSize.y, out: out.y)
        // Select 2×2 texels left to right until 22 % of the texels.
        var selected = Set<Int>()
        let limit = Int(0.22 * Float(Self.internalSize.x * Self.internalSize.y))
        outer: for x in 0..<Self.internalSize.x where fx[x] == 2 {
            for y in 0..<Self.internalSize.y where fy[y] == 2 {
                selected.insert(y * Self.internalSize.x + x)
                if selected.count >= limit { break outer }
            }
        }
        let outPixels = selected.reduce(0) { $0 + fx[$1 % Self.internalSize.x] * fy[$1 / Self.internalSize.x] }
        let texelFraction = Float(selected.count) / Float(Self.internalSize.x * Self.internalSize.y)
        let outFraction = Float(outPixels) / Float(out.x * out.y)
        let sel = selected
        let w = Self.internalSize.x
        let frame: Frame = { i, x, y in
            sel.contains(y * w + x) ? UpscaleFlashTests.grey((i / 3) % 2 == 0 ? 1 : 0) : .zero
        }
        let free = try FlashFrequencyTests.run(Self.internalSize, output: out, fps: 60, bypass: true, frame)
        let r = try FlashFrequencyTests.run(Self.internalSize, output: out, fps: 60, frame)
        print(String(format: "[upscale] footprint 64x36 → 100x56: texels %.3f, output %.3f; unlimited %.2f → limited %.2f (max %d/s), dimmed %d, min gain %.3f",
                     texelFraction, outFraction, free.fraction, r.fraction, r.maxRate, r.dimmed, r.minGain))
        #expect(texelFraction < 0.25 && outFraction >= 0.25)
        #expect(free.fraction >= 0.25)
        #expect(r.fraction < 0.25)
        #expect(r.unapproved == 0)
    }

    /// `_srgb` output: rendered values are linear light (linearContent path) and the hardware encodes on write.
    /// Full-field mid-contrast 10 Hz swing and the interleaved A/B case, judged on the displayed (encoded) bytes.
    @Test func srgbOutputIsLimited() throws {
        let swing: Frame = { i, _, _ in UpscaleFlashTests.grey((i / 3) % 2 == 0 ? 0.6 : 0.05) }
        let free = try FlashFrequencyTests.run(Self.internalSize, output: [100, 56], format: .bgra8Unorm_srgb, fps: 60, bypass: true, swing)
        let r = try FlashFrequencyTests.run(Self.internalSize, output: [100, 56], format: .bgra8Unorm_srgb, fps: 60, swing)
        print(String(format: "[upscale] srgb 0.05↔0.6 (linear) → 100x56: unlimited %.2f → limited %.2f (max %d/s), dimmed %d, min gain %.3f",
                     free.fraction, r.fraction, r.maxRate, r.dimmed, r.minGain))
        #expect(free.fraction >= 0.25)
        #expect(r.fraction < 0.25)
        #expect(r.maxRate <= 6)
        #expect(r.unapproved == 0)
        // (A) on the linearContent path: green 1.0 next to a linear 0 ↔ 0.064 flicker.
        let a: Frame = { i, x, _ in x % 2 == 0 ? SIMD3(0, 1, 0) : UpscaleFlashTests.grey((i / 3) % 2 == 0 ? 0.064 : 0) }
        let ra = try FlashFrequencyTests.run(Self.internalSize, output: [100, 56], format: .bgra8Unorm_srgb, fps: 60, a)
        print(String(format: "[upscale] srgb (A) → 100x56: output %.2f (max %d/s)", ra.fraction, ra.maxRate))
        #expect(ra.fraction < 0.25)
    }
}
