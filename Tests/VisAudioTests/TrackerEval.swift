// Beat-tracker evaluation harness: synthetic "tracks" with a tempo map and ground-truth beat grid, and the
// metrics used to judge the tracker as the rekordbox profile's MAIN clock.
// All signals are generated in code (deterministic LCG), nothing is read from disk.
import Foundation
@testable import VisAudio
import VisCore

enum DrumPattern {
    /// Kick every beat, off-beat hats, a snare on the last 16th of every 2nd beat (hardcore/techno).
    case fourOnFloor
    /// Half-time feel at the nominal tempo: kick on beat 1, snare on beat 3, hats on every 8th.
    case halfTime
    /// Drum & bass style: kick on 1 and the "and" of 2, snares on 2 and 4, hats on 8ths.
    case dnb
    /// Techno with a rolling bass on the 2nd–4th 16th of every beat (low band filled between kicks).
    case rollingBass
    /// Kick only on beats 1 and 3 of the bar and nothing else percussive (sparse half-time intro).
    case kickOnOneAndThree
    /// No kick, no hats: pad + (optional) acid; snare roll build-up in the last 2 bars.
    case breakdown
    /// Kick every beat, nothing else (used to inject the acid alone or test sparse material).
    case kickOnly
    /// No drums at all (acid-only intro).
    case none
    /// Breakdown (pad, no kick/hats/snare roll) with a sustained bass note on every off-beat (half a beat after
    /// each beat, 45 % of a beat long) at `offbeatBassAmp`: kick-band energy at near-kick level, off the grid.
    case breakdownOffbeatBass
}

struct Section {
    var beats: Int
    /// Tempo at the start of the section and, if `rampTo` is set, the end tempo of a linear ramp over
    /// `rampSeconds` that starts `rampDelay` s into the section.
    var bpm: Double
    var rampTo: Double? = nil
    var rampSeconds: Double = 3
    var rampDelay: Double = 0
    /// Short pitch-bend nudges: (time into the section, tempo factor, duration).
    var nudges: [(at: Double, factor: Double, seconds: Double)] = []
    var pattern: DrumPattern = .fourOnFloor
    var acidAmp: Float = 0.45
    /// Accent (louder, brighter) every N 16ths: 3 = dotted 8ths, 6 = dotted quarters, 4 = on every beat.
    var acidAccentEvery: Int = 3
    /// Heavier kick distortion (drive) and longer tonal tail.
    var kickDrive: Float = 25
    /// Kick body decay τ (s) and level (linear) — a tight techno kick is ~0.06 s.
    var kickDecay: Double = 0.16
    var kickGain: Float = 1
    /// Share (0–1) of the kicks rendered with a flat pitch (5 Hz sweep), so they fail the kick-shape test.
    /// Deterministic: kick n is flat when (n·7) mod 10 < share·10.
    var flatKickShare: Double = 0
    /// Gap (s) before the section (a "hard cut" lands on an arbitrary phase).
    var leadGap: Double = 0
    /// Level of the off-beat bass in `.breakdownOffbeatBass`.
    var offbeatBassAmp: Float = 0.6
    /// Pitch of that bass (Hz).
    var offbeatBassHz: Double = 55
    /// Length of each off-beat bass note (beats; ≥ 1 = legato, the next note starts over the tail of this one) and
    /// its envelope decay τ (beats; 0 = flat).
    var offbeatBassLength: Double = 0.45
    var offbeatBassDecay: Double = 0
    /// `.breakdownOffbeatBass` rhythm: first note at `offbeatBassStart` beats, then every `offbeatBassStride` beats
    /// (0.5/1 = off-beat; 0/0.75 = dotted 8ths; 0/1.333 = 3 against 4).
    var offbeatBassStart: Double = 0.5
    var offbeatBassStride: Double = 1
    /// `.breakdownOffbeatBass` timbre: false = sine(+2nd harmonic) note, true = filter-envelope pluck (saw through a
    /// closing low-pass: 90–180 Hz energy at the attack moves below 90 Hz — a "pitch drop" look-alike).
    var offbeatBassPluck = false
    /// `.breakdownOffbeatBass` timbre: a bright saw through a fixed 600 Hz two-pole low-pass (a low 303 line with its
    /// saw edges intact). Overrides `offbeatBassPluck`.
    var offbeatBassSaw = false
    /// `.breakdownOffbeatBass`: an open hat (amp 0.3) / a clap on every bass note.
    var hatsOnBass = false
    var clapsOnBass = false
    /// Any pattern: extra hats every `hatsStride` beats from `hatsOffset` (e.g. 0/0.25 = 16ths, 0/0.5 = 8ths,
    /// 0/1 = on every beat). nil = none.
    var hatsStride: Double? = nil
    var hatsOffset: Double = 0
    /// `.breakdownOffbeatBass`: a hat on every beat from this beat of the section on (nil = no hats).
    var onbeatHatsFrom: Int? = nil
    /// Kick pitch sweep (Hz above the 55 Hz body at the attack; 165 = 220 → 55 Hz). Small = almost no pitch drop.
    var kickSweep: Double = 165
}

