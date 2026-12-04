import Foundation
import Testing
import VisCore
@testable import VisSync

/// Settings with every numeric tunable set to the same (bad) value, on top of `base` (the rig profile).
func filledSettings(_ v: Double, float: Float, base: ClockSettings = .rekordbox) -> ClockSettings {
    var s = base
    s.quantum = v; s.initialBPM = v; s.maxRateDeviation = v; s.slewTimeConstantBeats = v
    s.relockAfterGapSeconds = v; s.lockedPhaseErrorMs = v; s.linkPeerGraceSeconds = v; s.audioStaleSeconds = v
    s.audioEnterConfidence = float; s.audioExitConfidence = float; s.audioHoldSeconds = v
    s.audioKickEvidenceBeats = v; s.audioKickEvidenceMinSeconds = v
    s.audioTempoSmoothingSeconds = v; s.audioTempoStepRatio = v; s.audioTempoStepHoldSeconds = v
    s.audioOctaveTolerance = v; s.audioOctaveHoldSeconds = v; s.coastTempoAveragingSeconds = v
    s.audioConfidenceWindowSeconds = v; s.audioStepGiveUpSeconds = v; s.audioEnterGridBeats = v; s.audioReseedRatio = v
    s.audioEnterUnconfirmedBeats = v; s.audioEnterFoldedBeats = v; s.audioFoldedStepHoldSeconds = v; s.audioOctaveGiveUpSeconds = v
    s.audioTempoOnlySlewPerSecond = v
    s.audioEnterConfirmBeats = v
    s.audioPreferredMinBPM = v; s.audioPreferredMaxBPM = v; s.audioOutOfRangeHoldSeconds = v
    s.maxNudgeMs = v
    return s
}

@Suite struct HandoverTests {
    /// M1: a new arbiter continues an old one's beat with no visible step.
    @Test func handoverWithHostTimeIsSeamless() {
        let tl = SimTimeline(bpm: 175)
        let link = FakeLink(tl)
        let audio = FakeAudio(SimTimeline(bpm: 175))
        let a = ClockArbiter(link: link, settings: settings())
        let logA = runFrames(a, audio: audio, from: 2, to: 6)
        let last = logA.last!
        let b = ClockArbiter(link: link, settings: settings(bpm: 120))
        b.handover(from: last.state, at: host(last.t))
        let logB = runFrames(b, audio: audio, from: last.t + 1.0 / 60, to: 12)
        let c = continuity([last] + logB)
        #expect(c.backwards == 0 && c.minRatio > 0.99 && c.maxRatio < 1.01 && c.skips == 0)
        for f in logB {
            #expect(f.state.source == .link)
            #expect(abs(phaseErrorMs(visual: f.state.beat, reference: tl.beat(at: f.t), modulo: 4, bpm: 175)) < 1)
        }
    }

    /// Without a host time the beat holds for one frame, then slews back onto Link. Also recorded + replayable.
    @Test func handoverWithoutHostTimeHoldsOneFrameAndIsRecorded() {
        let tl = SimTimeline(bpm: 175)
        let link = FakeLink(tl)
        let audio = FakeAudio(SimTimeline(bpm: 175))
        let a = ClockArbiter(link: link, settings: settings())
        let last = runFrames(a, audio: audio, from: 2, to: 6).last!
        let b = ClockArbiter(link: link, settings: settings())
        let rec = ClockRecorder(capacity: 5_000)
        b.attachRecorder(rec)
        b.handover(from: last.state)
        let logB = runFrames(b, audio: audio, from: last.t + 1.0 / 60, to: 12)
        #expect(logB[0].state.beat == last.state.beat)
        let c = continuity(Array(logB.dropFirst()))
        #expect(c.backwards == 0 && c.minRatio >= 0.919 && c.maxRatio <= 1.081)
        #expect(abs(phaseErrorMs(visual: logB.last!.state.beat, reference: tl.beat(at: logB.last!.t), modulo: 4, bpm: 175)) < 5)
        #expect(ClockReplayer.replay(rec.recording()) == logB.map(\.state))
    }
}

@Suite struct SanitiseTests {
    @Test func initRejectsInvalidSettings() {
        let arb = ClockArbiter(link: nil, settings: filledSettings(.nan, float: .nan))
        #expect(arb.settings == ClockSettings.rekordbox)
    }

