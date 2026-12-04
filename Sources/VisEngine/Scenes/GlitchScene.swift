import Foundation
import Metal
import VisCore

/// V12 — Glitch scene. An op-art source (stripes / bulging checker / concentric polygons, picked by
/// `style`, scrolling half-time, density snapping on kicks) torn up by slice displacement, a real
/// per-column span pixel sort and block datamosh smear of the previous frame. The glitch level jumps on
/// every snare (new random layout per snare), builds with fills (snare/hat density) and falls back to
/// `calm` between hits. Acid adds a wavy shear. Shaders: SceneGlitch.metal.
///
/// Owns two textures (base, history) at the max render size, allocated in `prepare`. History is only
/// used when the previous frame was rendered by this scene at the same render size.
///
/// Flash safety (CLAUDE.md §1b): the output is capped below the limiter's thresholds in the shader (see
/// SceneGlitch.metal), and snare re-layouts (≥ ¼ beat apart) and kick density snaps (≥ ½ beat apart) are
/// rate-limited in beats so a roll or a noisy detector can't re-randomise the frame every frame.
public final class GlitchScene: VisualScene, @unchecked Sendable {
    private var basePSO: MTLRenderPipelineState?
    private var glitchPSO: [MTLRenderPipelineState] = []   // per quality 0/1/2 (sort K = 6/10/14)
    private var baseTex: MTLTexture?
    private var history: MTLTexture?
    private var tracker = FXMusicTracker()
    private var lastFrame: UInt64 = .max
    private var lastSize = SIMD2<Int>(0, 0)
    // Rate-limited snaps (render thread only; plain values, no allocation).
    private var snareSeen: UInt32 = 0, layout: UInt32 = 0, layoutBeat = -1000.0
    private var kickSeen: UInt32 = 0, kickStep: UInt32 = 0, kickBeat = -1000.0

    /// Accepts an onset-counter change as a snap only if ≥ `minBeats` since the last accepted one (or the beat
    /// went backwards, e.g. a Link re-join).
    @inline(__always) private static func rateLimited(_ count: UInt32, seen: inout UInt32, value: inout UInt32,
                                                      last: inout Double, beat: Double, minBeats: Double) {
        guard count != seen else { return }
        seen = count
        if beat - last >= minBeats || beat < last { value &+= 1; last = beat }
    }

    public init() {}
    public let name = "Glitch"
    public let parameters: [SceneParameter] = [
        FXPalette.parameter(default: .acidNeon),
        SceneParameter("style", default: 0, range: 0...2, curve: .stepped(3)),
        SceneParameter("glitch", default: 0.7),
        SceneParameter("slice", default: 0.6),
        SceneParameter("sort", default: 0.7),
        SceneParameter("mosh", default: 0.5),
        SceneParameter("blockSize", default: 0.4, range: 16...96, curve: .stepped(6)),
        SceneParameter("calm", default: 0.25, range: 0...0.3),
        SceneParameter("acidWarp", default: 0.5),
        SceneParameter("hue", default: 0),
    ]

    struct U: BitwiseCopyable { var a: SIMD4<Float>; var b: SIMD4<Float>; var c: SIMD4<Float> }

    public func prepare(_ context: ScenePrepareContext) throws {
        let lib = try FXShaders.library(context, "SceneGlitch.metal")
        basePSO = try context.shaders.fullscreenPipeline(library: lib, fragment: "glitch_base_fragment", pixelFormat: context.pixelFormat)
        glitchPSO = try (0...2).map {
            try context.shaders.fullscreenPipeline(library: lib, fragment: "glitch_fragment_q\($0)", pixelFormat: context.pixelFormat)
        }
        baseTex = try FXShaders.texture(context, label: "glitch base")
        history = try FXShaders.texture(context, label: "glitch history")
    }

    public func encode(into commandBuffer: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let basePSO, glitchPSO.count == 3, let baseTex, let history else { return }
        let m = tracker.update(context)
        let beat = context.clock.beat
        let q = max(context.clock.quantum, 1)

        // Glitch level: calm baseline, snare hit (decays over ~0.5 beat), fill build-up.
        let snareHit = exp(-5 * m.snap.w) * (tracker.snareSnaps > 0 ? 1 : 0)
        let level = max(context.p(7), max(snareHit * min(1, m.env.y + 0.6), m.env2.y * 0.85))
        let g = min(max(level * context.p(2), 0), 1)
        Self.rateLimited(tracker.snareSnaps, seen: &snareSeen, value: &layout, last: &layoutBeat, beat: beat, minBeats: 0.25)
        Self.rateLimited(tracker.kickSnaps, seen: &kickSeen, value: &kickStep, last: &kickBeat, beat: beat, minBeats: 0.5)
        let snares = layout
        let beatIdx = UInt32(fxIndex(m.phase.w, 0, 255, round: false))
        let K: Float = context.quality >= 2 ? 14 : (context.quality == 1 ? 10 : 6)
        let valid: Float = (lastFrame != .max && context.frameIndex == lastFrame &+ 1 && context.renderSize == lastSize) ? 1 : 0
        let style = Float(fxIndex(context.p(1), 0, 2))
        let scroll = Float(fxMod(beat / 2, 64))                       // half-time scroll
        let snapStep = Float(kickStep % 3)
        let angle = Float(2 * Double.pi * fxMod(beat / (q * 16), 1)) * 0.25 + 0.6
        let sides = Float(3 + fxIndex(m.phase.z, 0, 63, round: false) / 2 % 4)                 // polygon changes every 2 bars
        var u = U(a: SIMD4(g, Float((snares &* 7 &+ 1) % 65_536), Float((beatIdx &* 13 &+ snares) % 65_536), Float(snares % 65_536)),
                  b: SIMD4(K, Float(2 * Double.pi * fxMod(beat / (q * 4), 1)), valid, style),
                  c: SIMD4(scroll, snapStep, angle, sides))
        lastFrame = context.frameIndex
        lastSize = context.renderSize

        if let enc = context.beginFullscreenPass(commandBuffer, target: baseTex, label: "glitch base") {
            enc.setRenderPipelineState(basePSO)
            enc.setFXMusic(m)
            enc.setFragmentBytes(&u, length: MemoryLayout<U>.stride, index: 3)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }
        guard let enc = context.beginFullscreenPass(commandBuffer, target: target, label: name) else { return }
        enc.setRenderPipelineState(glitchPSO[min(max(context.quality, 0), 2)])
        enc.setFXMusic(m)
        enc.setFragmentBytes(&u, length: MemoryLayout<U>.stride, index: 3)
        enc.setFragmentTexture(baseTex, index: 1)
        enc.setFragmentTexture(history, index: 2)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        guard let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        let w = min(context.renderSize.x, target.width, history.width)
        let h = min(context.renderSize.y, target.height, history.height)
        blit.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: history, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
    }
}
