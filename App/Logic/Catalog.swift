// Catalog of scenes / effects as plain data for the operator UI and the auto-pilot.
// Pure value types: tests build fake catalogs without touching Metal.
import VisEngine

struct ParamInfo: Sendable, Equatable, Hashable {
    var name: String
    var defaultValue: Float
    /// Stepped parameters (e.g. shape, segment count): the UI shows a stepper-like slider.
    var steps: Int?
}

struct SceneInfo: Sendable, Equatable {
    var name: String
    /// 0 = calm … 1 = wild. Used by the auto-pilot to match scenes to the energy dial + music.
    var energy: Double
    /// Parameters in declaration order. Index 0 is the palette on every visual-fx scene (`hasPalette`).
    var params: [ParamInfo]
    var hasPalette: Bool { params.first?.name == "palette" }
    var isIdle: Bool { name == Catalog.idleSceneName }
}

struct EffectInfo: Sendable, Equatable {
    var name: String
    var energy: Double
    var params: [ParamInfo]
}

struct PaletteInfo: Sendable, Equatable {
    var index: Int
    var name: String
    var energy: Double
}

struct Catalog: Sendable, Equatable {
    static let idleSceneName = "Idle"

    var scenes: [SceneInfo]
    var effects: [EffectInfo]
    var palettes: [PaletteInfo]

    func scene(_ name: String) -> SceneInfo? { scenes.first { $0.name == name } }
    func effect(_ name: String) -> EffectInfo? { effects.first { $0.name == name } }
    /// Scenes the auto-pilot may pick while music plays (never Idle).
    var playableScenes: [SceneInfo] { scenes.filter { !$0.isIdle } }
    var defaultScene: String { playableScenes.first?.name ?? scenes.first?.name ?? Self.idleSceneName }

    // MARK: Energy ratings (app-side curation; unknown names get 0.5)

    static let sceneEnergy: [String: Double] = [
        "Idle": 0.0, "Kaleido Fractal": 0.4, "Sacred Geometry": 0.55, "Sacred Logo": 0.5, "Geometric Tunnel": 0.7, "Glitch": 0.9,
    ]
    static let effectEnergy: [String: Double] = [
        "Kaleido Mirror": 0.35, "Feedback Zoom": 0.45, "VHS": 0.5, "Chroma Split": 0.6,
        "Slice Shift": 0.8, "Invert on Kick": 0.9, "Face on Kick": 0.85, "Code Rain": 0.6, "Bouncing Face": 0.3,
    ]
    static let paletteEnergy: [Int: Double] = [0: 0.8, 1: 0.55, 2: 0.3, 3: 0.9]

    /// The real catalog from `FXContent`. Instantiates each scene/effect once to read its parameter
    /// list (cheap inits; no Metal work happens before `prepare`). Main thread at launch.
    static func fromFXContent() -> Catalog {
        func info(_ p: SceneParameter) -> ParamInfo {
            if case .stepped(let n) = p.curve { return ParamInfo(name: p.name, defaultValue: p.defaultValue, steps: n) }
            return ParamInfo(name: p.name, defaultValue: p.defaultValue, steps: nil)
        }
        let scenes = FXContent.sceneFactories.map { f -> SceneInfo in
            let s = f.make()
            return SceneInfo(name: f.name, energy: sceneEnergy[f.name] ?? 0.5, params: s.parameters.prefix(32).map(info))
        }
        let effects = FXContent.effectFactories.map { f -> EffectInfo in
            let e = f.make()
            return EffectInfo(name: f.name, energy: effectEnergy[f.name] ?? 0.5, params: e.parameters.prefix(32).map(info))
        }
        let palettes = FXPalette.allCases.map { PaletteInfo(index: $0.rawValue, name: $0.displayName, energy: paletteEnergy[$0.rawValue] ?? 0.5) }
        return Catalog(scenes: scenes, effects: effects, palettes: palettes)
    }

    /// Normalised value selecting palette `index` (stepped 0…n-1 parameter).
    func paletteNormalized(_ index: Int) -> Float {
        let n = max(palettes.count, 2)
        return Float(min(max(index, 0), n - 1)) / Float(n - 1)
    }
}
