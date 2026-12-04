import Foundation
import Testing
import Metal
import Synchronization
import VisCore
@testable import VisEngine

/// Grey level param 4 inside the UV rect (params 0–3: x0, y0, x1, y1), black outside.
final class RegionScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    let name = "region"
    let rect: SIMD4<Float>
    init(_ r: SIMD4<Float>) { rect = r }
    var parameters: [SceneParameter] {
        [SceneParameter("x0", default: rect.x), SceneParameter("y0", default: rect.y),
         SceneParameter("x1", default: rect.z), SceneParameter("y1", default: rect.w), SceneParameter("v", default: 0)]
    }
    static let source = """
    fragment float4 region_fragment(VisVertexOut in [[stage_in]], constant SceneParams& p [[buffer(1)]]) {
        bool inside = in.uv.x >= vis_param(p, 0) && in.uv.y >= vis_param(p, 1) && in.uv.x < vis_param(p, 2) && in.uv.y < vis_param(p, 3);
        float v = inside ? vis_param(p, 4) : 0.0;
        return float4(v, v, v, 1.0);
    }
    """
    func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(source: Self.source, name: "region")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "region_fragment", pixelFormat: context.pixelFormat)
    }
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(cb, target: target) else { return }
        enc.setRenderPipelineState(pso)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

/// Draws `FrameContext.inputLayer` (or clears to black when absent) and records continuity flags.
final class InputEchoScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    let name = "echo"
    var parameters: [SceneParameter] { [] }
    var skippedFlags: [Bool] = []
    static let source = """
    fragment float4 echo_fragment(VisVertexOut in [[stage_in]], texture2d<float> t [[texture(1)]],
                                  constant FrameUniforms& f [[buffer(0)]]) {
        return vis_sample_rect(t, in.uv, f.uvScale);
    }
    """
    func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(source: Self.source, name: "echo")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "echo_fragment", pixelFormat: context.pixelFormat)
    }
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        skippedFlags.append(context.previousFrameSkipped)
        guard let input = context.inputLayer else {
            context.beginFullscreenPass(cb, target: target, clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1))?.endEncoding()
            return
        }
        guard let pso, let enc = context.beginFullscreenPass(cb, target: target) else { return }
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(input.texture, index: 1)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

@Suite(.serialized) struct AreaFlashTests {
    /// Mean relative luminance (linear) of the output inside a UV rect (BGRA8 readback).
    static func regionLuma(_ h: GPUHarness, _ r: SIMD4<Float>) -> Float {
        let b = h.bytes()
        let w = h.output.width, hh = h.output.height
        let x0 = Int(r.x * Float(w)), x1 = Int(r.z * Float(w)), y0 = Int(r.y * Float(hh)), y1 = Int(r.w * Float(hh))
        var s: Float = 0, n = 0
        for y in y0..<y1 { for x in x0..<x1 { s += WCAG.Y(WCAG.pixel(b, y * w + x)); n += 1 } }
        return s / Float(max(n, 1))
    }

    /// White region for the first 3 frames of every beat at 260 BPM (4.3 flashes/s), 3 s.
    func run(_ rect: SIMD4<Float>, fps: Double = 60) throws -> (flashes: [Int], clamped: Int) {
        let h = try GPUHarness(internal: [512, 288], bpm: 260)
        h.fps = fps
        let s = try h.prepareAndShow(RegionScene(rect))
        var lumas: [Float] = []
        var clamped = 0
        for i in 0..<Int(3 * fps) {
            let beat = h.beat(frame: i)
            let framesIntoBeat = (beat - beat.rounded(.down)) * 60 / 260 * fps
            s.set(4, framesIntoBeat < 3 ? 1 : 0)
            h.render()
            if h.engine.limiterGain < 0.9999 { clamped += 1 }
            lumas.append(Self.regionLuma(h, rect))
        }
        return (EngineRenderTests.flashFrames(lumas), clamped)
    }

    @Test(arguments: [SIMD4<Float>(0, 0, 0.5, 1), SIMD4<Float>(0.5, 0.5, 1, 1)])   // half screen, one quadrant
    func partialScreenFlashesAreCapped(rect: SIMD4<Float>) throws {
        let r = try run(rect)
        let worst = EngineRenderTests.maxPerSlidingSecond(r.flashes)
        #expect(worst <= 3, "\(rect): flashes at \(r.flashes)")
        #expect(r.flashes.count >= 6, "\(rect): should still allow 3/s: \(r.flashes)")
        #expect(r.clamped > 0)
    }

