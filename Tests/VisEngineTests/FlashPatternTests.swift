import Foundation
import Testing
import Metal
import VisCore
import Synchronization
@testable import VisEngine

/// Spatial test pattern. Pixels in the pattern's "on" set show `on`, the rest `background` (grey).
/// mode 0: UV rect (a, b) – (c, d). mode 1: checkerboard of `a`-px cells shifted by `d` px, only where
/// uv.x < b; `c` = 1 inverts the checker phase. mode 2: squares centred on the 8×8 tile corners (interior corners only),
/// half-size (a, b) in UV.
final class PatternScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    let name = "pattern"
    let mode: Float, a: Float, b: Float, c: Float, d: Float
    init(mode: Float, _ a: Float, _ b: Float, _ c: Float = 0, _ d: Float = 0) {
        self.mode = mode; self.a = a; self.b = b; self.c = c; self.d = d
    }
    var parameters: [SceneParameter] {
        [SceneParameter("on", default: 0), SceneParameter("bg", default: 0), SceneParameter("mode", default: mode / 4),
         SceneParameter("a", default: a / 64, range: 0...64), SceneParameter("b", default: b), SceneParameter("c", default: c),
         SceneParameter("d", default: d / 64, range: 0...64)]   // mode 3: lines every `a` px
    }
    static let source = """
    inline bool pattern_on(float2 uv, float2 px, constant SceneParams& p) {
        float mode = vis_param(p, 2) * 4.0;
        float a = vis_param(p, 3), b = vis_param(p, 4), c = vis_param(p, 5), d = vis_param(p, 6);
        if (mode < 0.5) return uv.x >= a && uv.y >= b && uv.x < c && uv.y < d;
        if (mode > 2.5) return (uint(px.x + d) % uint(a)) == 0u;
        if (mode < 1.5) {
            if (uv.x >= b) return false;
            uint2 cell = uint2((px + d) / a);
            return ((cell.x + cell.y + uint(c + 0.5)) & 1u) == 0u;
        }
        float2 t = uv * 8.0;
        float2 k = round(t);
        if (any(k < 1.0) || any(k > 7.0)) return false;
        float2 dd = abs(t - k) / 8.0;
        return dd.x < a / 64.0 && dd.y < b;
    }
    fragment float4 pattern_fragment(VisVertexOut in [[stage_in]], constant SceneParams& p [[buffer(1)]]) {
        float v = pattern_on(in.uv, floor(in.position.xy), p) ? vis_param(p, 0) : vis_param(p, 1);
        return float4(v, v, v, 1.0);
    }
    """
    func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(source: Self.source, name: "pattern")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "pattern_fragment", pixelFormat: context.pixelFormat)
    }
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(cb, target: target) else { return }
        enc.setRenderPipelineState(pso)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    /// CPU twin of `pattern_on` at pixel centres (for the output mask).
    func isOn(x: Int, y: Int, w: Int, h: Int) -> Bool {
        let u = (Float(x) + 0.5) / Float(w), v = (Float(y) + 0.5) / Float(h)
        switch mode {
        case 3: return (x + Int(d)) % Int(a) == 0
        case 0: return u >= a && v >= b && u < c && v < d
        case 1:
            guard u < b else { return false }
            let cx = (x + Int(d)) / Int(a), cy = (y + Int(d)) / Int(a)
            return (cx + cy + Int(c.rounded())) % 2 == 0
        default:
            let tx = u * 8, ty = v * 8
            let kx = tx.rounded(), ky = ty.rounded()
            guard kx >= 1, kx <= 7, ky >= 1, ky <= 7 else { return false }
            return abs(tx - kx) / 8 < a / 64 && abs(ty - ky) / 8 < b
        }
    }
}

@Suite(.serialized) struct FlashPatternTests {
    static let size = SIMD2<Int>(512, 288)

    struct Run { var maskLuma: [Float]; var gains: [Float]; var flaggedOnFlash: Float; var areaFlashes: UInt32; var coverage: Float }