/// A synthetic DJ set rendered sample by sample.
struct SyntheticTrack {
    var synth: Synth
    /// Ground-truth beat times (s), every beat of every section, including beats of breakdowns.
    var beats: [Double] = []
    /// Tempo at each beat (BPM, instantaneous).
    var beatBPM: [Double] = []
    var kicks: [Double] = []
    /// (start, end, nominal BPM at the end) of each section.
    var sections: [(start: Double, end: Double, bpm: Double)] = []

    /// Sum of two tracks (a DJ blend), mastered together. Sections = `a`'s; truth beats = both grids (locking
    /// to either track's kicks is correct), tempo per beat from the merged grid.
    static func blend(_ a: SyntheticTrack, _ b: SyntheticTrack, levelDBFS: Float = -24) -> SyntheticTrack {
        var r = a
        for i in r.synth.buf.indices where i < b.synth.buf.count { r.synth.buf[i] += b.synth.buf[i] }
        let merged = (zip(a.beats, a.beatBPM).map { ($0, $1) } + zip(b.beats, b.beatBPM).map { ($0, $1) }).sorted { $0.0 < $1.0 }
        r.beats = merged.map { $0.0 }; r.beatBPM = merged.map { $0.1 }
        r.synth.normalize(toDBFS: levelDBFS)
        return r
    }

