// Presets (user request 2026-11-29): named snapshots of the LOOK — scene, palette, enabled post-FX, all scene /
// effect parameters, slides setup — saved in the show file (auto-saved, survives quit / crash / reboot) and
// recalled any time, Show Mode included. Live controls (master brightness / intensity / speed, blackout, freeze,
// strobe allowed) are never stored nor changed by a recall. Pure value types.
import Foundation

struct VisualPreset: Codable, Equatable, Sendable, Identifiable {
    static let maxCount = 64
    static let maxNameLength = 40

    var id = UUID()
    var name: String
    var savedAt = Date()
    var scene: String
    var palette: Int
    var effects: [String]
    var sceneParams: [String: [String: Float]]
    var effectParams: [String: [String: Float]]
    var slides: SlidesState

    init(name: String, from s: LiveState) {
        self.name = Self.clean(name)
        scene = s.scene
        palette = s.palette
        effects = s.effects.sorted()
        sceneParams = s.sceneParams
        effectParams = s.effectParams
        slides = s.slides
    }

    /// Lenient decoding (like the show file): a damaged preset field falls back to a safe default.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func get<T: Decodable>(_ k: CodingKeys, _ def: T) -> T { ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? def }
        id = get(.id, UUID())
        name = Self.clean(get(.name, "Preset"))
        savedAt = get(.savedAt, Date(timeIntervalSince1970: 0))
        scene = get(.scene, "")
        palette = min(max(get(.palette, 0), 0), 15)
        effects = get(.effects, [])
        sceneParams = Self.unit(get(.sceneParams, [:]))
        effectParams = ParamRenames.effects(Self.unit(get(.effectParams, [:])))
        slides = get(.slides, SlidesState())
    }

    static func clean(_ name: String) -> String {
        let t = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return String((t.isEmpty ? "Preset" : t).prefix(maxNameLength))
    }

    private static func unit(_ p: [String: [String: Float]]) -> [String: [String: Float]] {
        p.mapValues { $0.compactMapValues { $0.isFinite ? min(max($0, 0), 1) : nil } }
    }

    /// The live state with this look applied. Unknown scenes / effects / palettes (content renamed or removed since
    /// the save) are skipped; a slides deck that is no longer loaded keeps the current deck. Live controls untouched.
    func applied(to s: LiveState, catalog: Catalog, decks: [DeckRef]) -> LiveState {
        var o = s
        if catalog.scene(scene) != nil { o.scene = scene }
        if catalog.palettes.contains(where: { $0.index == palette }) { o.palette = palette }
        o.effects = Set(effects.filter { catalog.effect($0) != nil })
        o.sceneParams = sceneParams
        o.effectParams = effectParams
        var sl = slides
        if let d = sl.deck, !decks.contains(where: { $0.path == d }) { sl.deck = s.slides.deck }
        o.slides = sl
        return o
    }
}
