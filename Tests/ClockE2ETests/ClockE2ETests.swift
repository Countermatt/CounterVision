import Foundation
import Testing
import VisAudio
import VisCore
@testable import VisSync

// End to end: synthetic master audio → real `AudioAnalyzer` / `BeatTracker` → `ClockArbiter` (rekordbox profile),
// frames at 60 fps. Deterministic (seeded noise, fixed host-time base). Owned by live-sync; VisAudio is only used.

/// Minimal deterministic signal generator (distorted hardcore kick, hats, a pad for breakdowns).
private struct Gen {
    let sr: Double
    var buf: [Float]
    var seed: UInt64 = 7
    init(sr: Double, seconds: Double) { self.sr = sr; buf = [Float](repeating: 0, count: Int(seconds * sr)) }
    mutating func noise() -> Float {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        return Float(Int32(truncatingIfNeeded: seed >> 32)) / Float(Int32.max)
    }
    /// Sine sweep (50 + `sweepHz`)→50 Hz, tanh drive, click. `sweepHz` ≈ 5 = a flat kick with almost no pitch drop.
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
    /// Short noise burst, crude high-tilt (first difference).
    mutating func hat(at t0: Double, amp: Float = 0.15) {
        let s0 = Int(t0 * sr), n = Int(0.04 * sr)
        var prev: Float = 0
        for i in 0..<n where s0 + i < buf.count {
            let w = noise()
            buf[s0 + i] += amp * (w - prev) * Float(exp(-Double(i) / sr / 0.01))
            prev = w
        }
    }
    /// Sustained sub/bass note, sine + 2nd harmonic (copy of VisAudioTests `Synth.bassNote`, the off-beat bassline
    /// of audio-dsp's `.breakdownOffbeatBass` pattern).
    mutating func bassNote(at t0: Double, hz: Double, length: Double, amp: Float) {
        let s0 = Int(t0 * sr), n = Int(length * sr)
        for i in 0..<n where s0 + i >= 0 && s0 + i < buf.count {
            let t = Double(i) / sr
            let env = Float(min(1, t / 0.004) * min(1, (length - t) / 0.01))
            buf[s0 + i] += amp * Float(sin(2 * .pi * hz * t) + 0.3 * sin(4 * .pi * hz * t)) * env
        }
    }
    mutating func pad(from t0: Double, to t1: Double, amp: Float = 0.08) {
        for i in Int(t0 * sr)..<min(buf.count, Int(t1 * sr)) {
            let t = Double(i) / sr
            buf[i] += amp * Float(sin(2 * .pi * 220 * t) + 0.7 * sin(2 * .pi * 277.2 * t) + 0.5 * sin(2 * .pi * 329.6 * t)) / 2.2
        }
    }
}

private struct FrameOut { var t: Double; var state: ClockState; var diag: ClockDiagnostics; var feat: AudioFeatures }

/// Runs the analyzer over the whole buffer, then the arbiter at 60 fps, each frame seeing the newest features
/// published at least `lead` s before its presentation time.
private func run(_ g: Gen, settings: ClockSettings, fps: Double = 60, lead: Double = 0.02) -> [FrameOut] {
    let base = HostTime.host(seconds: 1000)
    let analyzer = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: g.sr))
    var feats: [AudioFeatures] = []
    var i = 0
    g.buf.withUnsafeBufferPointer { b in
        while i < b.count {
            let n = min(512, b.count - i)
            analyzer.process(b.baseAddress! + i, count: n, firstSampleHostTime: base + HostTime.host(seconds: Double(i) / g.sr)) {
                feats.append($0)
            }
            i += n
        }
    }
    let arb = ClockArbiter(link: nil, settings: settings)
    var out: [FrameOut] = []
    var k = 0
    var cur = AudioFeatures()
    let frames = Int(g.duration * fps) - 2
    for f in 1..<frames {
        let t = Double(f) / fps
        while k < feats.count, HostTime.delta(feats[k].hostTime, base) <= t - lead { cur = feats[k]; k += 1 }
        let s = arb.state(at: base + HostTime.host(seconds: t), audio: cur)
        out.append(FrameOut(t: t, state: s, diag: arb.diagnostics, feat: cur))
    }
    return out
}

private extension Gen { var duration: Double { Double(buf.count) / sr } }

/// Phase error (ms) of the visual beat against a beat grid starting at `t0` at `bpm` (modulo 1 beat).
private func gridErrMs(_ f: FrameOut, t0: Double, bpm: Double) -> Double {
    let d = (f.t - t0) * bpm / 60 - f.state.beat
    return (d - d.rounded()) * 60_000 / bpm
}

/// pass 15 MAJOR-3: tempo steps the per-frame rate check can't see (it divides by each frame's own bpm).
/// Consecutive internal-clock frames (tempo-only / coasting): |bpm_j / bpm_{j−1} − 1| ≤ 0.08 · min(dt, 0.05) + ε.
/// Leaving audio: ≤ 0.6 % (the switch to the slow coast average, ≤ 0.5 %). Audio frames are excluded: an accepted
/// hard-cut step is taken at once there by design (phase slewed).
private func tempoStepsOK(_ log: [FrameOut]) -> (ok: Bool, worstFree: Double, worstLeave: Double) {
    var wf = 0.0, wl = 0.0
    for j in 1..<log.count where log[j].state.source == .freeRun {
        let step = abs(log[j].state.bpm / log[j - 1].state.bpm - 1)
        if log[j - 1].state.source == .freeRun {
            wf = max(wf, step - 0.08 * min(log[j].t - log[j - 1].t, 0.05))
        } else if log[j - 1].state.source == .audio {
            wl = max(wl, step)
        }
    }
    return (wf <= 1e-6 && wl <= 0.006, wf, wl)  // ε: re-anchoring round-off (3e-9 measured)
}

