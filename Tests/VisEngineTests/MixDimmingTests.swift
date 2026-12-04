import Foundation
import Testing
import Metal
import VisCore
@testable import VisEngine

/// The SceneEngineSmokeTests mix — Glitch on layer 0 crossfading (1 beat) into Kaleido Fractal, Sacred Geometry
/// on layer 1 (add), the full six-effect glitch pack as post chain, quality pinned to 0 — must never need the
/// flash limiter (CLAUDE.md §1b: content that gets dimmed is fixed, not the rule).
///
/// Before the fix this mix kept 5–25 % of the pixels over the 3 flashes/s budget and was area-dimmed (16
/// frames from ~frame 634 at 175 BPM with the smoke test's constant features; 240–540 of 700 frames with
/// onsets at 150–260 BPM). The 1-beat crossfade had ended ~600 frames earlier: steady-state budget sharing,
/// found by bisecting layers and effects:
///  - Sacred Geometry's moving wireframe was full contrast (10–18 % over budget on its own);
///  - VHS's 2-px scanlines, resampled by Kaleido Mirror's rotation, made a moiré of a 45 % luminance step;
///  - onset-driven post events (Mirror kick snap, Invert on Kick, Slice / Chroma / VHS snare layouts) fired on
///    every detector onset — every frame with a flooding detector.
/// Remaining (engine, not content): layers are composited in sRGB-encoded space, so a flash-safe additive layer
/// over a lit layer swings more in linear light than on its own (Kaleido + Sacred(add): 0.09–0.17 of the
/// pixels over budget, each alone 0.00). Printed by `mixWithFloodingDetectorReport`.
@Suite(.serialized) struct MixDimmingTests {
    final class Counter: @unchecked Sendable { var frame = 0 }

    struct Result { var dimmed = 0; var maxFlagged: Float = 0; var unapproved: UInt32 = 0 }

    /// `input` nil = the smoke test's constant features (no onsets).
    static func runMix(bpm: Double, input: FXHarness.Input?, size: SIMD2<Int>, frames: Int) throws -> Result {
        let constant: AudioFeatures = {
            var a = AudioFeatures(); a.kick = 0.5; a.low = 0.5; a.acid = 0.4; a.silent = false; a.rms = 0.5; return a
        }()
        let h = try GPUHarness(internal: size, bpm: bpm)
        h.engine.controls.autoQuality = false
        h.engine.controls.forcedQuality = 0
        let c = Counter()
        let ep = h.epoch
        h.engine.setInputs(FrameInputs(clock: { host, _ in
            var k = ClockState(); k.bpm = bpm; k.beat = max(0, HostTime.delta(host, ep)) * bpm / 60; return k
        }, audio: {
            let f = c.frame; c.frame += 1
            guard let input else { return constant }
            return FXHarness.audio(input, beat: Double(f) / 60 * bpm / 60, frame: f)
        }))
        _ = try h.prepareAndShow(GlitchScene(), layer: 0)
        _ = try h.prepareAndShow(SacredGeometryScene(), layer: 1)
        h.engine.controls.setLayer(1, blend: .add)
        h.engine.setPostChain(try h.engine.preparePostChain(FXContent.effectFactories.map { $0.make() }))
        let kaleido = try h.engine.prepare(KaleidoFractalScene())
        h.engine.schedule(kaleido, layer: 0, transition: .crossfade(beats: 1, quantize: .beat))
        var r = Result()
        for _ in 0..<frames {
            h.render()
            if h.engine.limiterGain < 0.9999 { r.dimmed += 1 }
            r.maxFlagged = max(r.maxFlagged, h.engine.limiterFlaggedArea)
        }
        r.unapproved = h.engine.limiterUnapproved
        h.engine.collectGarbage()
        return r
    }

    /// The reported repro: the smoke test's setup (1080p, constant features) at 150 / 175 / 200 / 260 BPM.
    @Test func smokeMixNeverDimmed() throws {
        for bpm in [150.0, 175, 200, 260] {
            let r = try Self.runMix(bpm: bpm, input: nil, size: [1920, 1080], frames: 700)
            print(String(format: "[mix] smoke mix %.0f BPM: dimmed %d/700, max pixels over budget %.3f", bpm, r.dimmed, r.maxFlagged))
            #expect(r.dimmed == 0, "smoke mix \(bpm) BPM: dimmed \(r.dimmed)")
            #expect(r.unapproved == 0)
        }
    }