    /// M2: NaN / 0 / negative settings through `.setSettings`: invalid fields keep the old value, clock stays finite.
    @Test @MainActor func setSettingsSanitises() {
        let tl = SimTimeline(bpm: 175)
        let link = FakeLink(tl)
        let audio = FakeAudio(SimTimeline(bpm: 175))
        let arb = ClockArbiter(link: link, settings: settings())
        let before = arb.settings
        var afterNaN: ClockSettings? = nil, afterZero: ClockSettings? = nil
        var step = 0
        let log = runFrames(arb, audio: audio, from: 2, to: 12) { t in
            if step == 0 && t >= 4 { arb.post(.setSettings(filledSettings(.nan, float: .nan, base: before))); step = 1 }
            else if step == 1 && t >= 5 { afterNaN = arb.settings; arb.post(.setSettings(filledSettings(0, float: 0, base: before))); step = 2 }
            else if step == 2 && t >= 6 { afterZero = arb.settings; arb.post(.setSettings(filledSettings(-1, float: -1, base: before))); step = 3 }
            else if step == 3 && t >= 7 { arb.post(.setSettings(filledSettings(.infinity, float: .infinity, base: before))); step = 4 }
            else if step == 4 && t >= 8 { arb.post(.setQuantum(.nan)); arb.post(.nudge(ms: .nan)); step = 5 }
        }
        #expect(afterNaN == before)
        let z = afterZero!
        #expect(z.quantum == 4 && z.initialBPM == before.initialBPM)            // out of range: kept
        #expect(z.slewTimeConstantBeats == before.slewTimeConstantBeats)        // must be > 0: kept
        #expect(z.audioStaleSeconds == before.audioStaleSeconds)
        #expect(z.audioTempoStepRatio == before.audioTempoStepRatio && z.audioOctaveTolerance == before.audioOctaveTolerance)
        #expect(z.lockedPhaseErrorMs == before.lockedPhaseErrorMs)
        #expect(z.maxRateDeviation == 0 && z.linkPeerGraceSeconds == 0)       // 0 is valid for these
        #expect(z.audioTempoStepHoldSeconds == 0 && z.audioOctaveHoldSeconds == 0 && z.audioKickEvidenceBeats == 0)
        // Negative and infinite values all rejected afterwards.
        #expect(arb.settings == z)
        let c = continuity(log)
        #expect(c.backwards == 0)
        #expect(log.allSatisfy { $0.state.beat.isFinite && $0.state.bpm.isFinite && $0.state.phase.isFinite })
        #expect(log.last!.diag.userOffsetMs == 0)
        #expect(log.last!.diag.nonFiniteRecoveries == 0)
    }

    /// m6: inverted confidence hysteresis (enter < exit) falls back to BOTH values from the fallback.
    @Test func invertedConfidenceHysteresisFallsBack() {
        var bad = ClockSettings.rekordbox
        bad.audioEnterConfidence = 0.2; bad.audioExitConfidence = 0.7
        var fallback = ClockSettings.rekordbox
        fallback.audioEnterConfidence = 0.6; fallback.audioExitConfidence = 0.4
        let o = bad.sanitized(fallback: fallback)
        #expect(o.audioEnterConfidence == 0.6 && o.audioExitConfidence == 0.4)
        // Equal values and valid ordering pass through unchanged.
        bad.audioEnterConfidence = 0.5; bad.audioExitConfidence = 0.5
        let eq = bad.sanitized(fallback: fallback)
        #expect(eq.audioEnterConfidence == 0.5 && eq.audioExitConfidence == 0.5)
        bad.audioEnterConfidence = 0.8; bad.audioExitConfidence = 0.1
        let ok = bad.sanitized(fallback: fallback)
        #expect(ok.audioEnterConfidence == 0.8 && ok.audioExitConfidence == 0.1)
        // Inversion created by clamping one field (exit invalid -> fallback 0.4 > enter 0.3) also falls back.
        bad.audioEnterConfidence = 0.3; bad.audioExitConfidence = .nan
        let mixed = bad.sanitized(fallback: fallback)
        #expect(mixed.audioEnterConfidence == 0.6 && mixed.audioExitConfidence == 0.4)
    }

