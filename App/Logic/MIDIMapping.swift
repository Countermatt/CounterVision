// MIDI-learn mapping (L9 / C3) with soft takeover. Pure; the CoreMIDI listener (Runtime/MIDIInput.swift)
// decodes packets into `MIDIMessage` and hands them to the main actor.
import Foundation

struct MIDIMessage: Sendable, Equatable {
    enum Kind: String, Codable, Sendable { case cc, note }
    var source: String
    /// 0–15
    var channel: UInt8
    var kind: Kind
    var number: UInt8
    /// CC value, or note velocity (0 = note off).
    var value: UInt8
    /// Packet host time (taps use it, not the arrival time).
    var hostTime: UInt64 = 0
}

enum MappedAction: String, Codable, Sendable, CaseIterable {
    case tap, blackoutToggle, freezeToggle, panic, nextScene, nextPalette, resumeAuto, autoPilotToggle
    /// Recall the preset in list slot 1–8 (user request 2026-11-29).
    case preset1, preset2, preset3, preset4, preset5, preset6, preset7, preset8

    /// 0-based preset slot, nil for the other actions.
    var presetSlot: Int? {
        let all: [MappedAction] = [.preset1, .preset2, .preset3, .preset4, .preset5, .preset6, .preset7, .preset8]
        return all.firstIndex(of: self)
    }

    var title: String {
        if let s = presetSlot { return "Preset \(s + 1)" }
        return switch self {
        case .tap: "Tap tempo"
        case .blackoutToggle: "Blackout"
        case .freezeToggle: "Freeze"
        case .panic: "PANIC"
        case .nextScene: "Next scene"
        case .nextPalette: "Next palette"
        case .resumeAuto: "Resume auto"
        case .autoPilotToggle: "Auto-pilot on/off"
        default: ""
        }
    }
}

enum MappingTarget: Codable, Hashable, Sendable {
    case masterBrightness, masterIntensity, masterSpeed, autoEnergy, autoChaos
    /// Parameter (by name) of whichever scene is live, e.g. "hue".
    case sceneParam(String)
    case effectToggle(String)
    case action(MappedAction)

    /// A note (pad/button) can't drive this target: on/off would black out the screen on release (review U2).
    var refusesNotes: Bool { self == .masterBrightness }

    var isContinuous: Bool {
        switch self {
        case .masterBrightness, .masterIntensity, .masterSpeed, .autoEnergy, .autoChaos, .sceneParam: true
        case .effectToggle, .action: false
        }
    }

    var title: String {
        switch self {
        case .masterBrightness: "Master brightness"
        case .masterIntensity: "Master intensity"
        case .masterSpeed: "Master speed"
        case .autoEnergy: "Auto-pilot energy"
        case .autoChaos: "Auto-pilot chaos"
        case .sceneParam(let p): "Scene · \(p)"
        case .effectToggle(let e): "FX · \(e)"
        case .action(let a): a.title
        }
    }
}

struct MIDIBinding: Codable, Hashable, Sendable {
    /// Substring of the source name ("DDJ-FLX4"); empty = any source.
    var source: String
    var channel: UInt8
    var kind: MIDIMessage.Kind
    var number: UInt8
    var target: MappingTarget

    /// Bindings the mapper ignores at runtime (e.g. a note on master brightness from an older show file).
    var isInactive: Bool { kind == .note && target.refusesNotes }

    func matches(_ m: MIDIMessage) -> Bool {
        m.channel == channel && m.kind == kind && m.number == number
            && (source.isEmpty || m.source.localizedCaseInsensitiveContains(source))
    }
    var controlLabel: String { "\(source.isEmpty ? "any" : source) ch\(Int(channel) + 1) \(kind == .cc ? "CC" : "note") \(number)" }
}

enum MappingOutput: Equatable, Sendable {
    case set(MappingTarget, Float)
    case toggleEffect(String)
    case trigger(MappedAction, hostTime: UInt64)
    case learned(MIDIBinding)
    /// MIDI-learn refused this control for the armed target (learn stays armed for a suitable control).
    case learnRefused(MappingTarget, reason: String)
}

struct MIDIMapper: Sendable {
    private(set) var bindings: [MIDIBinding]
    /// Armed MIDI-learn target: the next CC / note-on binds to it.
    var learnTarget: MappingTarget?
    /// Soft takeover window (normalised).
    var pickupTolerance: Float = 0.04
    private var picked: [Int: Bool] = [:]
    private var lastSent: [Int: Float] = [:]
    private var lastRaw: [Int: Float] = [:]
    private var ccHigh: [Int: Bool] = [:]

    init(bindings: [MIDIBinding] = []) { self.bindings = bindings }

    mutating func remove(_ b: MIDIBinding) {
        bindings.removeAll { $0 == b }
        resetPickup()
    }
    mutating func resetPickup() { picked = [:]; lastSent = [:]; lastRaw = [:]; ccHigh = [:] }