    /// The same mix with a real onset stream (kick every beat, snare on 2 & 4, hats on 8ths, acid sweeps).
    @Test func mixWithOnsetsNeverDimmed() throws {
        for bpm in [150.0, 200, 260] {
            let r = try Self.runMix(bpm: bpm, input: .typical, size: [640, 360], frames: 700)
            print(String(format: "[mix] onset mix %.0f BPM: dimmed %d/700, max pixels over budget %.3f", bpm, r.dimmed, r.maxFlagged))
            #expect(r.dimmed == 0, "onset mix \(bpm) BPM: dimmed \(r.dimmed)")
            #expect(r.unapproved == 0)
        }
    }

    /// Report only (open, engine side): every feature at 1 and an onset on EVERY frame. Each post effect and
    /// scene alone stays well under budget here; the full stack on Kaleido + Sacred(add) is still dimmed because
    /// of the sRGB-encoded additive composite (see the suite comment).
    @Test func mixWithFloodingDetectorReport() throws {
        for bpm in [150.0, 260] {
            let r = try Self.runMix(bpm: bpm, input: .maxed, size: [640, 360], frames: 700)
            print(String(format: "[mix] flooding-detector mix %.0f BPM: dimmed %d/700, max pixels over budget %.3f", bpm, r.dimmed, r.maxFlagged))
            #expect(r.unapproved == 0)
        }
    }
}

/// rt-review minors on the post-FX onset gates (GlitchPackEffects.swift): fail closed on a backwards clock, no
/// phantom event after a gap in calls, beat-quantised block re-seeds.
struct EventGateTests {
    typealias Gate = FXPostBase.EventGate

    /// Drives `g` one frame: frame index `f`, beat `b`, onset counter `n` at 175 BPM (min interval 1.3125 beats).
    static func step(_ g: inout Gate, _ f: UInt64, _ b: Double, _ n: UInt32) -> Bool {
        g.update(count: n, now: b, bpm: 175, frame: f)
    }

    @Test func backwardsClockFailsClosed() {
        var g = Gate()
        do { let r = Self.step(&g, 0, 10, 0); #expect(!r) }   // seeds
        do { let r = Self.step(&g, 1, 10, 1); #expect(r) }    // first event accepted
        #expect(g.accepted == 1)
        do { let r = Self.step(&g, 2, 5, 2); #expect(!r, "a backwards jump must not fire") }
        #expect(g.accepted == 1)
        do { let r = Self.step(&g, 3, 5.5, 3); #expect(!r, "re-based at the jump: the minimum interval counts from there") }
        do { let r = Self.step(&g, 4, 5 + 1.32, 4); #expect(r) }
        #expect(g.accepted == 2)
    }

    @Test func noPhantomEventAfterGap() {
        var g = Gate()
        do { let r = Self.step(&g, 0, 0, 0); #expect(!r) }
        do { let r = Self.step(&g, 1, 2, 1); #expect(r) }
        // effect disabled for frames 2…99 (no calls) while onsets keep coming; first call again at frame 100
        do { let r = Self.step(&g, 100, 40, 57); #expect(!r, "a change seen only across a gap is stale: re-sync, don't fire") }
        do { let r = Self.step(&g, 101, 40.02, 57); #expect(!r) }
        #expect(g.accepted == 1)
        do { let r = Self.step(&g, 102, 40.04, 58); #expect(r, "the next real onset fires") }
        // calling twice in one frame (effect on two chains) is not a gap
        do { let r = Self.step(&g, 102, 40.04, 58); #expect(!r) }
        do { let r = Self.step(&g, 103, 40.06, 59); #expect(!r, "still rate-limited") }
    }

    @Test(arguments: [120.0, 150, 175, 200, 260])
    func blockSeedsLandOnBeats(bpm: Double) {
        var s = FXPostBase.BeatSeed()
        var reseeds: [Double] = []
        for f in 0..<(60 * 20) {
            let beat = 3.37 + Double(f) / 60 * bpm / 60
            if s.update(beat: beat, bpm: bpm) { reseeds.append(beat) }
        }
        let frameBeats = bpm / 3600
        #expect(reseeds.count > 5)
        for b in reseeds { #expect(b - b.rounded(.down) < frameBeats + 1e-9, "re-seed off the beat at \(b)") }
        for (a, b) in zip(reseeds, reseeds.dropFirst()) {
            #expect((b - a) * 60 / bpm >= FXPostBase.minEventSeconds - 1 / 60.0, "re-seeds \(a) → \(b) closer than 0.45 s")
            #expect(b - a >= 1 - frameBeats)
        }
        // backwards: re-bases without re-seeding
        let before = s.seed
        do { let r = s.update(beat: 2.5, bpm: bpm); #expect(!r) }
        do { let r = s.update(beat: 2.99, bpm: bpm); #expect(!r, "same beat as the re-base: no re-seed") }
        #expect(s.seed == before)
    }
}
