import Foundation
import Testing
import VisCore
@testable import VisSync

/// Follow-tempo-only (user decision 2026-11-20; rt-review pass 15 MAJOR-3): the tracker is locked on a grid the
/// kick gate won't follow; the internal clock takes its TEMPO, keeps its own phase. Transitions in and out.

/// Per-frame tempo step on consecutive internal-clock frames: |bpm_j / bpm_{j−1} − 1| ≤ slew · min(dt, 0.05) + ε.
/// (Audio frames are excluded: an accepted hard-cut step is taken at once there by design, its phase slewed.)
func maxTempoStepExcess(_ log: [FrameLog], slewPerSecond: Double = 0.08) -> Double {
    var worst = -Double.infinity
    for j in 1..<log.count where log[j].state.source == .freeRun && log[j - 1].state.source == .freeRun {
        let dt = log[j].t - log[j - 1].t
        let step = abs(log[j].state.bpm / log[j - 1].state.bpm - 1)
        worst = max(worst, step - slewPerSecond * min(dt, 0.05) - 1e-6)  // ε: re-anchoring round-off
    }
    return worst
}

@Suite struct TempoOnlyTests {
    /// Tracker locked on unconfirmed, unshaped "kicks" (masked kicks) at `bpm`; the clock starts at `start`.
    static func masked(bpm: Double, start: Double = 160, music: SimTimeline? = nil,
                       arbiter: ((ClockArbiter) -> Void)? = nil,
                       before: @escaping (Double, FakeAudio, ClockArbiter) -> Void = { _, _, _ in },
                       mutate: @escaping (Double, inout AudioFeatures) -> Void = { _, _ in },
                       to end: Double = 20) -> [FrameLog] {
        let m = music ?? SimTimeline(bpm: bpm)
        let audio = rbAudio(m, lag: 0.5)
        audio.kicksUnconfirmed = true
        audio.kicksNotShaped = true
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: start))
        arbiter?(arb)
        return runFrames(arb, audio: audio, from: 2, to: end, before: { t in before(t, audio, arb) }, mutate: mutate)
    }

    @Test func followsTempoNotPhase() {
        let log = Self.masked(bpm: 175)
        expectAudioContinuity(log)
        #expect(maxTempoStepExcess(log) <= 1e-9)
        #expect(log.allSatisfy { $0.state.source != .audio })
        let late = log.filter { $0.t > 6 }
        #expect(late.allSatisfy { $0.diag.audioTempoOnly && !$0.state.coasting && abs($0.state.bpm - 175) < 0.3 })
        #expect(late.allSatisfy { abs($0.diag.phaseErrorBeats) < 1e-9 })  // never pulled towards the anchors
    }

    /// Leaving audio while the tracker stays locked and its grid stable (anchors go stale for > 2 s, health hold):
    /// tempo-only engages on the very frame audio is left, the tempo is continuous and phase stays put.
    @Test func entersTempoOnlyOnTheFrameAudioIsLeft() {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        var frozen: UInt64 = 0
        let log = runFrames(arb, audio: audio, from: 2, to: 16, mutate: { t, f in
            guard t >= 10 else { return }
            if frozen == 0 { frozen = f.audioBeatHostTime }
            f.audioBeatHostTime = frozen   // anchors stop advancing; still locked, confident, not coasting
        })
        expectAudioContinuity(log)
        #expect(maxTempoStepExcess(log) <= 1e-9)
        let leave = log.indices.first { $0 > 0 && log[$0 - 1].state.source == .audio && log[$0].state.source != .audio }
        #expect(leave != nil)
        if let i = leave {
            #expect(log[i].diag.audioTempoOnly)
            #expect(!log[i].state.coasting && log[i].state.coastingSeconds == 0)
            #expect(abs(log[i].state.bpm / log[i - 1].state.bpm - 1) < 0.006)  // ≤ the coast-average switch
        }
    }

    /// Tempo-only → audio once kicks confirm: the phase is slewed in (±8 % cap, no skip), then locked.
    @Test func tempoOnlyToAudioIsSlewed() {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        let tConfirm = 10.0
        let log = Self.masked(bpm: bpm, music: music, mutate: { t, f in
            if t >= tConfirm && f.audioBeatLocked { f.audioGridKickConfirmed = true }
        })
        expectAudioContinuity(log)
        #expect(log.filter { $0.t > 6 && $0.t < tConfirm }.allSatisfy { $0.diag.audioTempoOnly })
        let enter = log.first { $0.state.source == .audio }
        #expect(enter != nil && enter!.t >= tConfirm)
        #expect(log.last!.state.source == .audio && log.last!.state.locked)
        #expect(maxErrMs(log, music, from: 18, to: 20) < 5)
    }

    /// Tempo-only → tracker coasting (breakdown): coasting starts, `coastingSeconds` counted from the last
    /// tempo-only frame.
    @Test func tempoOnlyToCoastingCountsFromLastTempoOnlyFrame() {
        let tb = 10.0
        let log = Self.masked(bpm: 175, before: { t, a, _ in a.beatless = t >= tb })
        expectAudioContinuity(log)
        #expect(maxTempoStepExcess(log) <= 1e-9)
        guard let last = log.lastIndex(where: { $0.diag.audioTempoOnly }), last + 1 < log.count else {
            Issue.record("no tempo-only → coasting transition"); return
        }
        let first = log[last + 1]
        #expect(first.state.coasting)
        #expect(abs(first.state.coastingSeconds - (first.t - log[last].t)) < 1e-6)
        let later = log.last!
        #expect(later.state.coasting && abs(later.state.coastingSeconds - (later.t - log[last].t)) < 1e-6)
        #expect(abs(later.state.bpm - 175) < 0.3)
    }

    /// `.octave` pending (tracker flips to ×2 for 4 s) and then a `.step` (hard cut to 200) while in tempo-only:
    /// the octave keeps the folded tempo (never doubles); the step is taken after its hold and slewed in at 8 %/s.
    @Test func pendingChangesWhileInTempoOnly() {
        let bpm = 150.0
        let music = SimTimeline(bpm: bpm)
        let log = Self.masked(bpm: bpm, start: 150, music: music, mutate: { t, f in
            guard f.audioBPM > 0 else { return }
            if t >= 8 && t < 12 { f.audioBPM = 300 * (f.audioBPM / bpm) }          // ×2 (octave flip, ≤ 300)
            if t >= 14 { f.audioBPM = 200 * (f.audioBPM / bpm) }                     // step (new tempo)
        }, to: 24)
        expectAudioContinuity(log)
        #expect(maxTempoStepExcess(log) <= 1e-9)
        #expect(log.contains { $0.t < 12 && $0.diag.audioTempoPending == .octave })
        #expect(log.filter { $0.t >= 8 && $0.t < 14 }.allSatisfy { abs($0.state.bpm - bpm) < 0.5 })
        #expect(log.contains { $0.t >= 14 && $0.diag.audioTempoPending == .step })
        #expect(abs(log.last!.state.bpm - 200) < 0.5)
        #expect(log.allSatisfy { $0.state.source != .audio })
    }

    /// NaN or 0 slow coast average: tempo-only falls back to the filter tempo, never a non-finite clock.
    @Test(arguments: [Double.nan, 0.0, -Double.infinity] as [Double])
    func badCoastAverageIsIgnored(value: Double) {
        let log = Self.masked(bpm: 175, before: { _, _, arb in arb.setAudioCoastBPMForTests(value) })
        #expect(log.allSatisfy { $0.state.bpm.isFinite && $0.state.beat.isFinite })
        expectAudioContinuity(log)
        #expect(maxTempoStepExcess(log) <= 1e-9)
        #expect(abs(log.last!.state.bpm - 175) < 0.5 && log.last!.diag.audioTempoOnly)
        #expect(log.last!.diag.nonFiniteRecoveries == 0)
    }

    /// pass 15 m3: a handover forgets all grid evidence (valve arming, epoch, confirmation timer): the next features
    /// count as a new epoch, the entry gate restarts and a valve-entered (unconfirmed) grid isn't followed on stale
    /// arming — it re-enters only through the gate + an arming confirmation, so not within 8 beats.
    @Test @MainActor func handoverResetsGridEvidence() {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        audio.kicksUnconfirmed = true            // shaped but never confirmed: the valve path
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: 160))
        let tH = 10.0
        var did = false
        let log = runFrames(arb, audio: audio, from: 2, to: 16) { t in
            if t >= tH && !did { arb.handover(from: arb.lastStateForTests, at: nil); did = true }
        }
        #expect(log.contains { $0.t < tH && $0.state.source == .audio && !$0.diag.audioKickConfirmed })  // valve-entered
        let after = log.first { $0.t >= tH }!
        #expect(after.diag.audioGridStableSeconds < 0.05)               // gate restarted (new epoch for the arbiter)
        #expect(log.filter { $0.t >= tH && $0.t < tH + 8 * 60 / bpm }.allSatisfy { $0.state.source != .audio })
        let c = continuity(log)
        #expect(c.backwards == 0)
    }
}
