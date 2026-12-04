import Foundation
import Testing
import VisAudio
@testable import Visualiser

/// Presets (user request 2026-11-29): saved looks in the show file, recalled any time, kept after a reboot.
struct PresetTests {
    let catalog = Fixtures.catalog

    func look() -> LiveState {
        var s = LiveState(scene: "Wild")
        s.palette = 2
        s.effects = ["Soft", "Hard"]
        s.sceneParams = ["Wild": ["glitch": 0.9], "Calm": ["speed": 0.2]]
        s.effectParams = ["Hard": ["amount": 0.8]]
        s.slides.enabled = true
        s.slides.deck = "/decks/a"
        s.master.brightness = 0.7
        return s
    }

    @Test func recallRestoresTheLookAndKeepsLiveControls() {
        let p = VisualPreset(name: "  Drop  ", from: look())
        #expect(p.name == "Drop")
        var now = LiveState(scene: "Calm")
        now.master.brightness = 0.3
        now.master.blackout = true
        let r = p.applied(to: now, catalog: catalog, decks: [DeckRef(path: "/decks/a", name: "a")])
        #expect(r.scene == "Wild" && r.palette == 2 && r.effects == ["Soft", "Hard"])
        #expect(r.sceneParams["Wild"]?["glitch"] == 0.9 && r.effectParams["Hard"]?["amount"] == 0.8)
        #expect(r.slides.enabled && r.slides.deck == "/decks/a")
        // live controls are never part of a preset
        #expect(r.master.brightness == 0.3 && r.master.blackout)
    }

    @Test func unknownContentIsSkipped() {
        var p = VisualPreset(name: "Old", from: look())
        p.scene = "Removed Scene"
        p.effects = ["Soft", "Gone"]
        p.palette = 9
        var now = LiveState(scene: "Calm")
        now.palette = 1
        now.slides.deck = "/decks/current"
        let r = p.applied(to: now, catalog: catalog, decks: [])
        #expect(r.scene == "Calm" && r.palette == 1)   // kept
        #expect(r.effects == ["Soft"])
        #expect(r.slides.deck == "/decks/current")       // the saved deck is no longer loaded
    }

    /// After a quit / reboot: presets come back from the show file exactly (atomic save, lenient load).
    @Test func presetsSurviveSaveAndLoad() throws {
        let url = tempDir().appendingPathComponent("show.json")
        var f = ShowFile()
        f.presets = [VisualPreset(name: "A", from: look()), VisualPreset(name: "B", from: LiveState(scene: "Calm"))]
        ShowStore(url: url).saveNow(f)
        let (g, outcome) = ShowStore(url: url).load()
        #expect(outcome == .loaded)
        #expect(g.presets.count == 2)
        #expect(g.presets.map(\.name) == ["A", "B"])
        #expect(g.presets[0].id == f.presets[0].id)
        #expect(g.presets[0].applied(to: LiveState(scene: "Calm"), catalog: catalog, decks: []).effects == ["Soft", "Hard"])
    }

    @Test func damagedPresetFieldsFallBack() throws {
        let url = tempDir().appendingPathComponent("show.json")
        let json = #"{"version":2,"presets":[{"name":"X","scene":"Wild","palette":"oops","effects":["Soft"],"sceneParams":{"Wild":{"glitch":7}}}]}"#
        try Data(json.utf8).write(to: url)
        let (g, _) = ShowStore(url: url).load()
        #expect(g.presets.count == 1)
        #expect(g.presets[0].palette == 0)
        #expect(g.presets[0].sceneParams["Wild"]?["glitch"] == 1)   // clamped to 0…1
    }

    @Test func showModeAllowsRecallNotEditing() {
        #expect(ShowModePolicy.isAllowed(.presetRecall, showMode: true))
        #expect(!ShowModePolicy.isAllowed(.presetEdit, showMode: true))
        #expect(ShowModePolicy.isAllowed(.presetEdit, showMode: false))
    }

    /// Slots 1–8: global hotkeys ⌃⌥⌘1…8 (no clash with the other defaults) and MIDI-learn actions "Preset 1…8".
    @Test func presetHotkeysAndMIDISlots() {
        let d = HotKeySettings.defaults
        #expect(d.conflicts.isEmpty)
        let presetKeys = HotKeyAction.allCases.filter { $0.presetSlot != nil }
        #expect(presetKeys.count == 8)
        for a in presetKeys {
            let s = a.presetSlot!
            #expect(d.binding(a)?.label == "⌃⌥⌘\(s + 1)")
            #expect(a.shortcut == .recallPreset(s))
        }
        #expect(ShortcutAction.recallPreset(3).control == .presetRecall)
        let midi = MappedAction.allCases.compactMap(\.presetSlot)
        #expect(midi == Array(0..<8))
        #expect(MappedAction.preset1.title == "Preset 1")
        // an old show file without these bindings gets them with their defaults
        let migrated = HotKeySettings.normalized([HotKeyBinding(action: .blackout, keyCode: 11, modifiers: CarbonMods.hyper)])
        #expect(migrated.binding(.preset5)?.label == "⌃⌥⌘5")
    }

