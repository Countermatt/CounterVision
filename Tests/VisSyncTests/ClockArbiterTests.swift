import Foundation
import Testing
import VisCore
@testable import VisSync

/// Ableton-profile settings (Link drives the clock) with a known start tempo. The Link tests below are the
/// Ableton chain; the rekordbox (audio-clock) tests use `rbSettings` in RekordboxClockTests.swift.
func settings(bpm: Double = 175) -> ClockSettings { var s = ClockSettings.ableton; s.initialBPM = bpm; return s }

@Suite struct ClockArbiterTests {

    @Test func steadyLink175() {
        let tl = SimTimeline(bpm: 175)
        let link = FakeLink(tl)
        let audio = FakeAudio(SimTimeline(bpm: 175))  // music on the Link grid
        let arb = ClockArbiter(link: link, settings: settings())
        let log = runFrames(arb, audio: audio, from: 2, to: 22)

        let c = continuity(log)
        #expect(c.backwards == 0)
        #expect(c.minRatio > 0.999 && c.maxRatio < 1.001)
        var maxErr = 0.0
        for f in log {
            #expect(f.state.source == .link)
            #expect(f.state.warning == .none)
            maxErr = max(maxErr, abs(phaseErrorMs(visual: f.state.beat, reference: tl.beat(at: f.t), modulo: 4, bpm: 175)))
        }
        #expect(maxErr < 1)
        #expect(abs(log.last!.state.bpm - 175) < 1e-9)
        #expect(log.last!.state.locked && !log.last!.state.coasting)
    }

    /// Joining makes the Link beat jump by 3.4 beats (seen in M0). With a ±8 % rate cap the wrapped error
    /// (−0.6 beat) takes ~7.5 beats to remove; "within 2 beats" is not reachable without a visible speed change.
    @Test func linkJoinIsSlewed() {
        let t0 = 2.0, tJoin = 6.0
        let tl = SimTimeline(bpm: 175, t0: t0, beat0: 0)  // solo Link timeline == our free-run timeline
        let link = FakeLink(tl)
        link.peers = 0
        let audio = FakeAudio(SimTimeline(bpm: 175)); audio.silent = true
        let arb = ClockArbiter(link: link, settings: settings(bpm: 175))
        let log = runFrames(arb, audio: audio, from: t0, to: 20) { t in
            if t >= tJoin && link.peers == 0 { tl.jump(by: 3.4, at: t); link.peers = 1 }
        }

        let c = continuity(log)
        #expect(c.backwards == 0)
        #expect(c.minRatio >= 0.9 && c.maxRatio <= 1.1)
        #expect(c.minRatio >= 0.919 && c.maxRatio <= 1.081)  // the ±8 % cap
        // −0.6 beat wrapped error = −1 whole beat (→ forward skip of 3 at a boundary) + 0.4 slewed
        #expect(c.badSkips == 0 && c.skips == 1 && c.skippedBeats == 3)

        // Before the join: free-run, nothing to correct.
        #expect(log.filter { $0.t < tJoin }.allSatisfy { $0.state.source == .freeRun })
        // Convergence: < 5 ms within |e|/0.08 + 2 beats of the join, and it stays there.
        let beatSec = 60.0 / 175
        let bound = tJoin + (0.4 / 0.08 + 1) * beatSec
        var settledAt: Double? = nil
        for f in log where f.t >= tJoin {
            let e = abs(phaseErrorMs(visual: f.state.beat, reference: tl.beat(at: f.t), modulo: 4, bpm: 175))
            if e < 5 { if settledAt == nil { settledAt = f.t } } else { settledAt = nil }
        }
        #expect(settledAt != nil)
        if let s = settledAt {
            #expect(s <= bound)
            print("linkJoin: settled < 5 ms after \(String(format: "%.2f", (s - tJoin) / beatSec)) beats; rate ratio \(c.minRatio)…\(c.maxRatio)")
        }
        #expect(log.last!.state.source == .link)
    }

