import Foundation
import Testing
@testable import Visualiser
import VisEngine

@Suite struct PersistenceTests {
    let catalog = Fixtures.catalog

    @Test func roundTrip() throws {
        let dir = tempDir()
        let store = ShowStore(url: dir.appendingPathComponent("show.json"), debounce: 0.01)
        var live = LiveState(scene: "Wild")
        live.palette = 2
        live.effects = ["Hard", "Soft"]
        live.sceneParams = ["Wild": ["glitch": 0.25]]
        live.effectParams = ["Hard": ["amount": 0.9]]
        live.master.brightness = 0.8
        live.master.intensity = 0.7
        live.master.blackout = true
        live.master.freeze = true
        live.master.strobeAllowed = true
        var f = ShowFile()
        f.capture(live)
        f.output = OutputSettings(displayUUID: "ABC", displayName: "BenQ", builtinTestWindow: false)
        f.audio = AudioSettings(fallbackEnabled: true, fallbackUID: "usb-1", fallbackName: "Scarlett")
        f.autoPilot.energy = 0.9
        f.midiBindings = [MIDIBinding(source: "DDJ-FLX4", channel: 0, kind: .cc, number: 7, target: .masterBrightness)]
        f.showMode = true
        store.saveNow(f)

        let (loaded, outcome) = ShowStore(url: store.url).load()
        #expect(outcome == .loaded)
        #expect(loaded == f)   // builtinTestWindow was false: session-only flag
        let restored = loaded.liveState(catalog: catalog)
        #expect(restored.scene == "Wild")
        #expect(restored.palette == 2)
        #expect(restored.effects == ["Hard", "Soft"])
        #expect(restored.sceneParams["Wild"]?["glitch"] == 0.25)
        #expect(restored.master.brightness == 0.8)
        // Never restored: blackout, freeze, strobeAllowed.
        #expect(restored.master.blackout == false)
        #expect(restored.master.freeze == false)
        #expect(restored.master.strobeAllowed == false)
    }

    @Test func strobeAllowedIsNeverWritten() throws {
        var live = LiveState(scene: "Mid")
        live.master.strobeAllowed = true
        var f = ShowFile()
        f.capture(live)
        let json = String(decoding: try ShowStore.encode(f), as: UTF8.self)
        #expect(!json.lowercased().contains("strobe"))
    }

    @Test func debouncedSaveCoalesces() throws {
        let dir = tempDir()
        let store = ShowStore(url: dir.appendingPathComponent("show.json"), debounce: 0.2)
        for i in 0..<5 {
            var f = ShowFile(); f.palette = i
            store.scheduleSave(f)
        }
        #expect(!FileManager.default.fileExists(atPath: store.url.path))   // still debouncing
        store.flush()
        let (loaded, _) = store.load()
        #expect(loaded.palette == 4)
    }

    @Test func corruptFileIsBackedUpAndDefaultsUsed() throws {
        let dir = tempDir()
        let url = dir.appendingPathComponent("show.json")
        try Data("{ not json".utf8).write(to: url)
        let (f, outcome) = ShowStore(url: url).load()
        #expect(f == ShowFile())
        guard case .corrupt(let backup?) = outcome else { Issue.record("expected corrupt, got \(outcome)"); return }
        #expect(FileManager.default.fileExists(atPath: backup))
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect((try? String(contentsOfFile: backup, encoding: .utf8)) == "{ not json")
    }

    @Test func wrongTypesFallBackPerField() throws {
        let dir = tempDir()
        let url = dir.appendingPathComponent("show.json")
        let json = #"{"version":2,"scene":"Calm","palette":"red","master":{"brightness":5,"intensity":0.2,"speed":0.5},"effects":["Soft","Nope"]}"#
        try Data(json.utf8).write(to: url)
        let (f, outcome) = ShowStore(url: url).load()
        #expect(outcome == .loaded)
        #expect(f.scene == "Calm")
        #expect(f.palette == 0)
        #expect(f.master.brightness == 1)
        #expect(f.master.intensity == 0.2)
        #expect(f.liveState(catalog: catalog).effects == ["Soft"])   // unknown effect dropped
    }

    @Test func unknownSceneFallsBackToDefault() {
        var f = ShowFile(); f.scene = "Deleted Scene"
        #expect(f.liveState(catalog: catalog).scene == catalog.defaultScene)
    }

    @Test func migratesVersion0() throws {
        let dir = tempDir()
        let url = dir.appendingPathComponent("show.json")
        try Data(#"{"sceneName":"Wild","brightness":0.4}"#.utf8).write(to: url)
        let (f, outcome) = ShowStore(url: url).load()
        #expect(outcome == .migrated(from: 0))
        #expect(f.scene == "Wild")
        #expect(f.master.brightness == 0.4)
        #expect(f.version == ShowFile.currentVersion)
    }

    /// v1 → v2: Sacred Geometry gained the Logo shape before Auto (6 → 7 steps); saved shapes keep their shape.
    static let shapeCases: [(Double, Double)] = [(0, 0), (0.2, 1.0 / 6), (0.4, 2.0 / 6), (0.6, 3.0 / 6), (0.8, 4.0 / 6), (1, 1)]
    @Test(arguments: shapeCases)
    func migratesSacredShapeToV2(saved: Double, expected: Double) throws {
        let dir = tempDir()
        let url = dir.appendingPathComponent("show.json")
        try Data(#"{"version":1,"sceneParams":{"Sacred Geometry":{"shape":\#(saved),"fold":0.3}}}"#.utf8).write(to: url)
        let (f, outcome) = ShowStore(url: url).load()
        #expect(outcome == .migrated(from: 1))
        let v = Double(f.sceneParams["Sacred Geometry"]?["shape"] ?? -1)
        #expect(abs(v - expected) < 1e-5, "\(saved) → \(v)")
        #expect(abs(Double(f.sceneParams["Sacred Geometry"]?["fold"] ?? -1) - 0.3) < 1e-5)
        // and it lands on the same shape index in the new 7-step mapping
        let p = SceneParameter("shape", default: 1, range: 0...6, curve: .stepped(7))
        #expect(Int(p.map(Float(v))) == (saved >= 1 ? 6 : Int((saved * 5).rounded())))
    }

    @Test func newerVersionKeepsFileAndUsesDefaults() throws {
        let dir = tempDir()
        let url = dir.appendingPathComponent("show.json")
        try Data(#"{"version":99,"scene":"Wild"}"#.utf8).write(to: url)
        let (f, outcome) = ShowStore(url: url).load()
        #expect(f == ShowFile())
        guard case .newerVersion(99, let b?) = outcome else { Issue.record("\(outcome)"); return }
        #expect(FileManager.default.fileExists(atPath: url.path))   // original untouched
        #expect(FileManager.default.fileExists(atPath: b))
    }

    @Test func missingFileIsFresh() {
        let (_, outcome) = ShowStore(url: tempDir().appendingPathComponent("none.json")).load()
        #expect(outcome == .fresh)
    }
}