    /// Face on Kick's opacity is independent of master Intensity (user request 2026-11-29): its parameter is
    /// "opacity" (not a reactive macro key), and an old saved "amount" is migrated to it (show file and presets).
    @Test func faceOpacityIgnoresIntensityAndOldAmountMigrates() throws {
        var m = MasterState()
        m.intensity = 0
        #expect(Macros.effective(0.6, param: "opacity", master: m) == 0.6)
        #expect(Macros.effective(0.6, param: "amount", master: m) == 0)   // other effects still follow Intensity
        let url = tempDir().appendingPathComponent("show.json")
        let json = #"{"version":2,"effectParams":{"Face on Kick":{"amount":0.4,"size":0.7}},"presets":[{"name":"P","scene":"Calm","effectParams":{"Face on Kick":{"amount":0.3}}}]}"#
        try Data(json.utf8).write(to: url)
        let (f, _) = ShowStore(url: url).load()
        #expect(f.effectParams["Face on Kick"]?["opacity"] == 0.4 && f.effectParams["Face on Kick"]?["amount"] == nil)
        #expect(f.effectParams["Face on Kick"]?["size"] == 0.7)
        #expect(f.presets.first?.effectParams["Face on Kick"]?["opacity"] == 0.3)
    }

    /// Face rotation 0–360° (2026-11-29): old "tilt" migrates to "rotation" (on → full circle, off → upright).
    @Test func faceTiltMigratesToFullRotation() {
        let on = ParamRenames.effects(["Face on Kick": ["tilt": 0.4]])
        #expect(on["Face on Kick"]?["rotation"] == 1 && on["Face on Kick"]?["tilt"] == nil)
        let off = ParamRenames.effects(["Face on Kick": ["tilt": 0]])
        #expect(off["Face on Kick"]?["rotation"] == 0)
        let kept = ParamRenames.effects(["Face on Kick": ["tilt": 0.4, "rotation": 0.5]])
        #expect(kept["Face on Kick"]?["rotation"] == 0.5)
    }

    /// Rotation modes (2026-11-29): Off / ±15° / 0–360° map to the rotation parameter and back.
    @Test func faceRotationModes() {
        #expect(FaceRotationMode.tilt15.value * 180 == 15)
        for m in FaceRotationMode.allCases { #expect(FaceRotationMode(value: m.value) == m) }
        #expect(FaceRotationMode(value: 0.4) == .tilt15 && FaceRotationMode(value: 0.7) == .full)
    }

    /// Kick detection setting (2026-11-30): saved with the audio settings; old files / bad values → Classic.
    @Test func kickHitSourceIsSaved() throws {
        let url = tempDir().appendingPathComponent("show.json")
        var f = ShowFile()
        f.audio.kickHits = .both
        ShowStore(url: url).saveNow(f)
        #expect(ShowStore(url: url).load().0.audio.kickHits == .both)
        let old = tempDir().appendingPathComponent("show.json")
        try Data(#"{"version":2,"audio":{"fallbackEnabled":false}}"#.utf8).write(to: old)
        #expect(ShowStore(url: old).load().0.audio.kickHits == .classic)
        let bad = tempDir().appendingPathComponent("show.json")
        try Data(#"{"version":2,"audio":{"kickHits":"nonsense"}}"#.utf8).write(to: bad)
        #expect(ShowStore(url: bad).load().0.audio.kickHits == .classic)
    }

    /// Code Rain glitch (2026-11-30): saved "invert" (colour inversion) carries over as "reverse" (upward fall).
    @Test func codeRainInvertMigratesToReverse() {
        let o = ParamRenames.effects(["Code Rain": ["invert": 0.4, "glow": 0.7]])
        #expect(o["Code Rain"]?["reverse"] == 0.4 && o["Code Rain"]?["invert"] == nil && o["Code Rain"]?["glow"] == 0.7)
    }

    /// Bouncing Face uses Face on Kick's Opacity and Size (user request 2026-11-30); its other settings stay its own.
    @Test func bouncingFaceSharesFaceOnKickOpacityAndSize() {
        let cat = Catalog.fromFXContent()
        var s = LiveState(scene: "Idle")
        s.effectParams["Face on Kick"] = ["opacity": 0.3, "size": 0.8]
        s.effectParams["Bouncing Face"] = ["opacity": 1, "size": 0.1, "speed": 0.7]
        #expect(s.effectParam("Bouncing Face", "opacity", catalog: cat) == 0.3)
        #expect(s.effectParam("Bouncing Face", "size", catalog: cat) == 0.8)
        #expect(s.effectParam("Bouncing Face", "speed", catalog: cat) == 0.7)
        #expect(cat.effect("Bouncing Face") != nil)
    }
}
