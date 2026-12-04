// Show file (H3, C10): versioned JSON in Application Support. Every field decodes leniently (missing /
// invalid → default), so a partially damaged or older file still restores what it can.
// `strobeAllowed` is deliberately NOT a field of any type here: it can never be saved (CLAUDE.md §1b).
import Foundation
import VisAudio

struct OutputSettings: Codable, Equatable, Sendable {
    /// Display UUID (CGDisplayCreateUUIDFromDisplayID) chosen by the operator. nil = first external.
    var displayUUID: String?
    var displayName: String?
    /// Allow the output in a normal window on the MacBook screen when no external display exists (testing).
    /// Session only: never persisted (resets every launch, like strobeAllowed).
    var builtinTestWindow = false

    private enum CodingKeys: String, CodingKey { case displayUUID, displayName }

    init(displayUUID: String? = nil, displayName: String? = nil, builtinTestWindow: Bool = false) {
        self.displayUUID = displayUUID; self.displayName = displayName; self.builtinTestWindow = builtinTestWindow
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        displayUUID = (try? c.decodeIfPresent(String.self, forKey: .displayUUID)) ?? nil
        displayName = (try? c.decodeIfPresent(String.self, forKey: .displayName)) ?? nil
        builtinTestWindow = false
    }
}

struct AudioSettings: Codable, Equatable, Sendable {
    /// Backup input: an audio interface fed from the FLX4 MASTER RCA output (explicit choice only).
    var fallbackEnabled = false
    var fallbackUID: String?
    var fallbackName: String?
    /// Detector behind the visual kick hits (Face / Invert on Kick, Code Rain), 2026-11-30. Classic by default.
    var kickHits: KickHitSource = .classic

    init(fallbackEnabled: Bool = false, fallbackUID: String? = nil, fallbackName: String? = nil, kickHits: KickHitSource = .classic) {
        self.fallbackEnabled = fallbackEnabled; self.fallbackUID = fallbackUID; self.fallbackName = fallbackName
        self.kickHits = kickHits
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        fallbackEnabled = ((try? c.decodeIfPresent(Bool.self, forKey: .fallbackEnabled)) ?? nil) ?? false
        fallbackUID = (try? c.decodeIfPresent(String.self, forKey: .fallbackUID)) ?? nil
        fallbackName = (try? c.decodeIfPresent(String.self, forKey: .fallbackName)) ?? nil
        kickHits = ((try? c.decodeIfPresent(KickHitSource.self, forKey: .kickHits)) ?? nil) ?? .classic
    }
}

struct SavedMaster: Codable, Equatable, Sendable {
    var brightness: Float = 1
    var intensity: Float = 0.5
    var speed: Float = 0.5

    init(brightness: Float = 1, intensity: Float = 0.5, speed: Float = 0.5) {
        self.brightness = brightness; self.intensity = intensity; self.speed = speed
    }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func f(_ k: CodingKeys, _ def: Float) -> Float { ((try? c.decodeIfPresent(Float.self, forKey: k)) ?? nil) ?? def }
        brightness = f(.brightness, 1); intensity = f(.intensity, 0.5); speed = f(.speed, 0.5)
    }
}

struct ShowFile: Codable, Equatable, Sendable {
    static let currentVersion = 2

    var version = ShowFile.currentVersion
    var output = OutputSettings()
    var audio = AudioSettings()
    var scene: String?
    var palette = 0
    var effects: [String] = []
    var sceneParams: [String: [String: Float]] = [:]
    var effectParams: [String: [String: Float]] = [:]
    var autoPilot = AutoPilotSettings()
    var master = SavedMaster()
    var midiBindings: [MIDIBinding] = []
    /// Slide decks (folders) loaded at launch, and the slides layer settings.
    var decks: [DeckRef] = []
    /// App-wide hotkeys (work while rekordbox is frontmost).
    var hotKeys = HotKeySettings.defaults
    var slides = SlidesState()
    /// Relaunch during a show comes back locked.
    var showMode = false
    /// Face on Kick photo folder (user content, read at runtime; nil = none chosen).
    var facePhotoFolder: String?
    /// Saved looks (Presets.swift), in the operator's order.
    var presets: [VisualPreset] = []
    /// Rig profile (rekordbox + FLX4, or Listening for Spotify / browser audio).
    var rig: RigKind = .rekordbox

