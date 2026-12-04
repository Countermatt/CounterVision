import Foundation
import Metal
import VisCore

/// "Sacred Logo" (user request 2026-11-28) — the COUNTERMATT symbol redrawn as a glowing wireframe on black
/// (hexagram, seed-of-life ring, flower-of-life lattice and ray-tip circles removed at the user's request).
/// Shader: SceneSacredLogo.metal (one fullscreen pass, analytic distance fields; no textures).
///
/// Reactivity: kick env → logo brightening + a burst ring leaving the disk; acid → wider logo glow; phrase → aura and logo breath, hue. Silence: keeps moving on the free-running clock.
/// Flash safety: the logo outline is static (slow layer); everything that moves or pulses fast is composed as a WCAG
/// layer cap (≤ ΔY 0.07 / Δ(R − G − B) 0.04 above the slow layer), like Sacred Geometry.
public final class SacredLogoScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    private var tracker = FXMusicTracker()
    public init() {}
    public let name = "Sacred Logo"
    public let parameters: [SceneParameter] = [
        FXPalette.parameter(default: .ultraviolet),
        SceneParameter("kickSnap", default: 0.7),
        SceneParameter("glow", default: 0.6),
        SceneParameter("hue", default: 0),
        SceneParameter("logo size", default: 0.5, range: 0.2...0.42),   // disk radius, centred units (screen height = 2)
    ]

    struct U: BitwiseCopyable { var a: SIMD4<Float>; var b: SIMD4<Float> }

    public func prepare(_ context: ScenePrepareContext) throws {
        let lib = try FXShaders.library(context, "SceneSacredLogo.metal")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "sacred_logo_fragment", pixelFormat: context.pixelFormat)
    }

    public func encode(into commandBuffer: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(commandBuffer, target: target, label: name) else { return }
        let m = tracker.update(context)
        let twoPi = 2 * Double.pi
        let q = max(context.clock.quantum, 1)
        let beat = context.clock.beat
        let bars = beat / q
        // Slow breath (±1.5 % over 8 bars): sub-pixel motion per frame.
        let breath = 1 + 0.015 * sin(twoPi * Double(m.phrase.x))
        let kickEnv = m.env.x
        var u = U(a: SIMD4(0, 0, kickEnv, Float(breath)),
                  b: SIMD4(m.snap.y, Float(context.quality), m.env.w, Float(fxMod(bars / 64, 1))))
        enc.setRenderPipelineState(pso)
        enc.setFXMusic(m)
        enc.setFragmentBytes(&u, length: MemoryLayout<U>.stride, index: 3)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}
