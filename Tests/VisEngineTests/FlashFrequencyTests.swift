import Foundation
import Testing
import Metal
import VisCore
@testable import VisEngine

/// Independent displayed-flash counter (CPU, per pixel over time — no same-frame assumption) with the exact
/// WCAG 2.x definition (`WCAG`, CLAUDE.md §1b): per pixel, opposing transitions of relative luminance
/// (ΔY ≥ 0.1, darker state < 0.8) and of saturated red (Δ max(0, R − G − B) ≥ 0.0625, either state
/// R / (R + G + B) ≥ 0.8), on the sRGB-decoded 8-bit output, against running extremes (no hold window: any
/// creeping swing counts). A frame's Y and red transitions of a pixel count as one.
/// (Replaces the pass-3 counter, whose docstring said its hold window was 0.2–0.3 s; the GPU's two buckets
/// actually held 0.2–0.4 s. Neither has a hold window any more.)
/// Result: the max, over every sliding 1 s window, of the fraction of pixels with ≥ 7 transitions in it
/// (more than 3 flashes). The engine counts over 1.1 s with lower thresholds, so it is stricter.
final class FlashCounter {
    let fps: Double
    /// A pixel is flagged with more than this many flashes (≥ 2 × overFlashes + 1 transitions) in a second.
    let overFlashes: Int
    private var frame = 0
    private var n = 0
    private var px: [WCAG.Pixel] = []
    private(set) var events: [[Int]] = []     // transition frames per pixel

    init(fps: Double, overFlashes: Int = 3) { self.fps = fps; self.overFlashes = overFlashes }

    func feed(linear: [SIMD3<Float>]) {
        if n == 0 {
            n = linear.count
            px = Array(repeating: WCAG.Pixel(), count: n)
            events = Array(repeating: [], count: n)
        }
        for k in 0..<n where px[k].step(linear[k]).transition { events[k].append(frame) }
        frame += 1
    }

    /// Max over sliding 1 s windows of the fraction of pixels with ≥ 7 transitions (> 3 flashes) in that window.
    var maxFractionOver3PerSecond: Float {
        guard n > 0, frame > 0 else { return 0 }
        let w = Int(fps.rounded())
        let need = 2 * overFlashes + 1
        var diff = [Int](repeating: 0, count: frame + 2)
        for e in events where e.count >= need {
            // Window starts s with ≥ 7 transitions in [s, s + w): s ∈ (e[j+6] − w, e[j]] — merged per pixel.
            var cur: (Int, Int)?
            for j in 0..<(e.count - need + 1) where e[j + need - 1] - e[j] < w {
                let lo = max(0, e[j + need - 1] - w + 1), hi = e[j]
                if let c = cur, lo <= c.1 + 1 { cur = (c.0, max(c.1, hi)) } else {
                    if let c = cur { diff[c.0] += 1; diff[c.1 + 1] -= 1 }
                    cur = (lo, hi)
                }
            }
            if let c = cur { diff[c.0] += 1; diff[c.1 + 1] -= 1 }
        }
        var best = 0, acc = 0
        for s in 0..<frame { acc += diff[s]; best = max(best, acc) }
        return Float(best) / Float(n)
    }
    /// Highest number of transitions of any pixel within any 1 s (7 = more than 3 flashes).
    var maxEventsPerSecond: Int {
        let w = Int(fps.rounded())
        var best = 0
        for e in events {
            var j = 0
            for i in 0..<e.count { while e[i] - e[j] >= w { j += 1 }; best = max(best, i - j + 1) }
        }
        return best
    }

    /// Feeds the harness's current output (BGRA8).
    func feed(_ h: GPUHarness) {
        let b = h.bytes()
        feed(linear: (0..<(b.count / 4)).map { WCAG.pixel(b, $0) })
    }
}

/// Draws a CPU-generated RGBA8 frame 1:1 (test only: the bitmap is uploaded before each frame).
final class BitmapScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    let name = "bitmap"
    var parameters: [SceneParameter] { [] }
    let texture: MTLTexture
    let size: SIMD2<Int>
    init(device: MTLDevice, size: SIMD2<Int>) throws {
        self.size = size
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: size.x, height: size.y, mipmapped: false)
        d.usage = [.shaderRead]
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { throw VisEngineError.allocation("bitmap") }
        texture = t
    }
    static let source = """
    fragment float4 bitmap_fragment(VisVertexOut in [[stage_in]], texture2d<float> t [[texture(1)]]) {
        return float4(t.read(uint2(in.position.xy)).rgb, 1.0);
    }
    """
    func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(source: Self.source, name: "bitmap")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "bitmap_fragment", pixelFormat: context.pixelFormat)
    }
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(cb, target: target) else { return }
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(texture, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
    /// rgb(x, y) in 0…1.
    func upload(_ rgb: (Int, Int) -> SIMD3<Float>) {
        var bytes = [UInt8](repeating: 255, count: size.x * size.y * 4)
        for y in 0..<size.y { for x in 0..<size.x {
            let c = rgb(x, y), i = (y * size.x + x) * 4
            bytes[i] = UInt8((min(max(c.x, 0), 1) * 255).rounded())
            bytes[i + 1] = UInt8((min(max(c.y, 0), 1) * 255).rounded())
            bytes[i + 2] = UInt8((min(max(c.z, 0), 1) * 255).rounded())
        } }
        texture.replace(region: MTLRegionMake2D(0, 0, size.x, size.y), mipmapLevel: 0, withBytes: bytes, bytesPerRow: size.x * 4)
    }
}

