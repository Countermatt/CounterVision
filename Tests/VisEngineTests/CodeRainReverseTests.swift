import Foundation
import Testing
import VisCore
@testable import VisEngine

/// Code Rain reversed-column glitch (2026-11-30; was colour inversion 2026-11-29): random columns fall upward for 3–10 kicks. Worst case
/// through the REAL engine + flash limiter: reverse at max, kicks on every beat up to 260 BPM and every 16th (rolls),
/// over the darkest scene (Idle). Must never be dimmed; columns really reverse.
@Suite(.serialized) struct CodeRainReverseTests {
    @Test(arguments: [(175.0, 1), (260.0, 1), (155.0, 4), (180.0, 6)])
    func reversedColumnsNeverDimmed(bpm: Double, perBeat: Int) throws {
        let h = try GPUHarness(internal: SIMD2(640, 360), bpm: bpm)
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
        _ = try h.prepareAndShow(IdleScene(), layer: 0)
        let chain = try h.engine.preparePostChain([CodeRainEffect()])
        if let p = chain.parameters(of: 0) { p.set("amount", 1); p.set("reverse", 1); p.set("dim", 1) }
        h.engine.setPostChain(chain)
        var dimmed = 0
        var maxFlagged: Float = 0
        for _ in 0..<700 {
            h.render()
            if h.engine.limiterGain < 0.9999 { dimmed += 1 }
            maxFlagged = max(maxFlagged, h.engine.limiterFlaggedArea)
        }
        print(String(format: "[rain-reverse] %d hits/beat %.0f BPM: dimmed %d/700, max pixels over budget %.3f",
                     perBeat, bpm, dimmed, maxFlagged))
        #expect(dimmed == 0, "dimmed \(dimmed)")
        #expect(h.engine.limiterUnapproved == 0)
        h.engine.collectGarbage()
    }

    /// Reversed columns (2026-11-30): with reverse on, some columns fall upward — the picture differs from reverse 0 at
    /// the same moment — but nothing is colour-inverted: overall brightness stays the same (within 15 %).
    @Test func columnsReverseWithoutInverting() throws {
        let h = try FXHarness()
        func run(reverse: Float) throws -> (Float, [UInt8]) {
            let base = IdleScene()
            try base.prepare(h.prepareContext)
            let e = CodeRainEffect()
            try e.prepare(h.prepareContext)
            var sum: Float = 0
            for f in 0..<240 {
                let beat = Double(f) / h.fps * h.bpm / 60
                var audio = FXHarness.audio(.kicksOnly, beat: beat, frame: f)
                audio.kickHitCount = UInt32(beat.rounded(.down)) + 1
                let ctx = h.context(frame: f, audio: audio, quality: 2, params: base.parameters)
                let ectx = h.context(frame: f, audio: audio, quality: 2, params: e.parameters, overrides: ["reverse": reverse])
                sum += h.renderFrame(scene: base, effect: e, ctx: ctx, effectCtx: ectx).meanLuma
            }
            return (sum / 240, h.snapshotBytes(h.postTex))
        }
        let (off, offPix) = try run(reverse: 0), (on, onPix) = try run(reverse: 1)
        print(String(format: "[rain-reverse] mean luma off %.4f on %.4f", off, on))
        #expect(offPix != onPix, "reverse 1 changed nothing")
        #expect(abs(on - off) <= 0.15 * max(off, 0.01), "brightness changed (inversion?): off \(off) on \(on)")
    }

    /// All three kick effects at once (rt-review 2026-11-29): Code Rain reverse 1 + Invert on Kick at max size + Face on
    /// Kick, 4:3, 16ths at 133 BPM (the fastest the 0.11 s gate allows), darkest scene. Must never be dimmed.
    @Test(arguments: [false, true])
    func stackedKickEffectsNeverDimmed(bounceLogo: Bool) throws {
        let bpm = 133.0
        let h = try GPUHarness(internal: SIMD2(640, 480), bpm: bpm)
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
            au.kickHitCount = UInt32((beat * 4).rounded(.down)) + 1
            return au
        }))
        _ = try h.prepareAndShow(IdleScene(), layer: 0)
        let face = FaceOnKickEffect(folder: try FaceOnKickTests.fixtureFolder())
        let bounce = BouncingFaceEffect(source: face)
        let chain = try h.engine.preparePostChain([InvertOnKickEffect(), CodeRainEffect(), face, bounce])
        if let p = chain.parameters(of: 0) { p.set("amount", 1); p.set("size", 1); p.set("mode", 0); p.set("decay", 0) }
        if let p = chain.parameters(of: 1) { p.set("amount", 1); p.set("reverse", 1); p.set("dim", 1) }
        if let p = chain.parameters(of: 3) { p.set("opacity", 1); p.set("size", 1); p.set("speed", bounceLogo ? (BouncingFaceEffect.logoStackSafeSpeed - 0.03) / 0.57 : 1); p.set("pulse", 1)
            p.set("logo", bounceLogo ? 1 : 0) }   // logo: at its stack-safe speed (faster is the user's accepted trade-off)
        if let p = chain.parameters(of: 2) { p.set("opacity", 1); p.set("size", 1); p.set("hold", 0); p.set("rotation", 1) }
        h.engine.setPostChain(chain)
        var dimmed = 0
        var maxFlagged: Float = 0
        for _ in 0..<700 {
            h.render()
            if h.engine.limiterGain < 0.9999 { dimmed += 1 }
            maxFlagged = max(maxFlagged, h.engine.limiterFlaggedArea)
        }
        print(String(format: "[rain-reverse] stacked Invert + Rain + Face + Bounce (%@), 16ths 133 BPM 4:3: dimmed %d/700, max over budget %.3f, faces %d", bounceLogo ? "logo" : "faces",
                     dimmed, maxFlagged, Int(face.kicksSeen)))
        #expect(dimmed == 0, "dimmed \(dimmed)")
        #expect(h.engine.limiterUnapproved == 0)
        h.engine.collectGarbage()
    }
}