    init(_ secs: [Section], sampleRate: Double = 44_100, start: Double = 0.3, levelDBFS: Float = -24,
         masterDrive: Float = 1.5, seed: UInt64 = 7) {
        // Pass 1: the beat grid.
        var t = start
        var plan: [(t: Double, period: Double, sec: Int, idx: Int)] = []
        var secTimes: [(Double, Double, Double)] = []
        for (si, s) in secs.enumerated() {
            t += s.leadGap
            let t0 = t
            var lastBPM = s.bpm
            for b in 0..<s.beats {
                let into = t - t0
                var bpm = s.bpm
                if let r = s.rampTo {
                    let x = min(1, max(0, (into - s.rampDelay) / s.rampSeconds))
                    bpm = s.bpm + (r - s.bpm) * x
                }
                // Integrate nudges over the beat (piecewise): the beat period stretches by the bend.
                var period = 60 / bpm
                for n in s.nudges where into + period > n.at && into < n.at + n.seconds {
                    let ov = min(into + period, n.at + n.seconds) - max(into, n.at)
                    // Over the bent part, music advances `factor` beats per nominal beat-time.
                    period -= ov * (1 - 1 / n.factor)
                }
                plan.append((t, period, si, b))
                lastBPM = bpm
                t += period
            }
            secTimes.append((t0, t, lastBPM))
        }
        let total = t + 0.5
        synth = Synth(sampleRate: sampleRate, seconds: total)
        synth.rng = LCG(seed: seed)
        sections = secTimes.map { (start: $0.0, end: $0.1, bpm: $0.2) }

        // Pass 2: drums.
        for p in plan {
            let s = secs[p.sec]
            let P = p.period
            beats.append(p.t); beatBPM.append(60 / P)
            func kick(_ x: Double) {
                let flat = Double((kicks.count * 7) % 10) < s.flatKickShare * 10
                synth.hardKick(at: x, amp: 0.9 * s.kickGain, drive: s.kickDrive, length: min(0.35, P * 0.85), decay: s.kickDecay,
                               sweep: flat ? 5 : s.kickSweep)
                kicks.append(x)
            }
            switch s.pattern {
            case .fourOnFloor:
                kick(p.t)
                synth.hat(at: p.t + P / 2)
                if p.idx % 2 == 1 { synth.snare(at: p.t + P * 0.75, amp: 0.35) }
            case .halfTime:
                if p.idx % 4 == 0 { kick(p.t) }
                if p.idx % 4 == 2 { synth.snare(at: p.t, amp: 0.6) }
                synth.hat(at: p.t); synth.hat(at: p.t + P / 2, amp: 0.18)
            case .dnb:
                if p.idx % 4 == 0 { kick(p.t) }
                if p.idx % 4 == 1 { synth.snare(at: p.t, amp: 0.6); kick(p.t + P * 1.5) }
                if p.idx % 4 == 3 { synth.snare(at: p.t, amp: 0.6) }
                synth.hat(at: p.t); synth.hat(at: p.t + P / 2, amp: 0.18)
            case .rollingBass:
                kick(p.t)
                synth.hat(at: p.t + P / 2)
                for k in 1...3 { synth.bassNote(at: p.t + Double(k) * P / 4, hz: 49, length: P / 4 * 0.8, amp: 0.35) }
            case .kickOnOneAndThree:
                if p.idx % 2 == 0 { kick(p.t) }
            case .breakdown:
                // Pad over the whole beat; snare roll in the last 8 beats (8ths, then 16ths in the last 4).
                synth.pad(from: p.t, to: p.t + P, amp: 0.12)
                let left = s.beats - p.idx
                if left <= 8 {
                    let div = left <= 4 ? 4 : 2
                    for k in 0..<div { synth.snare(at: p.t + Double(k) * P / Double(div), amp: 0.25 * Float(9 - left) / 8) }
                }
            case .kickOnly:
                kick(p.t)
            case .breakdownOffbeatBass:
                synth.pad(from: p.t, to: p.t + P, amp: 0.12)
                // Notes of the rhythm that start inside this beat (section-relative beat positions).
                let stride = max(0.1, s.offbeatBassStride)
                var n = max(0, ((Double(p.idx) - s.offbeatBassStart) / stride).rounded(.up))
                while s.offbeatBassStart + n * stride < Double(p.idx + 1) {
                    let pos = s.offbeatBassStart + n * stride
                    let t = p.t + (pos - Double(p.idx)) * P
                    if s.offbeatBassSaw {
                        synth.sawBass(at: t, hz: s.offbeatBassHz, length: P * s.offbeatBassLength, amp: s.offbeatBassAmp)
                    } else if s.offbeatBassPluck {
                        synth.pluckBass(at: t, hz: s.offbeatBassHz, length: P * s.offbeatBassLength, amp: s.offbeatBassAmp)
                    } else {
                        synth.bassNote(at: t, hz: s.offbeatBassHz, length: P * s.offbeatBassLength, amp: s.offbeatBassAmp,
                                       decay: s.offbeatBassDecay * P)
                    }
                    if s.hatsOnBass { synth.hat(at: t, amp: 0.3) }
                    if s.clapsOnBass { synth.clap(at: t) }
                    n += 1
                }
                if let h = s.onbeatHatsFrom, p.idx >= h { synth.hat(at: p.t) }
            case .none:
                break
            }
            if let hs = s.hatsStride, hs > 0.05 {
                var n = max(0, ((Double(p.idx) - s.hatsOffset) / hs).rounded(.up))
                while s.hatsOffset + n * hs < Double(p.idx + 1) {
                    synth.hat(at: p.t + (s.hatsOffset + n * hs - Double(p.idx)) * P, amp: 0.22)
                    n += 1
                }
            }
        }
        // Pass 3: acid (16th steps on the grid of each section).
        var si = 0
        while si < secs.count {
            let s = secs[si]
            if s.acidAmp > 0 {
                var steps: [Double] = []
                for p in plan where p.sec == si { for k in 0..<4 { steps.append(p.t + Double(k) * p.period / 4) } }
                if let last = plan.last(where: { $0.sec == si }) { steps.append(last.t + last.period) }
                synth.acidSteps(steps, notes: [55, 55, 110, 55, 82.4, 55, 110, 65.4, 55, 73.4, 55, 110, 98, 55, 82.4, 61.7],
                                amp: s.acidAmp, q: 12, accentEvery: s.acidAccentEvery) { t in 900 * pow(2, 1.6 * sin(2 * .pi * t / 3.1)) }
            }
            si += 1
        }
        // Mastering: glue with a soft clipper, then set the level of a rekordbox master tap.
        var pk: Float = 0
        for x in synth.buf { pk = max(pk, abs(x)) }
        if pk > 0, masterDrive > 0 {
            let d = masterDrive, norm = tanhf(d)
            for i in synth.buf.indices { synth.buf[i] = tanhf(d * synth.buf[i] / pk) / norm }
        }
        synth.normalize(toDBFS: levelDBFS)
    }

