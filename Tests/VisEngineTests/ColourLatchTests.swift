import Foundation
import Testing
import Metal
import VisCore
@testable import VisEngine

/// Two-colour pattern: `phase` 0 shows colour A where the checker is "on" and B elsewhere; 1 swaps them.
/// mode 0 = full screen (A everywhere), 1 = checkerboard of `cell` px shifted by `offset` px over the left
/// `width` of the screen (outside: black).
final class ColourPatternScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    let name = "colour-pattern"
    let mode: Float, cell: Float, offset: Float, width: Float
    init(mode: Float, cell: Float = 8, offset: Float = 0, width: Float = 1) {
        self.mode = mode; self.cell = cell; self.offset = offset; self.width = width
    }
    var parameters: [SceneParameter] {
        [SceneParameter("aR", default: 1), SceneParameter("aG", default: 1), SceneParameter("aB", default: 1),
         SceneParameter("bR", default: 1), SceneParameter("bG", default: 0), SceneParameter("bB", default: 0),
         SceneParameter("phase", default: 0), SceneParameter("mode", default: mode),
         SceneParameter("cell", default: cell / 64, range: 0...64), SceneParameter("offset", default: offset / 64, range: 0...64),
         SceneParameter("width", default: width)]
    }
    static let source = """
    fragment float4 colour_pattern_fragment(VisVertexOut in [[stage_in]], constant SceneParams& p [[buffer(1)]]) {
        float3 a = float3(vis_param(p, 0), vis_param(p, 1), vis_param(p, 2));
        float3 b = float3(vis_param(p, 3), vis_param(p, 4), vis_param(p, 5));
        bool swap = vis_param(p, 6) > 0.5;
        bool on = true;
        if (vis_param(p, 7) > 0.5) {
            if (in.uv.x >= vis_param(p, 10)) return float4(0, 0, 0, 1);
            uint2 c = uint2((floor(in.position.xy) + vis_param(p, 9)) / max(vis_param(p, 8), 1.0));
            on = ((c.x + c.y) & 1u) == 0u;
        }
        float3 v = (on != swap) ? a : b;
        return float4(v, 1.0);
    }
    """
    func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(source: Self.source, name: "colour_pattern")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "colour_pattern_fragment", pixelFormat: context.pixelFormat)
    }
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(cb, target: target) else { return }
        enc.setRenderPipelineState(pso)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

/// rt-review 2 B1: the latch must not let colour alternations (whose flash condition never ends) through.
/// Displayed flashes are counted on the OUTPUT, per pixel, as WCAG opposing transitions of relative luminance
/// or saturated red (see `WCAG`); a frame is a transition frame when ≥ 25 % of the pixels make one.
@Suite(.serialized) struct ColourLatchTests {
    /// Renders `frames` frames calling `step(i)` before each; returns displayed TRANSITION frames: frames where
    /// ≥ 25 % of the pixels make a WCAG transition (relative luminance or saturated red, see `WCAG`). A flash
    /// is a pair: ≤ 3 flashes/s ⇔ ≤ 6 transitions in any second (a colour alternation like white↔red is a
    /// luminance rise and a red rise per cycle, so rises alone would count it twice).
    /// Also feeds a per-pixel-over-time `FlashCounter`: its fraction must stay < 25 %.
    nonisolated(unsafe) static var lastFraction: Float = 0   // suite is .serialized
    static func displayedFlashes(_ h: GPUHarness, frames: Int, _ step: (Int) -> Void) -> [Int] {
        var px: [WCAG.Pixel] = []
        var out: [Int] = []
        let counter = FlashCounter(fps: h.fps)
        defer { lastFraction = counter.maxFractionOver3PerSecond }
        for i in 0..<frames {
            step(i)
            h.render()
            counter.feed(h)
            let b = h.bytes()
            let n = b.count / 4
            if px.isEmpty { px = Array(repeating: WCAG.Pixel(), count: n) }
            var rising = 0
            for k in 0..<n where px[k].step(WCAG.pixel(b, k)).transition { rising += 1 }
            if i > 0, Float(rising) / Float(n) >= 0.25 { out.append(i) }
        }
        return out
    }

    static let colours: [(String, SIMD3<Float>, SIMD3<Float>)] = [
        ("white↔red", SIMD3(1, 1, 1), SIMD3(1, 0, 0)),
        ("yellow↔red", SIMD3(1, 1, 0), SIMD3(1, 0, 0)),
        ("white↔orange", SIMD3(1, 1, 1), SIMD3(1, 0.5, 0)),
    ]

    static func setColours(_ s: PreparedScene, _ a: SIMD3<Float>, _ b: SIMD3<Float>) {
        s.set(0, a.x); s.set(1, a.y); s.set(2, a.z); s.set(3, b.x); s.set(4, b.y); s.set(5, b.z)
    }

