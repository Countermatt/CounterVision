import Foundation
import Testing
import VisCore
@testable import VisSync

// Review S2 (user decision 2026-12-04): trusted rkbx_link with NO reported BPM received yet (`/master/bpm/current`
// is only sent on change, so after a relaunch / profile switch / receiver restart the slope cross-check
// `bpmMismatch` can't run) is rejected like in verified mode when it disagrees with a kick-confirmed audio grid for
// `rkbxDisagreeBeats` anchors in a row. Once a reported BPM was received, trusted behaviour is unchanged.

/// `FakeRkbx` always reports the deck BPM; this zeroes it (rkbx_link hasn't sent `/master/bpm/current`) while
/// `withheld(t)`.
private func feed(_ fake: FakeRkbx, _ t: Double, withheld: (Double) -> Bool = { _ in true }) {
    fake.update(t)
    if withheld(t) { fake.snap.reportedBPM = 0 }
}

/// Frames where the rkbx agreement check has a kick-confirmed audio reference.
private func firstReference(_ log: [FrameLog]) -> Double? { log.first { $0.diag.rkbxAudioReference }?.t }

@Suite struct RkbxUnconfirmedGuardTests {

    /// Wrong rkbx timelines (bad offsets after a rekordbox update): a quarter beat late, half a beat off, 3 % fast.
    /// Without a reported BPM they drive at first (trusted, before audio confirms), then are dropped to audio after
    /// `rkbxDisagreeBeats` disagreeing anchors, sticky, with a warning and no phase jump; the visuals end on the kicks.
    @Test(arguments: [(175.0, 0.25), (175.0, 0.5), (180.25, 0.0)])
    func unconfirmedDisagreeingRkbxDropsToAudio(deckBPM: Double, beat0: Double) {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let fake = FakeRkbx(SimTimeline(bpm: deckBPM, beat0: beat0))
        let arb = rkbxArbiter(fake)
        #expect(ClockSettings.rekordbox.rkbxTrusted)
        let log = runFrames(arb, audio: audio, from: 0, to: 30, before: { feed(fake, $0) })
        #expect(log.contains { $0.state.source == .rkbx })  // trusted: drove before the audio grid was confirmed
        let drop = log.indices.last { $0 > 0 && log[$0 - 1].state.source == .rkbx && log[$0].state.source != .rkbx }
        #expect(drop != nil)
        if let d = drop, let ref = firstReference(log) {
            #expect(log[d].state.source == .audio)
            #expect(log[d].diag.rkbxBlock == .disagreePhase || log[d].diag.rkbxBlock == .disagreeTempo)
            #expect(log[d].diag.rkbxWarning && !log[d].diag.rkbxDisagreesWithAudio)
            #expect(log[d...].allSatisfy { $0.state.source == .audio })  // sticky (no master change)
            // 4 anchors at 175 ≈ 1.4 s after the reference appears; a tempo-only start needs `rkbxTempoDisagreeSeconds`
            // (3 s) or the phase to drift out (3 % ≈ 10 ms per beat).
            let maxDelay = deckBPM == 175 ? 2.0 : 4.5
            #expect(log[d].t - ref < maxDelay, "dropped \(log[d].t - ref) s after the reference")
            print(String(format: "S2 guard (deck %.2f, beat0 %.2f): reference at %.2f s, dropped at %.2f s (+%.2f s), block %@",
                         deckBPM, beat0, ref, log[d].t, log[d].t - ref, "\(log[d].diag.rkbxBlock)"))
        }
        let last = log.last!
        #expect(last.diag.rkbxDrops == 1)
        #expect(abs(last.diag.rkbxAudioOffsetMs) < 3, "offset \(last.diag.rkbxAudioOffsetMs)")  // rolled back
        #expect(log.filter { $0.t > 25 }.allSatisfy { abs(errMs($0, music)) < 5 }, "max err \(maxErrMs(log, music, from: 25, to: 30))")
        expectRkbxContinuity(log)
    }

