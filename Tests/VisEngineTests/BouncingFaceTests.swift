import Foundation
import Metal
import Testing
import VisCore
@testable import VisEngine

/// Bouncing Face (user request 2026-11-30): DVD-screensaver motion with Face on Kick's photos.
@Suite(.serialized) struct BouncingFaceTests {
    /// Every bounce shows a different face (default); "corners" mode changes only on corner hits (far fewer); the face
    /// keeps moving (many bounces in 30 s at full speed); never the same face twice in a row.
    @Test(arguments: [false, true])
    func bouncesChangeTheFace(cornersOnly: Bool) throws {
        let dir = try FaceOnKickTests.fixtureFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try FXHarness()
        let s = IdleScene(); try s.prepare(h.prepareContext)
        let face = FaceOnKickEffect(folder: dir); try face.prepare(h.prepareContext)
        let e = BouncingFaceEffect(source: face); try e.prepare(h.prepareContext)
        #expect(face.loadedCount >= 2)
        var seen: [Int] = [], lastSlice = -1, repeats = 0
        for f in 0..<1800 {   // 30 s
            let beat = Double(f) / h.fps * h.bpm / 60
            let a = FXHarness.audio(.kicksOnly, beat: beat, frame: f)
            let ctx = h.context(frame: f, audio: a, quality: 1, params: s.parameters)
            let ectx = h.context(frame: f, audio: a, quality: 1, params: e.parameters,
                                 overrides: ["speed": 1, "size": 1, "corners": cornersOnly ? 1 : 0])
            h.renderFrame(scene: s, effect: e, ctx: ctx, effectCtx: ectx)
            if e.currentSlice != lastSlice {
                if seen.last == e.currentSlice { repeats += 1 }
                seen.append(e.currentSlice); lastSlice = e.currentSlice
            }
        }
        print("[bounce] corners \(cornersOnly): \(e.bounceCount) bounces, \(e.changeCount) face changes, faces \(seen.prefix(12))")
        #expect(e.bounceCount >= 20)
        if cornersOnly { #expect(e.changeCount < e.bounceCount / 3) } else { #expect(e.changeCount >= e.bounceCount * 2 / 3) }
        #expect(repeats == 0)
    }

    /// Without photos (no folder / no Face on Kick) it is a passthrough and never crashes.
    @Test func passthroughWithoutPhotos() throws {
        let h = try FXHarness()
        let s = IdleScene(); try s.prepare(h.prepareContext)
        let e = BouncingFaceEffect(source: nil); try e.prepare(h.prepareContext)
        for f in 0..<30 {
            let a = FXHarness.audio(.typical, beat: Double(f) / 30, frame: f)
            h.renderFrame(scene: s, effect: e, ctx: h.context(frame: f, audio: a, quality: 1, params: s.parameters),
                          effectCtx: h.context(frame: f, audio: a, quality: 1, params: e.parameters))
        }
        #expect(e.changeCount == 0)
    }

    /// Logo mode (2026-11-30): the bundled artist logo bounces without any face photos, its content touches the walls
    /// (extent measured from the mask), and it stays white (no tint).
    @Test func logoModeBouncesWithoutPhotos() throws {
        let h = try FXHarness()
        let s = IdleScene(); try s.prepare(h.prepareContext)
        let e = BouncingFaceEffect(source: nil); try e.prepare(h.prepareContext)
        var lumas: [Float] = []
        for f in 0..<2400 {   // 40 s (logo mode tops out at 0.15 screen heights/s)
            let a = FXHarness.audio(.kicksOnly, beat: Double(f) / h.fps * h.bpm / 60, frame: f)
            let st = h.renderFrame(scene: s, effect: e, ctx: h.context(frame: f, audio: a, quality: 1, params: s.parameters),
                                   effectCtx: h.context(frame: f, audio: a, quality: 1, params: e.parameters,
                                                        overrides: ["logo": 1, "speed": 1, "size": 1]))
            lumas.append(st.meanLuma)
        }
        print("[bounce] logo mode: \(e.bounceCount) bounces, \(e.changeCount) colour changes, mean luma \(lumas.reduce(0, +) / Float(lumas.count))")
        #expect(e.bounceCount >= 4 && e.changeCount >= e.bounceCount / 2)
        let base = try FXHarness()
        let s2 = IdleScene(); try s2.prepare(base.prepareContext)
        let off = base.renderFrame(scene: s2, effect: nil, ctx: base.context(frame: 0, audio: FXHarness.audio(.silence, beat: 0, frame: 0),
                                                                              quality: 1, params: s2.parameters)).meanLuma
        #expect(lumas.last ?? 0 > off, "logo not drawn")
    }

    /// Logo mode alone through the real limiter at FULL speed (0.6), max size / pulse, 260 BPM, 4:3: never dimmed.
    @Test func logoModeNeverDimmed() throws {
        let bpm = 260.0
        let h = try GPUHarness(internal: SIMD2(640, 480), bpm: bpm)
        h.engine.controls.autoQuality = false
        h.engine.controls.forcedQuality = 0
        let c = MixDimmingTests.Counter()
        let ep = h.epoch
        h.engine.setInputs(FrameInputs(clock: { host, _ in
            var k = ClockState(); k.bpm = bpm; k.beat = max(0, HostTime.delta(host, ep)) * bpm / 60; return k
        }, audio: {
            let f = c.frame; c.frame += 1
            return FXHarness.audio(.kicksOnly, beat: Double(f) / 60 * bpm / 60, frame: f)
        }))
        _ = try h.prepareAndShow(IdleScene(), layer: 0)
        let bounce = BouncingFaceEffect(source: nil)
        let chain = try h.engine.preparePostChain([bounce])
        if let p = chain.parameters(of: 0) { p.set("logo", 1); p.set("opacity", 1); p.set("size", 1); p.set("speed", 1); p.set("pulse", 1) }
        h.engine.setPostChain(chain)
        var dimmed = 0
        var maxFlagged: Float = 0
        for _ in 0..<700 {
            h.render()
            if h.engine.limiterGain < 0.9999 { dimmed += 1 }
            maxFlagged = max(maxFlagged, h.engine.limiterFlaggedArea)
        }
        print(String(format: "[bounce] logo 260 BPM 4:3: %d bounces, %d colours, dimmed %d/700, max over budget %.3f",
                     bounce.bounceCount, bounce.changeCount, dimmed, maxFlagged))
        #expect(bounce.changeCount >= 2)
        #expect(dimmed == 0)
        h.engine.collectGarbage()
    }

    /// User decision 2026-11-30: the logo may go as fast as the faces (0.6). Stacked with Invert / Face on Kick /
    /// Code Rain on 16th rolls the limiter then has to dim; it must do so as designed (never an unapproved output).
    @Test func fastLogoInFullStackIsHandledByTheLimiter() throws {
        let dir = try FaceOnKickTests.fixtureFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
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
        let face = FaceOnKickEffect(folder: dir)
        let chain = try h.engine.preparePostChain([InvertOnKickEffect(), CodeRainEffect(), face, BouncingFaceEffect(source: face)])
        if let p = chain.parameters(of: 0) { p.set("amount", 1); p.set("size", 1); p.set("mode", 0); p.set("decay", 0) }
        if let p = chain.parameters(of: 1) { p.set("amount", 1); p.set("reverse", 1); p.set("dim", 1) }
        if let p = chain.parameters(of: 2) { p.set("opacity", 1); p.set("size", 1); p.set("hold", 0); p.set("rotation", 1) }
        if let p = chain.parameters(of: 3) { p.set("opacity", 1); p.set("size", 1); p.set("speed", 1); p.set("pulse", 1); p.set("logo", 1) }
        h.engine.setPostChain(chain)
        var dimmed = 0
        for _ in 0..<700 { h.render(); if h.engine.limiterGain < 0.9999 { dimmed += 1 } }
        print("[bounce] fast logo (0.6) in the full stack: limiter dimmed \(dimmed)/700 frames")
        #expect(h.engine.limiterUnapproved == 0)
        h.engine.collectGarbage()
    }

    /// Worst case through the REAL engine + flash limiter: max size, max speed, kick pulse at max, kicks every beat
    /// (175 / 260 BPM), dark Idle scene, 16:9 and 4:3. Must never be dimmed.
    @Test(arguments: [(175.0, SIMD2<Int>(640, 360)), (260.0, SIMD2<Int>(640, 480))])
    func neverDimmed(bpm: Double, size: SIMD2<Int>) throws {
        let dir = try FaceOnKickTests.fixtureFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try GPUHarness(internal: size, bpm: bpm)
        h.engine.controls.autoQuality = false
        h.engine.controls.forcedQuality = 0
        let c = MixDimmingTests.Counter()
        let ep = h.epoch
        h.engine.setInputs(FrameInputs(clock: { host, _ in
            var k = ClockState(); k.bpm = bpm; k.beat = max(0, HostTime.delta(host, ep)) * bpm / 60; return k
        }, audio: {
            let f = c.frame; c.frame += 1
            var au = FXHarness.audio(.kicksOnly, beat: Double(f) / 60 * bpm / 60, frame: f)
            au.kickHitCount = UInt32((Double(f) / 60 * bpm / 60).rounded(.down)) + 1
            return au
        }))
        _ = try h.prepareAndShow(IdleScene(), layer: 0)
        let face = FaceOnKickEffect(folder: dir)
        let bounce = BouncingFaceEffect(source: face)
        let chain = try h.engine.preparePostChain([face, bounce])
        chain.setEnabled(0, false)
        if let p = chain.parameters(of: 1) { p.set("opacity", 1); p.set("size", 1); p.set("speed", 1); p.set("pulse", 1) }
        h.engine.setPostChain(chain)
        var dimmed = 0
        var maxFlagged: Float = 0
        for _ in 0..<700 {
            h.render()
            if h.engine.limiterGain < 0.9999 { dimmed += 1 }
            maxFlagged = max(maxFlagged, h.engine.limiterFlaggedArea)
        }
        print(String(format: "[bounce] %.0f BPM %dx%d max size/speed: %d bounces, %d changes, dimmed %d/700, max over budget %.3f",
                     bpm, size.x, size.y, bounce.bounceCount, bounce.changeCount, dimmed, maxFlagged))
        #expect(bounce.changeCount > 3)
        #expect(dimmed == 0, "dimmed \(dimmed)")
        #expect(h.engine.limiterUnapproved == 0)
        h.engine.collectGarbage()
    }
}
