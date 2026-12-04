import Foundation
import Testing
import VisCore
@testable import VisSync

// Review S1: the reported-vs-slope BPM mismatch must stay latched across fit restarts (pause, hot cue / beat jump,
// reported-BPM step), so a broken rkbx_link (wrong offsets / sample rate) doesn't flap back in as the trusted clock
// after every cue. These tests run the REAL receiver filter (`RkbxTimeline`) behind the arbiter, unlike `FakeRkbx`.

/// rkbx source that feeds a real `RkbxTimeline` with 60 Hz master bar-phase packets from `deck` (positions as
/// rkbx_link would compute them) and `/master/bpm/current` on change from `reported`.
final class TimelineRkbx: RkbxSource {
    var tl = RkbxTimeline()
    var deck: SimTimeline
    /// The BPM rekordbox reports at t (rkbx_link sends it only on change).
    var reported: (Double) -> Double
    /// Packets are not sent while `paused(t)` (rekordbox paused: no beat changes).
    var paused: (Double) -> Bool = { _ in false }
    private var lastPacket = -1.0
    private var lastReported: Float = -1

    init(deck: SimTimeline, reported: @escaping (Double) -> Double) {
        self.deck = deck
        self.reported = reported
        tl.setStatus(.listening, port: RkbxReceiver.defaultPort)
    }

    func latestSnapshot() -> RkbxSnapshot { tl.snapshot }

    func masterTitle(at t: Double) { tl.handle(.masterTitle, at: host(t)) }

    func update(_ t: Double) {
        var tp = lastPacket < 0 ? (t * 60).rounded(.down) / 60 : lastPacket + 1.0 / 60
        while tp <= t + 1e-9 {
            lastPacket = tp
            if !paused(tp) {
                let r = Float(reported(tp))
                if r != lastReported { lastReported = r; tl.handle(.bpm(deck: -1, value: r), at: host(tp)) }
                let b = deck.beat(at: tp)
                let v = Float((b.truncatingRemainder(dividingBy: 4) + 4).truncatingRemainder(dividingBy: 4) / 4)
                tl.handle(.beat(deck: -1, period: 4, value: v), at: host(tp))
            }
            tp += 1.0 / 60
        }
        tl.idle(at: host(t))
    }
}

/// rkbx_link converting a 48 kHz deck with a hard-coded 44.1 kHz: positions 8.8 % fast vs the reported BPM.
let wrongRate = 48_000.0 / 44_100

private func latchArbiter(_ rk: TimelineRkbx, bpm: Double = 175) -> ClockArbiter {
    ClockArbiter(link: nil, settings: rbSettings(bpm: bpm), rkbx: rk)
}

private func onRkbx(_ f: FrameLog) -> Bool { f.state.source == ClockSource.rkbx }
private func blockedByMismatch(_ f: FrameLog) -> Bool { !onRkbx(f) && f.diag.rkbxBlock == RkbxBlock.bpmMismatch }
private func frames(_ log: [FrameLog], after a: Double, before b: Double = .infinity) -> [FrameLog] {
    log.filter { (f: FrameLog) -> Bool in f.t > a && f.t < b }
}

@Suite struct RkbxMismatchLatchTests {

