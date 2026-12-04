import Foundation
import Metal
import VisCore
@testable import VisEngine

/// Offscreen test harness: one engine, one queue, frames rendered synchronously (tests only —
/// `waitUntilCompleted` is never used in the engine itself).
final class GPUHarness: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let engine: RenderEngine
    let output: MTLTexture
    let epoch: UInt64 = 10_000_000_000
    let bpm: Double
    var frame = 0
    var fps: Double = 60

    init(internal internalSize: SIMD2<Int> = [1920, 1080], output size: SIMD2<Int>? = nil,
         format: MTLPixelFormat = .bgra8Unorm, bpm: Double = 175, audio: AudioFeatures = AudioFeatures(),
         configure: ((inout EngineConfiguration) -> Void)? = nil,
         clock: (@Sendable (UInt64, AudioFeatures) -> ClockState)? = nil) throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw VisEngineError.noDevice }
        device = d
        queue = q
        self.bpm = bpm
        var cfg = EngineConfiguration()
        cfg.maxInternalSize = internalSize
        cfg.epochHostTime = epoch
        if !RenderEngine.audienceOutputFormats.contains(format) {
            // rt-review 6 minor 5: limiter tests on `_srgb` / half-float outputs (not allowed for the audience).
            cfg.allowNonAudienceOutputFormats = true
            cfg.outputPixelFormats.append(format)
        }
        configure?(&cfg)
        let ep = epoch
        let inputs = FrameInputs(clock: clock ?? { host, _ in
            var c = ClockState()
            c.bpm = bpm
            c.beat = max(0, HostTime.delta(host, ep)) * bpm / 60
            return c
        }, audio: { audio })
        engine = try RenderEngine(device: d, configuration: cfg, inputs: inputs)
        let os = size ?? internalSize
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: os.x, height: os.y, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .shared
        guard let t = d.makeTexture(descriptor: td) else { throw VisEngineError.allocation("test output") }
        output = t
    }

    func hostTime(frame f: Int) -> UInt64 { epoch + HostTime.host(seconds: Double(f) / fps) }
    func beat(frame f: Int) -> Double { Double(f) / fps * bpm / 60 }

    /// Renders the next frame and waits for it.
    @discardableResult
    func render() -> FrameInfo {
        guard let cb = queue.makeCommandBuffer() else { fatalError("no command buffer") }
        let info = engine.encodeFrame(commandBuffer: cb, output: output, presentationHostTime: hostTime(frame: frame),
                                      refreshInterval: 1 / fps)
        cb.commit()
        cb.waitUntilCompleted()
        frame += 1
        return info
    }

    func bytes() -> [UInt8] {
        var b = [UInt8](repeating: 0, count: output.width * output.height * 4)
        output.getBytes(&b, bytesPerRow: output.width * 4, from: MTLRegionMake2D(0, 0, output.width, output.height), mipmapLevel: 0)
        return b
    }

    /// BGRA8 pixel as RGB floats.
    func pixel(_ x: Int, _ y: Int, _ b: [UInt8]? = nil) -> SIMD3<Float> {
        let data = b ?? bytes()
        let i = (y * output.width + x) * 4
        return SIMD3(Float(data[i + 2]), Float(data[i + 1]), Float(data[i])) / 255
    }

    /// Mean Rec.709 luma of a BGRA8 output.
    func meanLuma() -> Float {
        let b = bytes()
        var s = 0.0
        for i in stride(from: 0, to: b.count, by: 4) {
            s += 0.0722 * Double(b[i]) + 0.7152 * Double(b[i + 1]) + 0.2126 * Double(b[i + 2])
        }
        return Float(s / Double(b.count / 4) / 255)
    }

    /// Mean red dominance max(0, R − max(G, B)) of a BGRA8 output.
    func meanRedDominance() -> Float {
        let b = bytes()
        var s = 0.0
        for i in stride(from: 0, to: b.count, by: 4) {
            s += Double(max(0, Int(b[i + 2]) - max(Int(b[i + 1]), Int(b[i]))))
        }
        return Float(s / Double(b.count / 4) / 255)
    }

    /// All RGBA16F output pixels.
    func halfPixels() -> [SIMD4<Float>] {
        var h = [Float16](repeating: 0, count: output.width * output.height * 4)
        output.getBytes(&h, bytesPerRow: output.width * 8, from: MTLRegionMake2D(0, 0, output.width, output.height), mipmapLevel: 0)
        return stride(from: 0, to: h.count, by: 4).map { SIMD4(Float(h[$0]), Float(h[$0 + 1]), Float(h[$0 + 2]), Float(h[$0 + 3])) }
    }

    /// RGBA16F output pixel.
    func pixelHalf(_ x: Int, _ y: Int) -> SIMD4<Float> {
        var h = [Float16](repeating: 0, count: 4)
        output.getBytes(&h, bytesPerRow: output.width * 8, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return SIMD4(Float(h[0]), Float(h[1]), Float(h[2]), Float(h[3]))
    }

    func prepareAndShow(_ scene: any VisualScene, layer: Int = 0) throws -> PreparedScene {
        let p = try engine.prepare(scene)
        engine.schedule(p, layer: layer, transition: .immediateCut)
        return p
    }
}

/// Test scene: flat colour from params (r, g, b, a), drawn with a fullscreen pass (respects the render rect).
final class SolidColorScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    let name: String
    let initial: SIMD4<Float>
    init(_ name: String, _ c: SIMD4<Float>) { self.name = name; initial = c }
    convenience init(_ c: SIMD4<Float>) { self.init("solid", c) }
    var parameters: [SceneParameter] {
        [SceneParameter("r", default: initial.x), SceneParameter("g", default: initial.y),
         SceneParameter("b", default: initial.z), SceneParameter("a", default: initial.w)]
    }
    static let source = """
    fragment float4 solid_fragment(VisVertexOut in [[stage_in]], constant SceneParams& p [[buffer(1)]]) {
        float a = vis_param(p, 3);
        return float4(float3(vis_param(p, 0), vis_param(p, 1), vis_param(p, 2)) * a, a);
    }
    """
    func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(source: Self.source, name: "solid")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "solid_fragment", pixelFormat: context.pixelFormat)
    }
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(cb, target: target) else { return }
        enc.setRenderPipelineState(pso)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

extension PreparedScene {
    func setColor(_ c: SIMD4<Float>) { set(0, c.x); set(1, c.y); set(2, c.z); set(3, c.w) }
    func setGray(_ v: Float) { setColor(SIMD4(v, v, v, 1)) }
}
