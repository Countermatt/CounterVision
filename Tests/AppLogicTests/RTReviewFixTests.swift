import Foundation
import Testing
@testable import Visualiser
import VisCore
import VisEngine

@Suite struct SceneSwitchTrackerTests {
    @Test func neverReschedulesActiveScene() {
        var t = SceneSwitchTracker()
        #expect(t.request("A", transition: .immediateCut, beat: 0, quantum: 4, time: 0) == .schedule(.immediateCut))
        t.update(beat: 0.1, time: 0.1)
        #expect(t.active == "A")
        #expect(t.request("A", transition: .cutOnBeat, beat: 1, quantum: 4, time: 1) == .none)
    }

    @Test func backToActiveBeforePendingStartsCancels() {
        var t = SceneSwitchTracker()
        _ = t.request("A", transition: .immediateCut, beat: 0, quantum: 4, time: 0)
        t.update(beat: 0.5, time: 0.5)
        // B crossfade quantised to the next bar (starts at beat 4).
        #expect(t.request("B", transition: .crossfade(beats: 2, quantize: .bar), beat: 1, quantum: 4, time: 1)
                == .schedule(.crossfade(beats: 2, quantize: .bar)))
        #expect(t.request("B", transition: .cutOnBeat, beat: 1.5, quantum: 4, time: 1.2) == .none)   // same pending
        #expect(t.request("A", transition: .cutOnBeat, beat: 2, quantum: 4, time: 1.5) == .cancelPending)
        #expect(t.active == "A" && t.pending == nil)
    }

    @Test func backToOldSceneAfterTransitionStartedIsANormalSwitch() {
        var t = SceneSwitchTracker()
        _ = t.request("A", transition: .immediateCut, beat: 0, quantum: 4, time: 0)
        t.update(beat: 0.5, time: 0.5)
        _ = t.request("B", transition: .crossfade(beats: 8, quantize: .beat), beat: 1, quantum: 4, time: 1)
        // At beat 3 the crossfade A→B is running: going back to A is B→A, never A→A.
        #expect(t.request("A", transition: .cutOnBeat, beat: 3, quantum: 4, time: 2) == .schedule(.cutOnBeat))
        #expect(t.active == "B" && t.pending == "A")
    }

    @Test func promotesAfterTransitionOrTimeout() {
        var t = SceneSwitchTracker()
        _ = t.request("A", transition: .crossfade(beats: 4, quantize: .bar), beat: 1, quantum: 4, time: 0)
        t.update(beat: 7.9, time: 1); #expect(t.active == nil)
        t.update(beat: 8.0, time: 1); #expect(t.active == "A")
        _ = t.request("B", transition: .cutOnBeat, beat: .nan, quantum: .nan, time: 10)
        t.update(beat: .nan, time: 10 + SceneSwitchTracker.maxSeconds); #expect(t.active == "B")
    }
}

@Suite struct ClockSanitizeTests {
    @Test func sanitize() {
        var prev = ClockState(); prev.beat = 10; prev.bpm = 175
        var c = ClockState(); c.beat = .nan; c.bpm = .infinity; c.quantum = .nan; c.linkAudioOffsetMs = .nan; c.linkPeers = -1
        let s = StatusLogic.sanitized(c, previous: prev)
        #expect(s.beat == 10 && s.bpm == 175 && s.quantum == 4 && s.linkAudioOffsetMs == nil && s.linkPeers == 0)
        c.quantum = 99; c.beat = 3; c.bpm = 180
        let t = StatusLogic.sanitized(c, previous: prev)
        #expect(t.quantum == 16 && t.beat == 3 && t.bpm == 180)
    }
}

@Suite struct MIDIFloodTests {
    func m(_ kind: MIDIMessage.Kind, _ n: UInt8, _ v: UInt8, ch: UInt8 = 0, src: String = "DDJ-FLX4") -> MIDIMessage {
        MIDIMessage(source: src, channel: ch, kind: kind, number: n, value: v)
    }

    @Test func filterDropsUnboundUnlessLearning() {
        let f = MIDIFilter(bindings: [MIDIBinding(source: "DDJ-FLX4", channel: 0, kind: .cc, number: 7, target: .masterBrightness)])
        #expect(f.accepts(source: "Pioneer DDJ-FLX4", channel: 0, kind: .cc, number: 7))
        #expect(!f.accepts(source: "Pioneer DDJ-FLX4", channel: 0, kind: .cc, number: 33))   // jog wheel, unbound
        #expect(!f.accepts(source: "APC40", channel: 0, kind: .cc, number: 7))
        #expect(!f.accepts(source: "Pioneer DDJ-FLX4", channel: 0, kind: .note, number: 7))
        var learning = f; learning.learnArmed = true
        #expect(learning.accepts(source: "anything", channel: 3, kind: .note, number: 1))
    }

    @Test func coalesceKeepsNewestCCAndAllNotes() {
        let input = [m(.cc, 7, 1), m(.note, 11, 127), m(.cc, 7, 2), m(.cc, 8, 5), m(.note, 11, 0), m(.cc, 7, 3)]
        let out = MIDICoalescer.coalesce(input)
        #expect(out == [m(.note, 11, 127), m(.cc, 8, 5), m(.note, 11, 0), m(.cc, 7, 3)])
        #expect(MIDICoalescer.coalesce([m(.cc, 7, 1, ch: 0), m(.cc, 7, 2, ch: 1)]).count == 2)
    }
}