    func bpm(at t: Double) -> Double {
        var lo = 0
        for (i, b) in beats.enumerated() where b <= t { lo = i }
        return beatBPM.isEmpty ? 0 : beatBPM[lo]
    }
}

extension Synth {
    /// Gabber/hardcore kick: 220→55 Hz sweep, hard drive, a long tonal tail that leaks into the mids.
    mutating func hardKick(at t0: Double, amp: Float = 0.9, drive: Float = 25, length: Double = 0.3, decay: Double = 0.16,
                           sweep: Double = 165) {
        let s0 = Int(t0 * sr), n = Int(length * sr)
        var phase = 0.0
        for i in 0..<n where s0 + i >= 0 && s0 + i < buf.count {
            let t = Double(i) / sr
            let f = 55 + sweep * exp(-t / 0.025)
            phase += 2 * .pi * f / sr
            let env = Float(exp(-t / decay)) * min(1, Float(t / 0.0008))
            let x = Float(sin(phase)) * env
            // drive + hard clip (only for distorted kicks; drive ≤ 3 = clean techno kick)
            var y = drive > 3 ? max(-0.8, min(0.8, tanhf(drive * x) / tanhf(drive))) / 0.8 : tanhf(drive * x) / tanhf(drive)
            if t < 0.003 { y += 0.4 * rng.next() * Float(1 - t / 0.003) }
            buf[s0 + i] += amp * y * min(1, Float((length - t) / 0.01))
        }
    }

    /// Short sub/bass note (rolling techno bass).
    mutating func bassNote(at t0: Double, hz: Double, length: Double, amp: Float, decay: Double = 0) {
        let s0 = Int(t0 * sr), n = Int(length * sr)
        for i in 0..<n where s0 + i < buf.count {
            let t = Double(i) / sr
            let env = Float(min(1, t / 0.004) * min(1, (length - t) / 0.01) * (decay > 0 ? exp(-t / decay) : 1))
            let x = sin(2 * .pi * hz * t) + 0.3 * sin(4 * .pi * hz * t)
            buf[s0 + i] += amp * Float(x) * env
        }
    }

