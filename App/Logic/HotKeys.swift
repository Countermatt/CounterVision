// Global hotkeys (C4): work while rekordbox is frontmost. Pure model; registration with Carbon
// `RegisterEventHotKey` lives in Runtime/GlobalHotKeys.swift (no Accessibility permission needed).
// Default modifier: ⌃⌥⌘ (Hyper-ish), which rekordbox's default shortcuts don't use.
import Foundation

enum HotKeyAction: String, Codable, CaseIterable, Sendable {
    case blackout, freeze, panic, tap, nextScene, autoPilotToggle
    /// Recall the preset in list slot 1–8 (user request 2026-11-29).
    case preset1, preset2, preset3, preset4, preset5, preset6, preset7, preset8

    /// 0-based preset slot, nil for the other actions.
    var presetSlot: Int? {
        switch self {
        case .preset1: 0
        case .preset2: 1
        case .preset3: 2
        case .preset4: 3
        case .preset5: 4
        case .preset6: 5
        case .preset7: 6
        case .preset8: 7
        default: nil
        }
    }

    var title: String {
        if let s = presetSlot { return "Recall preset \(s + 1)" }
        return switch self {
        case .blackout: "Blackout"
        case .freeze: "Freeze"
        case .panic: "PANIC"
        case .tap: "Tap tempo"
        case .nextScene: "Next scene"
        case .autoPilotToggle: "Auto-pilot on/off"
        default: ""
        }
    }

    var shortcut: ShortcutAction {
        if let s = presetSlot { return .recallPreset(s) }
        return switch self {
        case .blackout: .blackout
        case .freeze: .freeze
        case .panic: .panic
        case .tap: .tap
        case .nextScene: .nextScene
        case .autoPilotToggle: .autoPilotToggle
        default: .autoPilotToggle   // unreachable (presets handled above)
        }
    }
}

/// Carbon modifier mask values (Events.h: cmdKey, shiftKey, optionKey, controlKey).
enum CarbonMods {
    static let command: UInt32 = 1 << 8
    static let shift: UInt32 = 1 << 9
    static let option: UInt32 = 1 << 11
    static let control: UInt32 = 1 << 12
    static let all: UInt32 = command | shift | option | control
    static let hyper: UInt32 = control | option | command

    static func symbols(_ m: UInt32) -> String {
        var s = ""
        if m & control != 0 { s += "⌃" }
        if m & option != 0 { s += "⌥" }
        if m & shift != 0 { s += "⇧" }
        if m & command != 0 { s += "⌘" }
        return s
    }

    /// Selectable modifier sets (all with at least two modifiers, so a stray key never fires them).
    static let presets: [UInt32] = [control | option | command, control | option, control | shift | command, option | shift | command]
}

/// ANSI virtual key codes (HIToolbox kVK_ANSI_*), letters and digits.
enum KeyCodes {
    static let table: [(key: String, code: UInt32)] = [
        ("A", 0), ("S", 1), ("D", 2), ("F", 3), ("H", 4), ("G", 5), ("Z", 6), ("X", 7), ("C", 8), ("V", 9),
        ("B", 11), ("Q", 12), ("W", 13), ("E", 14), ("R", 15), ("Y", 16), ("T", 17), ("1", 18), ("2", 19),
        ("3", 20), ("4", 21), ("6", 22), ("5", 23), ("9", 25), ("7", 26), ("8", 28), ("0", 29), ("O", 31),
        ("U", 32), ("I", 34), ("P", 35), ("L", 37), ("J", 38), ("K", 40), ("N", 45), ("M", 46),
    ]
    static func code(_ key: String) -> UInt32? { table.first { $0.key == key.uppercased() }?.code }
    static func key(_ code: UInt32) -> String? { table.first { $0.code == code }?.key }
    static var keys: [String] { table.map(\.key).sorted() }
}

struct HotKeyBinding: Codable, Equatable, Hashable, Sendable {
    var action: HotKeyAction
    var keyCode: UInt32
    var modifiers: UInt32
    var enabled = true

    var label: String { CarbonMods.symbols(modifiers) + (KeyCodes.key(keyCode) ?? "?") }
    var combo: UInt64 { UInt64(modifiers & CarbonMods.all) << 32 | UInt64(keyCode) }
}

struct HotKeySettings: Codable, Equatable, Sendable {
    var bindings: [HotKeyBinding]

    static let defaultKeys: [HotKeyAction: String] = [
        .blackout: "B", .freeze: "F", .panic: "P", .tap: "T", .nextScene: "N", .autoPilotToggle: "A",
        .preset1: "1", .preset2: "2", .preset3: "3", .preset4: "4", .preset5: "5", .preset6: "6", .preset7: "7", .preset8: "8",
    ]

    static var defaults: HotKeySettings {
        HotKeySettings(bindings: HotKeyAction.allCases.map {
            HotKeyBinding(action: $0, keyCode: KeyCodes.code(defaultKeys[$0] ?? "B") ?? 11, modifiers: CarbonMods.hyper)
        })
    }

    init(bindings: [HotKeyBinding]) { self.bindings = bindings }

    /// Lenient: unknown actions/keys dropped, missing actions get their default, invalid modifiers → ⌃⌥⌘.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let raw = ((try? c.decodeIfPresent([LossyBinding].self, forKey: .bindings)) ?? nil) ?? []
        self = HotKeySettings.normalized(raw.compactMap(\.value))
    }

    private struct LossyBinding: Decodable {
        let value: HotKeyBinding?
        init(from d: Decoder) throws { value = try? HotKeyBinding(from: d) }
    }

    /// One binding per action, in `HotKeyAction` order, each valid.
    static func normalized(_ list: [HotKeyBinding]) -> HotKeySettings {
        let defs = defaults.bindings
        return HotKeySettings(bindings: HotKeyAction.allCases.map { a in
            guard var b = list.first(where: { $0.action == a }), KeyCodes.key(b.keyCode) != nil else {
                return defs.first { $0.action == a } ?? HotKeyBinding(action: a, keyCode: 11, modifiers: CarbonMods.hyper)
            }
            if !isValidModifiers(b.modifiers) { b.modifiers = CarbonMods.hyper }
            return b
        })
    }

    /// At least two modifiers, one of them ⌃ or ⌥ (plain ⌘-combos collide with app menus).
    static func isValidModifiers(_ m: UInt32) -> Bool {
        let masked = m & CarbonMods.all
        guard masked == m else { return false }
        return masked.nonzeroBitCount >= 2 && masked & (CarbonMods.control | CarbonMods.option) != 0
    }

    func binding(_ a: HotKeyAction) -> HotKeyBinding? { bindings.first { $0.action == a } }

    /// Enabled bindings sharing a key combo (they would fail to register / shadow each other).
    var conflicts: Set<HotKeyAction> {
        var seen: [UInt64: HotKeyAction] = [:]
        var out: Set<HotKeyAction> = []
        for b in bindings where b.enabled {
            if let other = seen[b.combo] { out.insert(other); out.insert(b.action) } else { seen[b.combo] = b.action }
        }
        return out
    }

    /// Returns a copy with `action` set to `key` (letter/digit) and `modifiers`; nil if invalid.
    func setting(_ action: HotKeyAction, key: String, modifiers: UInt32) -> HotKeySettings? {
        guard let code = KeyCodes.code(key), Self.isValidModifiers(modifiers) else { return nil }
        var s = self
        if let i = s.bindings.firstIndex(where: { $0.action == action }) {
            s.bindings[i].keyCode = code
            s.bindings[i].modifiers = modifiers
        }
        return s
    }
}