/// rt-review pass 3: staggered onsets, band-wise reversals, scrolling content and creeping crossings, judged
/// per pixel over time. Every scenario at 60 and 120 fps; `limited` must keep < 25 % of the pixels below
/// 4 flashes in any second, and the same scenario with the limiter bypassed must violate (counter sanity).
@Suite(.serialized) struct FlashFrequencyTests {
    typealias Frame = @Sendable (Int, Int, Int) -> SIMD3<Float>   // (frame, x, y) → rgb

    struct Result {
        var fraction: Float; var maxRate: Int; var dimmed: Int; var minGain: Float; var unapproved: UInt32 = 0; var areaFlashes: UInt32 = 0
        var recoverFrames: UInt32 = 0
    }

    /// `output`: output size (nil = the internal size: no upscale); `format`: output pixel format (BGRA8 order).
    static func run(_ size: SIMD2<Int>, output: SIMD2<Int>? = nil, format: MTLPixelFormat = .bgra8Unorm, fps: Double,
                    seconds: Double = 3, bypass: Bool = false, strobe: Bool = false,
                    overFlashes: Int = 3, _ frame: @escaping Frame) throws -> Result {
        let h = try GPUHarness(internal: size, output: output, format: format, bpm: 175)
        h.fps = fps
        h.engine.controls.limiterBypass = bypass
        h.engine.controls.strobeAllowed = strobe
        let scene = try BitmapScene(device: h.device, size: size)
        _ = try h.prepareAndShow(scene)
        let counter = FlashCounter(fps: fps, overFlashes: overFlashes)
        var dimmed = 0
        var minGain: Float = 1
        for i in 0..<Int(seconds * fps) {
            scene.upload { x, y in frame(i, x, y) }
            h.render()
            counter.feed(h)
            if h.engine.limiterGain < 0.9999 { dimmed += 1 }
            minGain = min(minGain, h.engine.limiterGain)
        }
        return Result(fraction: counter.maxFractionOver3PerSecond, maxRate: counter.maxEventsPerSecond, dimmed: dimmed, minGain: minGain,
                      unapproved: h.engine.limiterUnapproved, areaFlashes: h.engine.limiterAreaFlashes,
                      recoverFrames: h.engine.limiterRecoverFrames)
    }

    static func grey(_ v: Float) -> SIMD3<Float> { SIMD3(v, v, v) }

    /// The reviewer's scenarios (rtsim3).
    static let scenarios: [(String, SIMD2<Int>, Frame)] = [
        ("B 40% box, halves staggered 1 frame, 6-frame period", [120, 36], { i, x, _ in
            let k = i % 6
            if x < 24 { return grey([0, 1, 2].contains(k) ? 1 : 0) }
            if x < 48 { return grey([1, 2, 3].contains(k) ? 1 : 0) }
            return grey(0)
        }),
        ("A checker (4 px) reversed in 3 bands, one band per frame", [120, 36], { i, x, y in
            let band = x * 3 / 120
            let nrev = i >= band ? (i - band) / 3 + 1 : 0
            let on = ((x / 4 + y / 4) % 2 == 0) != (nrev % 2 == 1)
            return grey(on ? 1 : 0)
        }),
        ("bars 60 px moving 20 px/frame", [240, 24], { i, x, _ in grey(((x + 20 * i) / 60) % 2 == 0 ? 1 : 0) }),
        ("bars 60 px moving 10 px/frame", [240, 24], { i, x, _ in grey(((x + 10 * i) / 60) % 2 == 0 ? 1 : 0) }),
        ("creep 0/127/129/131/0/0", [48, 27], { i, _, _ in grey([0, 127, 129, 131, 0, 0][i % 6] / 255) }),
        ("creep 12-frame 0,127..137,0×5", [48, 27], { i, _, _ in
            grey(([0] + (0..<6).map { Float(127 + 2 * $0) } + [0, 0, 0, 0, 0])[i % 12] / 255)
        }),
        ("creep near white 0.5/203/205/207/0.5/0.5", [48, 27], { i, _, _ in
            grey([127.5, 203, 205, 207, 127.5, 127.5][i % 6] / 255)
        }),
        ("red-dominance creep R .2999/.3074/.3149/0/0/0", [48, 27], { i, _, _ in
            SIMD3([0.2999, 0.3074, 0.3149, 0, 0, 0][i % 6], 0, 0)
        }),
    ]

    @Test(arguments: [Double(60), Double(120)])
    func reviewerScenariosAreLimited(fps: Double) throws {
        for (name, size, frame) in Self.scenarios {
            let free = try Self.run(size, fps: fps, bypass: true, frame)
            let r = try Self.run(size, fps: fps, frame)
            print(String(format: "[flash3] %@ @%.0f: unlimited %.2f of pixels >3/s (max %d/s) → limited %.2f (max %d/s), dimmed %d frames, min gain %.3f",
                         name, fps, free.fraction, free.maxRate, r.fraction, r.maxRate, r.dimmed, r.minGain))
            #expect(free.fraction >= 0.25, "\(name) @\(fps): counter must see the unlimited violation (\(free.fraction))")
            #expect(r.fraction < 0.25, "\(name) @\(fps): \(r.fraction) of pixels flash ≥ 4×/s")
            #expect(r.unapproved == 0, "\(name) @\(fps): displayed rises the limiter had not approved")
        }
    }
}
