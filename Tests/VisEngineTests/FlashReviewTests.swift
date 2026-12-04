import Foundation
import Testing
import Metal
import Synchronization
import VisCore
@testable import VisEngine

/// rt-review of 40c833f: B1 (phase-reversal patterns off the 2×2 grid) and M1 (slow swings that a decaying
/// per-sample window missed). Measured on the OUTPUT, independent of the limiter's own bookkeeping.
@Suite(.serialized) struct FlashReviewTests {
    /// Output relative luminance (linear) per pixel (BGRA8).
    static func lumas(_ h: GPUHarness) -> [Float] {
        let b = h.bytes()
        return (0..<(b.count / 4)).map { WCAG.Y(WCAG.pixel(b, $0)) }
    }

    // MARK: B1

    /// Checkerboard of `cell`-px cells shifted 1 px off the even grid, reversing phase every 3 frames (10 Hz:
    /// every covered pixel flashes 5×/s) over `width` of the screen. Judged per pixel over time (pass-3
    /// design): < 25 % of the pixels may flash ≥ 4× in any second.
    @Test(arguments: [(4, Float(0.6)), (8, Float(0.6)), (16, Float(0.6)), (4, Float(1)), (8, Float(1)), (16, Float(1))])
    func phaseReversalCheckerboardsAreCapped(cell: Int, width: Float) throws {
        let h = try GPUHarness(internal: [128, 72], bpm: 175)
        let s = try h.prepareAndShow(PatternScene(mode: 1, Float(cell), width, 0, 1))
        s.set(0, 1); s.set(1, 0)
        let counter = FlashCounter(fps: 60)
        for i in 0..<180 {
            s.set(5, (i / 3) % 2 == 0 ? 0 : 1)          // phase reversal every 3 frames
            h.render()
            counter.feed(h)
        }
        print(String(format: "[flash] B1 phase reversal %2d px cells, width %.1f: pixels flashing ≥4×/s %.3f (max %d/s), area-dimmed frames %u",
                     cell, width, counter.maxFractionOver3PerSecond, counter.maxEventsPerSecond, h.engine.limiterAreaFlashes))
        #expect(counter.maxFractionOver3PerSecond < 0.25)
        #expect(h.engine.limiterAreaFlashes > 0)
    }

    // MARK: M1

    enum Wave: String, CaseIterable { case sine, triangle }

    /// A region swinging 0 ↔ 0.79 (sine / triangle) at 3–8 Hz: region = 30 % of the screen (area rule) or a
    /// 60 % solid shape (mean 0.47: below the full-field threshold, so only the area rule can catch it).
    static func swing(_ wave: Wave, hz: Double, area: Float, fps: Double) throws -> (onsets: [Int], worst: Int, minGain: Float) {
        let h = try GPUHarness(internal: [256, 144], bpm: 175)
        h.fps = fps
        let side = area.squareRoot()
        let scene = PatternScene(mode: 0, 0.0625, 0.0625, 0.0625 + side, 0.0625 + side)
        let s = try h.prepareAndShow(scene)
        let w = h.output.width, hh = h.output.height
        var mask: [Int] = []
        for y in 0..<hh { for x in 0..<w where scene.isOn(x: x, y: y, w: w, h: hh) { mask.append(y * w + x) } }
        var series: [Float] = []
        var minGain: Float = 1
        for i in 0..<Int(4 * fps) {
            let ph = (Double(i) / fps * hz).truncatingRemainder(dividingBy: 1)
            let u = wave == .sine ? 0.5 - 0.5 * cos(2 * Double.pi * ph) : (ph < 0.5 ? 2 * ph : 2 - 2 * ph)
            s.set(0, Float(0.79 * u))
            h.render()
            minGain = min(minGain, h.engine.limiterGain)
            let l = Self.lumas(h)
            series.append(mask.reduce(Float(0)) { $0 + l[$1] } / Float(max(mask.count, 1)))
        }
        let on = EngineRenderTests.flashFrames(series)     // WCAG rises of the region's relative luminance
        return (on, EngineRenderTests.maxPerSlidingSecond(on, fps: Int(fps)), minGain)
    }

