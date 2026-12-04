import Foundation
import Metal
import VisCore

/// V4 — Geometric tunnel / flythrough. Speed is locked to the beat grid (¼, ½, 1 or 2 rings per beat);
/// the tunnel rotates by half a side on every phrase (8 or 16 bars, eased over one bar) on top of a slow
/// roll (one turn / 32 bars). Kick pulses the near rings, snares light a few far panels, hats sparkle the
/// joints, the acid line twists the tunnel with depth. Shader: SceneTunnel.metal.
///
/// Flash safety (CLAUDE.md §1b and WCAG 2.x): rings pass each pixel `ringsPerBeat × BPM / 60` times a second
/// (up to 8.7/s at 2 rings/beat, 260 BPM). From 1.2 passes/s the travelling layer (rings, panels) fades to a
/// contrast below both flash definitions (fully at 1.8/s), so fast flythroughs render as dim soft streaks
/// under crisp, full-contrast side edges; the kick pulses the (thin) near edges. Panel sub-stripes and hat
/// sparkles are always low-contrast. Snare panel layouts re-roll at most every ½ beat.
public final class GeometricTunnelScene: VisualScene, @unchecked Sendable {
    /// Rings per beat for the `speed` index 0…3 (a switch, not a static array: no lazy init on the render thread).
    @inline(__always) public static func ringsPerBeat(_ index: Int) -> Double {
        switch index { case ..<1: 0.25; case 1: 0.5; case 2: 1; default: 2 }
    }

    private var pso: MTLRenderPipelineState?
    private var tracker = FXMusicTracker()
    // Snare panel re-roll, rate-limited in beats (render thread only; plain values, no allocation).
    private var snareSeen: UInt32 = 0
    private var snareSeed: UInt32 = 0
    private var snareBeat = -1000.0

    /// Fast-layer amount 0…1 for a ring pass rate (passes/s): 0 up to 1.2, 1 from 1.8 (smoothstep).
    @inline(__always) static func fastAmount(passesPerSecond r: Double) -> Float {
        guard r.isFinite else { return 1 }
        let x = min(max((r - 1.2) / 0.6, 0), 1)
        return Float(x * x * (3 - 2 * x))
    }

    public init() {}
    public let name = "Geometric Tunnel"
    public let parameters: [SceneParameter] = [
        FXPalette.parameter(default: .acidNeon),
        SceneParameter("sides", default: 0.6, range: 3...8, curve: .stepped(6)),
        SceneParameter("speed", default: 0.67, range: 0...3, curve: .stepped(4)),
        SceneParameter("phraseBars", default: 0, range: 8...16, curve: .stepped(2)),
        SceneParameter("lineWidth", default: 0.4, range: 0.3...1.5),
        SceneParameter("panels", default: 0.5),
        SceneParameter("acidTwist", default: 0.6),
        SceneParameter("kickPulse", default: 0.7),
        SceneParameter("fog", default: 0.5, range: 0.5...2, curve: .exponential),
        SceneParameter("hue", default: 0),
    ]

    struct U: BitwiseCopyable { var a: SIMD4<Float>; var b: SIMD4<Float>; var c: SIMD4<Float> }

    public func prepare(_ context: ScenePrepareContext) throws {
        let lib = try FXShaders.library(context, "SceneTunnel.metal")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "tunnel_fragment", pixelFormat: context.pixelFormat)
    }

    public func encode(into commandBuffer: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(commandBuffer, target: target, label: name) else { return }
        let m = tracker.update(context)
        let beat = context.clock.beat
        let q = max(context.clock.quantum, 1)
        let twoPi = 2 * Double.pi
        let sides = Double(max(context.p(1), 3))
        let speedIdx = fxIndex(context.p(2), 0, 3)
        let rpb = Self.ringsPerBeat(speedIdx)
        let travel = Float(fxMod(beat * rpb, 64))
        // Phrase rotation: half a side per phrase, eased over the phrase's first bar, + slow roll.
        let phraseBars = context.p(3) > 12 ? 16.0 : 8.0
        let barPos = beat / q
        let phraseIdx = (barPos / phraseBars).rounded(.down)
        let intoPhrase = barPos - phraseIdx * phraseBars
        let e = min(max(intoPhrase, 0), 1)
        let ease = e * e * (3 - 2 * e)
        let stepAngle = twoPi / sides * 0.5
        let rot = fxMod((fxMod(phraseIdx, 1024) + ease) * stepAngle + twoPi * fxMod(beat / (q * 32), 1), twoPi)
        // Snare: a new panel layout at most every ½ beat (a snare roll or a noisy detector can't re-roll the
        // far panels every frame); the hit envelope runs from the accepted re-roll.
        if tracker.snareSnaps != snareSeen {
            snareSeen = tracker.snareSnaps
            if !(beat - snareBeat < 0.5 && beat >= snareBeat) { snareSeed &+= 1; snareBeat = beat }
        }
        let sinceSnare = min(max(beat - snareBeat, 0), 64)
        let snareHit = snareSeed > 0 ? Float(exp(-6 * sinceSnare)) : 0
        let pal = fxMod(Double(context.p(9)) + fxMod(phraseIdx, 64) * 0.125, 1)
        let fast = Self.fastAmount(passesPerSecond: rpb * max(context.clock.bpm, 0) / 60)
        var u = U(a: SIMD4(Float(rot), travel, Float(snareSeed % 65_536), snareHit),
                  b: SIMD4(Float(pal), m.env.z, m.env.x * context.p(7), context.p(6) * m.env.w),
                  c: SIMD4(fast, 0, 0, 0))
        enc.setRenderPipelineState(pso)
        enc.setFXMusic(m)
        enc.setFragmentBytes(&u, length: MemoryLayout<U>.stride, index: 3)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}