@Suite struct ClockE2ETests {
    /// rt-review pass 8 MAJOR 1 end to end: four-on-the-floor at 175 → 8-bar breakdown (pad only) → next track at
    /// 180 in half-time only (kick every other beat, hats on the off-beats). The clock coasts through the
    /// breakdown and must re-enter audio and lock in the half-time section instead of coasting through it.
    ///
    /// Arbiter assertions (entry, staying on audio, continuity, coasting) are strict. Tempo/phase on the new track
    /// depend on the tracker: with a tempo change (175 → 180) the 2026-11-17 BeatTracker keeps reporting 175.00
    /// through the whole half-time section (its PLL never updates the period), so those two checks are a known
    /// issue for that case (reported to audio-dsp), still strict for the same-tempo case.
    @Test(arguments: [175.0, 180.0])
    func fourOnFloorBreakdownThenHalfTime(bpm2: Double) {
        let sr = 44_100.0
        let bpm1 = 175.0
        let p1 = 60 / bpm1, p2 = 60 / bpm2
        let tStart = 0.5
        let tBreak = tStart + 64 * p1            // 16 bars
        let tBack = tBreak + 32 * p1             // 8-bar breakdown
        let tBack0 = tBack + 0.3 * p2            // new track lands 0.3 beat off the old grid
        let end = tBack0 + 96 * p2               // 24 bars of half-time
        var g = Gen(sr: sr, seconds: end + 1)
        for b in 0..<64 { let t = tStart + Double(b) * p1; g.kick(at: t); g.hat(at: t + p1 / 2) }
        g.pad(from: tBreak, to: tBack0 + 4 * p2)
        for b in 0..<96 {
            let t = tBack0 + Double(b) * p2
            if b % 2 == 0 { g.kick(at: t) }
            g.hat(at: t + p2 / 2)
        }
        let log = run(g, settings: ClockSettings.rekordbox)

        // Continuity: monotonic, no skips, ±8.1 % of nominal per frame.
        var back = 0, skips = 0, minR = 9.0, maxR = 0.0
        for j in 1..<log.count {
            let inc = log[j].state.beat - log[j - 1].state.beat
            if inc < 0 { back += 1 }
            if log[j].diag.skippedBeats != 0 { skips += 1 }
            let r = inc / (log[j].state.bpm / 60 * (log[j].t - log[j - 1].t))
            minR = min(minR, r); maxR = max(maxR, r)
        }
        #expect(back == 0 && skips == 0)
        #expect(minR >= 0.919 && maxR <= 1.081)

        // Section 1 locked on the grid.
        let s1 = log.filter { $0.t > tStart + 32 * p1 && $0.t < tBreak }
        let s1Err = s1.map { abs(gridErrMs($0, t0: tStart, bpm: bpm1)) }.max() ?? .infinity
        #expect(s1.allSatisfy { $0.state.source == .audio })
        // Breakdown: coasting within a few beats of the last kick.
        let coastAt = log.first { $0.t > tBreak && $0.state.coasting }?.t ?? .infinity
        #expect(coastAt - tBreak < 4 * p1)
        // Half-time section: back on audio, then stays there and on the new grid.
        let enterAt = log.first { $0.t > tBack0 && $0.state.source == .audio }?.t ?? .infinity
        #expect(enterAt - tBack0 < 6)
        let late = log.filter { $0.t > tBack0 + 12 && $0.t < end - 1 }
        let audioShare = Double(late.filter { $0.state.source == .audio }.count) / Double(max(1, late.count))
        #expect(audioShare > 0.95)
        let lateErr = late.map { abs(gridErrMs($0, t0: tBack0, bpm: bpm2)) }.max() ?? .infinity
        let trackerChecks = {
            #expect(lateErr < 15)
            #expect(abs((late.last?.state.bpm ?? 0) - bpm2) < 1)
        }
        trackerChecks()   // fixed in BeatTracker 2026-11-17 (period updates gated on confirmed kicks, not presence)
        print(String(format: "E2E 175 4/4 → breakdown → %.0f half-time: section-1 max error %.1f ms; coasting %.2f s after the last kick; " +
                     "audio again %.2f s after the half-time section started; last 12+ s: %.0f %% audio, max error %.1f ms, %.2f BPM",
                     bpm2, s1Err, coastAt - tBreak, enterAt - tBack0, audioShare * 100, lateErr, late.last?.state.bpm ?? 0))
    }