    /// Non-finite inputs (Link snapshot, audio tempo) never reach the output.
    @Test func nonFiniteInputsStayContained() {
        let arb = ClockArbiter(link: nil, settings: settings())
        var f = AudioFeatures()
        f.silent = false; f.audioBPM = .nan; f.audioTempoConfidence = .nan
        var last = -Double.infinity
        for i in 0..<600 {
            let t = 2 + Double(i) / 60
            f.hostTime = host(t - 0.03); f.audioBeatHostTime = host(t - 0.1)
            let bad = LinkSnapshot(hostTime: host(t), bpm: i % 2 == 0 ? .nan : .infinity, beat: .nan, peers: 1, enabled: true)
            let s = arb.step(at: host(t), link: bad, audio: f)
            #expect(s.beat.isFinite && s.bpm.isFinite && s.beat > last)
            last = s.beat
        }
    }
}

@Suite struct BarSkipTests {
    /// M8: audio → Link handover with whole-beat bar errors. The fraction is slewed, whole beats are skipped
    /// forward exactly at a beat boundary.
    @Test(arguments: [(1.0, 1.0), (2.0, 2.0), (1.4, 1.0), (-1.0, 3.0)])
    func audioToLinkBarSkip(offset: Double, expectedSkip: Double) {
        let bpm = 175.0, tJoin = 8.0
        let music = SimTimeline(bpm: bpm)
        let link = FakeLink(SimTimeline(bpm: bpm)); link.peers = 0
        let audio = FakeAudio(music)
        let arb = ClockArbiter(link: link, settings: settings())
        var log: [FrameLog] = []
        var joined = false
        for i in 0..<Int(14 * 60.0) {
            let t = 2 + Double(i) / 60
            if !joined, t >= tJoin, let prev = log.last {
                // Link session = our visual beat + offset; the deck follows Link (music moves by the fraction).
                let visualAtT = prev.state.beat + bpm / 60 * (t - prev.t)
                link.timeline = SimTimeline(bpm: bpm, t0: t, beat0: visualAtT + offset)
                let frac = offset - offset.rounded()
                if frac != 0 { music.jump(by: frac, at: t) }
                link.peers = 1
                joined = true
            }
            let s = arb.state(at: host(t), audio: audio.features(forFrameAt: t))
            log.append(FrameLog(t: t, state: s, diag: arb.diagnostics))
        }
        #expect(log.filter { $0.t < tJoin && $0.t > 3 }.allSatisfy { $0.state.source == .audio })
        let c = continuity(log)
        #expect(c.backwards == 0 && c.minRatio >= 0.919 && c.maxRatio <= 1.081)
        #expect(c.badSkips == 0)
        #expect(c.skippedBeats == expectedSkip)
        let beatSec = 60 / bpm
        for f in log where f.t > tJoin + 6 * beatSec {
            #expect(f.state.source == .link)
            let ref = link.timeline.beat(at: f.t)
            #expect(abs(phaseErrorMs(visual: f.state.beat, reference: ref, modulo: 1, bpm: bpm)) < 5)
            #expect(abs(phaseErrorMs(visual: f.state.beat, reference: ref, modulo: 4, bpm: bpm)) < 5)
        }
    }
}

@Suite struct MinorFixTests {
    /// Minor 9: hops with audioBeatHostTime == 0 are ignored (last valid beat held).
    @Test func zeroAudioBeatTimeIsIgnored() {
        let music = SimTimeline(bpm: 175)
        let audio = FakeAudio(music)
        let arb = ClockArbiter(link: nil, settings: settings())
        let log = runFrames(arb, audio: audio, from: 2, to: 14,
                            mutate: { t, f in if t > 6 && t < 7.5 { f.audioBeatHostTime = 0 } })
        for f in log where f.t > 5 {
            #expect(f.state.source == .audio)
            #expect(abs(phaseErrorMs(visual: f.state.beat, reference: music.beat(at: f.t), modulo: 1, bpm: 175)) < 5)
        }
    }

    /// Minor 7: diagnostics reach the UI through the triple buffer.
    @Test @MainActor func diagnosticsPublished() {
        let arb = ClockArbiter(link: FakeLink(SimTimeline(bpm: 175)), settings: settings())
        let log = runFrames(arb, audio: FakeAudio(SimTimeline(bpm: 175)), from: 2, to: 4)
        #expect(arb.latestDiagnostics() == log.last!.diag)
        #expect(arb.latestDiagnostics().linkUsable)
    }
}