    @Test(arguments: [(Double(60), Float(0.3)), (Double(60), Float(0.6)), (Double(120), Float(0.3)), (Double(120), Float(0.6))])
    func slowSwingsAreCapped(fps: Double, area: Float) throws {
        for wave in Wave.allCases {
            for hz in [3.0, 4.0, 6.0, 8.0] {
                let r = try Self.swing(wave, hz: hz, area: area, fps: fps)
                print(String(format: "[flash] M1 %@ %.0f Hz, area %.0f%%, %.0f fps: flashes %d (worst %d/s), min gain %.3f",
                             wave.rawValue, hz, area * 100, fps, r.onsets.count, r.worst, r.minGain))
                #expect(r.worst <= 3, "\(wave) \(hz) Hz area \(area) @\(fps): onsets \(r.onsets)")
            }
        }
    }

    // MARK: minor 2

    /// A render-rect change (dynamic resolution) in the middle of a full-screen strobe: the per-pixel
    /// references restart, but the full-field cap state is kept, so the reset frame never lets extra
    /// flashes through.
    @Test func renderRectChangeKeepsTheCap() throws {
        let h = try GPUHarness(internal: [256, 144], bpm: 175)
        h.engine.controls.autoQuality = false
        h.engine.testImmediateScale.store(true, ordering: .relaxed)   // exercise the merge, not the deferral
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(0, 0, 0, 1)))
        var lumas: [Float] = []
        for i in 0..<180 {
            if i % 20 == 10 { h.engine.controls.forcedQuality = (i / 20) % 2 == 0 ? 4 : 0 }   // rect changes
            s.setGray(i % 2 == 0 ? 0 : 1)
            h.render()
            lumas.append(h.meanY())
        }
        let flashes = EngineRenderTests.flashFrames(lumas)
        #expect(EngineRenderTests.maxPerSlidingSecond(flashes) <= 3, "flashes at \(flashes)")
    }

    /// Same with an AREA pattern (30 % phase-reversal checkerboard, which only the per-pixel rule catches):
    /// the per-pixel references follow the rect change (scaled), so no reset hands out free flashes.
    @Test func renderRectChangeKeepsTheAreaRule() throws {
        let h = try GPUHarness(internal: [128, 72], bpm: 175)
        h.engine.controls.autoQuality = false
        h.engine.testImmediateScale.store(true, ordering: .relaxed)   // exercise the merge, not the deferral
        let s = try h.prepareAndShow(PatternScene(mode: 1, 8, 0.6, 0, 1))
        s.set(0, 1); s.set(1, 0)
        let counter = FlashCounter(fps: 60)
        for i in 0..<240 {
            if i % 7 == 3 { h.engine.controls.forcedQuality = (i / 7) % 2 == 0 ? 4 : 0 }   // frequent rect changes
            s.set(5, (i / 3) % 2 == 0 ? 0 : 1)
            h.render()
            counter.feed(h)
        }
        #expect(counter.maxFractionOver3PerSecond < 0.25, "\(counter.maxFractionOver3PerSecond)")
    }

    // MARK: minor 4

    /// Real fixture deck, a cut every beat at 260 BPM: area flashes recorded (report).
    @Test func measureFixtureCutsAt260() throws {
        try MediaFixtures.ensure()
        let h = try GPUHarness(internal: [640, 360], bpm: 260)
        let media = try MediaEngine(device: h.device)
        let deck = try media.loadDeck(at: MediaFixtures.deck)
        let scene = SlideScene(media: media, deck: deck)
        let p = try h.prepareAndShow(scene)
        p.set(SlideScene.Param.cut.rawValue, MediaEngineTests.cutValue(.beat))
        var clamped = 0
        for _ in 0..<600 {
            h.render()
            if h.engine.limiterGain < 0.9999 { clamped += 1 }
        }
        print(String(format: "[flash] MEASURE fixture slide cuts 260 BPM (10 s): cuts %llu, clamped %d/600, flashes %u, area flashes %u",
                     scene.stats.cuts, clamped, h.engine.stats.limiterFlashes, h.engine.limiterAreaFlashes))
    }
}