    /// rt-review pass 11 MAJOR M3 end to end: cold start in a bass-only intro (pad + a sustained bass note on every
    /// off-beat at near-kick level, no kick), then four-on-the-floor kicks enter under the same bassline. The tracker
    /// may seed a grid on the off-beat bass; the arbiter must never drive the clock from it (it is never kick-shaped),
    /// and must be on audio, on the true grid, soon after the kicks enter.
    ///
    /// "Off-beat" is judged on the arbiter's TARGET phase (`state.beat + diag.phaseErrorBeats`), not the visual beat:
    /// right after a correct entry the visual beat may still be up to ½ beat off while it slews from free-run.
    /// `hatsOnBass` (rt-review pass 12 MJ1): an open hat on every bass note (same 16th) — its ≥ 7 kHz transient must
    /// not pass as the bass note's beater click.
    @Test(arguments: [(180.0, false), (200.0, false), (180.0, true), (200.0, true)] as [(Double, Bool)])
    func coldStartInOffbeatBassIntroThenKicks(bpm: Double, hatsOnBass: Bool) {
        let sr = 44_100.0
        let p = 60 / bpm
        let t0 = 0.3                                  // beat 0 of the true grid
        let introBeats = 32, kickBeats = 64
        let tKick = t0 + Double(introBeats) * p       // first kick
        let end = tKick + Double(kickBeats) * p
        var g = Gen(sr: sr, seconds: end + 1)
        g.pad(from: t0, to: tKick, amp: 0.12)
        for b in 0..<(introBeats + kickBeats) {
            let t = t0 + Double(b) * p
            g.bassNote(at: t + p / 2, hz: 55, length: 0.45 * p, amp: 0.9)
            if hatsOnBass { g.hat(at: t + p / 2, amp: 0.3) }
            if b >= introBeats { g.kick(at: t) }
        }
        let log = run(g, settings: ClockSettings.rekordbox)

        func fracBeats(_ x: Double) -> Double { x - x.rounded() }  // [-0.5, 0.5]
        // Intro: what the tracker did with the bassline.
        let intro = log.filter { $0.t < tKick }
        let seeded = intro.contains { $0.feat.audioGridEpoch > 0 && $0.feat.audioBPM > 0 }
        var lockedSince = -1.0, maxLockedConf = 0.0, offbeatLocked = 0, locked = 0
        for f in intro {
            if f.feat.audioBeatLocked && f.feat.audioTempoConfidence >= 0.5 {
                if lockedSince < 0 { lockedSince = f.t }
                maxLockedConf = max(maxLockedConf, f.t - lockedSince)
            } else { lockedSince = -1 }
            if f.feat.audioBeatLocked && f.feat.audioBeatHostTime != 0 {
                locked += 1
                let a = HostTime.delta(f.feat.audioBeatHostTime, HostTime.host(seconds: 1000))
                if abs(fracBeats((a - t0) / p)) > 0.25 { offbeatLocked += 1 }
            }
        }
        let shapedInIntro = intro.contains { $0.feat.audioGridKickShapedSinceSeed }
        let kickBlocked = intro.filter { $0.diag.audioEntryBlocked == .kick }.count
        #expect(intro.allSatisfy { $0.state.source != .audio })

        // Never on audio with the target ~½ beat off the true grid.
        let onAudio = log.filter { $0.state.source == .audio }
        let targetErr = onAudio.map { abs(fracBeats(($0.t - t0) / p - ($0.state.beat + $0.diag.phaseErrorBeats))) }
        let maxTargetErrBeats = targetErr.max() ?? 0
        #expect(maxTargetErrBeats < 0.25)

        // On audio soon after the kicks enter, then converged on the true grid. Bound 6 s: the tracker must first
        // leave the off-beat grid (coast or a 3-kick phase jump; measured 0.3–2.2 s), then either confirm 2 kicks +
        // the 2-beat grid gate, or (kicks still unconfirmed under the bassline, as at 200) the valve's 8 locked beats;
        // plus the 0.5 s health hold. Measured 2.97 s @ 180 (confirmed path), 5.15 s @ 200 (valve path).
        let enterAt = log.first { $0.t >= tKick && $0.state.source == .audio }?.t ?? .infinity
        #expect(enterAt - tKick <= 6)
        print(String(format: "E2E cold start @ %.0f%@: audio entered %.2f s after the first kick (kc %@)", bpm, hatsOnBass ? " + hats" : "",
                     enterAt - tKick, (log.first { $0.t >= tKick && $0.state.source == .audio }?.feat.audioGridKickConfirmed ?? false) ? "y" : "n"))
        let late = log.filter { $0.t > enterAt + 4 && $0.t < end - 0.5 }
        let audioShare = Double(late.filter { $0.state.source == .audio }.count) / Double(max(1, late.count))
        let lateErr = late.map { abs(gridErrMs($0, t0: t0, bpm: bpm)) }.max() ?? .infinity
        #expect(!late.isEmpty && audioShare > 0.95)
        #expect(lateErr < 15)

        // Continuity: monotonic, no skips, ±8.1 % of nominal per frame.
        var back = 0, skips = 0, minR = 9.0, maxR = 0.0
        for j in 1..<log.count {
            let inc = log[j].state.beat - log[j - 1].state.beat
            if inc < 0 { back += 1 }
            if log[j].diag.skippedBeats != 0 { skips += 1 }
            let r = inc / (log[j].state.bpm / 60 * (log[j].t - log[j - 1].t))
            minR = min(minR, r); maxR = max(maxR, r)
        }
        #expect(back == 0 && skips == 0)
        #expect(minR >= 0.919 && maxR <= 1.081)

        print(String(format: "E2E M3 off-beat bass intro%@ @ %.0f: intro seeded %@, locked&conf≥0.5 max %.2f s (%.1f beats), " +
                     "locked hops with anchor >¼ beat off %d/%d, kick-shaped in intro %@, .kick-blocked frames %d; " +
                     "audio %.2f s (%.1f beats) after the first kick; max |target − true grid| on audio %.3f beat; " +
                     "from entry+4 s: %.0f %% audio, max visual error %.1f ms",
                     hatsOnBass ? " +hats on bass" : "", bpm, seeded ? "yes" : "no", maxLockedConf, maxLockedConf / p, offbeatLocked, locked,
                     shapedInIntro ? "YES" : "no", kickBlocked, enterAt - tKick, (enterAt - tKick) / p, maxTargetErrBeats,
                     audioShare * 100, lateErr))
    }
    /// Hard cut while on audio (rt-review pass 13 MJ-1 scenarios). Track 1: four-on-the-floor at `bpm1` with normal
    /// swept kicks and off-beat hats. At `tCut` (no gap) track 2 at `bpm2`, its beat 0 `offset` beats after the cut:
    /// kicks with `sweep` Hz of pitch drop at `kickAmp`, optionally a sustained off-beat bassline (+ an open hat on
    /// every bass note), otherwise off-beat hats.
    struct CutCase {
        var bpm1 = 175.0, bpm2 = 205.0, offset = 0.3
        var sweep = 100.0, kickAmp: Float = 0.9
        var bass = false, hatsOnBass = false
        /// Beats of track 2 (pass 14: ~200 for the never-enter cases, long enough for the shaped ratio to cross).
        var beats2 = 80
    }
    fileprivate struct CutResult {
        fileprivate var log: [FrameOut] = []
        var tCut = 0.0, t2 = 0.0, end = 0.0
        var preErr = 0.0                 // max |target − old grid| (beats) on audio before the cut
        var postErr = 0.0                // max |target − new grid| (beats) on audio frames that must be on it
        var checkedFrames = 0
        var oldEpochSeconds = 0.0        // last audio frame on the pre-cut epoch, s after the cut
        var reseedsOnAudio = 0           // epoch changes seen while the previous frame was on audio
        var exits = 0, entries = 0       // audio ↔ non-audio after the cut
        var firstReseedDrop = Double.infinity  // t of the first frame that left audio on an epoch change
        var reenter = Double.infinity    // first audio frame after `firstReseedDrop` (or after the first exit)
        var settledAt = Double.infinity  // from here on: on audio and < 15 ms from the new grid
        var drops = 0
        var shapedAfterCut = false
        var continuityOK = false
        var line = ""
    }