    @Test(arguments: [Double(60), Double(120)])
    func fullScreenColourStrobesAreCapped(fps: Double) throws {
        for (label, a, b) in Self.colours {
            for hz in [10.0, 15.0] {
                let h = try GPUHarness(internal: [128, 72], bpm: 175)
                h.fps = fps
                let s = try h.prepareAndShow(ColourPatternScene(mode: 0))
                Self.setColours(s, a, b)
                let half = max(1, Int((fps / hz / 2).rounded()))
                let f = Self.displayedFlashes(h, frames: Int(3 * fps)) { i in s.set(6, (i / half) % 2 == 0 ? 0 : 1) }
                let worst = EngineRenderTests.maxPerSlidingSecond(f, fps: Int(fps))
                print("[flash] colour strobe \(label) \(Int(hz)) Hz @\(Int(fps)) fps: displayed transitions \(f.count) (worst \(worst)/s)")
                #expect(worst <= 6, "\(label) \(hz) Hz @\(fps): \(f)")
                #expect(Self.lastFraction < 0.25, "\(label) \(hz) Hz @\(fps): per-pixel \(Self.lastFraction)")
                #expect(f.count >= 12, "\(label): ~3 flashes/s must still pass")
            }
        }
    }

    /// Counter sanity: with the limiter bypassed it must see the raw strobe (10 Hz → 20 transitions/s).
    @Test func counterSeesUnlimitedStrobes() throws {
        for (label, a, b) in Self.colours {
            let h = try GPUHarness(internal: [64, 36], bpm: 175)
            h.engine.controls.limiterBypass = true
            let s = try h.prepareAndShow(ColourPatternScene(mode: 0))
            Self.setColours(s, a, b)
            let f = Self.displayedFlashes(h, frames: 180) { i in s.set(6, (i / 3) % 2 == 0 ? 0 : 1) }
            let worst = EngineRenderTests.maxPerSlidingSecond(f)
            #expect(worst >= 18, "\(label): counter must see the unlimited strobe: \(worst)/s")
            #expect(Self.lastFraction >= 0.25, "\(label): per-pixel counter must see it too")
        }
    }

    /// White/red checkerboard, odd cell size and odd offset, phase-reversing at 10 Hz: area rule.
    @Test(arguments: [(Double(60), Float(0.6)), (Double(60), Float(1)), (Double(120), Float(0.6)), (Double(120), Float(1))])
    func whiteRedCheckerboardsAreCapped(fps: Double, width: Float) throws {
        for cell: Float in [5, 9] {
            let h = try GPUHarness(internal: [256, 144], bpm: 175)
            h.fps = fps
            let s = try h.prepareAndShow(ColourPatternScene(mode: 1, cell: cell, offset: 3, width: width))
            let half = Int((fps / 20).rounded())                 // 10 Hz reversal
            let f = Self.displayedFlashes(h, frames: Int(3 * fps)) { i in s.set(6, (i / half) % 2 == 0 ? 0 : 1) }
            let worst = EngineRenderTests.maxPerSlidingSecond(f, fps: Int(fps))
            print("[flash] white/red checker \(Int(cell)) px, width \(width) @\(Int(fps)) fps: displayed flashes \(f.count) (worst \(worst)/s), area flashes \(h.engine.limiterAreaFlashes)")
            #expect(worst <= 6, "cell \(cell) width \(width) @\(fps): \(f)")
            #expect(Self.lastFraction < 0.25, "cell \(cell) width \(width) @\(fps): per-pixel \(Self.lastFraction)")
        }
    }

    /// Black frame, then 0.62 ↔ 1.0 every frame for 0.2 s, then hold 0.62; three times a second.
    @Test(arguments: [Double(60), Double(120)])
    func blackThenNearWhiteBurstIsCapped(fps: Double) throws {
        let h = try GPUHarness(internal: [128, 72], bpm: 175)
        h.fps = fps
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(0, 0, 0, 1)))
        let period = Int(fps / 3), burst = Int(0.2 * fps)
        let f = Self.displayedFlashes(h, frames: Int(3 * fps)) { i in
            let k = i % period
            let v: Float = k == 0 ? 0 : (k <= burst ? (k % 2 == 1 ? 0.62 : 1.0) : 0.62)
            s.setGray(v)
        }
        let worst = EngineRenderTests.maxPerSlidingSecond(f, fps: Int(fps))
        print("[flash] black + 0.62/1.0 burst @\(Int(fps)) fps: displayed transitions \(f.count) (worst \(worst)/s)")
        #expect(worst <= 6, "\(f)")
        #expect(Self.lastFraction < 0.25, "per-pixel \(Self.lastFraction)")
    }
}
