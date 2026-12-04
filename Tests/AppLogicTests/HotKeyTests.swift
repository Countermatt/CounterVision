import Foundation
import Testing
@testable import Visualiser

@Suite struct HotKeyTests {
    @Test func defaultsCoverEveryActionWithHyperAndNoConflicts() {
        let d = HotKeySettings.defaults
        #expect(d.bindings.map(\.action) == HotKeyAction.allCases)
        #expect(d.bindings.allSatisfy { $0.modifiers == CarbonMods.hyper && $0.enabled })
        #expect(d.conflicts.isEmpty)
        #expect(d.binding(.panic)?.label == "⌃⌥⌘P")
        #expect(d.binding(.blackout)?.keyCode == 11)   // kVK_ANSI_B
    }

    @Test func modifierRules() {
        #expect(HotKeySettings.isValidModifiers(CarbonMods.hyper))
        #expect(HotKeySettings.isValidModifiers(CarbonMods.control | CarbonMods.option))
        #expect(!HotKeySettings.isValidModifiers(CarbonMods.command))                     // single modifier
        #expect(!HotKeySettings.isValidModifiers(CarbonMods.command | CarbonMods.shift))  // ⌘⇧ collides with menus
        #expect(!HotKeySettings.isValidModifiers(0))
        for p in CarbonMods.presets { #expect(HotKeySettings.isValidModifiers(p)) }
    }

    @Test func editAndConflicts() {
        let d = HotKeySettings.defaults
        #expect(d.setting(.tap, key: "Ü", modifiers: CarbonMods.hyper) == nil)
        #expect(d.setting(.tap, key: "X", modifiers: CarbonMods.command) == nil)
        let s = d.setting(.tap, key: "b", modifiers: CarbonMods.hyper)
        #expect(s?.binding(.tap)?.keyCode == 11)
        #expect(s?.conflicts == [.tap, .blackout])
        var off = s
        off?.bindings[3].enabled = false   // .tap disabled → no conflict
        #expect(off?.conflicts.isEmpty == true)
    }

    @Test func lenientDecodeAndPersistence() throws {
        let json = #"{"bindings":[{"action":"panic","keyCode":7,"modifiers":6144,"enabled":true},{"action":"bogus","keyCode":1,"modifiers":0},{"action":"tap","keyCode":999,"modifiers":6400}]}"#
        let s = try JSONDecoder().decode(HotKeySettings.self, from: Data(json.utf8))
        #expect(s.bindings.count == HotKeyAction.allCases.count)
        #expect(s.binding(.panic)?.label == "⌃⌥X")
        #expect(s.binding(.tap) == HotKeySettings.defaults.binding(.tap))   // invalid key → default
        var f = ShowFile()
        f.hotKeys = s
        let back = try JSONDecoder().decode(ShowFile.self, from: try ShowStore.encode(f))
        #expect(back.hotKeys == s)
        // A show file without hotKeys gets the defaults.
        let old = try JSONDecoder().decode(ShowFile.self, from: Data(#"{"version":1}"#.utf8))
        #expect(old.hotKeys == .defaults)
    }

    @Test func hotKeysLockedInShowModeAndPanicIsMIDILearnable() {
        #expect(!ShowModePolicy.isAllowed(.hotKeys, showMode: true))
        #expect(ShowModePolicy.isAllowed(.panic, showMode: true))
        #expect(HotKeyAction.panic.shortcut == .panic && HotKeyAction.blackout.shortcut == .blackout)
        var m = MIDIMapper()
        m.learnTarget = .action(.panic)
        _ = m.handle(MIDIMessage(source: "DDJ-FLX4", channel: 6, kind: .note, number: 99, value: 127)) { _ in nil }
        let out = m.handle(MIDIMessage(source: "DDJ-FLX4", channel: 6, kind: .note, number: 99, value: 127, hostTime: 5)) { _ in nil }
        #expect(out == [.trigger(.panic, hostTime: 5)])
    }

    @Test func localKeyMapIgnoresGlobalCombos() {
        // ⌃⌥⌘B must not also fire the local monitor (no double toggle when Visualiser is frontmost).
        #expect(KeyMap.action(chars: "b", keyCode: 11, modifiers: [.control, .option, .command]) == nil)
    }
}