    fileprivate static func runCut(_ c: CutCase) -> CutResult {
        let sr = 44_100.0
        let p1 = 60 / c.bpm1, p2 = 60 / c.bpm2
        let tStart = 0.5
        let tCut = tStart + 48 * p1               // 12 bars of track 1
        let t2 = tCut + c.offset * p2             // beat 0 of track 2
        let beats2 = c.beats2
        let end = t2 + Double(beats2) * p2
        var g = Gen(sr: sr, seconds: end + 1)
        for b in 0..<48 { let t = tStart + Double(b) * p1; g.kick(at: t); g.hat(at: t + p1 / 2) }
        for b in 0..<beats2 {
            let t = t2 + Double(b) * p2
            g.kick(at: t, amp: c.kickAmp, sweepHz: c.sweep)
            if c.bass {
                g.bassNote(at: t + p2 / 2, hz: 55, length: 0.45 * p2, amp: 0.9)
                if c.hatsOnBass { g.hat(at: t + p2 / 2, amp: 0.3) }
            } else {
                g.hat(at: t + p2 / 2)
            }
        }
        var r = CutResult()
        r.log = run(g, settings: ClockSettings.rekordbox)
        r.tCut = tCut; r.t2 = t2; r.end = end
        let log = r.log
        func fracBeats(_ x: Double) -> Double { x - x.rounded() }  // [-0.5, 0.5]
        func target(_ f: FrameOut) -> Double { f.state.beat + f.diag.phaseErrorBeats }
        let epochAtCut = log.last { $0.t <= tCut }?.feat.audioGridEpoch ?? 0
        r.preErr = log.filter { $0.t <= tCut && $0.state.source == .audio }
            .map { abs(fracBeats(($0.t - tStart) / p1 - target($0))) }.max() ?? 0
        var lastEpoch = epochAtCut
        var firstExit = Double.infinity
        for j in log.indices where log[j].t > tCut {
            let f = log[j], prev = log[j - 1]
            let epochMoved = f.feat.audioGridEpoch != lastEpoch
            if epochMoved {
                if prev.state.source == .audio { r.reseedsOnAudio += 1 }
                lastEpoch = f.feat.audioGridEpoch
            }
            if prev.state.source == .audio && f.state.source != .audio {
                r.exits += 1
                firstExit = min(firstExit, f.t)
                if epochMoved && r.firstReseedDrop == .infinity { r.firstReseedDrop = f.t }
            }
            if prev.state.source != .audio && f.state.source == .audio { r.entries += 1 }
            if f.state.source == .audio && f.feat.audioGridEpoch == epochAtCut && f.t < firstExit {
                r.oldEpochSeconds = f.t - tCut
            }
            // Must be on the new grid: any audio frame following a post-cut grid, and every audio frame after the
            // first post-cut exit (whatever its epoch: a re-entry onto the old grid counts).
            if f.state.source == .audio && (f.feat.audioGridEpoch != epochAtCut || f.t >= firstExit) {
                r.checkedFrames += 1
                r.postErr = max(r.postErr, abs(fracBeats((f.t - t2) / p2 - target(f))))
            }
        }
        let from = r.firstReseedDrop < .infinity ? r.firstReseedDrop : firstExit
        r.reenter = log.first { $0.t > from && $0.state.source == .audio }?.t ?? .infinity
        for f in log.reversed() where f.t < end - 0.5 {
            if f.state.source == .audio && abs(gridErrMs(f, t0: t2, bpm: c.bpm2)) < 15 { r.settledAt = f.t } else { break }
        }
        r.drops = log.last?.diag.audioReseedDrops ?? 0
        r.shapedAfterCut = log.contains { $0.t > tCut && $0.feat.audioGridEpoch != epochAtCut && $0.feat.audioGridKickShapedSinceSeed }
        var back = 0, skips = 0, minR = 9.0, maxR = 0.0
        for j in 1..<log.count {
            let inc = log[j].state.beat - log[j - 1].state.beat
            if inc < 0 { back += 1 }
            if log[j].diag.skippedBeats != 0 { skips += 1 }
            let q = inc / (log[j].state.bpm / 60 * (log[j].t - log[j - 1].t))
            minR = min(minR, q); maxR = max(maxR, q)
        }
        r.continuityOK = back == 0 && skips == 0 && minR >= 0.919 && maxR <= 1.081 && tempoStepsOK(log).ok
        let desc = String(format: "%.0f → %.0f off %.1f, kicks sweep %.0f Hz amp %.2f%@", c.bpm1, c.bpm2, c.offset, c.sweep,
                          c.kickAmp, c.bass ? (c.hatsOnBass ? " + off-beat bass + hats on bass" : " + off-beat bass") : " + off-beat hats")
        r.line = String(format: "E2E MJ-1 cut %@: pre-cut max |target err| %.3f beat; re-seeds while on audio %d, re-seed drops %d; " +
                        "kick-shaped post-cut grid %@; old-epoch audio until cut+%.2f s; drop at cut+%.2f s, re-enter cut+%.2f s " +
                        "(%.2f s off audio); settled < 15 ms at cut+%.2f s; exits %d, entries %d; checked frames %d, max |target − new grid| %.3f beat; continuity %@",
                        desc, r.preErr, r.reseedsOnAudio, r.drops, r.shapedAfterCut ? "yes" : "no", r.oldEpochSeconds,
                        from - tCut, r.reenter - tCut, r.reenter - from, r.settledAt - tCut, r.exits, r.entries,
                        r.checkedFrames, r.postErr, r.continuityOK ? "ok" : "BROKEN")
        return r
    }

    /// MJ-1 repro: on audio at 175 (swept kicks), hard cut into 205 with flat (5 Hz sweep), quiet kicks under a loud
    /// off-beat bassline with an open hat on every bass note. With the 2026-11-18 BeatTracker the old grid stays
    /// usable for a while (presence from the bass / hats), then the monitor re-seeds onto the off-beat bass while
    /// the clock is still on audio. Before the fix the arbiter followed that grid for the rest of the track, ½ beat
    /// off (measured 0.498 beat). Now: dropped on the re-seed frame, never re-entered (no kick-shaped hit on it).
    @Test(arguments: [0.3, 0.6])
    func hardCutOnAudioIntoFlatKicksOffbeatBass(offset: Double) {
        let r = Self.runCut(CutCase(bpm1: 175, bpm2: 205, offset: offset, sweep: 5, kickAmp: 0.35, bass: true, hatsOnBass: true))
        print(r.line)
        #expect(r.preErr < 0.25)
        // Precondition: the tracker re-seeded while the clock was on audio (the MJ-1 path). If audio-dsp changes
        // the tracker so that this scenario no longer reaches it, this fails instead of passing vacuously.
        #expect(r.reseedsOnAudio >= 1)
        #expect(r.drops >= 1)
        #expect(r.postErr < 0.25)
        #expect(r.entries == 0 && r.exits <= 1)
        #expect(r.continuityOK)
        // Separate, pre-existing (reported, not fixed in pass 13): the OLD grid is kept on audio at the old tempo
        // after the cut for as long as the new track's bass / hats keep its presence ≥ the exit threshold — kick
        // confirmation lapses, but nothing the arbiter sees separates that from a valve-entered track whose shaped
        // kicks never confirm. Needs a recency-based kick-backed flag from audio-dsp.
        withKnownIssue("old grid kept on audio after a cut until the tracker re-seeds or coasts (needs a recency kick flag)") {
            #expect(r.oldEpochSeconds < 4)
        }
    }