    /// Filter-envelope bass pluck: a saw at `hz` through two one-pole low-passes whose cutoff closes from ≈ 400 Hz to
    /// 80 Hz (τ 30 ms), so the 2nd–3rd harmonics (90–180 Hz) fade while the fundamental stays: the kick band's energy
    /// moves below 90 Hz like a kick's pitch drop, with no broadband click.
    mutating func pluckBass(at t0: Double, hz: Double, length: Double, amp: Float) {
        let s0 = Int(t0 * sr), n = Int(length * sr)
        var ph = 0.0, y1 = 0.0, y2 = 0.0
        for i in 0..<n where s0 + i >= 0 && s0 + i < buf.count {
            let t = Double(i) / sr
            ph += hz / sr; if ph >= 1 { ph -= 1 }
            let x = 2 * ph - 1
            let fc = 80 + 320 * exp(-t / 0.03)
            let a = 1 - exp(-2 * .pi * fc / sr)
            y1 += a * (x - y1); y2 += a * (y1 - y2)
            let env = min(1, t / 0.004) * min(1, (length - t) / 0.01)
            buf[s0 + i] += amp * 1.6 * Float(y2 * env)
        }
    }

    /// Low saw bass (303 line without filter envelope): naive saw through a fixed 600 Hz two-pole low-pass, so its
    /// waveform edges leave a little energy up to several kHz at every note start.
    mutating func sawBass(at t0: Double, hz: Double, length: Double, amp: Float) {
        let s0 = Int(t0 * sr), n = Int(length * sr)
        var ph = 0.0, y1 = 0.0, y2 = 0.0
        let a = 1 - exp(-2 * .pi * 600 / sr)
        for i in 0..<n where s0 + i >= 0 && s0 + i < buf.count {
            let t = Double(i) / sr
            ph += hz / sr; if ph >= 1 { ph -= 1 }
            y1 += a * ((2 * ph - 1) - y1); y2 += a * (y1 - y2)
            let env = min(1, t / 0.002) * min(1, (length - t) / 0.005)
            buf[s0 + i] += amp * Float(y2 * env)
        }
    }

    /// Clap: three short noise bursts 10 ms apart, band-passed around 1–3 kHz, then a 60 ms tail.
    mutating func clap(at t0: Double, amp: Float = 0.35) {
        let s0 = Int(t0 * sr), n = Int(0.09 * sr)
        var bp1 = Biquad.highpass(900, q: 0.7, sr: sr), bp2 = Biquad.lowpass(3500, q: 0.7, sr: sr)
        for i in 0..<n where s0 + i < buf.count {
            let t = Double(i) / sr
            let burst = t < 0.03 ? Float(exp(-(t.truncatingRemainder(dividingBy: 0.01)) / 0.002)) : Float(0.6 * exp(-(t - 0.03) / 0.02))
            buf[s0 + i] += amp * bp2.run(bp1.run(rng.next())) * burst
        }
    }

    /// Sustained detuned-saw pad, low-passed (no transients).
    mutating func pad(from t0: Double, to t1: Double, amp: Float) {
        let s0 = Int(t0 * sr), s1 = min(buf.count, Int(t1 * sr))
        guard s1 > s0 else { return }
        for s in s0..<s1 {
            let t = Double(s) / sr
            var x = 0.0
            for (f, d) in [(220.0, 1.0), (277.2, 1.003), (329.6, 0.997)] {
                let ph = (f * d * t).truncatingRemainder(dividingBy: 1)
                x += 2 * ph - 1
            }
            buf[s] += amp * Float(x / 3)
        }
    }

