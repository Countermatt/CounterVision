// The operator-facing "intent" state: what should be on screen. Main actor owns it; a single apply
// step (EngineHost.apply) turns differences into lock-free engine writes.
import Foundation

struct MasterState: Equatable, Sendable {
    var brightness: Float = 1
    /// 0.5 = neutral. Scales the reactive parameters (kick punch, glitch amount, …). App-side macro.
    var intensity: Float = 0.5
    /// 0.5 = neutral. Scales speed-like parameters. App-side macro.
    var speed: Float = 0.5
    var blackout = false
    var freeze = false
    /// Never persisted; false at every launch (CLAUDE.md §1b, C13).
    var strobeAllowed = false
}

struct LiveState: Equatable, Sendable {
    var scene: String
    var palette: Int = 0
    /// Enabled post-FX names.
    var effects: Set<String> = []
    /// Base (pre-macro) normalised values per scene / parameter. Missing = parameter default.
    var sceneParams: [String: [String: Float]] = [:]
    var effectParams: [String: [String: Float]] = [:]
    var master = MasterState()
    var slides = SlidesState()

    init(scene: String) { self.scene = scene }

    func sceneParam(_ scene: String, _ name: String, catalog: Catalog) -> Float {
        if let v = sceneParams[scene]?[name] { return v }
        return catalog.scene(scene)?.params.first { $0.name == name }?.defaultValue ?? 0
    }

    /// Bouncing Face follows Face on Kick's Opacity and Size sliders (user request 2026-11-30: one control for both).
    static let sharedFaceParams: Set<String> = ["opacity", "size"]

    func effectParam(_ effect: String, _ name: String, catalog: Catalog) -> Float {
        if effect == "Bouncing Face", Self.sharedFaceParams.contains(name) {
            return effectParam("Face on Kick", name, catalog: catalog)
        }
        if let v = effectParams[effect]?[name] { return v }
        return catalog.effect(effect)?.params.first { $0.name == name }?.defaultValue ?? 0
    }
}

/// App-side master macros (the engine has brightness only). `intensity` and `speed` rescale matching
/// scene/effect parameters around their base value; 0.5 = unchanged. Pure.
enum Macros {
    static let reactiveKeys = ["kick", "snare", "glitch", "acid", "amount", "mosh", "slice", "sort", "punch",
                               "snap", "pulse", "jitter", "response"]
    static let speedKeys = ["speed", "drift"]  // not "rotate": bipolar params (e.g. Feedback Zoom) would flip direction

    static func isReactive(_ name: String) -> Bool {
        let n = name.lowercased(); return reactiveKeys.contains { n.contains($0) }
    }
    static func isSpeed(_ name: String) -> Bool {
        let n = name.lowercased(); return speedKeys.contains { n.contains($0) }
    }

    /// Effective normalised value sent to the engine.
    static func effective(_ base: Float, param: String, master: MasterState) -> Float {
        guard param != "palette", base.isFinite else { return base.isFinite ? base : 0 }
        var v = base
        if isReactive(param) { v *= scale(master.intensity) }
        if isSpeed(param) { v *= scale(master.speed) }
        return min(max(v, 0), 1)
    }

    /// 0 → ×0, 0.5 → ×1, 1 → ×2.
    static func scale(_ m: Float) -> Float { m.isFinite ? min(max(m, 0), 1) * 2 : 1 }
}

/// Parameter renames (saved shows / presets store parameters by name). 2026-11-29: Face on Kick "amount" → "opacity"
/// (so master Intensity no longer scales it); an old saved "amount" is kept as the opacity.
enum ParamRenames {
    static func effects(_ p: [String: [String: Float]]) -> [String: [String: Float]] {
        var o = p
        if var face = o["Face on Kick"], let v = face["amount"] {
            if face["opacity"] == nil { face["opacity"] = v }
            face["amount"] = nil
            o["Face on Kick"] = face
        }
        // 2026-11-30: Code Rain "invert" (colour-inverted columns) → "reverse" (columns falling upward), same amount.
        if var rain = o["Code Rain"], let v = rain["invert"] {
            if rain["reverse"] == nil { rain["reverse"] = v }
            rain["invert"] = nil
            o["Code Rain"] = rain
        }
        // 2026-11-29: "tilt" (±25° max) → "rotation" (0–360°): rotation on stays on, now at full range.
        if var face = o["Face on Kick"], let t = face["tilt"] {
            if face["rotation"] == nil { face["rotation"] = t > 0.001 ? 1 : 0 }
            face["tilt"] = nil
            o["Face on Kick"] = face
        }
        return o
    }
}