    /// The pattern switches between `bg` and `on` every `period / 2` frames (10 Hz at period 6, 60 fps) for 3 s.
    static func run(_ scene: PatternScene, on: Float, bg: Float, period: Int = 6, frames: Int = 180) throws -> Run {
        let h = try GPUHarness(internal: size, bpm: 175)
        let s = try h.prepareAndShow(scene)
        s.set(1, bg)
        let w = h.output.width, hh = h.output.height
        var mask: [Int] = []
        for y in 0..<hh { for x in 0..<w where scene.isOn(x: x, y: y, w: w, h: hh) { mask.append(y * w + x) } }
        var lumas: [Float] = [], gains: [Float] = []
        var flagged: Float = 0
        for i in 0..<frames {
            let lit = (i % period) < period / 2
            s.set(0, lit ? on : bg)
            h.render()
            gains.append(h.engine.limiterGain)
            if i == 0 { flagged = 0 }
            if lit && i % period == 0 && i > 0 { flagged = max(flagged, h.engine.limiterFlaggedArea) }
            let b = h.bytes()
            var sum: Float = 0
            for p in mask { sum += WCAG.Y(WCAG.pixel(b, p)) }      // relative luminance (linear)
            lumas.append(sum / Float(max(mask.count, 1)))
        }
        return Run(maskLuma: lumas, gains: gains, flaggedOnFlash: flagged, areaFlashes: h.engine.limiterAreaFlashes,
                   coverage: Float(mask.count) / Float(w * hh))
    }

    static func check(_ r: Run, _ label: String) {
        let flashes = EngineRenderTests.flashFrames(r.maskLuma)
        let worst = EngineRenderTests.maxPerSlidingSecond(flashes)
        print(String(format: "[flash] %@: coverage %.3f, max flagged area %.3f, flashes %d (worst %d/s), area flashes %u, min gain %.3f",
                     label, r.coverage, r.flaggedOnFlash, flashes.count, worst, r.areaFlashes, r.gains.min() ?? 1))
        #expect(worst <= 3, "\(label): flashes at \(flashes)")
        #expect(flashes.count >= 6, "\(label): 3/s must still pass: \(flashes)")
        #expect(r.areaFlashes > 0, "\(label): the area rule (not the full field) must be what limits this")
    }

    /// 45 % checkerboard (16 px cells, left 90 % of the screen) toggling at 10 Hz: every tile is only half
    /// lit, so a tile-mean detector sees a 0.5 rise (not > threshold); per-sample detection must catch it.
    @Test func checkerboard45PercentAt10Hz() throws {
        let scene = PatternScene(mode: 1, 16, 0.9)
        let r = try Self.run(scene, on: 1, bg: 0)
        #expect(abs(r.coverage - 0.45) < 0.01)
        #expect(r.flaggedOnFlash < 0.25, "pixels with ≥ 4 flashes in 1 s stay < 25 %: \(r.flaggedOnFlash)")
        Self.check(r, "checker 45%")
    }

    /// 30 % checkerboard of 16-px cells shifted by 1 px (no cell edge on the 2×2 sample grid) at 10 Hz:
    /// a block-mean detector counts only ~77 % of it (23 %, under the area fraction).
    @Test func checkerboardOffByOnePixel() throws {
        let scene = PatternScene(mode: 1, 16, 0.6, 0, 1)
        let r = try Self.run(scene, on: 1, bg: 0)
        #expect(abs(r.coverage - 0.30) < 0.01)
        #expect(r.flaggedOnFlash < 0.25, "pixels with ≥ 4 flashes in 1 s stay < 25 %: \(r.flaggedOnFlash)")
        Self.check(r, "checker 30% off by 1 px")
    }

    /// 49 squares centred on the interior tile corners, 26 % of the screen: each tile holds four quarter
    /// squares (≈ 34 % of the tile), so no tile mean rises by more than the threshold.
    @Test func squaresOnTileCorners() throws {
        let scene = PatternScene(mode: 2, 18.0 / 512 * 64, 11.0 / 288)   // 36×22 px squares
        let r = try Self.run(scene, on: 1, bg: 0)
        #expect(r.coverage > 0.255 && r.coverage < 0.28, "coverage \(r.coverage)")
        Self.check(r, "corner squares")
    }

    /// A 26 % square offset by half a tile (every tile it touches is partially covered), on black and on
    /// mid grey (0.5 → 1.0: caught by the near-white clause per sample).
    @Test(arguments: [Float(0), Float(0.5)])
    func halfTileOffset26Percent(background: Float) throws {
        let side = Float(0.26).squareRoot()
        let scene = PatternScene(mode: 0, 0.0625, 0.0625, 0.0625 + side, 0.0625 + side)
        let r = try Self.run(scene, on: 1, bg: background)
        #expect(abs(r.coverage - 0.26) < 0.01)
        Self.check(r, "half-tile offset 26% on \(background)")
    }