    /// 303 line with explicit step boundaries (follows tempo changes). `steps` = step start times; the last
    /// entry is the end of the last step.
    mutating func acidSteps(_ steps: [Double], notes: [Double], amp: Float, q: Double, accentEvery: Int = 3,
                            cutoff: (Double) -> Double) {
        guard steps.count >= 2 else { return }
        var f1 = Biquad.lowpass(500, q: q, sr: sr), f2 = Biquad.lowpass(500, q: 0.7, sr: sr)
        var ph = 0.0
        for k in 0..<(steps.count - 1) {
            let a = Int(steps[k] * sr), b = min(buf.count, Int(steps[k + 1] * sr))
            guard b > a else { continue }
            let len = Double(b - a) / sr
            let freq = notes[k % notes.count]
            let accent: Float = k % accentEvery == 0 ? 1.3 : 1
            for s in a..<b {
                let tn = Double(s - a) / sr
                ph += freq / sr; if ph >= 1 { ph -= 1 }
                if (s - a) % 32 == 0 {
                    let c = min(cutoff(Double(s) / sr) * (k % accentEvery == 0 ? 1.6 : 1), sr * 0.4)
                    f1.setLowpass(c, q: q, sr: sr); f2.setLowpass(c, q: 0.7, sr: sr)
                }
                let off = len * 0.8
                let gate = Float(tn < off ? min(1, tn / 0.002) : max(0, 1 - (tn - off) / 0.003))
                buf[s] += amp * accent * f2.run(f1.run(Float(2 * ph - 1))) * gate
            }
        }
    }
}

/// Clock-quality metrics of one run over a time window, against the truth grid.
struct ClockEval: CustomStringConvertible {
    var lockTime: Double?          // s after window start: from here on tempo ±1 % and next-beat error ≤ 25 ms
    var medianPhaseMs: Double = 0  // |error| of the predicted next beat, hops after lock
    var p95PhaseMs: Double = 0
    var biasMs: Double = 0         // mean signed error (+ = predicted beat late)
    var octaveRate: Double = 0     // fraction of hops (after `settle` s) reading ×2 or ×½ the truth
    var otherErrRate: Double = 0   // fraction reading something else wrong (> 3 %, not an octave), incl. 0
    var bpmStd: Double = 0         // std of BPM error after lock (jitter)
    var finalBPM: Double = 0
    var finalConf: Float = 0
    var minConfAfterLock: Float = 0
    var hops = 0

    var description: String {
        String(format: "lock %@  phase med %.1f / p95 %.1f ms  bias %+.1f ms  oct %.0f%%  other %.0f%%  bpmσ %.2f  final %.2f conf %.2f",
               lockTime.map { String(format: "%5.2f s", $0) } ?? " none ", medianPhaseMs, p95PhaseMs, biasMs,
               octaveRate * 100, otherErrRate * 100, bpmStd, finalBPM, finalConf) + String(format: " minConf %.2f", minConfAfterLock)
    }

    static func percentile(_ xs: [Double], _ p: Double) -> Double {
        guard !xs.isEmpty else { return 0 }
        let s = xs.sorted()
        return s[min(s.count - 1, Int((Double(s.count - 1) * p).rounded()))]
    }

    /// Error (s) of the first predicted beat at/after `now` against the nearest true beat.
    static func nextBeatError(_ f: AudioFeatures, now: Double, truth: [Double]) -> Double? {
        guard f.audioBPM > 0, f.audioBeatHostTime != 0 else { return nil }
        let b0 = AnalysisRun.seconds(f.audioBeatHostTime)
        let P = 60 / f.audioBPM
        let k = max(0, ((now - b0) / P).rounded(.up))
        let pred = b0 + k * P
        // nearest truth beat (binary search)
        var lo = 0, hi = truth.count - 1
        while hi - lo > 1 { let m = (lo + hi) / 2; if truth[m] <= pred { lo = m } else { hi = m } }
        let e0 = pred - truth[lo], e1 = pred - truth[hi]
        return abs(e0) < abs(e1) ? e0 : e1
    }

