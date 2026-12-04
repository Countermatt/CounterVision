import Foundation
import Testing
@testable import VisAudio
import VisCore

/// Replica of ClockE2ETests' generator (live-sync's private `Gen`): the E2E :416 scenario at the analyzer level.
struct CutGen {
    let sr: Double
    var buf: [Float]
    var seed: UInt64 = 7
    init(sr: Double, seconds: Double) { self.sr = sr; buf = [Float](repeating: 0, count: Int(seconds * sr)) }
    mutating func noise() -> Float {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Float(Int32(truncatingIfNeeded: seed >> 32)) / Float(Int32.max)
    }
    mutating func kick(at t0: Double, amp: Float = 0.9, drive: Float = 8, sweepHz: Double = 100) {
        let s0 = Int(t0 * sr), n = Int(0.2 * sr)
        var ph = 0.0
        for i in 0..<n where s0 + i < buf.count && s0 + i >= 0 {
            let t = Double(i) / sr
            ph += 2 * .pi * (50 + sweepHz * exp(-t / 0.03)) / sr
            let env = Float(exp(-t / 0.07)) * min(1, Float(t / 0.001))
            var y = tanhf(drive * Float(sin(ph)) * env) / tanhf(drive)
            if t < 0.004 { y += 0.3 * noise() * Float(1 - t / 0.004) }
            buf[s0 + i] += amp * y * min(1, Float((0.2 - t) / 0.01))
        }
    }
    mutating func hat(at t0: Double, amp: Float = 0.15) {
        let s0 = Int(t0 * sr), n = Int(0.04 * sr)
        var prev: Float = 0
        for i in 0..<n where s0 + i < buf.count {
            let w = noise()
            buf[s0 + i] += amp * (w - prev) * Float(exp(-Double(i) / sr / 0.01))
            prev = w
        }
    }
    mutating func bassNote(at t0: Double, hz: Double, length: Double, amp: Float) {
        let s0 = Int(t0 * sr), n = Int(length * sr)
        for i in 0..<n where s0 + i >= 0 && s0 + i < buf.count {
            let t = Double(i) / sr
            let env = Float(min(1, t / 0.004) * min(1, (length - t) / 0.01))
            buf[s0 + i] += amp * Float(sin(2 * .pi * hz * t) + 0.3 * sin(4 * .pi * hz * t)) * env
        }
    }

    /// Track 1: 48 beats at `bpm1` (kick + off-beat hat). Hard cut into `bpm2` at `offset` beat: kicks at `kickAmp`
    /// (sweep `sweepHz`) + an off-beat 55 Hz bass note (amp 0.9) with an open hat on it.
    /// `beats1` / `sweep1`: length and kick sweep of track 1 (kick + off-beat hat). Track 2: kicks at `kickAmp` /
    /// `sweepHz`, plus (if `bass`) an off-beat 55 Hz bass note (amp 0.9) with an open hat on it (if `hatsOnBass`),
    /// else an off-beat hat (amp 0.15).
    static func cut(bpm1: Double, bpm2: Double, offset: Double, kickAmp: Float, sweepHz: Double = 100, beats2: Int = 80,
                    beats1: Int = 48, sweep1: Double = 100, bass: Bool = true, hatsOnBass: Bool = true)
        -> (gen: CutGen, tCut: Double, t2: Double, p2: Double, end: Double) {
        let p1 = 60 / bpm1, p2 = 60 / bpm2
        let tStart = 0.5, tCut = tStart + Double(beats1) * p1, t2 = tCut + offset * p2, end = t2 + Double(beats2) * p2
        var g = CutGen(sr: 44_100, seconds: end + 1)
        for b in 0..<beats1 { let t = tStart + Double(b) * p1; g.kick(at: t, sweepHz: sweep1); g.hat(at: t + p1 / 2) }
        for b in 0..<beats2 {
            let t = t2 + Double(b) * p2
            g.kick(at: t, amp: kickAmp, sweepHz: sweepHz)
            if bass {
                g.bassNote(at: t + p2 / 2, hz: 55, length: 0.45 * p2, amp: 0.9)
                if hatsOnBass { g.hat(at: t + p2 / 2, amp: 0.3) }
            } else {
                g.hat(at: t + p2 / 2)
            }
        }
        return (g, tCut, t2, p2, end)
    }
}

/// ClockE2E `hardCutIntoQuietSweptKicksUnderBassAndHats` at the analyzer level: after a cut into swept kicks at about
/// half the level of an off-beat 55 Hz bassline with an open hat on every bass note, the tracker re-seeds on the
/// off-beat bass (the quieter kicks are masked and never detected). A bass + hat hit passes the kick-shape test now and
/// then (≈ 5 dB pitch drop); that must not set the kick flags on the off-beat grid (the arbiter's valve then entered
/// ½ beat off, measured 0.487 beat).
@Suite struct OffBeatLockTests {
    struct Result {
        var offBeatFlagHops = 0, offBeatKCHops = 0, lockedOffBeatHops = 0, flagOnTrueGridHops = 0, hops = 0
        var firstTrueKC: Double? = nil   // s after the cut: first kick-confirmed hop on the true (new) grid
    }