    @Test func peersDropFallsBackToAudio() {
        let tl = SimTimeline(bpm: 175)
        let link = FakeLink(tl)
        let audio = FakeAudio(SimTimeline(bpm: 175))
        let arb = ClockArbiter(link: link, settings: settings())
        let tDrop = 10.0
        let log = runFrames(arb, audio: audio, from: 2, to: 25) { t in if t >= tDrop { link.peers = 0 } }
        let c = continuity(log)
        #expect(c.backwards == 0 && c.minRatio >= 0.9 && c.maxRatio <= 1.1)
        #expect(log.filter { $0.t < tDrop + 0.9 }.allSatisfy { $0.state.source == .link })  // grace period
        #expect(log.filter { $0.t > tDrop + 1.1 }.allSatisfy { $0.state.source == .audio && $0.state.warning == .noLinkPeers })
        for f in log { #expect(abs(phaseErrorMs(visual: f.state.beat, reference: tl.beat(at: f.t), modulo: 1, bpm: 175)) < 5) }
    }

    @Test func peersDropWithSilentAudioFreeRuns() {
        let tl = SimTimeline(bpm: 175)
        let link = FakeLink(tl)
        let audio = FakeAudio(SimTimeline(bpm: 175)); audio.silent = true
        let arb = ClockArbiter(link: link, settings: settings(bpm: 120))
        let tDrop = 10.0
        let log = runFrames(arb, audio: audio, from: 2, to: 25) { t in if t >= tDrop { link.peers = 0 } }
        let c = continuity(log)
        #expect(c.backwards == 0 && c.minRatio >= 0.9 && c.maxRatio <= 1.1)
        #expect(log.filter { $0.t > tDrop + 1.1 }.allSatisfy { $0.state.source == .freeRun && abs($0.state.bpm - 175) < 1e-9 })
        // Free-run continues the Link tempo and bar phase exactly.
        for f in log { #expect(abs(phaseErrorMs(visual: f.state.beat, reference: tl.beat(at: f.t), modulo: 4, bpm: 175)) < 1) }
    }

    @Test func linkTempoRampIsFollowed() {
        let tl = SimTimeline(bpm: 170)
        let rampLen = 32 * 60.0 / 175  // 8 bars at the mean tempo
        tl.ramp(to: 180, from: 5, over: rampLen)
        let link = FakeLink(tl)
        let audio = FakeAudio(tl)  // the music follows the Link deck
        let arb = ClockArbiter(link: link, settings: settings(bpm: 170))
        let log = runFrames(arb, audio: audio, from: 2, to: 25)
        let c = continuity(log)
        #expect(c.backwards == 0 && c.minRatio >= 0.99 && c.maxRatio <= 1.01)
        var maxErr = 0.0
        for f in log {
            #expect(f.state.source == .link)
            maxErr = max(maxErr, abs(phaseErrorMs(visual: f.state.beat, reference: tl.beat(at: f.t), modulo: 4, bpm: tl.bpm(at: f.t))))
        }
        #expect(maxErr < 5)
        #expect(abs(log.last!.state.bpm - 180) < 1e-6)
    }

    @Test @MainActor func tapTempoDrivesClockWhenNothingElse() {
        let audio = FakeAudio(SimTimeline(bpm: 160)); audio.silent = true
        let arb = ClockArbiter(link: nil, settings: settings(bpm: 175))
        let tapBPM = 160.0, period = 60 / tapBPM
        // Tap 6 beats starting at 3.1 s (an arbitrary phase) — posted as commands, applied on the next frame.
        var tapsLeft = (0..<6).map { 3.1 + Double($0) * period }
        let log = runFrames(arb, audio: audio, from: 2, to: 15) { t in
            while let first = tapsLeft.first, first <= t { arb.postTap(at: host(first)); tapsLeft.removeFirst() }
        }
        let c = continuity(log)
        #expect(c.backwards == 0 && c.minRatio >= 0.9 && c.maxRatio <= 1.1)
        let last = log.last!
        #expect(last.state.source == .tap)
        #expect(abs(last.state.bpm - tapBPM) < 0.01)
        let ref = (last.t - 3.1) / period
        #expect(abs(phaseErrorMs(visual: last.state.beat, reference: ref, modulo: 1, bpm: tapBPM)) < 5)
    }

    @Test @MainActor func nudgeShiftsPhaseSmoothly() {
        let tl = SimTimeline(bpm: 175)
        let link = FakeLink(tl)
        let audio = FakeAudio(SimTimeline(bpm: 175))
        let arb = ClockArbiter(link: link, settings: settings())
        var nudged = false
        let log = runFrames(arb, audio: audio, from: 2, to: 12) { t in
            if t >= 5 && !nudged { arb.postNudge(ms: 20); nudged = true }
        }
        let c = continuity(log)
        #expect(c.backwards == 0 && c.minRatio >= 0.919 && c.maxRatio <= 1.081)
        let f = log.last!
        let aheadMs = -phaseErrorMs(visual: f.state.beat, reference: tl.beat(at: f.t), modulo: 4, bpm: 175)
        #expect(abs(aheadMs - 20) < 0.5)
        #expect(f.diag.userOffsetMs == 20)
    }

    @Test func noTimeOrBackwardsTimeKeepsState() {
        let arb = ClockArbiter(link: nil, settings: settings())
        let a = arb.step(at: host(1), link: nil, audio: AudioFeatures())
        let b = arb.step(at: host(1.5), link: nil, audio: AudioFeatures())
        let c = arb.step(at: host(1.2), link: nil, audio: AudioFeatures())
        #expect(b.beat > a.beat)
        #expect(c == b)
    }
}

@Suite struct TapTempoTests {
    @Test func averagesARun() {
        var tap = TapTempo()
        for i in 0..<8 { tap.tap(at: host(Double(i) * 60 / 175)) }
        #expect(abs((tap.bpm ?? 0) - 175) < 0.01)
        #expect(tap.runCount == 8)
    }
    @Test func gapStartsNewRunButKeepsTempo() {
        var tap = TapTempo()
        for i in 0..<4 { tap.tap(at: host(Double(i) * 0.4)) }  // 150 BPM
        tap.tap(at: host(10))
        #expect(tap.runCount == 1)
        #expect(abs((tap.bpm ?? 0) - 150) < 0.01)
        #expect(tap.anchorHostTime == host(10))
    }
    @Test func outlierRestartsFromPreviousTap() {
        var tap = TapTempo()
        for i in 0..<4 { tap.tap(at: host(Double(i) * 0.4)) }  // 150
        tap.tap(at: host(1.2 + 0.22))  // ~273 BPM interval (45 % off): tempo changed
        #expect(tap.runCount == 2)
        #expect(abs((tap.bpm ?? 0) - 60 / 0.22) < 0.01)
    }
}

@Suite struct TempoRangeTests {
    /// 150–260 BPM: steady lock, then a 0.45-beat Link realignment slewed within the ±8 % cap.
    @Test(arguments: [150.0, 200.0, 260.0])
    func lockAndSlewAcrossRange(bpm: Double) {
        let tl = SimTimeline(bpm: bpm)
        let link = FakeLink(tl)
        let music = SimTimeline(bpm: bpm)
        let audio = FakeAudio(music)  // the deck follows Link, so the music moves with it
        let arb = ClockArbiter(link: link, settings: settings(bpm: bpm))
        var jumped = false
        let log = runFrames(arb, audio: audio, from: 2, to: 20) { t in
            if t >= 8 && !jumped { tl.jump(by: 0.45, at: t); music.jump(by: 0.45, at: t); jumped = true }
        }
        let c = continuity(log)
        #expect(c.backwards == 0 && c.minRatio >= 0.919 && c.maxRatio <= 1.081)
        #expect(log.allSatisfy { $0.state.source == .link })
        let beatSec = 60 / bpm
        for f in log where f.t < 8 || f.t > 8 + (0.45 / 0.08 + 2) * beatSec {
            #expect(abs(phaseErrorMs(visual: f.state.beat, reference: tl.beat(at: f.t), modulo: 4, bpm: bpm)) < 5)
        }
    }
}