    /// `window`: absolute seconds. `settle`: s after window start before octave/other-error counting.
    init(run: AnalysisRun, track: SyntheticTrack, window: ClosedRange<Double>, settle: Double = 8,
         phaseTolMs: Double = 25, tempoTolPercent: Double = 1) {
        var rows: [(t: Double, bpm: Double, truth: Double, err: Double?, conf: Float)] = []
        for f in run.features {
            let t = AnalysisRun.seconds(f.hostTime)
            // The last 0.5 s has no "next true beat" when the window ends the track.
            guard window.contains(t), t <= window.upperBound - 0.5 else { continue }
            let tb = track.bpm(at: t)
            rows.append((t, f.audioBPM, tb, Self.nextBeatError(f, now: t, truth: track.beats), f.audioTempoConfidence))
            finalBPM = f.audioBPM; finalConf = f.audioTempoConfidence
        }
        hops = rows.count
        // Lock: last hop that is NOT ok; lock = the hop after it.
        var lockIdx = 0
        for (i, r) in rows.enumerated().reversed() {
            let tempoOK = r.bpm > 0 && abs(r.bpm / r.truth - 1) * 100 <= tempoTolPercent
            let phaseOK = r.err.map { abs($0) * 1000 <= phaseTolMs } ?? false
            if !(tempoOK && phaseOK) { lockIdx = i + 1; break }
        }
        if lockIdx < rows.count { lockTime = rows[lockIdx].t - window.lowerBound } else { lockTime = nil }
        let after = lockIdx < rows.count ? Array(rows[lockIdx...]) : []
        minConfAfterLock = after.map { $0.conf }.min() ?? 0
        let errs = after.compactMap { $0.err }.map { $0 * 1000 }
        medianPhaseMs = Self.percentile(errs.map(abs), 0.5)
        p95PhaseMs = Self.percentile(errs.map(abs), 0.95)
        biasMs = errs.isEmpty ? 0 : errs.reduce(0, +) / Double(errs.count)
        let be = after.map { $0.bpm - $0.truth }
        if !be.isEmpty {
            let m = be.reduce(0, +) / Double(be.count)
            bpmStd = sqrt(be.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(be.count))
        }
        let late = rows.filter { $0.t >= window.lowerBound + settle }
        if !late.isEmpty {
            var oct = 0, other = 0
            for r in late {
                let q = r.bpm / r.truth
                if r.bpm > 0 && (abs(q - 2) < 0.06 || abs(q - 0.5) < 0.015) { oct += 1 }
                else if !(r.bpm > 0 && abs(q - 1) <= 0.03) { other += 1 }
            }
            octaveRate = Double(oct) / Double(late.count)
            otherErrRate = Double(other) / Double(late.count)
        }
    }
}

/// Time the reading needs after `from` to stay within `tolPercent` % of the true tempo (same criterion as
/// the lock time) and next-beat error ≤ 25 ms until `to`. nil = never.
func settleTime(run: AnalysisRun, track: SyntheticTrack, from: Double, to: Double, tolPercent: Double = 1,
                phaseTolMs: Double = 25) -> Double? {
    var lastBad: Double? = nil
    var any = false
    for f in run.features {
        let t = AnalysisRun.seconds(f.hostTime)
        guard t >= from && t <= to - 0.5 else { continue }
        any = true
        let ok = f.audioBPM > 0 && abs(f.audioBPM / track.bpm(at: t) - 1) * 100 <= tolPercent
            && (ClockEval.nextBeatError(f, now: t, truth: track.beats).map { abs($0) * 1000 <= phaseTolMs } ?? false)
        if !ok { lastBad = t }
    }
    guard any else { return nil }
    guard let lb = lastBad else { return 0 }
    return lb >= to - 0.6 ? nil : lb - from
}


extension SyntheticTrack {
    /// Tracks above the 2026-11-28 default range (120–220) run with the former hardcore prior (150–260).
    var trackerConfig: BeatTrackerConfiguration {
        (sections.map(\.bpm).max() ?? 0) > 220 || (beatBPM.max() ?? 0) > 220 ? .hardcore : .init()
    }
}