    /// The same flat-kick track at a nearby slower tempo (190 → 160), with and without hats on the bass. Here the
    /// tracker doesn't re-seed while on audio: the old grid coasts, then re-locks on the new track's off-beats with
    /// the old track's sticky shaped flag. Before the valve-arming fix the valve re-entered that grid (target 0.50
    /// beat off the new grid, 5 entries in 30 s without hats). Now never re-entered.
    @Test(arguments: [false, true])
    func hardCutIntoFlatKicksSlowerTempo(hatsOnBass: Bool) {
        // 200 beats of track 2 (pass 14 MJ-1): long enough for the shaped ratio to sink and cross within the epoch.
        let r = Self.runCut(CutCase(bpm1: 190, bpm2: 160, offset: 0.3, sweep: 5, kickAmp: 0.6, bass: true, hatsOnBass: hatsOnBass,
                                    beats2: 200))
        print(r.line)
        #expect(r.preErr < 0.25)
        #expect(r.postErr < 0.25)
        #expect(r.entries == 0 && r.exits == 1)
        // Measured 1.03 s / 5.14 s (hats): the old grid kept on audio after the cut (the known issue in the test
        // above) until it coasts. A hard bound here as a regression guard for this scenario only.
        #expect(r.oldEpochSeconds < 6)
        #expect(r.continuityOK)
    }

    /// Cut into swept kicks at half the bass level under an off-beat bass + an open hat on every bass note
    /// (175 → 160, offset 0.6). The old grid coasts and the tracker re-locks on the OFF-BEAT (bass + hat) grid.
    /// Before the 2026-11-20 BeatTracker fix a bass-note + hat hit passed the kick-shape check inside that grid's
    /// gate, the shaped flag rose and the valve entered ½ beat off (measured 0.487 beat). Now the sticky
    /// `audioGridKickShapedSinceSeed` needs ≥ 2 kick-shaped hits making up ≥ half of the kick-band hits on the grid,
    /// so the off-beat grid is never flagged, the valve never enters and the clock stays on the internal clock.
    ///
    /// Accepted cost: kicks masked by a louder off-beat bass are never detected as the beat, so for such a track
    /// the clock stays off the tracker's phase until the kick detector can find them (operator can tap). With
    /// follow-tempo-only (user decision 2026-11-20) it runs at the tracker's tempo (→ 160) on its own phase, so
    /// it doesn't drift through the beat. Wrong-phase visuals are worse than a fixed fraction-of-a-beat offset.
    ///
    /// Track 2 is 200 beats (pass 14 MJ-1). Fixed 2026-11-21: the tracker used to raise `audioGridKickConfirmed` on the
    /// off-beat bass grid ~44.8 s after the cut (clock entered 0.486 beat off); `kickConfirmed` now needs the
    /// shaped-share rule. Covers a RE-SEEDED off-beat grid only — a same-epoch re-lock after a long track 1 and
    /// a 3-shaped-hit phase jump on a same-tempo cut are still open (rt-review 15 MAJOR-1/2).
    @Test func hardCutIntoQuietSweptKicksUnderBassAndHats() {
        let r = Self.runCut(CutCase(bpm1: 175, bpm2: 160, offset: 0.6, sweep: 100, kickAmp: 0.5, bass: true, hatsOnBass: true,
                                    beats2: 200))
        print(r.line)
        #expect(r.preErr < 0.25)
        #expect(r.continuityOK)
        let firstAudio = r.log.first { $0.t > r.t2 + 4 && $0.state.source == .audio }?.t ?? r.end  // re-entry (the old grid is left at cut+0.4 s)
        let firstKC = r.log.first { $0.t > r.t2 + 4 && $0.feat.audioGridKickConfirmed }?.t ?? r.end
        let offAudio = r.log.filter { $0.t > r.t2 + 4 && $0.t < min(firstAudio, firstKC) }
        // m1: the tap-to-sync prompt is reachable: an entry block is published while off audio on the locked grid.
        let blocks = offAudio.filter { $0.feat.audioBeatLocked }.map(\.diag.audioEntryBlocked)
        #expect(!blocks.isEmpty && blocks.allSatisfy { $0 == .kick || $0 == .notLocked || $0 == .grid })
        #expect(blocks.contains { $0 == .kick || $0 == .notLocked })
        #expect(r.log.contains { $0.diag.audioEntryBlockedSeconds > 8 })
        // Non-vacuous: the tracker really is locked on a post-cut grid that sits on the off-beat of the new track
        // (the scenario still reaches the dangerous state), measured on its published beat anchors.
        let p2 = 60 / 160.0
        let base = HostTime.host(seconds: 1000)
        let offBeatLocked = r.log.filter { f in
            guard f.t > r.t2 + 4, f.t < r.end - 0.5, f.feat.audioBeatLocked, f.feat.audioBeatHostTime != 0 else { return false }
            let anchor = HostTime.delta(f.feat.audioBeatHostTime, base)
            let ph = (anchor - r.t2) / p2
            return abs(ph - ph.rounded(.down) - 0.5) < 0.15  // anchor within ±0.15 beat of an off-beat
        }
        print("off-beat-locked tracker frames after the cut: \(offBeatLocked.count)")
        #expect(offBeatLocked.count > 60)  // > 1 s of frames locked on the off-beat grid
        // Never flagged; until the tracker's false confirmation: off audio, following the tempo only.
        // Shape thresholds 2.5 / 4.0 dB (user request 2026-11-22, audio-dsp): the off-beat bass grid gets kick-flagged.
        withKnownIssue("thresholds lowered at user request 2026-11-22 — real kicks failed the shape test") {
            #expect(!r.shapedAfterCut)
        }
        #expect(offAudio.allSatisfy { $0.state.source != .audio })
        let following = offAudio.filter { $0.t > r.t2 + 8 }
        let tempoOnlyShare = Double(following.filter { $0.diag.audioTempoOnly }.count) / Double(max(1, following.count))
        let maxTempoDev = following.map { abs($0.state.bpm - 160) }.max() ?? .infinity
        // Not phase-locked to the tracker's off-beat grid: the visual phase is NOT pulled towards the anchors
        // (target − visual stays ~0 on the free-run timeline).
        let maxSlew = following.map { abs($0.diag.phaseErrorBeats) }.max() ?? .infinity
        print(String(format: "masked kicks, tempo-only: %.1f %% of frames from cut+8 s to the first kick confirmation (cut+%.1f s), " +
                     "max |bpm − 160| %.2f, max slew error %.4f beat", tempoOnlyShare * 100, firstKC - r.tCut, maxTempoDev, maxSlew))
        #expect(!following.isEmpty && tempoOnlyShare > 0.9)
        #expect(maxTempoDev < 1)
        #expect(maxSlew < 0.01)
        // Measured at 2.5 / 4.0 dB: 1 entry at cut + 67.8 s, 0.486 beat off (0 entries at 4.0 / 6.5 dB).
        withKnownIssue("thresholds lowered at user request 2026-11-22 — real kicks failed the shape test") {
            #expect(r.entries == 0)
            #expect(r.log.filter { $0.t > r.t2 + 4 && $0.t < r.end - 0.5 }.allSatisfy { $0.state.source != .audio })
            #expect(r.postErr < 0.25)
        }
    }