    /// Just under the area fraction (24 %) at 10 Hz: not a flash by the area rule, never dimmed.
    @Test func justUnderTheAreaFractionIsNotLimited() throws {
        let side = Float(0.24).squareRoot()
        let scene = PatternScene(mode: 0, 0.0625, 0.0625, 0.0625 + side, 0.0625 + side)
        let r = try Self.run(scene, on: 1, bg: 0)
        #expect((r.gains.min() ?? 0) > 0.9999, "min gain \(r.gains.min() ?? 0)")
        #expect(r.areaFlashes == 0)
    }

    /// Glitch scene, checker style, through the engine with typical audio: the limiter must not dim it
    /// beyond what its own flashes require. Same host-time sequence with and without the limiter.
    @Test func glitchCheckerStyleIsNotOverDimmed() throws {
        var maxFlagged: Float = 0
        func render(limited: Bool) throws -> (lumas: [Float], gains: [Float]) {
            var audio = AudioFeatures()
            audio.kick = 0.5; audio.low = 0.5; audio.snare = 0.3; audio.acid = 0.4; audio.silent = false; audio.rms = 0.5
            let h = try GPUHarness(internal: [640, 360], bpm: 175, audio: audio)
            // Kick on every beat, snare on 2 and 4 (envelopes from the frame counter), so the checker
            // density snaps and the glitch level jumps.
            let counter = FrameCounter()
            let base = audio
            let bpm = 175.0, ep = h.epoch
            h.engine.setInputs(FrameInputs(clock: { host, _ in
                var c = ClockState(); c.bpm = bpm; c.beat = max(0, HostTime.delta(host, ep)) * bpm / 60; return c
            }, audio: {
                let beat = Double(counter.next()) / 60 * bpm / 60
                let frac = beat - beat.rounded(.down)
                var a = base
                a.kick = Float(exp(-10 * frac))
                a.snare = Int(beat.rounded(.down)) % 2 == 1 ? Float(exp(-8 * frac)) : 0
                a.rms = 0.3 + 0.5 * a.kick
                return a
            }))
            h.engine.controls.limiterBypass = !limited
            let s = try h.prepareAndShow(GlitchScene())
            s.set("style", 0.5)                      // 0 stripes, 0.5 checker, 1 polygons (normalised)
            var lumas: [Float] = [], gains: [Float] = []
            for _ in 0..<240 {
                h.render()
                lumas.append(h.meanLuma())
                gains.append(h.engine.limiterGain)
                maxFlagged = max(maxFlagged, h.engine.limiterFlaggedArea)
            }
            return (lumas, gains)
        }
        let free = try render(limited: false)
        let lim = try render(limited: true)
        let ratio = zip(lim.lumas, free.lumas).map { $1 > 0.02 ? $0 / $1 : 1 }
        let meanRatio = ratio.reduce(0, +) / Float(ratio.count)
        let clamped = lim.gains.filter { $0 < 0.9999 }.count
        let freeFlashes = EngineRenderTests.flashFrames(free.lumas)
        print(String(format: "[flash] glitch checker (pulsed audio): mean out/in %.3f, min %.3f, clamped frames %d/240, unlimited flashes %d (worst %d/s), max flagged area %.3f",
                     meanRatio, ratio.min() ?? 1, clamped, freeFlashes.count, EngineRenderTests.maxPerSlidingSecond(freeFlashes), maxFlagged))
        #expect(meanRatio > 0.95, "mean output/input luma \(meanRatio)")
        #expect(clamped <= 24, "clamped on \(clamped) of 240 frames")
    }

    /// Approved content (CLAUDE.md §1b), spatial version: a slide cut on every beat at 250 BPM between two
    /// different mid-contrast images (inverted checkers, 0.25 / 0.65) passes unclamped.
    @Test func spatialSlideCutsEveryBeatAreNotLimited() throws {
        let h = try GPUHarness(internal: Self.size, bpm: 250)
        let a = try h.engine.prepare(PatternScene(mode: 1, 32, 1, 0))
        let b = try h.engine.prepare(PatternScene(mode: 1, 32, 1, 1))
        for p in [a, b] { p.set(0, 0.65); p.set(1, 0.25) }
        var clamped = 0, lastBeat = -1
        for i in 0..<240 {
            let beat = Int(h.beat(frame: i).rounded(.down))
            if beat != lastBeat {
                h.engine.schedule(beat % 2 == 0 ? a : b, layer: 0, transition: .immediateCut)
                lastBeat = beat
            }
            h.render()
            if h.engine.limiterGain < 0.9999 { clamped += 1 }
        }
        #expect(clamped == 0)
    }