    /// Same wrong timelines, but rkbx_link has sent a reported BPM: trusted behaviour unchanged (keeps driving, the
    /// disagreement is only reported).
    @Test(arguments: [(175.0, 0.25), (175.0, 0.5), (180.25, 0.0)])
    func reportedBPMKeepsTrustedBehaviour(deckBPM: Double, beat0: Double) {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let deck = SimTimeline(bpm: deckBPM, beat0: beat0)
        let fake = FakeRkbx(deck)
        let arb = rkbxArbiter(fake)
        let log = runFrames(arb, audio: audio, from: 0, to: 30, before: { feed(fake, $0, withheld: { _ in false }) })
        let enter = log.firstIndex { $0.state.source == .rkbx }
        #expect(enter != nil)
        if let e = enter { #expect(log[e...].allSatisfy { $0.state.source == .rkbx }) }
        let last = log.last!
        #expect(last.diag.rkbxDrops == 0 && last.diag.rkbxBlock == .none && !last.diag.rkbxWarning)
        #expect(log.contains { $0.diag.rkbxDisagreesWithAudio })
        #expect(log.filter { $0.t > 25 }.allSatisfy { abs(errMs($0, deck)) < 5 }, "max err vs deck \(maxErrMs(log, deck, from: 25, to: 30))")
        expectRkbxContinuity(log)
    }

    /// No reported BPM, rkbx agrees with the audio grid (15 ms ahead: learned offset): keeps driving, verified.
    @Test func unconfirmedAgreeingRkbxKeepsDriving() {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let fake = FakeRkbx(music)
        fake.lead = 0.015
        let arb = rkbxArbiter(fake)
        let log = runFrames(arb, audio: audio, from: 0, to: 30, before: { feed(fake, $0) })
        let enter = log.firstIndex { $0.state.source == .rkbx }
        #expect(enter != nil)
        if let e = enter { #expect(log[e...].allSatisfy { $0.state.source == .rkbx }) }
        let last = log.last!
        #expect(last.diag.rkbxDrops == 0 && !last.diag.rkbxWarning && !last.diag.rkbxDisagreesWithAudio)
        #expect(last.diag.rkbxAgreeing && last.diag.rkbxAudioReference && !last.diag.rkbxUnverified)
        #expect(log.filter { $0.t > 25 }.allSatisfy { abs(errMs($0, music)) < 5 && abs(barErrMs($0, music)) < 5 })
        expectRkbxContinuity(log)
    }

    /// No reported BPM and no kick-confirmed audio grid (beatless / unconfirmed kicks / silence): nothing to check
    /// against, so even a wrong rkbx drives alone (unverified), as before.
    @Test(arguments: [0, 1, 2])
    func noAudioReferenceRkbxStillDrives(mode: Int) {
        let music = SimTimeline(bpm: 165)
        let audio = rbAudio(music)
        switch mode {
        case 0: audio.beatless = true
        case 1: audio.kicksUnconfirmed = true; audio.kicksNotShaped = true
        default: audio.silent = true
        }
        let deck = SimTimeline(bpm: 165, beat0: 0.5)
        let fake = FakeRkbx(deck)
        let arb = rkbxArbiter(fake, bpm: 165)
        let log = runFrames(arb, audio: audio, from: 0, to: 20, before: { feed(fake, $0) })
        let enter = log.firstIndex { $0.state.source == .rkbx }
        #expect(enter != nil)
        if let e = enter { #expect(log[e...].allSatisfy { $0.state.source == .rkbx && !$0.diag.rkbxAudioReference }) }
        #expect(log.last!.diag.rkbxDrops == 0 && !log.last!.diag.rkbxWarning)
        #expect(log.filter { $0.t > 10 }.allSatisfy { abs(barErrMs($0, deck)) < 5 })
        expectRkbxContinuity(log)
    }

    /// rekordbox gridded the track at half / double tempo (beats on the kicks), no reported BPM: a clean ×2 / ×½ grid
    /// is a trusted choice (user decision 2026-11-28: "gridded at 115 runs at 115"), not bad data: it keeps driving.
    @Test(arguments: [(230.0, 115.0), (130.0, 260.0)])
    func cleanOctaveGridIsNotBadData(music bpm: Double, grid: Double) {
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music)
        let fake = FakeRkbx(SimTimeline(bpm: grid))
        let arb = rkbxArbiter(fake, bpm: bpm)
        let log = runFrames(arb, audio: audio, from: 0, to: 30, before: { feed(fake, $0) })
        let tail = log.filter { $0.t > 12 }
        #expect(tail.allSatisfy { $0.state.source == .rkbx && abs($0.state.bpm - grid) < 0.2 }, "bpm \(tail.last?.state.bpm ?? 0)")
        #expect(log.last!.diag.rkbxDrops == 0 && !log.last!.diag.rkbxWarning)
        let c = continuity(log)
        #expect(c.backwards == 0 && c.badSkips == 0)
    }

    /// Rejected while unconfirmed; then a reported BPM arrives (fader touched): the rejection stays (sticky, no
    /// new evidence about the phase), but no new one can happen. A master / track change clears it: the same wrong
    /// grid now drives (trusted, report received) and is only reported as disagreeing.
    @Test func rejectionStaysAfterReportUntilMasterChange() {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let deck = SimTimeline(bpm: 175, beat0: 0.25)
        let fake = FakeRkbx(deck)
        let arb = rkbxArbiter(fake)
        let tReport = 15.0, tMaster = 22.0
        let log = runFrames(arb, audio: audio, from: 0, to: 35, before: { t in
            feed(fake, t, withheld: { $0 < tReport })
            if t >= tMaster { fake.snap.masterChanges = 1 }  // new track on the master deck
        })
        let rejected = log.filter { $0.t > 10 && $0.t < tMaster }
        #expect(rejected.allSatisfy { $0.state.source == .audio && $0.diag.rkbxWarning
                && ($0.diag.rkbxBlock == .disagreePhase || $0.diag.rkbxBlock == .disagreeTempo) })
        let back = log.first { $0.t >= tMaster && $0.state.source == .rkbx }
        #expect(back != nil)
        if let b = back { #expect(b.t < tMaster + 1, "back on rkbx at \(b.t)") }
        let after = log.filter { $0.t > tMaster + 1 }
        #expect(after.allSatisfy { $0.state.source == .rkbx && !$0.diag.rkbxWarning })
        #expect(after.contains { $0.diag.rkbxDisagreesWithAudio })
        #expect(log.last!.diag.rkbxDrops == 1)
        expectRkbxContinuity(log)
    }
}
