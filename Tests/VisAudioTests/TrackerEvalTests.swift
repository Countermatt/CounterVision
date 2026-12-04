import Foundation
import Testing
@testable import VisAudio
import VisCore

/// The audio beat tracker as the rekordbox profile's MAIN clock (user decision 2026-11-17).
/// Each test prints one line of metrics (`TRACKER-EVAL …`) and checks the acceptance thresholds.
@Suite struct TrackerEvalTests {
    static let steadyTempos: [Double] = [150, 160, 170, 174, 180, 190, 200, 210, 230, 250, 260]

    @Test(arguments: steadyTempos)
    func steadyDistortedKicksLoudAcid(bpm: Double) {
        let beats = Int(bpm / 60 * 20)
        let tr = SyntheticTrack([Section(beats: beats, bpm: bpm)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let e = ClockEval(run: run, track: tr, window: tr.sections[0].start...tr.sections[0].end)
        print(String(format: "TRACKER-EVAL steady %3.0f: ", bpm) + e.description)
        #expect(e.lockTime != nil && e.lockTime! <= 5)
        #expect(e.octaveRate == 0 && e.otherErrRate == 0)
        #expect(e.p95PhaseMs <= 15)
    }

    @Test(arguments: [(DrumPattern.halfTime, 170.0, 0.0), (.halfTime, 180, 0), (.halfTime, 190, 0), (.halfTime, 200, 0),
                      (.halfTime, 175, 0.3), (.halfTime, 190, 0.3), (.halfTime, 180, 0.5),
                      (.dnb, 174, 0), (.dnb, 174, 0.3), (.rollingBass, 150, 0), (.rollingBass, 160, 0), (.rollingBass, 190, 0), (.rollingBass, 240, 0)])
    func patterns(pattern: DrumPattern, bpm: Double, flatShare: Double) {
        let beats = Int(bpm / 60 * 20)
        let tr = SyntheticTrack([Section(beats: beats, bpm: bpm, pattern: pattern, flatKickShare: flatShare)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let e = ClockEval(run: run, track: tr, window: tr.sections[0].start...tr.sections[0].end)
        let k = OnsetScore(truth: tr.kicks, detected: run.kicks, range: 1...(tr.sections[0].end - 0.5))
        // Kick flags from lock + 2 s to the end (rt-review pass 14 MAJOR-2: the shaped-majority rule must not starve).
        let from = tr.sections[0].start + (e.lockTime ?? 6) + 2
        let w = run.features.filter { let t = AnalysisRun.seconds($0.hostTime); return t > from && t < tr.sections[0].end - 0.6 }
        let flagShare = Double(w.filter { $0.audioGridKickShapedSinceSeed }.count) / Double(max(1, w.count))
        let kcShare = Double(w.filter { $0.audioGridKickConfirmed }.count) / Double(max(1, w.count))
        var falls = 0, firstOn: Double? = nil, prevFlag = false
        for f in run.features where AnalysisRun.seconds(f.hostTime) < tr.sections[0].end - 0.6 {
            if f.audioGridKickShapedSinceSeed && firstOn == nil { firstOn = AnalysisRun.seconds(f.hostTime) - tr.sections[0].start }
            if prevFlag && !f.audioGridKickShapedSinceSeed { falls += 1 }
            prevFlag = f.audioGridKickShapedSinceSeed
        }
        print(String(format: "TRACKER-EVAL %@ %3.0f flat %.0f%%: ", "\(pattern)", bpm, flatShare * 100) + e.description
              + String(format: " | shaped flag %.0f%% (first on %.2f s, falls %d), kickConfirmed %.0f%%", flagShare * 100, firstOn ?? -1, falls, kcShare * 100)
              + " | kicks \(k)")
        #expect(e.lockTime != nil && e.lockTime! <= 6)
        #expect(e.octaveRate == 0 && e.otherErrRate <= 0.02)
        #expect(e.minConfAfterLock >= 0.5)
        // Asserted up to 30 % shape-failing kicks (rt-review pass 14 MAJOR-2). The 50 % case is measured only: the flag
        // rises late (2nd shaped kick) and can fall once while the share is still on the ½ tier (< 4 shaped hits).
        // dnb with 30 % flat kicks is measured only too (user decision 2026-11-22, strong-shape rule: only hits with a
        // ≥ 6.5 dB pitch drop count for the shaped share; dnb's one on-grid kick per bar plus flat / weak kicks leaves
        // the flag at ≈ 74 % with 2 falls; kickConfirmed stays ≈ 19–20 % via the 4 dB recent-kick test).
        if flatShare <= 0.3 && !(pattern == .dnb && flatShare > 0) {
            #expect(flagShare >= 0.9)
            #expect(falls == 0)   // once kick-backed, the sticky flag must not drop within the grid's epoch
        }
        if pattern == .dnb && flatShare > 0 {
            // Floors (rt-review pass 16 m5) around the accepted cost: measured 74 % flag / 19 % confirmed.
            #expect(flagShare >= 0.7)
            #expect(kcShare > 0.1)
        }
    }

    /// Kick detection on the hard synthetic material (the PLL leans on individual kicks).
    @Test(arguments: [150.0, 200.0, 260.0])
    func kickDetectionOnHardMaterial(bpm: Double) {
        let tr = SyntheticTrack([Section(beats: Int(bpm / 60 * 12), bpm: bpm)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let k = OnsetScore(truth: tr.kicks, detected: run.kicks, range: 1...(tr.sections[0].end - 0.5))
        print(String(format: "TRACKER-EVAL kicks steady %3.0f: ", bpm) + "\(k)")
        #expect(k.precision >= 0.95 && k.recall >= 0.95)
    }

    /// Hard cut into a track whose kicks look different from the locked ones: tight (short decay, low drive)
    /// or 9 dB quieter. These fail the "confirmed kick" evidence gates (sustain / level); re-lock must still
    /// happen (coast fallback).
    @Test(arguments: [(200.0, 160.0, 0.05, Float(1)), (160, 230, 0.05, 1), (200, 160, 0.16, 0.35), (175, 150, 0.06, 0.35)])
    func hardCutDifferentKick(from: Double, to: Double, decay: Double, gain: Float) {
        let tr = SyntheticTrack([Section(beats: Int(from / 60 * 15), bpm: from),
                                 Section(beats: Int(to / 60 * 20), bpm: to, kickDrive: 4, kickDecay: decay, kickGain: gain, leadGap: 0.137)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let s = tr.sections[1]
        let relock = settleTime(run: run, track: tr, from: s.start, to: s.end)
        let e = ClockEval(run: run, track: tr, window: s.start...s.end)
        print(String(format: "TRACKER-EVAL hard cut %3.0f→%3.0f, new kick τ %.2f s gain %.2f: re-lock %@; ", from, to, decay, gain,
                     relock.map { String(format: "%.2f s", $0) } ?? "never") + e.description)
        if gain >= 1 {
            #expect(relock != nil && relock! <= 6)
        } else {
            // KNOWN ISSUE (2026-11-17): a new track whose kick is ~9 dB quieter is not even detected as kicks
            // until the kick detector's peak-hold reference has decayed (1.5 dB/s ⇒ 3–6 s), so re-lock was
            // 5.7 s (200→160) and 17.6 s (175→150, short + quiet kick) on 2026-11-17; on 2026-11-21 (after the
            // pass 10–14 kick-shape rules) neither re-locks within the 20 s section (tracker stays on the old tempo). Meanwhile confidence is low and the
            // arbiter free-runs on the old tempo. Faster reference decay lets 303 notes in breakdowns through.
            withKnownIssue("quiet-kick cut re-lock is slow", isIntermittent: true) {
                #expect(relock != nil && relock! <= 6)
            }
        }
    }

    /// rt-review pass 10 M2: hard cut into a track whose kicks have almost no pitch drop (sweep 15 Hz, heavy drive):
    /// they fail the "kick-shaped" test, so after the fallback window confirmed hits must count as evidence again.
    @Test(arguments: [(200.0, 160.0), (160, 230), (175, 150)])
    func hardCutFlatKick(from: Double, to: Double) {
        let tr = SyntheticTrack([Section(beats: Int(from / 60 * 15), bpm: from),
                                 Section(beats: Int(to / 60 * 20), bpm: to, leadGap: 0.137, kickSweep: 15)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let s = tr.sections[1]
        let relock = settleTime(run: run, track: tr, from: s.start, to: s.end)
        let e = ClockEval(run: run, track: tr, window: s.start...s.end)
        print(String(format: "TRACKER-EVAL hard cut %3.0f→%3.0f, flat kick (sweep 15 Hz): re-lock %@; ", from, to,
                     relock.map { String(format: "%.2f s", $0) } ?? "never") + e.description)
        if from == 175 && to == 150 {
            // KNOWN ISSUE (2026-11-17): 6.03 s at the 4a27c9d checkpoint → 8.28 s after the pass-12 MJ1 click
            // restrictions (hat/clap-coincident clicks rejected, so less fallback evidence). Since the click alone no
            // longer opens the arbiter's gate (user decision), flat kicks don't drive audio anyway; to revisit with
            // real-track data.
            #expect(relock != nil && relock! <= 10)   // must still re-lock (rt-review pass 13 m4)
            // Since the 2.5 dB shape threshold (2026-11-22) the flat kicks shape again: 3.29 s, the known issue is gone.
            #expect(relock != nil && relock! <= 8)
        } else if from == 200 && to == 160 {
            // Shape thresholds 2.5 / 4.0 dB (user request 2026-11-22): re-lock 12.51 s (passed ≤ 8 s at 4.0 / 6.5 dB).
            #expect(relock != nil)
            withKnownIssue("thresholds lowered at user request 2026-11-22 — real kicks failed the shape test") {
                #expect(relock != nil && relock! <= 8)
            }
        } else {
            #expect(relock != nil && relock! <= 8)
        }
    }

    /// Hard cut to the SAME tempo at a different phase (the old grid stays tempo-correct but off-beat).
    @Test(arguments: [(200.0, 0.37), (174, 0.5), (230, 0.25)])
    func hardCutSameTempoPhaseJump(bpm: Double, beatOffset: Double) {
        let tr = SyntheticTrack([Section(beats: Int(bpm / 60 * 15), bpm: bpm),
                                 Section(beats: Int(bpm / 60 * 15), bpm: bpm, leadGap: beatOffset * 60 / bpm)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let s = tr.sections[1]
        let relock = settleTime(run: run, track: tr, from: s.start, to: s.end)
        let e = ClockEval(run: run, track: tr, window: s.start...s.end)
        print(String(format: "TRACKER-EVAL phase-jump cut %3.0f +%.2f beat: re-lock %@; ", bpm, beatOffset,
                     relock.map { String(format: "%.2f s", $0) } ?? "never") + e.description)
        #expect(relock != nil && relock! <= 4)
    }

    /// Beat returns after a breakdown at another tempo/phase (DJ moved the fader or mixed into another track).
    @Test(arguments: [(190.0, 200.0, 0.0), (190, 190, 0.4)])
    func breakdownReturnsDifferent(bpm: Double, after: Double, phase: Double) {
        let b = Int(bpm / 60 * 12)
        let tr = SyntheticTrack([Section(beats: b, bpm: bpm), Section(beats: 32, bpm: bpm, pattern: .breakdown),
                                 Section(beats: Int(after / 60 * 12), bpm: after, leadGap: phase * 60 / after)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let s = tr.sections[2]
        let relock = settleTime(run: run, track: tr, from: s.start, to: s.end)
        print(String(format: "TRACKER-EVAL breakdown returns %3.0f→%3.0f +%.1f beat: re-lock %@", bpm, after, phase,
                     relock.map { String(format: "%.2f s", $0) } ?? "never"))
        #expect(relock != nil && relock! <= 4)
    }

    /// DJ blend: two tracks at the same tempo with kicks ~20 ms apart. Must stay locked to (either) grid.
    @Test func sameTempoBlend() {
        let a = SyntheticTrack([Section(beats: Int(190.0 / 60 * 20), bpm: 190)], masterDrive: 0, seed: 7)
        let b = SyntheticTrack([Section(beats: Int(190.0 / 60 * 20), bpm: 190, acidAmp: 0.3)], start: 0.32, masterDrive: 0, seed: 9)
        let tr = SyntheticTrack.blend(a, b)
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        // Detection alternates between the two kick streams (= ±20 ms phase steps), so the reading wobbles by
        // up to ~1.5 %; the phase (what the clock uses) stays within ~10 ms. Judged with a 2 % tempo band.
        let e = ClockEval(run: run, track: tr, window: tr.sections[0].start...tr.sections[0].end, tempoTolPercent: 2)
        print("TRACKER-EVAL blend 190 (kicks 20 ms apart): " + e.description)
        #expect(e.lockTime != nil && e.lockTime! <= 5)
        #expect(e.minConfAfterLock >= 0.5)
    }

    /// rt-review m4: DJ blend drifting apart, 190 vs 192 BPM for 40 s (the kick streams slide through each other: the
    /// leading stream switches about half-way). Must stay locked to either grid (truth = both grids, 2 % tempo band).
    @Test func driftingBlend190vs192() {
        let a = SyntheticTrack([Section(beats: Int(190.0 / 60 * 40), bpm: 190)], masterDrive: 0, seed: 7)
        let b = SyntheticTrack([Section(beats: Int(192.0 / 60 * 40), bpm: 192, acidAmp: 0.3)], start: 0.32, masterDrive: 0, seed: 9)
        let tr = SyntheticTrack.blend(a, b)
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let w = tr.sections[0].start...tr.sections[0].end
        let e = ClockEval(run: run, track: tr, window: w, tempoTolPercent: 2)
        // Share of hops after the first 5 s whose next-beat prediction is within 25 ms of either grid.
        var ok = 0, n = 0, maxErr = 0.0
        for f in run.features {
            let t = AnalysisRun.seconds(f.hostTime)
            guard t >= w.lowerBound + 5 && t <= w.upperBound - 0.6 else { continue }
            n += 1
            if let er = ClockEval.nextBeatError(f, now: t, truth: tr.beats) {
                maxErr = max(maxErr, abs(er) * 1000)
                if abs(er) <= 0.025 && f.audioBPM >= 188 && f.audioBPM <= 194 { ok += 1 }
            }
        }
        let share = Double(ok) / Double(max(1, n))
        print(String(format: "TRACKER-EVAL drifting blend 190 vs 192: on either grid (±25 ms, 188–194 BPM) %.1f%% of hops after 5 s, max next-beat err %.1f ms; ", share * 100, maxErr) + e.description)
        // KNOWN ISSUE (2026-11-17, user decision: fix after the real-audio test): an unsynced blend whose kick
        // streams drift through each other stays on either grid only ~85 % of the time and "locks" after ~33 s.
        // Pre-existing behaviour (72.6 % before the M1 fix). Not yet diagnosed.
        withKnownIssue("drifting unsynced blend: tracker hops between the two kick streams", isIntermittent: true) {
            #expect(e.lockTime != nil && e.lockTime! <= 5)
            #expect(share >= 0.95)
        }
    }

    /// A half-time intro (kick on 1 and 3 only, i.e. pulses at bpm/2) after a full-time section must keep the
    /// full tempo (octave hysteresis): bpm/2 is a sub-multiple of the running tempo.
    @Test(arguments: [180.0, 200.0])
    func halfTimeSectionHoldsOctave(bpm: Double) {
        let b = Int(bpm / 60 * 15)
        let tr = SyntheticTrack([Section(beats: b, bpm: bpm), Section(beats: b, bpm: bpm, pattern: .kickOnOneAndThree, acidAmp: 0)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let s = tr.sections[1]
        let e = ClockEval(run: run, track: tr, window: s.start...s.end, settle: 0)
        print(String(format: "TRACKER-EVAL half-time section after full %3.0f: ", bpm) + e.description)
        #expect(e.octaveRate <= 0.02)
    }

    /// rt-review pass 10 minor: 200 BPM, a 32-bar breakdown (38 s, beyond the tempo memory), then a real 100 BPM track (kick only, every beat, at
    /// another phase). The tempo memory has expired, so the tracker re-acquires and reads ~100; the arbiter's
    /// below-range fold (time-limited) decides what the visuals use. (With hats on the "and" or a 16th acid line the
    /// estimator's double-tempo rule reads 200 by design: the music then really pulses at 200.)
    @Test func realHalfTempoAfterLongBreakdown() {
        let tr = SyntheticTrack([Section(beats: 40, bpm: 200), Section(beats: 128, bpm: 200, pattern: .breakdown, acidAmp: 0),
                                 Section(beats: 50, bpm: 100, pattern: .kickOnly, acidAmp: 0, leadGap: 0.23)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let s = tr.sections[2]
        let late = run.features.filter { let t = AnalysisRun.seconds($0.hostTime); return t > s.end - 6 && t < s.end - 0.6 }
        let readings = late.map { $0.audioBPM }
        let ok = readings.filter { abs($0 - 100) <= 2 }.count
        print(String(format: "TRACKER-EVAL 200 → 32-bar breakdown → real 100: last 5 s reads ~100 on %.0f%%, final %.2f BPM",
                     100 * Double(ok) / Double(max(1, readings.count)), readings.last ?? 0))
        #expect(Double(ok) >= 0.9 * Double(max(1, readings.count)))
    }

    /// Tempo-fader ramp (±8 % in 2–4 s): lag of the reading and phase error during and after the ramp.
    @Test(arguments: [(180.0, 194.4, 3.0), (200, 184, 2), (160, 172.8, 4), (240, 220.8, 3)])
    func faderRamp(from: Double, to: Double, seconds: Double) {
        let tr = SyntheticTrack([Section(beats: Int(from / 60 * 30), bpm: from, rampTo: to, rampSeconds: seconds, rampDelay: 12)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let s = tr.sections[0]
        let rampStart = s.start + 12, rampEnd = rampStart + seconds
        let settle = settleTime(run: run, track: tr, from: rampEnd, to: s.end)
        // Worst phase error during the ramp + 2 s.
        var worst = 0.0, worstBPM = 0.0
        for f in run.features {
            let t = AnalysisRun.seconds(f.hostTime)
            guard t >= rampStart && t <= rampEnd + 2 else { continue }
            if let e = ClockEval.nextBeatError(f, now: t, truth: tr.beats) { worst = max(worst, abs(e)) }
            worstBPM = max(worstBPM, abs(f.audioBPM - tr.bpm(at: t)))
        }
        // Tempo lag: when the reading crosses the ramp's midpoint tempo vs when the music does.
        let mid = (from + to) / 2
        let up = to > from
        let trueMid = rampStart + seconds / 2
        let readMid = run.features.first { f in
            let t = AnalysisRun.seconds(f.hostTime)
            return t >= rampStart && (up ? f.audioBPM >= mid : (f.audioBPM > 0 && f.audioBPM <= mid))
        }.map { AnalysisRun.seconds($0.hostTime) }
        // Beat anchors (audioBeatHostTime) during the ramp + 2 s: error vs the nearest true beat.
        var anchorErr = 0.0
        for f in run.features {
            let t = AnalysisRun.seconds(f.hostTime)
            guard t >= rampStart && t <= rampEnd + 2, f.audioBeatHostTime != 0 else { continue }
            let b = AnalysisRun.seconds(f.audioBeatHostTime)
            let near = tr.beats.min { abs($0 - b) < abs($1 - b) } ?? b
            anchorErr = max(anchorErr, abs(b - near))
        }
        print(String(format: "TRACKER-EVAL ramp %3.0f→%5.1f in %.0f s: tempo lag %@, settle after ramp end %@, worst during ramp: next-beat %.1f ms / anchor %.1f ms / %.1f BPM",
                     from, to, seconds, readMid.map { String(format: "%.2f s", $0 - trueMid) } ?? "never",
                     settle.map { String(format: "%.2f s", $0) } ?? "never", worst * 1000, anchorErr * 1000, worstBPM))
        #expect(settle != nil && settle! <= 2)
        #expect(worst <= 0.060)
    }

    /// Jog-wheel nudges: ±4 % for 0.4 s every 4 s. The reading must not jitter, the phase must follow.
    @Test func pitchBendNudges() {
        let nudges: [(at: Double, factor: Double, seconds: Double)] = (0..<6).map { i in
            (at: 8 + Double(i) * 4, factor: i % 2 == 0 ? 1.04 : 0.96, seconds: 0.4)
        }
        let tr = SyntheticTrack([Section(beats: Int(190.0 / 60 * 34), bpm: 190, nudges: nudges)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let s = tr.sections[0]
        var bpms: [Double] = [], errs: [Double] = []
        for f in run.features {
            let t = AnalysisRun.seconds(f.hostTime)
            guard t >= s.start + 8 && t <= s.end - 0.5 else { continue }
            bpms.append(f.audioBPM)
            if let e = ClockEval.nextBeatError(f, now: t, truth: tr.beats) { errs.append(abs(e) * 1000) }
        }
        let m = bpms.reduce(0, +) / Double(max(1, bpms.count))
        let sd = sqrt(bpms.map { ($0 - m) * ($0 - m) }.reduce(0, +) / Double(max(1, bpms.count)))
        let maxDev = bpms.map { abs($0 - 190) }.max() ?? 0
        print(String(format: "TRACKER-EVAL nudges 190 ±4%%/0.4 s: BPM mean %.2f σ %.2f max dev %.2f; phase med %.1f p95 %.1f max %.1f ms",
                     m, sd, maxDev, ClockEval.percentile(errs, 0.5), ClockEval.percentile(errs, 0.95), errs.max() ?? 0))
        // A nudge IS a short tempo change (±7.6 BPM for 0.4 s): the reading may follow part of it.
        #expect(sd <= 2.0 && maxDev <= 7.6)
        #expect(ClockEval.percentile(errs, 0.95) <= 25)
    }

    /// 16-bar breakdown (no kick, no hats; pad + loud acid + snare-roll build) between two beat sections.
    @Test(arguments: [(190.0, Float(0.45)), (230, 0.45), (170, 0)])
    func breakdown16Bars(bpm: Double, acid: Float) {
        let b = Int(bpm / 60 * 12)
        let tr = SyntheticTrack([Section(beats: b, bpm: bpm), Section(beats: 64, bpm: bpm, pattern: .breakdown, acidAmp: acid),
                                 Section(beats: b, bpm: bpm)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let bd = tr.sections[1], after = tr.sections[2]
        var confAt4s: Float = 1, minConf: Float = 1, maxDev = 0.0, zeroHops = 0, hops = 0, confBelow: Double? = nil
        var lockedEntry = 0   // hops (after the first 2 s of the breakdown) with locked && conf ≥ 0.3
        for f in run.features {
            let t = AnalysisRun.seconds(f.hostTime)
            guard t >= bd.start && t <= bd.end else { continue }
            hops += 1
            if f.audioBPM > 0 { maxDev = max(maxDev, abs(f.audioBPM - bpm)) } else { zeroHops += 1 }
            minConf = min(minConf, f.audioTempoConfidence)
            if confBelow == nil && f.audioTempoConfidence < 0.3 { confBelow = t - bd.start }
            if t <= bd.start + 4 { confAt4s = f.audioTempoConfidence }
            if t >= bd.start + 2 && f.audioBeatLocked && f.audioTempoConfidence >= 0.3 { lockedEntry += 1 }
        }
        let relock = settleTime(run: run, track: tr, from: after.start, to: after.end)
        print(String(format: "TRACKER-EVAL breakdown %3.0f acid %.2f: conf<0.3 after %@, conf@4s %.2f, min conf %.2f, max |BPM-true| %.2f, BPM=0 %.0f%%, re-lock %@",
                     bpm, acid, confBelow.map { String(format: "%.2f s", $0) } ?? "never", confAt4s, minConf, maxDev,
                     100 * Double(zeroHops) / Double(max(1, hops)), relock.map { String(format: "%.2f s", $0) } ?? "never")
              + String(format: ", locked&&conf≥0.3 on %.0f%% of breakdown hops", 100 * Double(lockedEntry) / Double(max(1, hops))))
        #expect(confBelow != nil && confBelow! <= 4)
        #expect(maxDev <= 1.5)
        #expect(relock != nil && relock! <= 4)
    }

    /// Hard cut to another track at another tempo (and arbitrary phase).
    @Test(arguments: [(200.0, 160.0), (160, 230), (175, 150), (250, 190)])
    func hardCut(from: Double, to: Double) {
        let tr = SyntheticTrack([Section(beats: Int(from / 60 * 15), bpm: from),
                                 Section(beats: Int(to / 60 * 15), bpm: to, leadGap: 0.137)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let s = tr.sections[1]
        let relock = settleTime(run: run, track: tr, from: s.start, to: s.end)
        let e = ClockEval(run: run, track: tr, window: s.start...s.end)
        print(String(format: "TRACKER-EVAL hard cut %3.0f→%3.0f: re-lock %@; ", from, to,
                     relock.map { String(format: "%.2f s", $0) } ?? "never") + e.description)
        #expect(relock != nil && relock! <= 5)
    }
}

/// rt-review pass 8 (7): a non-finite grid must be dropped, never frozen, and the tracker must re-acquire.
@Suite struct TrackerFaultTests {
    @Test(arguments: [(Double.nan, 0.0), (Double.infinity, 0.0), (80.0, Double.nan), (-1.0, 0.0)])
    func corruptedGridIsDroppedAndReacquired(period: Double, openBeatOffset: Double) {
        let sr = 44_100.0
        let tr = SyntheticTrack([Section(beats: Int(190.0 / 60 * 16), bpm: 190)])
        let a = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: sr))
        let half = tr.synth.buf.count / 2
        var last = AudioFeatures()
        tr.synth.buf.withUnsafeBufferPointer { buf in
            var i = 0
            while i < buf.count {
                if i >= half && i < half + 512 {
                    #expect(a.beatTracker.debugState.gridActive)   // locked before the fault
                    let t = a.beatTracker
                    t.testHookCorruptGrid(period: period, openBeat: openBeatOffset.isNaN ? .nan : Double(t.frameIndex))
                }
                let n = min(512, buf.count - i)
                a.process(buf.baseAddress! + i, count: n, firstSampleHostTime: AnalysisRun.baseHost + HostTime.host(seconds: Double(i) / sr)) { f in
                    // Judge before the track's last beat (the silent tail makes the grid coast).
                    if AnalysisRun.seconds(f.hostTime) <= tr.sections[0].end - 0.6 { last = f }
                    #expect(f.audioBPM.isFinite && f.audioTempoConfidence.isFinite)
                }
                i += n
            }
        }
        // Re-acquired on the remaining ~8 s (the estimator re-seeds the grid).
        print(String(format: "TRACKER-EVAL fault period %@ beat %@: final %.2f BPM conf %.2f locked %d",
                     "\(period)", "\(openBeatOffset)", last.audioBPM, last.audioTempoConfidence, last.audioBeatLocked ? 1 : 0))
        #expect(abs(last.audioBPM - 190) <= 1.9)
        #expect(last.audioBeatLocked && last.audioTempoConfidence >= 0.5)
    }

    @Test func seedRejectsNonFiniteInput() {
        let t = BeatTracker(frameRate: 44_100.0 / 256)
        for _ in 0..<100 { t.advance(continuous: 0, silent: false) }
        t.testHookSeed(bpm: .nan, beatFrame: 10)
        t.testHookSeed(bpm: 190, beatFrame: .infinity)
        t.testHookSeed(bpm: 0, beatFrame: 10)
        #expect(!t.debugState.gridActive)
        #expect(t.bpm == 0)
    }
}

/// live-sync E2E repro (2026-11-17): after a coast, a half-time section (kick every other beat) at a slightly
/// different tempo must pull the period — the PLL's period update was gated on presence, which sits at ≈ 0.4
/// on every-other-beat kicks, so the reading stayed at the old tempo. Also checks `audioGridEpoch` and
/// `audioGridKickConfirmed`.
@Suite struct TrackerHalfTimeAfterCoastTests {
    @Test(arguments: [(175.0, 180.0), (175, 170), (190, 196)])
    func halfTimeAfterBreakdownFollowsNewTempo(from: Double, to: Double) {
        let tr = SyntheticTrack([Section(beats: 64, bpm: from), Section(beats: 32, bpm: from, pattern: .breakdown, acidAmp: 0),
                                 Section(beats: 96, bpm: to, pattern: .kickOnOneAndThree, acidAmp: 0, leadGap: 0.3 * 60 / to)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let s = tr.sections[2]
        let relock = settleTime(run: run, track: tr, from: s.start, to: s.end)
        let late = run.features.filter { AnalysisRun.seconds($0.hostTime) > s.start + 12 && AnalysisRun.seconds($0.hostTime) < s.end - 0.6 }
        let maxErr = late.compactMap { ClockEval.nextBeatError($0, now: AnalysisRun.seconds($0.hostTime), truth: tr.beats) }.map { abs($0) * 1000 }.max() ?? 999
        let epochBefore = run.features.last { AnalysisRun.seconds($0.hostTime) < s.start }?.audioGridEpoch ?? 0
        let last = late.last ?? AudioFeatures()
        print(String(format: "TRACKER-EVAL half-time after coast %3.0f→%3.0f: re-lock %@, last 12+ s max next-beat error %.1f ms, BPM %.2f, epoch %u→%u, kickConfirmed %d",
                     from, to, relock.map { String(format: "%.2f s", $0) } ?? "never", maxErr, last.audioBPM,
                     epochBefore, last.audioGridEpoch, last.audioGridKickConfirmed ? 1 : 0))
        #expect(relock != nil && relock! <= 8)
        #expect(maxErr <= 15)
        #expect(abs(last.audioBPM - to) <= 1)
        // No epoch assertion: when the new kicks drift into the gate, the PLL pulls the grid over (phase steps
        // ≤ α·gate) without a re-seed, so the epoch may legitimately stay the same.
        #expect(last.audioGridKickConfirmed)
    }

    @Test func epochOnlyIncreasesAndKickConfirmedFollowsSeeds() {
        let tr = SyntheticTrack([Section(beats: Int(200.0 / 60 * 12), bpm: 200),
                                 Section(beats: Int(200.0 / 60 * 12), bpm: 200, leadGap: 0.37 * 60 / 200)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        var prev: UInt32 = 0, changes = 0, unconfirmedAfterSeed = 0
        for f in run.features {
            #expect(f.audioGridEpoch >= prev)
            if f.audioGridEpoch != prev { changes += 1; if !f.audioGridKickConfirmed { unconfirmedAfterSeed += 1 } }
            prev = f.audioGridEpoch
        }
        print("TRACKER-EVAL epoch changes \(changes), unconfirmed at seed \(unconfirmedAfterSeed), final confirmed \(run.features.last?.audioGridKickConfirmed ?? false)")
        #expect(changes >= 2)   // first lock + phase jump at the cut
        #expect(run.features.first { $0.audioGridEpoch == 1 }?.audioGridKickConfirmed == false)   // first seed: not yet confirmed
    }
}

/// rt-review pass 9 MAJOR 1: kick confirmation must work on clean/tight techno kicks, with rolling bass and on
/// dnb patterns (recovery paths and period updates depend on it), and must stay false on an acid-only intro.
@Suite struct KickConfirmationTests {
    /// A standard section, then a hard cut into the style under test at another tempo, then a ±6 % ramp.
    static func runStyle(_ name: String, from: Double, to: Double, pattern: DrumPattern, drive: Float, decay: Double) {
        let tr = SyntheticTrack([Section(beats: Int(from / 60 * 12), bpm: from),
                                 Section(beats: Int(to / 60 * 26), bpm: to, rampTo: to * 1.06, rampSeconds: 3, rampDelay: 14,
                                         pattern: pattern, acidAmp: 0.25, kickDrive: drive, kickDecay: decay, leadGap: 0.137)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let s = tr.sections[1]
        let rampStart = s.start + 14, rampEnd = rampStart + 3
        let relock = settleTime(run: run, track: tr, from: s.start, to: rampStart - 0.1)
        let rampSettle = settleTime(run: run, track: tr, from: rampEnd, to: s.end)
        let from6 = s.start + max(6, (relock ?? 6) + 2)   // 2 s after re-lock (2 confirmed kicks needed)
        let window = run.features.filter { let t = AnalysisRun.seconds($0.hostTime); return t > from6 && t < rampStart }
        let confirmedShare = Double(window.filter { $0.audioGridKickConfirmed }.count) / Double(max(1, window.count))
        let flagShare = Double(window.filter { $0.audioGridKickShapedSinceSeed }.count) / Double(max(1, window.count))
        print(String(format: "TRACKER-EVAL kickstyle %@ %3.0f→%3.0f: re-lock %@, ramp settle %@, kickConfirmed %.0f%% (from max(6 s, re-lock + 2 s) after the cut to the ramp), shaped flag %.0f%%",
                     name, from, to, relock.map { String(format: "%.2f s", $0) } ?? "never",
                     rampSettle.map { String(format: "%.2f s", $0) } ?? "never", confirmedShare * 100, flagShare * 100))
        #expect(relock != nil && relock! <= 6)
        // 3.05: the 2026-11-28 range change (tracker prior 120–220) moved dnb 180→174 from 2.76 to 3.01 s (one 0.25 s
        // tracker update); the re-lock itself is unchanged (5.03 s).
        #expect(rampSettle != nil && rampSettle! <= 3.05)
        #expect(confirmedShare >= 0.9)
    }

    @Test(arguments: [(0.04, Float(1)), (0.05, 1.5), (0.06, 2)])
    func tightCleanKicks(decay: Double, drive: Float) {
        Self.runStyle(String(format: "clean τ%.2f d%.1f", decay, drive), from: 190, to: 175, pattern: .fourOnFloor, drive: drive, decay: decay)
    }

    @Test(arguments: [160.0, 175, 200])
    func rollingBass(bpm: Double) {
        Self.runStyle("rollingBass τ0.05", from: bpm * 1.08, to: bpm, pattern: .rollingBass, drive: 2, decay: 0.05)
    }

    @Test func dnb174() {
        Self.runStyle("dnb", from: 180, to: 174, pattern: .dnb, drive: 2, decay: 0.06)
    }

    /// 303 accented on every beat, no kicks: the grid may seed on it, but must never count as kick-confirmed.
    @Test(arguments: [175.0, 200.0])
    func acidIntroNeverKickConfirmed(bpm: Double) {
        let tr = SyntheticTrack([Section(beats: Int(bpm / 60 * 16), bpm: bpm, pattern: .none, acidAmp: 0.6, acidAccentEvery: 4)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let confirmed = run.features.filter { $0.audioGridKickConfirmed }.count
        let locked = run.features.filter { $0.audioBeatLocked }.count
        print("TRACKER-EVAL acid intro \(Int(bpm)) (accent every beat, no kicks): locked hops \(locked), kick-confirmed hops \(confirmed), kicks detected \(run.kicks.count)")
        #expect(confirmed == 0)
    }

    /// MINOR 7: dotted-quarter acid accents (every 6 16ths) in an intro can seed at 2/3 of the tempo; when the
    /// kick enters, the monitor / lost-lock must re-seed to the real tempo.
    @Test(arguments: [175.0, 200.0])
    func dottedAcidIntroThenKick(bpm: Double) {
        let tr = SyntheticTrack([Section(beats: Int(bpm / 60 * 10), bpm: bpm, pattern: .none, acidAmp: 0.6, acidAccentEvery: 6),
                                 Section(beats: Int(bpm / 60 * 16), bpm: bpm, acidAmp: 0.45, acidAccentEvery: 6)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let intro = tr.sections[0], s = tr.sections[1]
        let introBPM = run.features.last { AnalysisRun.seconds($0.hostTime) < intro.end }?.audioBPM ?? 0
        let relock = settleTime(run: run, track: tr, from: s.start, to: s.end)
        print(String(format: "TRACKER-EVAL dotted-acid intro %3.0f: intro reads %.1f BPM, re-lock after the kick enters %@",
                     bpm, introBPM, relock.map { String(format: "%.2f s", $0) } ?? "never"))
        #expect(relock != nil && relock! <= 6)
    }
}

/// rt-review pass 10 M1: a sustained off-beat bassline in a breakdown (kick-band energy near kick level, passes the
/// "not a gated note" check) must not phase-jump the grid onto the off-beat and must not count as kick-confirmed;
/// when the kick returns the tracker re-locks fast — at the original phase, and also at a genuinely new phase.
@Suite struct OffbeatBassBreakdownTests {
    struct Result { var jumps = 0; var confirmedHops = 0; var offBeatLockedHops = 0; var hops = 0; var relock: Double?
                    var maxBPMDev = 0.0 }

    static func run(bpm: Double, amp: Float, returnPhase: Double, hz: Double = 55, length: Double = 0.45, decay: Double = 0,
                    hatsFrom: Int? = nil, acid: Float = 0, start: Double = 0.5, stride: Double = 1, pluck: Bool = false,
                    label: String = "") -> Result {
        var bdSec = Section(beats: 64, bpm: bpm, pattern: .breakdownOffbeatBass, acidAmp: acid, offbeatBassAmp: amp, offbeatBassHz: hz)
        bdSec.acidAccentEvery = 4
        bdSec.offbeatBassStart = start; bdSec.offbeatBassStride = stride; bdSec.offbeatBassPluck = pluck
        bdSec.offbeatBassLength = length; bdSec.offbeatBassDecay = decay; bdSec.onbeatHatsFrom = hatsFrom
        let tr = SyntheticTrack([Section(beats: Int(bpm / 60 * 12), bpm: bpm), bdSec,
                                 Section(beats: Int(bpm / 60 * 12), bpm: bpm, leadGap: returnPhase * 60 / bpm)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let bd = tr.sections[1], after = tr.sections[2]
        var r = Result()
        var prevEpoch = run.features.last { AnalysisRun.seconds($0.hostTime) < bd.start }?.audioGridEpoch ?? 0
        for f in run.features {
            let t = AnalysisRun.seconds(f.hostTime)
            guard t >= bd.start && t <= bd.end else { continue }
            r.hops += 1
            if f.audioGridEpoch != prevEpoch { r.jumps += 1; prevEpoch = f.audioGridEpoch }
            // The first 5 beats: the tracker cannot know yet that the kicks stopped (it coasts after 2 missed beats, and
            // with on-beat hats/303 keeps "kick-confirmed" for up to 4.5 beats: dnb has a grid kick only every 4 beats).
            if f.audioGridKickConfirmed && t >= bd.start + 5 * 60 / bpm { r.confirmedHops += 1 }
            if f.audioBeatLocked, let e = ClockEval.nextBeatError(f, now: t, truth: tr.beats), abs(e) > 0.06 { r.offBeatLockedHops += 1 }
            if f.audioBPM > 0 { r.maxBPMDev = max(r.maxBPMDev, abs(f.audioBPM - bpm)) }
        }
        r.relock = settleTime(run: run, track: tr, from: after.start, to: after.end)
        print(String(format: "TRACKER-EVAL offbeat-bass breakdown%@ %3.0f amp %.2f %3.0f Hz return +%.2f beat: grid epochs during breakdown %d, kick-confirmed hops (from beat 5) %d/%d, locked off-beat (>60 ms) hops %d, max |BPM−true| %.2f, re-lock %@, kicks detected in breakdown %d",
                     label, bpm, amp, hz, returnPhase, r.jumps, r.confirmedHops, r.hops, r.offBeatLockedHops, r.maxBPMDev,
                     r.relock.map { String(format: "%.2f s", $0) } ?? "never",
                     run.kicks.filter { $0 >= bd.start && $0 <= bd.end }.count))
        return r
    }

    @Test(arguments: [(180.0, Float(0.4)), (180, 0.6), (180, 0.9), (200, 0.6), (200, 0.9)])
    func breakdownOffbeatBassSamePhase(bpm: Double, amp: Float) {
        let r = Self.run(bpm: bpm, amp: amp, returnPhase: 0)
        #expect(r.confirmedHops == 0)
        #expect(r.offBeatLockedHops == 0)
        #expect(r.relock != nil && r.relock! <= 4)
    }

    /// Bass pitch 40–90 Hz (a higher bass note sits closer to a kick's late body in the sub/kick-band ratio).
    @Test(arguments: [40.0, 70, 90])
    func breakdownOffbeatBassPitch(hz: Double) {
        let r = Self.run(bpm: 180, amp: 0.9, returnPhase: 0, hz: hz)
        #expect(r.confirmedHops == 0)
        if hz == 70 {
            // Shape thresholds 2.5 / 4.0 dB (user request 2026-11-22): the 70 Hz off-beat bass now passes the shape test
            // and drags the coasting grid off-beat during the breakdown — measured 3257 locked off-beat hops
            // (0 kick-confirmed); 0 at 4.0 / 6.5 dB.
            withKnownIssue("thresholds lowered at user request 2026-11-22 — real kicks failed the shape test") {
                #expect(r.offBeatLockedHops == 0)
            }
        } else {
            #expect(r.offBeatLockedHops == 0)
        }
        #expect(r.relock != nil && r.relock! <= 4)
    }

    /// rt-review pass 10 M1a: long legato off-beat bass (notes 1.0 and 1.05 beats, decaying envelope): every onset sits
    /// on the previous note's tail.
    @Test(arguments: [(180.0, 1.0), (180, 1.05), (200, 1.0), (200, 0.9)])
    func breakdownLegatoOffbeatBass(bpm: Double, length: Double) {
        let r = Self.run(bpm: bpm, amp: 0.9, returnPhase: 0, length: length, decay: 0.6,
                         label: String(format: " legato %.2f", length))
        #expect(r.confirmedHops == 0)
        #expect(r.offBeatLockedHops == 0)
        #expect(r.relock != nil && r.relock! <= 4)
    }

    /// rt-review pass 10 M1b: kick stops, ≥ 2 empty beats (the grid coasts), then on-beat hats (or an on-beat 303
    /// accent) resume over an off-beat bass. The on-beat onsets end the coast; the bass must still not move the grid.
    @Test(arguments: [(180.0, false), (180, true), (200, false), (200, true)])
    func breakdownOnbeatHatsOffbeatBass(bpm: Double, acid: Bool) {
        let r = Self.run(bpm: bpm, amp: 0.9, returnPhase: 0, length: 0.45, hatsFrom: acid ? nil : 4, acid: acid ? 0.5 : 0,
                         label: acid ? " +on-beat 303" : " +on-beat hats")
        #expect(r.confirmedHops == 0)
        #expect(r.offBeatLockedHops == 0)
        #expect(r.relock != nil && r.relock! <= 4)
    }

    /// rt-review pass 11 M1: syncopated kick-band bass in a breakdown (dotted 8ths = every 0.75 beat; 3 against 4 =
    /// every 4/3 beat). The estimator sees 4/3× (240 at 180); the M2 fallback must not take it: no grid change, BPM held.
    @Test(arguments: [(180.0, 0.75), (200.0, 0.75), (180.0, 4.0 / 3.0), (200.0, 4.0 / 3.0)] as [(Double, Double)])
    func breakdownSyncopatedBass(bpm: Double, stride: Double) {
        let r = Self.run(bpm: bpm, amp: 0.9, returnPhase: 0, length: min(0.6, stride * 0.8), start: 0, stride: stride,
                         label: String(format: " every %.2f beat", stride))
        #expect(r.jumps == 0)
        #expect(r.maxBPMDev <= 1.5)
        #expect(r.confirmedHops == 0)
        #expect(r.relock != nil && r.relock! <= 4)
    }

    /// rt-review pass 11 m4: off-beat filter-envelope bass pluck (closing LP: a pitch-drop look-alike without a click).
    @Test(arguments: [(180.0, 45.0), (200.0, 55.0)] as [(Double, Double)])
    func breakdownOffbeatPluckBass(bpm: Double, hz: Double) {
        let r = Self.run(bpm: bpm, amp: 0.9, returnPhase: 0, hz: hz, length: 0.45, pluck: true, label: " pluck")
        #expect(r.jumps == 0)
        #expect(r.confirmedHops == 0)
        #expect(r.offBeatLockedHops == 0)
        #expect(r.relock != nil && r.relock! <= 4)
    }

    @Test(arguments: [(180.0, Float(0.6)), (200, 0.9)])
    func breakdownOffbeatBassNewPhase(bpm: Double, amp: Float) {
        let r = Self.run(bpm: bpm, amp: amp, returnPhase: 0.3)
        #expect(r.confirmedHops == 0)
        #expect(r.relock != nil && r.relock! <= 4)
    }
}


/// rt-review pass 10 minor: the kick-check ring must cover the 95 ms check at high sample rates.
@Suite struct HighSampleRateTrackerTests {
    @Test(arguments: [96_000.0, 192_000.0])
    func steadyAtHighRate(sr: Double) {
        let tr = SyntheticTrack([Section(beats: Int(190.0 / 60 * 16), bpm: 190)], sampleRate: sr)
        let run = AnalysisRun(tr.synth.buf, sampleRate: sr, beat: tr.trackerConfig)
        let w = tr.sections[0].start...tr.sections[0].end
        let e = ClockEval(run: run, track: tr, window: w)
        let after = run.features.filter { AnalysisRun.seconds($0.hostTime) > w.lowerBound + 8 && AnalysisRun.seconds($0.hostTime) < w.upperBound - 0.6 }
        let share = Double(after.filter { $0.audioGridKickConfirmed }.count) / Double(max(1, after.count))
        print(String(format: "TRACKER-EVAL steady 190 at %.0f kHz: kickConfirmed %.0f%% after 8 s; ", sr / 1000, share * 100) + e.description)
        // Lock time is reported, not bounded here: at 192 kHz one predicted beat at ~10.5 s lands exactly 25.0 ms late
        // (the lock criterion's edge), which resets the strict "lock" metric; p95 stays ≈ 12 ms.
        #expect(e.lockTime != nil)
        #expect(e.p95PhaseMs <= 15)
        #expect(e.octaveRate == 0)
        #expect(share >= 0.9)   // was 74 % with the fixed 24-hop check ring at 192 kHz / hop 512 (= 64 ms)
    }
}

/// live-sync M3 follow-up: `audioGridKickShapedSinceSeed` gates the arbiter's unconfirmed-grid valve.
@Suite struct KickBackedFlagTests {
    /// Kicks with almost no pitch sweep (5–20 Hz above the 55 Hz body), clean or driven. User decision 2026-11-17
    /// (rt-review pass 12 MJ1): the beater click alone no longer sets the kick flags, so these kicks may never open the
    /// arbiter's gate (accepted cost: internal clock + tap-to-sync). The tracker must still lock and follow them, so
    /// a later kick-shaped hit or a tap lands on a correct grid. Flag / confirmation shares are reported, not asserted.
    @Test(arguments: [(175.0, 5.0, Float(1), false), (175, 20, 25, false), (230, 5, 25, false), (230, 20, 1, false),
                      (175, 12, 4, false), (230, 12, 4, false), (175, 5, 1, true), (230, 20, 25, true), (175, 12, 4, true)])
    func flatSweepKicksStillTrack(bpm: Double, sweep: Double, drive: Float, onbeatHats: Bool) {
        var sec = Section(beats: Int(bpm / 60 * 16), bpm: bpm, kickDrive: drive, kickDecay: drive > 3 ? 0.16 : 0.06, kickSweep: sweep)
        if onbeatHats { sec.hatsStride = 1; sec.hatsOffset = 0 }   // a hat on every kick (+ the pattern's off-beat hat)
        let tr = SyntheticTrack([sec])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let w = tr.sections[0].start...tr.sections[0].end
        let e = ClockEval(run: run, track: tr, window: w)
        let lockT = w.lowerBound + (e.lockTime ?? 99)
        let flagT = run.features.first { $0.audioGridKickShapedSinceSeed && AnalysisRun.seconds($0.hostTime) >= w.lowerBound }
            .map { AnalysisRun.seconds($0.hostTime) }
        let late = run.features.filter { AnalysisRun.seconds($0.hostTime) > lockT + 4 && AnalysisRun.seconds($0.hostTime) < w.upperBound - 0.6 }
        let conf = Double(late.filter { $0.audioGridKickConfirmed }.count) / Double(max(1, late.count))
        let flagShare = Double(late.filter { $0.audioGridKickShapedSinceSeed }.count) / Double(max(1, late.count))
        print(String(format: "TRACKER-EVAL flat-sweep kick%@ %3.0f sweep %2.0f Hz drive %.0f: flag %@ after lock (on %.0f%% from lock+4 s), kickConfirmed %.0f%%; ",
                     onbeatHats ? " +on-beat hats" : "", bpm, sweep, drive, flagT.map { String(format: "%.2f s", $0 - lockT) } ?? "never", flagShare * 100, conf * 100) + e.description)
        #expect(e.lockTime != nil && e.lockTime! <= 5)
        #expect(e.octaveRate == 0 && e.otherErrRate <= 0.02)
        #expect(e.p95PhaseMs <= 15)
        _ = (flagShare, conf)   // reported above; no longer required (click alone doesn't set the flags)
    }

    /// Cold start in a bass-only section (no kick): whatever grid the tracker seeds on the bass must never be flagged
    /// kick-backed (nor kick-confirmed); when the kick enters, the flag comes within ~4 s.
    @Test(arguments: ["offbeat", "legato", "dotted", "3:4", "pluck", "offbeat70", "offbeat90"])
    func bassOnlyColdStartKeepsFlagFalse(kind: String) {
        let bpm = 180.0
        var b = Section(beats: 48, bpm: bpm, pattern: .breakdownOffbeatBass, acidAmp: 0, offbeatBassAmp: 0.9)
        switch kind {
        case "legato": b.offbeatBassLength = 1.0; b.offbeatBassDecay = 0.6
        case "dotted": b.offbeatBassStart = 0; b.offbeatBassStride = 0.75; b.offbeatBassLength = 0.6
        case "3:4": b.offbeatBassStart = 0; b.offbeatBassStride = 4.0 / 3; b.offbeatBassLength = 0.6
        case "pluck": b.offbeatBassPluck = true; b.offbeatBassHz = 45
        case "offbeat70": b.offbeatBassHz = 70
        case "offbeat90": b.offbeatBassHz = 90
        default: break
        }
        let tr = SyntheticTrack([b, Section(beats: Int(bpm / 60 * 12), bpm: bpm)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let bass = tr.sections[0], kicks = tr.sections[1]
        var flagged = 0, confirmed = 0, locked = 0, hops = 0
        for f in run.features {
            let t = AnalysisRun.seconds(f.hostTime)
            guard t >= bass.start && t < kicks.start else { continue }
            hops += 1
            if f.audioGridKickShapedSinceSeed { flagged += 1 }
            if f.audioGridKickConfirmed { confirmed += 1 }
            if f.audioBeatLocked { locked += 1 }
        }
        let flagT = run.features.first { $0.audioGridKickShapedSinceSeed && AnalysisRun.seconds($0.hostTime) >= kicks.start }
            .map { AnalysisRun.seconds($0.hostTime) - kicks.start }
        let relock = settleTime(run: run, track: tr, from: kicks.start, to: kicks.end)
        print(String(format: "TRACKER-EVAL bass-only cold start %@: flag on %d / kickConfirmed on %d of %d bass hops (locked %d); kick enters: flag after %@, re-lock %@",
                     kind, flagged, confirmed, hops, locked, flagT.map { String(format: "%.2f s", $0) } ?? "never",
                     relock.map { String(format: "%.2f s", $0) } ?? "never"))
        #expect(flagged == 0)
        #expect(confirmed == 0)
        #expect(flagT != nil && flagT! <= 4)
        #expect(relock != nil && relock! <= 6)
    }
}


/// rt-review pass 12 MJ1: hats / claps / saw edges coinciding with bass notes must not pass as a kick's beater click.
@Suite struct ClickBypassTests {
    static let scenarios = ["offbeat+hatsOnBass", "dotted+16thHats", "3:4+16thHats", "dotted+claps", "legatoSaw+8thHats"]

    static func bassSection(_ kind: String, bpm: Double, beats: Int) -> Section {
        var b = Section(beats: beats, bpm: bpm, pattern: .breakdownOffbeatBass, acidAmp: 0, offbeatBassAmp: 0.9)
        switch kind {
        case "offbeat+hatsOnBass": b.hatsOnBass = true
        case "dotted+16thHats": b.offbeatBassStart = 0; b.offbeatBassStride = 0.75; b.offbeatBassLength = 0.6; b.hatsStride = 0.25
        case "3:4+16thHats": b.offbeatBassStart = 0; b.offbeatBassStride = 4.0 / 3; b.offbeatBassLength = 0.6; b.hatsStride = 0.25
        case "dotted+claps": b.offbeatBassStart = 0; b.offbeatBassStride = 0.75; b.offbeatBassLength = 0.6; b.clapsOnBass = true
        case "legatoSaw+8thHats":
            b.offbeatBassSaw = true; b.offbeatBassStart = 0.5; b.offbeatBassStride = 0.5; b.offbeatBassLength = 0.5
            b.offbeatBassAmp = 0.6; b.hatsStride = 0.5
        default: break
        }
        return b
    }

    struct Window { var hops = 0, flagged = 0, confirmed = 0, epochChanges = 0; var maxBPMDev = 0.0 }
    static func scan(_ run: AnalysisRun, from: Double, to: Double, bpm: Double, confirmedFrom: Double) -> Window {
        var w = Window()
        var prev: UInt32? = nil
        for f in run.features {
            let t = AnalysisRun.seconds(f.hostTime)
            guard t >= from && t < to else { continue }
            w.hops += 1
            if f.audioGridKickShapedSinceSeed { w.flagged += 1 }
            if f.audioGridKickConfirmed && t >= confirmedFrom { w.confirmed += 1 }
            if let p = prev, p != f.audioGridEpoch { w.epochChanges += 1 }
            prev = f.audioGridEpoch
            if f.audioBPM > 0 { w.maxBPMDev = max(w.maxBPMDev, abs(f.audioBPM - bpm)) }
        }
        return w
    }

    /// Cold start in the bass section (no kick yet): never flagged / kick-confirmed; re-lock when the kick enters.
    @Test(arguments: scenarios)
    func coldStart(kind: String) {
        let bpm = 180.0
        let tr = SyntheticTrack([Self.bassSection(kind, bpm: bpm, beats: 48), Section(beats: Int(bpm / 60 * 12), bpm: bpm)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let bass = tr.sections[0], kicks = tr.sections[1]
        let w = Self.scan(run, from: bass.start, to: kicks.start, bpm: bpm, confirmedFrom: bass.start)
        let flagT = run.features.first { $0.audioGridKickShapedSinceSeed && AnalysisRun.seconds($0.hostTime) >= kicks.start }
            .map { AnalysisRun.seconds($0.hostTime) - kicks.start }
        let relock = settleTime(run: run, track: tr, from: kicks.start, to: kicks.end)
        print(String(format: "TRACKER-EVAL click-bypass cold start %@: flag %d / kickConfirmed %d of %d bass hops; kick enters: flag after %@, re-lock %@",
                     kind, w.flagged, w.confirmed, w.hops, flagT.map { String(format: "%.2f s", $0) } ?? "never",
                     relock.map { String(format: "%.2f s", $0) } ?? "never"))
        #expect(w.flagged == 0)
        #expect(w.confirmed == 0)
        #expect(flagT != nil && flagT! <= 4)
        #expect(relock != nil && relock! <= 6)
    }

    /// Breakdown after kicks: no grid change, BPM held, never kick-confirmed after beat 5; re-lock on the kick's return.
    /// (The flag stays true here from the kicks before the breakdown: the grid really is kick-backed.)
    @Test(arguments: scenarios)
    func breakdown(kind: String) {
        let bpm = 180.0
        let tr = SyntheticTrack([Section(beats: Int(bpm / 60 * 12), bpm: bpm), Self.bassSection(kind, bpm: bpm, beats: 64),
                                 Section(beats: Int(bpm / 60 * 12), bpm: bpm)])
        let run = AnalysisRun(tr.synth.buf, sampleRate: 44_100, beat: tr.trackerConfig)
        let bd = tr.sections[1], after = tr.sections[2]
        let w = Self.scan(run, from: bd.start, to: bd.end, bpm: bpm, confirmedFrom: bd.start + 5 * 60 / bpm)
        let relock = settleTime(run: run, track: tr, from: after.start, to: after.end)
        print(String(format: "TRACKER-EVAL click-bypass breakdown %@: epoch changes %d, max |BPM−true| %.2f, kickConfirmed (from beat 5) %d of %d hops, re-lock %@",
                     kind, w.epochChanges, w.maxBPMDev, w.confirmed, w.hops, relock.map { String(format: "%.2f s", $0) } ?? "never"))
        #expect(w.epochChanges == 0)
        #expect(w.maxBPMDev <= 1.5)
        #expect(w.confirmed == 0)
        #expect(relock != nil && relock! <= 4)
    }
}