    /// - Parameter current: current normalised value of a continuous target (for soft takeover).
    mutating func handle(_ m: MIDIMessage, current: (MappingTarget) -> Float?) -> [MappingOutput] {
        if let t = learnTarget, m.kind == .cc || m.value > 0 {
            if m.kind == .note && t.refusesNotes { return [.learnRefused(t, reason: Self.noteOnBrightnessReason)] }
            learnTarget = nil
            let b = MIDIBinding(source: Self.shortSourceName(m.source), channel: m.channel, kind: m.kind, number: m.number, target: t)
            // One control → one target; one target → one control.
            bindings.removeAll { $0.target == t || ($0.channel == b.channel && $0.kind == b.kind && $0.number == b.number && $0.source == b.source) }
            bindings.append(b)
            resetPickup()
            return [.learned(b)]
        }
        var out: [MappingOutput] = []
        for (i, b) in bindings.enumerated() where !b.isInactive && b.matches(m) {
            let v = Float(m.value) / 127
            switch b.target {
            case .action(let a):
                if fires(i, m) { out.append(.trigger(a, hostTime: m.hostTime)) }
            case .effectToggle(let e):
                if fires(i, m) { out.append(.toggleEffect(e)) }
            default:
                guard m.kind == .cc else {   // a note drives a continuous target as on/off
                    out.append(.set(b.target, m.value > 0 ? 1 : 0)); continue
                }
                if pickup(i, v, current: current(b.target)) {
                    lastSent[i] = v
                    out.append(.set(b.target, v))
                }
            }
        }
        return out
    }

    /// Notes fire on note-on; CCs fire when crossing 64 upwards (buttons sending 127/0).
    private mutating func fires(_ i: Int, _ m: MIDIMessage) -> Bool {
        if m.kind == .note { return m.value > 0 }
        let high = m.value >= 64
        defer { ccHigh[i] = high }
        return high && !(ccHigh[i] ?? false)
    }

    /// Soft takeover: follow only once the hardware reaches (or crosses) the current value. If something
    /// else (UI, auto-pilot) moved the target since our last write, pick up again.
    private mutating func pickup(_ i: Int, _ v: Float, current: Float?) -> Bool {
        defer { lastRaw[i] = v }
        guard let cur = current, cur.isFinite else { return true }
        if picked[i] == true, let sent = lastSent[i], abs(cur - sent) > 0.02 { picked[i] = false }
        if picked[i] == true { return true }
        let crossed = lastRaw[i].map { ($0 - cur) * (v - cur) <= 0 } ?? false
        if abs(v - cur) <= pickupTolerance || crossed {
            picked[i] = true
            return true
        }
        return false
    }

    static let noteOnBrightnessReason = "Pads/buttons can't drive Master brightness (releasing would black out the screen): use a knob/fader for brightness"

    /// Loaded bindings ignored at runtime (reported once at load; kept in the file so nothing is lost silently).
    var inactiveBindings: [MIDIBinding] { bindings.filter(\.isInactive) }

    /// "DDJ-FLX4" from "Pioneer DDJ-FLX4 MIDI 1": keeps bindings stable across port renames.
    static func shortSourceName(_ s: String) -> String {
        for known in ["DDJ-FLX4", "APC40 mkII", "APC40"] where s.localizedCaseInsensitiveContains(known) { return known }
        return s
    }
}

/// Decides on the CoreMIDI thread which messages are worth a main-actor hop: only bound controls, or
/// everything while MIDI-learn is armed. Value type; the listener keeps a copy behind a Mutex.
struct MIDIFilter: Sendable, Equatable {
    struct Key: Hashable, Sendable { var channel: UInt8; var kind: MIDIMessage.Kind; var number: UInt8 }
    var learnArmed = false
    /// Control → source substrings bound to it ("" = any source).
    var keys: [Key: [String]] = [:]

    init(bindings: [MIDIBinding] = [], learnArmed: Bool = false) {
        self.learnArmed = learnArmed
        for b in bindings { keys[Key(channel: b.channel, kind: b.kind, number: b.number), default: []].append(b.source) }
    }

    func accepts(source: String, channel: UInt8, kind: MIDIMessage.Kind, number: UInt8) -> Bool {
        if learnArmed { return true }
        guard let sources = keys[Key(channel: channel, kind: kind, number: number)] else { return false }
        return sources.contains { $0.isEmpty || source.localizedCaseInsensitiveContains($0) }
    }
}

enum MIDICoalescer {
    /// Within one packet list: notes are all kept in order (presses must never be lost); CCs keep only the
    /// newest value per (source, channel, number), at the position of that newest value.
    static func coalesce(_ msgs: [MIDIMessage]) -> [MIDIMessage] {
        struct CCKey: Hashable { var s: String; var c: UInt8; var n: UInt8 }
        var lastIndex: [CCKey: Int] = [:]
        for (i, m) in msgs.enumerated() where m.kind == .cc { lastIndex[CCKey(s: m.source, c: m.channel, n: m.number)] = i }
        return msgs.enumerated().compactMap { i, m in
            m.kind == .note || lastIndex[CCKey(s: m.source, c: m.channel, n: m.number)] == i ? m : nil
        }
    }
}