    /// Control: the same cut into normal swept kicks (off-beat hats, or the off-beat bass + hats). The tracker
    /// re-seeds while on audio; the new grid is not kick-backed on the re-seed frame (its first shaped hit lands a
    /// beat later), so audio is dropped and re-entered through the gate. Bounds from the measurements (see the
    /// printed line): drop → re-entry 1.10 s (hats) / 1.65 s (bass + hats); re-entry ≤ 2.5 s, settled ≤ 4.5 s.
    @Test(arguments: [(0.3, false), (0.6, false), (0.6, true)] as [(Double, Bool)])
    func hardCutOnAudioIntoSweptKicksReenters(offset: Double, bass: Bool) {
        let r = Self.runCut(CutCase(bpm1: 175, bpm2: 205, offset: offset, sweep: 100, kickAmp: 0.9, bass: bass, hatsOnBass: bass))
        print(r.line)
        #expect(r.preErr < 0.25)
        #expect(r.reseedsOnAudio >= 1 && r.drops >= 1)   // precondition: the re-seed-on-audio path
        #expect(r.shapedAfterCut)
        #expect(r.reenter - r.firstReseedDrop <= 2.5)
        #expect(r.settledAt - r.firstReseedDrop <= 4.5)
        #expect(r.postErr < 0.25)
        #expect(r.exits <= 2 && r.entries <= 1)
        #expect(r.continuityOK)
    }

