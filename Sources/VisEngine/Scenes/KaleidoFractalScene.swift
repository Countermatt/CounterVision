import Foundation
import Metal
import VisCore

/// V6 — Psychedelic kaleidoscope / fractal. A kaleidoscopic IFS inside an N-way mirror. The acid line
/// warps the domain and bends the fold angle (the acidcore signature); colour cycles in steps on every
/// bar; the mirror snaps half a segment on each kick (eased over 0.12 beat); rotation is bar-level.
/// Shader: SceneKaleido.metal.
///
/// Flash safety (CLAUDE.md §1b, WCAG 2.x): luminance lives only in a slow coarse star (first two folds, no
/// warp / snap, rotation rate-capped per pixel); everything fast (filigree, acid warp, kick snap and hue jump,
/// kick/energy highlight) is equal-luminance hue within a ±0.05/−0.025 relative-luminance band, red-ratio
/// guarded. Never dimmed at any parameter setting at 150–260 BPM (SceneDimmingTests).
public final class KaleidoFractalScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    private var tracker = FXMusicTracker()
    // Render-thread state (plain values, no allocation): rate-limited kick snaps, rate-capped coarse rotation.
    private var kickSeen: UInt32 = 0
    private var snaps: UInt32 = 0
    private var snapBeat = -1000.0
    private var coarseRot = 0.0
    private var coarseInit = false
    private var lastBeat = 0.0
    /// Coarse-star segment periods per second a pixel may see from rotation (each period = one luminance
    /// up/down pair at most a few times: keeps the luminance layer well under 3 flashes/s).
    static let coarsePeriodsPerSecond = 0.35

    public init() {}
    public let name = "Kaleido Fractal"
    public let parameters: [SceneParameter] = [
        FXPalette.parameter(default: .ultraviolet),
        SceneParameter("segments", default: 0.33, range: 3...12, curve: .stepped(10)),
        SceneParameter("rotateSpeed", default: 0.5, range: 0.25...4, curve: .exponential),
        SceneParameter("zoom", default: 0.5, range: 0.5...2, curve: .exponential),
        SceneParameter("complexity", default: 0.5),
        SceneParameter("acidWarp", default: 0.6, range: 0...1.5),
        SceneParameter("colourCycle", default: 0.5),
        SceneParameter("kickPunch", default: 0.7),
        SceneParameter("brightness", default: 0.7, range: 0.3...1),
        SceneParameter("hue", default: 0),
    ]

    struct U: BitwiseCopyable { var a: SIMD4<Float>; var b: SIMD4<Float>; var c: SIMD4<Float> }

    public func prepare(_ context: ScenePrepareContext) throws {
        let lib = try FXShaders.library(context, "SceneKaleido.metal")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "kaleido_fragment", pixelFormat: context.pixelFormat)
    }

    public func encode(into commandBuffer: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(commandBuffer, target: target, label: name) else { return }
        let m = tracker.update(context)
        let beat = context.clock.beat
        let q = max(context.clock.quantum, 1)
        let speed = Double(context.p(2))
        let segs = Double(max(context.p(1), 2))
        let zoom = Double(context.p(3))
        let twoPi = 2 * Double.pi
        // one turn per 16 bars at speed 1 (big move, bar level)
        let rot = Float(twoPi * fxMod(beat * speed / (q * 16), 1))
        // colour: a step every bar, eased over the first 12 % of the bar
        let barPos = beat / q
        let barIdx = barPos.rounded(.down)
        let barEase = Double(1 - pow(1 - min(max(Float(barPos - barIdx) / 0.12, 0), 1), 3))
        let pal = fxMod(Double(context.p(9)) + Double(context.p(6)) * 0.25 * (fxMod(barIdx, 64) + barEase), 1)
        // kick snap: half a mirror segment + a quarter palette hue step per accepted kick (at most one per ¾ beat:
        // a detector firing every frame can't spin the filigree), eased over 0.12 beat
        if tracker.kickSnaps != kickSeen {
            kickSeen = tracker.kickSnaps
            if !(beat - snapBeat < 0.75 && beat >= snapBeat) { snaps &+= 1; snapBeat = beat }
        }
        let since = min(max(beat - snapBeat, 0), 64)
        let ease = snaps > 0 ? 1 - pow(1 - min(since / 0.12, 1), 3) : 0
        // wrapped at 55 440 = 2 × lcm(1…12): a whole number of turns for every integer segment count, so the
        // snap rotation uses the rounded count (no jump at the wrap, ~3.5 h of kicks at 260 BPM)
        let snapCount = snaps > 0 ? Double((snaps - 1) % 55_440) + ease : 0
        let snapSegs = max(segs.rounded(), 2)
        let kickPunch = context.p(7)
        let kickOn = Double(kickPunch > 0.05 ? 1 : 0)
        let snapRot = Float(fxMod(snapCount * (twoPi / snapSegs) * 0.5 * kickOn, twoPi))
        let kickHue = Float(fxMod(snapCount * 0.25 * kickOn, 1))
        // coarse rotation: the scene rotation, rate-capped so a pixel sees ≤ 0.35 segment periods per second
        // (zoom > 1 packs more of the star per pixel). Integrated (phase-continuous through tempo and
        // parameter changes); locked to the fine rotation while uncapped.
        let bpm = context.clock.bpm.isFinite ? max(context.clock.bpm, 0) : 0
        let omega = twoPi * speed / (q * 16) * bpm / 60                // rad/s of the fine rotation
        let omegaCap = Self.coarsePeriodsPerSecond * (twoPi / segs) / max(zoom, 1)
        let dBeat = beat - lastBeat
        let dt = (dBeat.isFinite && dBeat > 0 && bpm > 0) ? min(dBeat * 60 / bpm, 0.1) : 0   // s; jumps ignored
        if !coarseInit || !coarseRot.isFinite {
            coarseRot = Double(rot); coarseInit = true
        } else if omega <= omegaCap {
            // follow the fine rotation (shortest way); after a capped stretch (e.g. rotateSpeed lowered fast)
            // it catches up with the total coarse rate still ≤ omegaCap (the step includes the fine motion)
            let diff = fxMod(Double(rot) - coarseRot + .pi, twoPi) - .pi
            let lim = omegaCap * dt
            coarseRot = fxMod(coarseRot + min(max(diff, -lim), lim), twoPi)
        } else {
            coarseRot = fxMod(coarseRot + omegaCap * dt, twoPi)
        }
        lastBeat = beat
        let half = Float(twoPi) * m.phrase.w
        let iters: Float = context.quality >= 2 ? 8 : (context.quality == 1 ? 6 : 4)
        let foldAngle = 0.35 + 0.25 * Float(sin(twoPi * fxMod(beat / (q * 8), 1)))
        var u = U(a: SIMD4(rot, Float(pal), snapRot, half),
                  b: SIMD4(iters, foldAngle, context.p(5) * m.env.w, kickPunch),
                  c: SIMD4(Float(coarseRot), m.env.x * kickPunch, m.env2.z, kickHue))
        enc.setRenderPipelineState(pso)
        enc.setFXMusic(m)
        enc.setFragmentBytes(&u, length: MemoryLayout<U>.stride, index: 3)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}
