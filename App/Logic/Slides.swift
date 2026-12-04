// Beat-synced slides (M1–M7) as app intent: which deck, cut mode, how slides mix with the scenes.
// Layers: slides on engine layer 0, generative scenes on layer 1 (so the Glitch scene can read the slides
// layer as its input: inputs must be lower-numbered layers).
import Foundation

/// Mirrors VisEngine.SlideCutMode raw values (0 = ¼ beat … 6 = phrase).
enum SlideCut: Int, Codable, CaseIterable, Sendable {
    case quarterBeat = 0, halfBeat, beat, twoBeats, fourBeats, bar, phrase
    var title: String {
        switch self {
        case .quarterBeat: "¼ beat"
        case .halfBeat: "½ beat"
        case .beat: "beat"
        case .twoBeats: "2 beats"
        case .fourBeats: "4 beats"
        case .bar: "bar"
        case .phrase: "phrase"
        }
    }
    /// Normalised value of the SlideScene "cut" parameter (stepped 0…6).
    var normalized: Float { Float(rawValue) / 6 }
}

/// How the scene layer combines with the slides underneath.
enum SlideMix: String, Codable, CaseIterable, Sendable {
    case slidesOnly, screen, add, multiply
    var title: String {
        switch self {
        case .slidesOnly: "Slides only"
        case .screen: "Screen"
        case .add: "Add"
        case .multiply: "Multiply"
        }
    }
}

/// What Face on Kick loaded from its folder (shown in the setup panel).
struct FacePhotoStatus: Equatable, Sendable {
    var loading = false
    var count = 0
    var skipped: [String] = []
}

struct DeckRef: Codable, Equatable, Hashable, Sendable {
    /// Folder path (the deck key).
    var path: String
    var name: String
}

struct SlidesState: Codable, Equatable, Sendable {
    var enabled = false
    /// Folder path of the live deck.
    var deck: String?
    var cut: SlideCut = .beat
    var mix: SlideMix = .screen

    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        enabled = ((try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? nil) ?? false
        deck = (try? c.decodeIfPresent(String.self, forKey: .deck)) ?? nil
        cut = ((try? c.decodeIfPresent(SlideCut.self, forKey: .cut)) ?? nil) ?? .beat
        mix = ((try? c.decodeIfPresent(SlideMix.self, forKey: .mix)) ?? nil) ?? .screen
    }
}

enum SlidePolicy {
    /// Cut modes the auto-pilot may choose for a target energy. ½ and ¼ beat are left to the operator
    /// (S5: half-beat cuts still drop 0.3–1.3 % of frames) except at the very top of the energy range.
    static func autoCuts(energy: Double, chaos: Double) -> [SlideCut] {
        if energy < 0.35 { return [.fourBeats, .bar, .twoBeats] }
        if energy < 0.75 { return [.twoBeats, .beat] }
        return chaos > 0.8 && energy > 0.9 ? [.beat, .halfBeat] : [.beat]
    }
}