    // MARK: measurements for the coordinator (print only; policy questions, not pass/fail)

    /// High-contrast slide cut on every beat at 250 BPM: inverted 32-px checkers 0.05 / 0.85 (half the
    /// screen rises by 0.8 at each cut). Tile means never change, the per-sample detector sees 50 %.
    @Test func measureHighContrastSpatialCuts() throws {
        let h = try GPUHarness(internal: Self.size, bpm: 250)
        let a = try h.engine.prepare(PatternScene(mode: 1, 32, 1, 0))
        let b = try h.engine.prepare(PatternScene(mode: 1, 32, 1, 1))
        for p in [a, b] { p.set(0, 0.85); p.set(1, 0.05) }
        var clamped = 0, lastBeat = -1
        var minGain: Float = 1
        for i in 0..<240 {
            let beat = Int(h.beat(frame: i).rounded(.down))
            if beat != lastBeat { h.engine.schedule(beat % 2 == 0 ? a : b, layer: 0, transition: .immediateCut); lastBeat = beat }
            h.render()
            if h.engine.limiterGain < 0.9999 { clamped += 1 }
            minGain = min(minGain, h.engine.limiterGain)
        }
        print(String(format: "[flash] MEASURE high-contrast cuts 250 BPM (checker 0.05/0.85): clamped %d/240 frames, area flashes %u, min gain %.3f",
                     clamped, h.engine.limiterAreaFlashes, minGain))
    }

    /// Thin geometric lines: 1-px bright lines every 5 px (20 % drawn) scrolling 2 px per frame. The block
    /// mean of a sample is at most 0.5 (never > threshold); the brightest-pixel metric dilates each line to
    /// its 2-px sample column.
    @Test func measureThinScrollingLines() throws {
        let h = try GPUHarness(internal: Self.size, bpm: 175)
        let s = try h.prepareAndShow(PatternScene(mode: 3, 5, 0))
        s.set(0, 1); s.set(1, 0)
        var clamped = 0
        var maxFlagged: Float = 0, minGain: Float = 1
        for i in 0..<180 {
            s.set(6, Float((2 * i) % 5) / 64)
            h.render()
            if h.engine.limiterGain < 0.9999 { clamped += 1 }
            maxFlagged = max(maxFlagged, h.engine.limiterFlaggedArea)
            minGain = min(minGain, h.engine.limiterGain)
        }
        print(String(format: "[flash] MEASURE thin lines 1px/5px scrolling 2px/frame (20%% drawn): max flagged area %.3f, clamped %d/180, area flashes %u, min gain %.3f",
                     maxFlagged, clamped, h.engine.limiterAreaFlashes, minGain))
    }

    /// Real slide cuts (fixture deck) on every beat at 250 BPM through the limiter.
    @Test func measureFixtureSlideCuts() throws {
        try MediaFixtures.ensure()
        let h = try GPUHarness(internal: [640, 360], bpm: 250)
        let media = try MediaEngine(device: h.device)
        let deck = try media.loadDeck(at: MediaFixtures.deck)
        let scene = SlideScene(media: media, deck: deck)
        let p = try h.prepareAndShow(scene)
        p.set(SlideScene.Param.cut.rawValue, MediaEngineTests.cutValue(.beat))
        var clamped = 0
        var maxFlagged: Float = 0
        for _ in 0..<480 {
            h.render()
            if h.engine.limiterGain < 0.9999 { clamped += 1 }
            maxFlagged = max(maxFlagged, h.engine.limiterFlaggedArea)
        }
        print(String(format: "[flash] MEASURE fixture slide cuts 250 BPM: cuts %llu, clamped %d/480, area flashes %u, max flagged area %.3f",
                     scene.stats.cuts, clamped, h.engine.limiterAreaFlashes, maxFlagged))
    }
}

final class FrameCounter: @unchecked Sendable {
    private let n = Atomic<Int>(0)
    func next() -> Int { n.add(1, ordering: .relaxed).oldValue }
}