    /// Timeline level: the latch survives a pause, a beat jump and a reported-BPM step, and the known-wrong slope
    /// tempo is not carried over the restart.
    @Test func latchSurvivesFitRestarts() {
        var tl = RkbxTimeline()
        let reported = 175.0, actual = reported * wrongRate
        tl.handle(.bpm(deck: -1, value: Float(reported)), at: host(0))
        var offset = 0.0
        func feed(_ t: Double) {
            let b = offset + t * actual / 60
            tl.handle(.beat(deck: -1, period: 4, value: Float(b.truncatingRemainder(dividingBy: 4) / 4)), at: host(t))
        }
        for i in 1...240 { feed(Double(i) / 60) }
        #expect(tl.snapshot.bpmMismatch)
        // Pause 1 s → gap restart.
        feed(5.0)
        #expect(tl.snapshot.bpmMismatch)
        #expect(tl.snapshot.bpm == reported, "bpm \(tl.snapshot.bpm): wrong slope carried over the restart")
        for i in 1...30 { feed(5.0 + Double(i) / 60) }
        #expect(tl.snapshot.bpmMismatch)
        // Hot cue: jump 1.5 beats → discontinuity restart.
        offset = 1.5
        feed(5.6)
        #expect(tl.snapshot.discontinuities == 1)
        #expect(tl.snapshot.bpmMismatch && tl.snapshot.bpm == reported)
        for i in 1...120 { feed(5.6 + Double(i) / 60) }
        // Reported step > 2 % (still broken: slope follows at the wrong rate).
        tl.handle(.bpm(deck: -1, value: Float(reported * 1.05)), at: host(7.6))
        #expect(tl.snapshot.bpmMismatch)
        // A master change clears it.
        tl.handle(.masterTitle, at: host(7.7))
        #expect(!tl.snapshot.bpmMismatch)
    }

    /// (a) Wrong-rate timeline with hot cues and pauses at intervals both above and below the latch time: after the
    /// first mismatch, trusted rkbx never drives again until the master / track changes.
    @Test(arguments: [1.2, 3.0])
    func wrongRateNeverReentersAfterLatch(cueEvery: Double) {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let deck = SimTimeline(bpm: 175 * wrongRate)
        let rk = TimelineRkbx(deck: deck, reported: { _ in 175 })
        // Pause 0.8 s every 4th event, otherwise a hot cue (jump 1.5 beats).
        var events: [Double] = []
        // From 1 s: with cues every 1.2 s no fit restart is ever more than ~0.8 s of fitted data away, so the latch
        // must accumulate disagreement across restarts (it can't latch within one fit).
        var e = 1.0
        while e < 38 { events.append(e); e += cueEvery }
        for (i, ev) in events.enumerated() where i % 4 != 3 { deck.jump(by: 1.5, at: ev) }
        let pauses = events.enumerated().filter { $0.offset % 4 == 3 }.map(\.element)
        rk.paused = { t in pauses.contains { t >= $0 && t < $0 + 0.8 } }
        let arb = latchArbiter(rk)
        var latchedAt: Double?
        let log = runFrames(arb, audio: audio, from: 0, to: 40, before: { t in
            rk.update(t)
            if latchedAt == nil, rk.tl.snapshot.bpmMismatch { latchedAt = t }
        })
        guard let l = latchedAt else { Issue.record("never latched"); return }
        #expect(l < 8, "latched only at \(l)")
        let after = frames(log, after: l)
        let reentered = after.filter(onRkbx).count
        #expect(reentered == 0, "rkbx re-entered \(reentered) frames")
        // Stronger than "not on rkbx" (cues 1.2 s apart also trip the arbiter's `unstable` block): the mismatch block
        // (which outranks `unstable`) must hold on every frame with packets flowing, i.e. outside pauses (+0.3 s).
        let flowing = after.filter { (f: FrameLog) -> Bool in !pauses.contains { f.t >= $0 && f.t < $0 + 1.1 } }
        let notMismatch = flowing.filter { !blockedByMismatch($0) }.count
        #expect(notMismatch == 0, "\(notMismatch) frames not blocked by the mismatch after the latch")
        #expect(log.last.map(blockedByMismatch) == true)
        #expect(rk.tl.snapshot.bpmMismatch)
        print(String(format: "S1 wrong rate, cue every %.1f s: latched at %.2f s, rkbx frames after latch %d", cueEvery, l, reentered))
        expectRkbxContinuity(log)
    }