    @Test func quadrantFlashesAreCappedAt120Hz() throws {
        let r = try run(SIMD4(0.5, 0.5, 1, 1), fps: 120)
        #expect(EngineRenderTests.maxPerSlidingSecond(r.flashes, fps: 120) <= 3, "flashes at \(r.flashes)")
    }

    @Test func twentyPercentAreaIsNotLimited() throws {
        let r = try run(SIMD4(0, 0, 0.4, 0.5))        // 20 % of the screen
        #expect(r.clamped == 0)
        #expect(r.flashes.count >= 12, "all 13 beats flash unlimited: \(r.flashes.count)")
    }
}

@Suite(.serialized) struct ContractRequestTests {
    @Test func includeResolverCompilesSharedCode() throws {
        guard let d = MTLCreateSystemDefaultDevice() else { return }
        let lib = try ShaderLibrary(device: d)
        let src = """
        #include "SceneCommon.metal"
        #include "SceneCommon.metal"
        fragment float4 inc_fragment(VisVertexOut in [[stage_in]], constant FXMusic& m [[buffer(2)]]) {
            return float4(m.phase.x, 0, 0, 1);
        }
        """
        let l = try lib.library(source: src, name: "inc")
        #expect(l.makeFunction(name: "inc_fragment") != nil)
        #expect(throws: (any Error).self) { try lib.library(source: "#include \"Missing.metal\"\n", name: "bad") }
    }

    @Test func nanParameterIsIgnored() {
        let p = PreparedScene(scene: DummyScene("x"), id: 1)
        let q = PreparedScene(scene: SolidColorScene(SIMD4(0.3, 0, 0, 1)), id: 2)
        q.set(0, .nan)
        #expect(q.value(0) == 0.3)
        q.set(0, .infinity)
        #expect(q.value(0) == 1)
        _ = p
    }

    @Test func layerInputAndContinuityFlags() throws {
        let h = try GPUHarness(internal: [32, 18])
        h.engine.controls.limiterBypass = true
        _ = try h.prepareAndShow(SolidColorScene(SIMD4(1, 0, 0, 1)), layer: 0)
        let echo = InputEchoScene()
        _ = try h.prepareAndShow(echo, layer: 1)
        h.render()
        #expect(h.pixel(16, 9).x < 0.01, "no input routed: layer 1 is black on top")
        h.engine.controls.setLayer(1, input: 0)
        h.render()
        #expect(h.pixel(16, 9).x > 0.99, "layer 1 echoes layer 0")
        h.engine.controls.freeze = true
        h.render()
        h.engine.controls.freeze = false
        h.render()
        #expect(echo.skippedFlags == [true, false, true], "first frame and after freeze: \(echo.skippedFlags)")
        h.engine.controls.setLayer(0, input: 0)          // self/forward routing is rejected
        #expect(h.engine.controls.layerInputSource(0) == nil)
    }

    @Test func previewMatchesTheOutput() throws {
        let h = try GPUHarness(internal: [640, 360])
        _ = try h.prepareAndShow(SolidColorScene(SIMD4(0.2, 0.6, 0.4, 1)))
        #expect(h.engine.preview?.acquireLatest() == nil)
        for _ in 0..<4 { h.render() }
        let pv = try #require(h.engine.preview)
        let f = try #require(pv.acquireLatest())
        #expect(f.frameIndex == 2)
        #expect(f.texture.width == 480 && f.texture.height == 270)
        var px = [UInt8](repeating: 0, count: 4)
        f.texture.getBytes(&px, bytesPerRow: 480 * 4, from: MTLRegionMake2D(240, 135, 1, 1), mipmapLevel: 0)
        let out = h.pixel(320, 180)
        #expect(abs(Float(px[2]) / 255 - out.x) < 0.01 && abs(Float(px[1]) / 255 - out.y) < 0.01)
        // The acquired slot is never the one written next, even after newer frames are published.
        for _ in 0..<6 {
            if let n = pv.nextFreeSlot() { #expect(pv.textures[n] !== f.texture) }
            h.render()
        }
        if let n = pv.nextFreeSlot() { #expect(pv.textures[n] !== f.texture) }
    }
}