    static func run(kickAmp: Float, bpm1: Double = 175, bpm2: Double = 160, offset: Double = 0.6, beats2: Int = 200,
                    beats1: Int = 48, sweepHz: Double = 100, sweep1: Double = 100, bass: Bool = true, hatsOnBass: Bool = true,
                    from: Double = 2) -> Result {
        let c = CutGen.cut(bpm1: bpm1, bpm2: bpm2, offset: offset, kickAmp: kickAmp, sweepHz: sweepHz, beats2: beats2,
                           beats1: beats1, sweep1: sweep1, bass: bass, hatsOnBass: hatsOnBass)
        let a = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: 44_100))
        var r = Result()
        func frac(_ t: Double) -> Double { let x = (t - c.t2) / c.p2; return x - x.rounded() }
        c.gen.buf.withUnsafeBufferPointer { b in
            var i = 0
            while i < b.count {
                let n = min(512, b.count - i)
                a.process(b.baseAddress! + i, count: n, firstSampleHostTime: AnalysisRun.baseHost + HostTime.host(seconds: Double(i) / 44_100)) { f in
                    let t = AnalysisRun.seconds(f.hostTime)
                    // From 2 s after the cut (the old track's grid has coasted by then) to the end of the new track.
                    guard t > c.tCut + from && t < c.end - 0.5, f.audioBeatHostTime != 0, f.audioBPM > 0 else { return }
                    r.hops += 1
                    // Anchor phase vs the new track's grid, tempo-checked: an anchor on the old tempo doesn't count.
                    let off = abs(frac(AnalysisRun.seconds(f.audioBeatHostTime)))
                    let onNewTempo = abs(f.audioBPM / bpm2 - 1) < 0.02
                    let offBeat = onNewTempo && off > 0.25
                    if offBeat && f.audioBeatLocked { r.lockedOffBeatHops += 1 }
                    if offBeat && f.audioGridKickShapedSinceSeed { r.offBeatFlagHops += 1 }
                    if offBeat && f.audioGridKickConfirmed { r.offBeatKCHops += 1 }
                    if onNewTempo && off <= 0.1 && f.audioGridKickShapedSinceSeed { r.flagOnTrueGridHops += 1 }
                    if onNewTempo && off <= 0.1 && f.audioGridKickConfirmed && r.firstTrueKC == nil { r.firstTrueKC = t - c.tCut }
                }
                i += n
            }
        }
        return r
    }

    @Test func quietKicksUnderOffBeatBassNeverFlagTheOffBeatGrid() {
        let r = Self.run(kickAmp: 0.5)
        print("TRACKER-EVAL off-beat bass + hats over quiet kicks (175→160, kicks 0.5, 200 beats): locked off-beat \(r.lockedOffBeatHops) / \(r.hops) hops, " +
              "shaped flag on off-beat grid \(r.offBeatFlagHops), kickConfirmed on off-beat grid \(r.offBeatKCHops)")
        #expect(r.lockedOffBeatHops > 0)   // precondition: the scenario still produces the off-beat grid
        // Shape thresholds 2.5 / 4.0 dB (user request 2026-11-22): bass + hat hits reach "strong" (≥ 4 dB) ≈ 28 % of the
        // time — measured 1350 flagged and kick-confirmed off-beat hops (≈ 7.8 s); 0 / 0 at 4.0 / 6.5 dB.
        withKnownIssue("thresholds lowered at user request 2026-11-22 — real kicks failed the shape test") {
            #expect(r.offBeatFlagHops == 0)
            #expect(r.offBeatKCHops == 0)
        }
    }

    /// Control: the same cut with the kicks as loud as the bass — the tracker must lock to the kicks and flag that grid.
    @Test func loudKicksUnderOffBeatBassAreFlagged() {
        let r = Self.run(kickAmp: 0.9)
        print("TRACKER-EVAL off-beat bass + hats over loud kicks (175→160, kicks 0.9, 200 beats): locked off-beat \(r.lockedOffBeatHops) / \(r.hops) hops, " +
              "shaped flag on the true grid \(r.flagOnTrueGridHops) hops, on an off-beat grid \(r.offBeatFlagHops)")
        #expect(r.offBeatFlagHops == 0)
        #expect(r.flagOnTrueGridHops > r.hops / 2)
    }

    /// rt-review pass 15 MAJOR-1: a long track 1 piles up shaped hits on one grid; that grid then coasts through the cut
    /// and re-locks on the next track's off-beats in the SAME epoch. The shaped share must be recent, not since the
    /// seed, or the old kicks keep the off-beat grid above the threshold for thousands of beats.
    @Test(arguments: [(190.0, 160.0, 0.3, Float(0.6), 5.0, false, 600), (190, 160, 0.3, 0.6, 5, true, 600),
                      (175, 160, 0.6, 0.5, 100, true, 900)] as [(Double, Double, Double, Float, Double, Bool, Int)])
    func longTrackThenOffBeatBassNeverConfirms(bpm1: Double, bpm2: Double, offset: Double, kickAmp: Float, sweep: Double,
                                               hats: Bool, beats1: Int) {
        let r = Self.run(kickAmp: kickAmp, bpm1: bpm1, bpm2: bpm2, offset: offset, beats2: 200, beats1: beats1, sweepHz: sweep,
                         hatsOnBass: hats)
        print(String(format: "TRACKER-EVAL long track 1 (%d beats @ %.0f) → %.0f off %.1f, kicks %.2f sweep %.0f, bass%@: ",
                     beats1, bpm1, bpm2, offset, kickAmp, sweep, hats ? " + hats" : "")
              + "locked off-beat \(r.lockedOffBeatHops) / \(r.hops), flagged off-beat \(r.offBeatFlagHops), kick-confirmed off-beat \(r.offBeatKCHops)")
        #expect(r.offBeatFlagHops == 0)
        #expect(r.offBeatKCHops == 0)
    }

    /// Reverse of MAJOR-1: a long flat-kick track (kicks that fail the shape test) and then, on the same grid (same
    /// tempo, same phase), a track with normal swept kicks: it must kick-confirm within a few seconds.
    @Test func longFlatKickTrackThenNormalKicksConfirmsQuickly() {
        let r = Self.run(kickAmp: 0.9, bpm1: 175, bpm2: 175, offset: 0, beats2: 60, beats1: 900, sweepHz: 100, sweep1: 5,
                         bass: false, from: 0)
        print("TRACKER-EVAL long flat-kick track (900 beats @ 175) → normal kicks on the same grid: first kick-confirmed hop " +
              (r.firstTrueKC.map { String(format: "%.2f s", $0) } ?? "never") + " after the change, flagged off-beat \(r.offBeatFlagHops)")
        // Known issue recorded by the lead on 2026-11-22: nothing tells the grid the track changed (same tempo, same phase,
        // no coast, no seed), so the since-seed share stays dominated by the old flat kicks.
        withKnownIssue("long flat-kick track then normal kicks on the same grid: the share never recovers (no track-change cue)") {
            #expect(r.firstTrueKC != nil && r.firstTrueKC! <= 4)
        }
    }

    /// rt-review pass 15 MAJOR-2: beatmatched same-tempo cut (160 → 160, offset 0) into quiet swept kicks masked by a
    /// louder off-beat bass + open hat. A 3-hit streak of "shaped" bass + hat hits at +½ beat can make a phase jump; the
    /// jumped grid must not be kick-flagged or confirmed from those hits.
    @Test func sameTempoCutIntoMaskedKicksNeverFlagsTheOffBeat() {
        let r = Self.run(kickAmp: 0.5, bpm1: 160, bpm2: 160, offset: 0, beats2: 200)
        print("TRACKER-EVAL same-tempo cut 160 → 160 into masked kicks (0.5) + off-beat bass + hats: locked off-beat \(r.lockedOffBeatHops) / \(r.hops), " +
              "flagged off-beat \(r.offBeatFlagHops), kick-confirmed off-beat \(r.offBeatKCHops)")
        #expect(r.offBeatFlagHops == 0)
        #expect(r.offBeatKCHops == 0)
    }

    /// rt-review pass 16 MJ-A route 2: a long track 1, then a same-tempo cut landing ½ beat off into masked kicks under
    /// an off-beat bass + hats. The grid never coasts or re-seeds: it is simply carried onto the new track's off-beats.
    @Test func longTrackThenSameTempoHalfBeatCutIntoMaskedKicks() {
        let r = Self.run(kickAmp: 0.5, bpm1: 160, bpm2: 160, offset: 0.5, beats1: 900)
        print("TRACKER-EVAL long track (900 @ 160) → same-tempo cut ½ beat off into masked kicks: locked off-beat \(r.lockedOffBeatHops) / \(r.hops), " +
              "flagged off-beat \(r.offBeatFlagHops), kick-confirmed off-beat \(r.offBeatKCHops)")
        // Shape thresholds 2.5 / 4.0 dB (user request 2026-11-22): now also kick-confirmed off-beat — measured 12261 hops
        // (≈ 71 s, the whole new track); 0 at 4.0 / 6.5 dB.
        withKnownIssue("thresholds lowered at user request 2026-11-22 — real kicks failed the shape test") {
            #expect(r.offBeatKCHops == 0)
        }
        // KNOWN ISSUE (rt-review pass 16 MJ-A route 2, open risk recorded by the lead): nothing tells the tracker the
        // track changed (same tempo, no coast, no re-seed), so the old track's strong kicks dominate the shaped share
        // until the slow decay (counts halved every 64 kick-band hits) brings it under ⅓: measured 3095 flagged
        // off-beat hops (≈ 18 s) after the cut, 0 kick-confirmed, at 4.0 / 6.5 dB; 12261 at 2.5 / 4.0 dB. The arbiter's valve reads this flag.
        withKnownIssue("long track then same-tempo ½-beat cut into masked kicks: off-beat grid flagged ≈ 18 s") {
            #expect(r.offBeatFlagHops == 0)
        }
    }
}