    /// Valve arming cost check (pass 13): the cold-start bass-intro track (at 200 it enters through the valve with
    /// unconfirmed kicks, at 180 kick-confirmed), then a pad-only breakdown of `bdBeats` (the tracker coasts and keeps
    /// the same epoch), then kicks + bass return on the same grid. Arming disarms the valve on the coast; re-entry
    /// must still be quick (the returning kicks confirm). Measured 0.93 / 1.23 s @ 200 and 0.97 / 1.30 s @ 180
    /// (8 / 32 beats), identical with arming disabled.
    @Test(arguments: [8, 32])
    func valveEnteredTrackReentersAfterBreakdown(bdBeats: Int) {
        for bpm in [200.0, 180.0] {
        let sr = 44_100.0, p = 60 / bpm, t0 = 0.3
        let intro = 32, k1 = 48, k2 = 64
        let tKick = t0 + Double(intro) * p, tBd = tKick + Double(k1) * p, tBack = tBd + Double(bdBeats) * p
        let end = tBack + Double(k2) * p
        var g = Gen(sr: sr, seconds: end + 1)
        g.pad(from: t0, to: tKick, amp: 0.12); g.pad(from: tBd, to: tBack, amp: 0.12)
        for b in 0..<(intro + k1 + bdBeats + k2) {
            let t = t0 + Double(b) * p
            let inBd = t >= tBd - 0.01 && t < tBack - 0.01
            if !inBd { g.bassNote(at: t + p / 2, hz: 55, length: 0.45 * p, amp: 0.9) }
            if b >= intro && !inBd { g.kick(at: t) }
        }
        let log = run(g, settings: ClockSettings.rekordbox)
        let e1 = log.first { $0.t >= tKick && $0.state.source == .audio }
        let epochBd = log.last { $0.t < tBd }?.feat.audioGridEpoch ?? 0
        let back = log.first { $0.t >= tBack && $0.state.source == .audio }
        let epochBack = back?.feat.audioGridEpoch ?? 0
        let kcBack = back?.feat.audioGridKickConfirmed ?? false
        let late = log.filter { $0.t > (back?.t ?? end) + 2 && $0.t < end - 0.5 }
        let lateErr = late.map { abs(gridErrMs($0, t0: t0, bpm: bpm)) }.max() ?? .infinity
        let confirmedAnyBack = log.contains { $0.t >= tBack && $0.feat.audioGridKickConfirmed }
        #expect(e1 != nil)
        if bpm == 200 { #expect(e1?.feat.audioGridKickConfirmed == false) }  // m3: the valve path, not vacuous
        #expect(epochBack == epochBd)                               // same grid: the case arming could cost
        // pass 16 MJ-A: entry through the kick path needs the confirmation held 1 beat (+ the 0.5 s health hold).
        // Measured re-entry 1.97–2.45 s (was 0.93–1.30 s without the hold).
        #expect((back?.t ?? .infinity) - tBack <= 3)
        #expect(lateErr < 15)
        print(String(format: "E2E valve-after-breakdown @ %.0f, %d-beat breakdown: first entry %.2f s after kicks (kc %@); epoch before bd %d, at re-entry %d; re-entry %.2f s after kicks return (kc %@), any kc after return %@; late err %.1f ms",
                     bpm, bdBeats, (e1?.t ?? .infinity) - tKick, (e1?.feat.audioGridKickConfirmed ?? false) ? "y" : "n", Int(epochBd), Int(epochBack), (back?.t ?? .infinity) - tBack, kcBack ? "y" : "n", confirmedAnyBack ? "y" : "n", lateErr))
        }
    }

    /// pass 14 MAJOR-3: unsynced DJ blend drifting apart, 190 vs 192 BPM for 40 s (pattern of
    /// `TrackerEvalTests.driftingBlend190vs192`): the kick streams slide through each other and the tracker hops
    /// between them, re-seeding while on audio. Each re-seed without kick backing costs 1.1–1.7 s on the internal
    /// clock (accepted, user 2026-11-20). Measures re-seed drops and the audio share; asserts continuity and that
    /// audio frames sit on either grid.
    @Test func driftingBlend190vs192Flapping() {
        let sr = 44_100.0, dur = 40.0, t0 = 0.3
        var g = Gen(sr: sr, seconds: t0 + dur + 1)
        let pa = 60 / 190.0, pb = 60 / 192.0, tb0 = t0 + 0.32
        var gridA: [Double] = [], gridB: [Double] = []
        var t = t0
        while t < t0 + dur { g.kick(at: t); g.hat(at: t + pa / 2); gridA.append(t); t += pa }
        t = tb0
        while t < t0 + dur { g.kick(at: t, amp: 0.8); gridB.append(t); t += pb }
        let log = run(g, settings: ClockSettings.rekordbox)
        var back = 0, skips = 0, minR = 9.0, maxR = 0.0
        for j in 1..<log.count {
            let inc = log[j].state.beat - log[j - 1].state.beat
            if inc < 0 { back += 1 }
            if log[j].diag.skippedBeats != 0 { skips += 1 }
            let q = inc / (log[j].state.bpm / 60 * (log[j].t - log[j - 1].t))
            minR = min(minR, q); maxR = max(maxR, q)
        }
        func nearestErrMs(_ f: FrameOut, _ grid: [Double], _ p: Double) -> Double {
            // phase of the visual beat vs the grid's beat phase at f.t (mod 1 beat)
            guard let first = grid.first else { return .infinity }
            let d = (f.t - first) / p - f.state.beat
            return abs(d - d.rounded()) * p * 1000
        }
        let w = log.filter { $0.t > t0 + 5 && $0.t < t0 + dur - 0.5 }
        let onAudio = w.filter { $0.state.source == .audio }
        let share = Double(onAudio.count) / Double(max(1, w.count))
        // pass 15: the error on ALL audio frames (also while slewing onto a grid), not only locked ones.
        let errs = onAudio.map { min(nearestErrMs($0, gridA, pa), nearestErrMs($0, gridB, pb)) }
        let maxErr = errs.max() ?? 0
        let p99Err = errs.sorted()[min(errs.count - 1, errs.count * 99 / 100)]
        let steps = tempoStepsOK(log)
        let drops = log.last?.diag.audioReseedDrops ?? 0
        let epochs = Set(w.map(\.feat.audioGridEpoch)).count
        let tempoOnly = w.filter { $0.diag.audioTempoOnly }.count
        print(String(format: "E2E drifting blend 190 vs 192: audio share %.1f %% (after 5 s), re-seed drops %d, epochs seen %d, tempo-only frames %.1f %%, " +
                     "audio frames vs either grid max %.1f ms / p99 %.1f ms, rate %.3f…%.3f, tempo steps free %.2e / leave %.4f",
                     share * 100, drops, epochs, Double(tempoOnly) / Double(max(1, w.count)) * 100, maxErr, p99Err, minR, maxR,
                     steps.worstFree, steps.worstLeave))
        #expect(back == 0 && skips == 0 && minR >= 0.919 && maxR <= 1.081)
        #expect(steps.ok)
        #expect(share >= 0.9)
        #expect(drops <= 3)
        // All audio frames incl. those slewing between the two grids (they lie 0.32 s ≈ 1 beat apart and drift):
        // measured max 90.4 ms / p99 77.5 ms.
        #expect(maxErr < 100)
        #expect(p99Err < 85)
    }

    /// pass 15 MAJOR-2 repro (arbiter side, defence in depth): same tempo, no offset (160 → 160 at the exact beat),
    /// quiet kicks under a louder off-beat bass + hats. The tracker may phase-jump onto the off-beat while on
    /// audio, inheriting the shaped flag; the arbiter drops audio on any re-seed without a kick confirmation, so
    /// the clock never follows the off-beat grid (tempo only until confirmed).
    @Test func sameTempoCutIntoMaskedKicksNoOffbeatAudio() {
        let r = Self.runCut(CutCase(bpm1: 160, bpm2: 160, offset: 0.0, sweep: 100, kickAmp: 0.5, bass: true, hatsOnBass: true,
                                    beats2: 200))
        print(r.line)
        let p2 = 60 / 160.0
        let offBeatAudio = r.log.filter { f in
            guard f.t > r.tCut, f.state.source == .audio else { return false }
            let d = (f.t - r.t2) / p2 - (f.state.beat + f.diag.phaseErrorBeats)
            return abs(d - d.rounded()) > 0.25
        }
        print(String(format: "same-tempo masked cut: off-beat audio frames %d, re-seeds on audio %d, drops %d, tempo-only frames %d",
                     offBeatAudio.count, r.reseedsOnAudio, r.drops, r.log.filter { $0.diag.audioTempoOnly }.count))
        let ok = r.continuityOK, pre = r.preErr, post = r.postErr, nOff = offBeatAudio.count
        #expect(pre < 0.25)
        #expect(ok)
        #expect(r.reseedsOnAudio == 0 || r.drops >= r.reseedsOnAudio)  // the arbiter side: every unconfirmed re-seed on audio dropped
        // pass 16 MJ-B: hard asserts (deterministic input). The arbiter needs a 2-beat held confirmation to enter.
        #expect(nOff == 0)
        #expect(post < 0.25)
    }
}

// MARK: - rkbx_link end to end (real analyzer + a fake rkbx receiver following the same grid)

/// Fake rkbx_link receiver: 60 Hz packets on rekordbox's grid (beat 0 = downbeat at `t0`), `lead` s ahead of the
/// audio, until `stopAt`.
private final class GridRkbx: RkbxSource {
    let t0: Double, bpm: Double, lead: Double, stopAt: Double, base: UInt64
    var snap = RkbxSnapshot()
    init(t0: Double, bpm: Double, lead: Double, stopAt: Double, base: UInt64) {
        self.t0 = t0; self.bpm = bpm; self.lead = lead; self.stopAt = stopAt; self.base = base
        snap.status = .listening
    }
    func latestSnapshot() -> RkbxSnapshot { snap }
    func update(_ t: Double) {
        guard t < stopAt else { return }
        let tp = (t * 60).rounded(.down) / 60
        snap.status = .receiving
        snap.anchorHostTime = base + HostTime.host(seconds: tp)
        snap.lastPacketHostTime = snap.anchorHostTime
        snap.anchorBeat = (tp + lead - t0) * bpm / 60
        snap.bpm = bpm
        snap.period = 4
        snap.beatPackets &+= 1
    }
}

extension ClockE2ETests {
    /// 175 BPM distorted kicks (12 bars) → 8-bar pad breakdown → kicks again; rkbx_link runs 12 ms ahead of the
    /// tapped audio and quits 4 bars before the end. Expected: rkbx drives (after agreeing with the confirmed audio
    /// grid), keeps the beat and bar through the breakdown where audio alone would coast, learns the +12 ms offset,
    /// and when it quits the clock is back on audio within 0.3 s. Continuity like `continuityOK`, plus: whole-beat
    /// skips only at beat boundaries (bar alignment), and no BPM step on rkbx frames (≤ 10 %/s slew, none at entry).
    @Test func rkbxDrivesThroughBreakdownThenFallsBackToAudio() {
        let sr = 44_100.0, bpm = 175.0, p = 60 / bpm
        let tStart = 0.5
        let tBreak = tStart + 48 * p, tBack = tBreak + 32 * p, end = tBack + 48 * p
        let tStop = end - 16 * p
        var g = Gen(sr: sr, seconds: end + 1)
        for b in 0..<48 { let t = tStart + Double(b) * p; g.kick(at: t); g.hat(at: t + p / 2) }
        g.pad(from: tBreak, to: tBack)
        for b in 0..<48 { let t = tBack + Double(b) * p; g.kick(at: t); g.hat(at: t + p / 2) }
        let base = HostTime.host(seconds: 1000)
        let rk = GridRkbx(t0: tStart, bpm: bpm, lead: 0.012, stopAt: tStop, base: base)
        // Same frame loop as `run`, with the fake receiver updated before each frame.
        let analyzer = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: sr))
        var feats: [AudioFeatures] = []
        var i = 0
        g.buf.withUnsafeBufferPointer { b in
            while i < b.count {
                let n = min(512, b.count - i)
                analyzer.process(b.baseAddress! + i, count: n, firstSampleHostTime: base + HostTime.host(seconds: Double(i) / sr)) { feats.append($0) }
                i += n
            }
        }
        let arb = ClockArbiter(link: nil, settings: .rekordbox, rkbx: rk)
        var log: [FrameOut] = []
        var k = 0
        var cur = AudioFeatures()
        for f in 1..<Int(g.duration * 60) - 2 {
            let t = Double(f) / 60
            while k < feats.count, HostTime.delta(feats[k].hostTime, base) <= t - 0.02 { cur = feats[k]; k += 1 }
            rk.update(t)
            let s = arb.state(at: base + HostTime.host(seconds: t), audio: cur)
            log.append(FrameOut(t: t, state: s, diag: arb.diagnostics, feat: cur))
        }
        let breakdown = log.filter { $0.t > tBreak + 2 && $0.t < tBack }
        #expect(breakdown.allSatisfy { $0.state.source == .rkbx }, "breakdown sources: \(Set(breakdown.map { "\($0.state.source)" }))")
        let verified = log.first { $0.state.source == .rkbx && !$0.diag.rkbxUnverified && $0.diag.rkbxAudioReference }
        #expect(verified != nil && verified!.t < tBreak)
        let beforeStop = log.filter { $0.t > tBack + 4 && $0.t < tStop }
        #expect(beforeStop.allSatisfy { $0.state.source == .rkbx && abs(gridErrMs($0, t0: tStart, bpm: bpm)) < 5 })
        // bar alignment: beat 0 of the visual bar on rekordbox's downbeat
        #expect(beforeStop.allSatisfy { abs(fracBar($0.state.beat - ($0.t - tStart) / p)) < 0.02 })
        let offset = log.last { $0.t < tStop }!.diag.rkbxAudioOffsetMs
        #expect(offset > 5 && offset < 20, "learned offset \(offset) ms")
        let off = log.first { $0.t >= tStop && $0.state.source != .rkbx }
        #expect(off != nil && off!.t - tStop <= 0.3 && off!.state.source == .audio)
        #expect(log.filter { $0.t > tStop && $0.t < end - 0.5 }.allSatisfy { abs(gridErrMs($0, t0: tStart, bpm: bpm)) < 8 })
        // Continuity
        var back = 0, badSkips = 0, minR = 9.0, maxR = 0.0, worstStep = 0.0
        for j in 1..<log.count {
            let skip = log[j].diag.skippedBeats
            if skip != 0, skip != skip.rounded() || floor(log[j].state.beat - skip) <= floor(log[j - 1].state.beat) { badSkips += 1 }
            let inc = log[j].state.beat - log[j - 1].state.beat - skip
            if inc < 0 { back += 1 }
            let q = inc / (log[j].state.bpm / 60 * (log[j].t - log[j - 1].t))
            minR = min(minR, q); maxR = max(maxR, q)
            if log[j].state.source == .rkbx {
                let step = abs(log[j].state.bpm / log[j - 1].state.bpm - 1)
                worstStep = max(worstStep, log[j - 1].state.source == .rkbx ? step - 0.1 * min(log[j].t - log[j - 1].t, 0.05) * 1.000001 : step)
            }
        }
        let continuityOK = back == 0 && badSkips == 0 && minR >= 0.919 && maxR <= 1.081 && worstStep <= 1e-9
        print(String(format: "E2E rkbx: verified at %.2f s, learned offset %.1f ms, off rkbx %.3f s after stop; rate %.4f…%.4f, worst bpm step %.2e; continuity %@",
                     verified?.t ?? -1, offset, (off?.t ?? 99) - tStop, minR, maxR, worstStep, continuityOK ? "ok" : "BROKEN"))
        #expect(continuityOK)
    }
}

/// x wrapped into [-2, 2) (bar position difference, quantum 4).
private func fracBar(_ x: Double) -> Double { x - 4 * (x / 4).rounded() }
