import Metal

/// Built-in test scene: kaleidoscopic geometry with polygon rings snapping on the beat. Exercises the
/// pipeline (quality levels, parameters, clock, audio). Not show content; visual-fx owns real scenes.
/// Template for visual-fx: compile in `prepare`, encode with `context.beginFullscreenPass`.
public final class PulseGeometryScene: VisualScene, @unchecked Sendable {
    // Written once in prepare (off-thread), then read-only on the render thread.
    private var pso: MTLRenderPipelineState?

    public init() {}
    public let name = "Pulse Geometry (test)"
    public let parameters: [SceneParameter] = [
        SceneParameter("speed", default: 0.5, range: 0.25...4, curve: .exponential),
        SceneParameter("segments", default: 0.5, range: 4...12, curve: .stepped(9)),
        SceneParameter("hue", default: 0, range: 0...1),
        SceneParameter("pulse", default: 0.8, range: 0...1.5),
    ]

    public func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(resource: "TestPattern.metal")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "vis_testpattern_fragment",
                                                     pixelFormat: context.pixelFormat)
    }

    public func encode(into commandBuffer: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(commandBuffer, target: target, label: name) else { return }
        enc.setRenderPipelineState(pso)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

/// Built-in post effect: kick-driven RGB split + scanlines. Exercises the post chain.
public final class RGBSplitEffect: PostEffect, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    public init() {}
    public let name = "RGB Split (test)"
    public let parameters: [SceneParameter] = [
        SceneParameter("amount", default: 0.3, range: 0...0.02),
        SceneParameter("scanlines", default: 0.3, range: 0...0.6),
    ]

    public func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(resource: "Engine.metal", mathMode: .safe)  // shares the engine's compiled library
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "vis_post_rgbsplit_fragment",
                                                     pixelFormat: context.pixelFormat)
    }

    public func encode(into commandBuffer: MTLCommandBuffer, source: MTLTexture, destination: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(commandBuffer, target: destination, label: name) else { return }
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(source, index: BindPoint.sourceTexture)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}
