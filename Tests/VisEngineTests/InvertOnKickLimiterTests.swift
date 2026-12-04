import Foundation
import Testing
import VisCore
@testable import VisEngine

/// Invert on Kick on every kick and double kick (user decision 2026-11-29): worst case through the REAL engine + flash
/// limiter — maximum size and amount, kick-like hits every beat (175 / 260 BPM) and every 16th (rolls, 155 / 175 BPM),
/// over the darkest scene (Idle: an inversion flips near-black to near-white) and a bright one (Kaleido), 16:9 and 4:3. Must never be dimmed.
@Suite(.serialized) struct InvertOnKickLimiterTests {
    @Test(arguments: [(175.0, SIMD2<Int>(640, 360), 1, false), (260.0, SIMD2<Int>(640, 360), 1, false),
                      (260.0, SIMD2<Int>(640, 480), 1, false), (175.0, SIMD2<Int>(640, 360), 4, false),
                      (155.0, SIMD2<Int>(640, 480), 4, false), (175.0, SIMD2<Int>(640, 480), 4, true),
                      // fastest rate the 0.11 s spacing allows (~9 events/s)
                      (133.0, SIMD2<Int>(640, 360), 4, false), (133.0, SIMD2<Int>(640, 480), 4, false),
                      (180.0, SIMD2<Int>(640, 360), 6, false), (180.0, SIMD2<Int>(640, 480), 6, false),
                      (133.0, SIMD2<Int>(640, 480), 4, true)])
    func everyKickNeverDimmed(bpm: Double, size: SIMD2<Int>, perBeat: Int, bright: Bool) throws {
        let h = try GPUHarness(internal: size, bpm: bpm)
        h.engine.controls.autoQuality = false
        h.engine.controls.forcedQuality = 0
        let c = MixDimmingTests.Counter()
        let ep = h.epoch
        h.engine.setInputs(FrameInputs(clock: { host, _ in
            var k = ClockState(); k.bpm = bpm; k.beat = max(0, HostTime.delta(host, ep)) * bpm / 60; return k
        }, audio: {
            let f = c.frame; c.frame += 1
            let beat = Double(f) / 60 * bpm / 60
            var au = FXHarness.audio(.kicksOnly, beat: beat, frame: f)
            au.kickHitCount = UInt32((beat * Double(perBeat)).rounded(.down)) + 1
            return au
        }))
        _ = try h.prepareAndShow(bright ? KaleidoFractalScene() as any VisualScene : IdleScene(), layer: 0)
        let chain = try h.engine.preparePostChain([InvertOnKickEffect()])
        if let p = chain.parameters(of: 0) { p.set("amount", 1); p.set("size", 1); p.set("mode", 0); p.set("decay", 0) }
        h.engine.setPostChain(chain)
        var dimmed = 0
        var maxFlagged: Float = 0
        for _ in 0..<700 {
            h.render()
            if h.engine.limiterGain < 0.9999 { dimmed += 1 }
            maxFlagged = max(maxFlagged, h.engine.limiterFlaggedArea)
        }
        print(String(format: "[invert] %d hits/beat %.0f BPM, %dx%d, %@, max size: dimmed %d/700, max pixels over budget %.3f",
                     perBeat, bpm, size.x, size.y, bright ? "Kaleido" : "Idle", dimmed, maxFlagged))
        #expect(dimmed == 0, "dimmed \(dimmed)")
        #expect(h.engine.limiterUnapproved == 0)
        h.engine.collectGarbage()
    }
}