    init() {}

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? def }
        let def = ShowFile()
        version = get(.version, def.version)
        output = get(.output, def.output)
        audio = get(.audio, def.audio)
        scene = get(.scene, def.scene)
        palette = min(max(get(.palette, def.palette), 0), 15)
        effects = get(.effects, def.effects)
        sceneParams = Self.clean(get(.sceneParams, def.sceneParams))
        effectParams = ParamRenames.effects(Self.clean(get(.effectParams, def.effectParams)))
        autoPilot = get(.autoPilot, def.autoPilot)
        var m = get(.master, def.master)
        m.brightness = Self.unit(m.brightness, 1); m.intensity = Self.unit(m.intensity, 0.5); m.speed = Self.unit(m.speed, 0.5)
        master = m
        midiBindings = get(.midiBindings, def.midiBindings)
        decks = get(.decks, def.decks)
        hotKeys = get(.hotKeys, def.hotKeys)
        slides = get(.slides, def.slides)
        showMode = get(.showMode, def.showMode)
        facePhotoFolder = get(.facePhotoFolder, def.facePhotoFolder)
        presets = Array(get(.presets, def.presets).prefix(VisualPreset.maxCount))
        rig = get(.rig, def.rig)
    }

    private static func unit(_ v: Float, _ d: Float) -> Float { v.isFinite ? min(max(v, 0), 1) : d }
    private static func clean(_ p: [String: [String: Float]]) -> [String: [String: Float]] {
        p.mapValues { $0.compactMapValues { $0.isFinite ? min(max($0, 0), 1) : nil } }
    }

    // MARK: Live state ↔ file

    /// Builds the live state (never restores blackout / freeze / strobeAllowed).
    func liveState(catalog: Catalog) -> LiveState {
        let sceneName = scene.flatMap { catalog.scene($0) != nil ? $0 : nil } ?? catalog.defaultScene
        var s = LiveState(scene: sceneName)
        s.palette = catalog.palettes.contains { $0.index == palette } ? palette : 0
        s.effects = Set(effects.filter { catalog.effect($0) != nil })
        s.sceneParams = sceneParams
        s.effectParams = effectParams
        s.master.brightness = master.brightness
        s.master.intensity = master.intensity
        s.master.speed = master.speed
        s.slides = slides
        if let d = s.slides.deck, !decks.contains(where: { $0.path == d }) { s.slides.deck = nil }
        return s
    }

    mutating func capture(_ s: LiveState) {
        scene = s.scene
        palette = s.palette
        effects = s.effects.sorted()
        sceneParams = s.sceneParams
        effectParams = s.effectParams
        master = SavedMaster(brightness: s.master.brightness, intensity: s.master.intensity, speed: s.master.speed)
        slides = s.slides
    }
}

/// Version migration. JSON object in, JSON object at `currentVersion` out.
enum ShowFileMigration {
    enum Failure: Error, Equatable { case notAnObject, newerVersion(Int) }

    static func migrate(_ object: Any) throws -> (json: [String: Any], from: Int) {
        guard var o = object as? [String: Any] else { throw Failure.notAnObject }
        let from = (o["version"] as? Int) ?? 0
        if from > ShowFile.currentVersion { throw Failure.newerVersion(from) }
        if from < 1 {
            // v0 (pre-release drafts): "sceneName" → "scene", flat "brightness" → master.brightness.
            if o["scene"] == nil, let s = o["sceneName"] { o["scene"] = s }
            o["sceneName"] = nil
            if let b = o["brightness"] as? Double {
                var m = (o["master"] as? [String: Any]) ?? [:]
                m["brightness"] = b
                o["master"] = m
                o["brightness"] = nil
            }
        }
        if from < 2 {
            // v1 → v2 (2026-11-28): Sacred Geometry's "shape" went from 6 steps (5 shapes + Auto) to 7 (+ Logo before
            // Auto). Keep each saved shape: index i = round(n·5) → n' = i / 6; Auto (1.0) stays 1.0.
            if var sp = o["sceneParams"] as? [String: Any], var sg = sp["Sacred Geometry"] as? [String: Any],
               let n = (sg["shape"] as? Double) ?? (sg["shape"] as? NSNumber)?.doubleValue, n.isFinite {
                let i = (min(max(n, 0), 1) * 5).rounded()
                sg["shape"] = i >= 5 ? 1.0 : i / 6
                sp["Sacred Geometry"] = sg
                o["sceneParams"] = sp
            }
        }
        o["version"] = ShowFile.currentVersion
        return (o, from)
    }
}

extension KickHitSource {
    var title: String {
        switch self {
        case .classic: "Classic"
        case .transient: "New"
        case .both: "Classic + New"
        }
    }
    var help: String {
        switch self {
        case .classic: "The beat clock's kick detector plus roll hits (as before). The beat clock always uses it."
        case .transient: "New kick-transient detector (kick-band attack + upper low band). Measured on 15 library tracks: slightly more kicks on the beat than Classic; weaker on side-chained subs (e.g. Lobotomie). Visual triggers only."
        case .both: "Every Classic hit plus kicks only the new detector found: catches the most kicks (≈ 11 % more beats hit on 15 library tracks), but more hits off the beat. Visual triggers only."
        }
    }
}
