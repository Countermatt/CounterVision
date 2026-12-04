import Testing
@testable import Visualiser

@Suite struct MIDIMappingTests {
    func cc(_ n: UInt8, _ v: UInt8, ch: UInt8 = 0) -> MIDIMessage {
        MIDIMessage(source: "Pioneer DDJ-FLX4", channel: ch, kind: .cc, number: n, value: v, hostTime: 123)
    }

    @Test func learnBindsNextControl() {
        var m = MIDIMapper()
        m.learnTarget = .masterBrightness
        let out = m.handle(cc(7, 10)) { _ in 0.5 }
        guard case .learned(let b) = out.first else { Issue.record("\(out)"); return }
        #expect(b.source == "DDJ-FLX4")
        #expect(b.number == 7)
        #expect(m.learnTarget == nil)
        #expect(m.bindings.count == 1)
        // Re-learning the same target replaces the binding.
        m.learnTarget = .masterBrightness
        _ = m.handle(cc(8, 10)) { _ in 0.5 }
        #expect(m.bindings.count == 1 && m.bindings[0].number == 8)
    }

    @Test func softTakeover() {
        var m = MIDIMapper(bindings: [MIDIBinding(source: "DDJ-FLX4", channel: 0, kind: .cc, number: 7, target: .masterBrightness)])
        var current: Float = 0.8
        // Fader at 0: far from 0.8 → ignored.
        #expect(m.handle(cc(7, 0)) { _ in current }.isEmpty)
        #expect(m.handle(cc(7, 50)) { _ in current }.isEmpty)
        // Crosses 0.8 → picked up.
        let out = m.handle(cc(7, 110)) { _ in current }
        #expect(out == [.set(.masterBrightness, Float(110) / 127)])
        current = Float(110) / 127
        #expect(m.handle(cc(7, 20)) { _ in current } == [.set(.masterBrightness, Float(20) / 127)])
        // Someone else (UI) moved it → must pick up again.
        current = 0.9
        #expect(m.handle(cc(7, 25)) { _ in current }.isEmpty)
    }

    @Test func triggersFireOnceOnPressAndPassHostTime() {
        var m = MIDIMapper(bindings: [
            MIDIBinding(source: "DDJ-FLX4", channel: 0, kind: .note, number: 11, target: .action(.tap)),
            MIDIBinding(source: "", channel: 6, kind: .cc, number: 8, target: .action(.blackoutToggle)),
        ])
        let on = MIDIMessage(source: "DDJ-FLX4", channel: 0, kind: .note, number: 11, value: 127, hostTime: 999)
        #expect(m.handle(on) { _ in nil } == [.trigger(.tap, hostTime: 999)])
        #expect(m.handle(MIDIMessage(source: "DDJ-FLX4", channel: 0, kind: .note, number: 11, value: 0)) { _ in nil }.isEmpty)
        #expect(m.handle(cc(8, 127, ch: 6)) { _ in nil }.count == 1)
        #expect(m.handle(cc(8, 127, ch: 6)) { _ in nil }.isEmpty)   // still high: no re-fire
        _ = m.handle(cc(8, 0, ch: 6)) { _ in nil }
        #expect(m.handle(cc(8, 127, ch: 6)) { _ in nil }.count == 1)
    }

    @Test func otherSourcesDontMatch() {
        var m = MIDIMapper(bindings: [MIDIBinding(source: "DDJ-FLX4", channel: 0, kind: .cc, number: 7, target: .masterSpeed)])
        let other = MIDIMessage(source: "APC40 mkII", channel: 0, kind: .cc, number: 7, value: 64)
        #expect(m.handle(other) { _ in 0.5 }.isEmpty)
    }
}