    /// (b) A normal fader move on good data: gentle ramp, then a > 2 % step (tempo reset / hard move). rkbx keeps
    /// driving the whole time and the mismatch never latches.
    @Test func faderMovesKeepRkbxDriving() {
        let music = SimTimeline(bpm: 175)
        music.ramp(to: 185, from: 10, over: 2)
        music.setTempo(175, at: 18)  // −5.4 % in one step
        music.ramp(to: 168, from: 24, over: 1.5)
        let audio = rbAudio(music)
        let rk = TimelineRkbx(deck: music, reported: { music.bpm(at: $0) })
        let arb = latchArbiter(rk)
        var everMismatch = false
        let log = runFrames(arb, audio: audio, from: 0, to: 34, before: { t in
            rk.update(t)
            if rk.tl.snapshot.bpmMismatch { everMismatch = true }
        })
        #expect(!everMismatch)
        let entered = log.first(where: onRkbx)?.t ?? 99
        #expect(entered < 3, "entered at \(entered)")
        #expect(frames(log, after: entered).allSatisfy(onRkbx))
        #expect(maxErrMs(log, music, from: 30, to: 34) < 5)
        expectRkbxContinuity(log)
    }

    /// (b') A fast real fader throw (175 → 210 in 2 s) may latch while the 1 s fit lags behind; once the tempo is
    /// steady the fit agrees with the reported BPM again and the latch clears: rkbx drives again, not locked out.
    @Test func fastFaderThrowUnlatches() {
        let music = SimTimeline(bpm: 175)
        music.ramp(to: 210, from: 10, over: 2)
        let audio = rbAudio(music)
        let rk = TimelineRkbx(deck: music, reported: { music.bpm(at: $0) })
        let arb = latchArbiter(rk)
        let log = runFrames(arb, audio: audio, from: 0, to: 24, before: { t in rk.update(t) })
        #expect(!rk.tl.snapshot.bpmMismatch)
        #expect(frames(log, after: 16).allSatisfy(onRkbx), "rkbx locked out after a fast fader move")
        print("S1 fast fader throw: mismatch-blocked frames \(log.filter(blockedByMismatch).count)")
        expectRkbxContinuity(log)
    }

    /// (c) A master / track change clears the latch: the new (good) deck drives again. If rkbx_link is still broken,
    /// it latches again within ~2 s and drops out.
    @Test(arguments: [false, true])
    func masterChangeClearsLatch(stillBroken: Bool) {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let deck = SimTimeline(bpm: 175 * wrongRate)
        let rk = TimelineRkbx(deck: deck, reported: { _ in 175 })
        let arb = latchArbiter(rk)
        let tSw = 15.0
        var switched = false
        let log = runFrames(arb, audio: audio, from: 0, to: 30, before: { t in
            if t >= tSw && !switched {
                switched = true
                rk.masterTitle(at: t)
                if !stillBroken { rk.deck = music }  // new deck, correct positions
            }
            rk.update(t)
        })
        #expect(frames(log, after: 6, before: tSw).allSatisfy(blockedByMismatch))
        if stillBroken {
            #expect(frames(log, after: tSw + 3).allSatisfy(blockedByMismatch))
            let n = frames(log, after: tSw).filter(onRkbx).count
            print("S1 master change, still broken: rkbx frames after the change \(n)")
        } else {
            let back = frames(log, after: tSw).first(where: onRkbx)?.t ?? 99
            #expect(back < tSw + 1.5, "re-entered at \(back)")
            #expect(frames(log, after: back).allSatisfy(onRkbx))
            #expect(maxErrMs(log, music, from: 26, to: 30) < 5)
            expectRkbxContinuity(log)
        }
        // Still broken: re-entering at the wrong rate (8.8 % off the clock) seeds rkbx's tempo by design (NM1: a step
        // beyond `maxRateDeviation`), so only the phase is checked: never backwards, whole-beat skips only.
        let c = rkbxContinuity(log).c
        #expect(c.backwards == 0 && c.badSkips == 0)
    }
}
