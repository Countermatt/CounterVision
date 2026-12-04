// Show Mode lock rules (H1) and keyboard shortcuts (C4). Pure.
import Foundation

/// Every operator action that can come from the UI or the keyboard.
enum ControlAction: Hashable, Sendable {
    case scene, palette, effects, sceneParam, effectParam
    /// Slides on/off, deck, cut mode, mix.
    case slides
    /// Add / remove deck folders (setup).
    case decks
    case masterBrightness, masterIntensity, masterSpeed
    case blackout, freeze, panic, tap, nudge
    case strobeAllowed
    case autoPilotToggle, autoPilotDials, resumeAuto
    case outputDisplay, audioSettings, midiLearn, checklistEdit, hotKeys
    case nextScene
    case showModeEnter, showModeExit
    /// Recall a saved look (allowed in Show Mode: "accessed anytime"); save / update / rename / delete.
    case presetRecall, presetEdit
}

enum ShowModePolicy {
    /// Still available while the UI is locked: master, blackout/freeze/panic, tap/nudge, resume auto, next scene
    /// (user decision 2026-12-04, review U7: a way out of Idle after a PANIC besides a preset), preset recall,
    /// and leaving Show Mode (via a deliberate gesture: ⌘⇧S or press-and-hold).
    static let allowedInShowMode: Set<ControlAction> = [
        .masterBrightness, .masterIntensity, .masterSpeed, .blackout, .freeze, .panic, .tap, .nudge,
        .resumeAuto, .nextScene, .showModeExit, .presetRecall,
    ]

    static func isAllowed(_ a: ControlAction, showMode: Bool) -> Bool {
        if a == .showModeExit { return showMode }
        if a == .showModeEnter { return !showMode }
        return !showMode || allowedInShowMode.contains(a)
    }

    /// Hold duration for the on-screen "Exit Show Mode" control.
    static let exitHoldSeconds = 1.5
}

enum ShortcutAction: Equatable, Sendable {
    case blackout, freeze, panic, nextScene, tap, nudge(ms: Double), autoPilotToggle, resumeAuto, showModeToggle
    /// Recall the preset in list slot n (0-based).
    case recallPreset(Int)

    var control: ControlAction {
        switch self {
        case .blackout: .blackout
        case .freeze: .freeze
        case .panic: .panic
        case .nextScene: .nextScene
        case .tap: .tap
        case .nudge: .nudge
        case .autoPilotToggle: .autoPilotToggle
        case .resumeAuto: .resumeAuto
        case .showModeToggle: .showModeEnter   // resolved against the current mode by the caller
        case .recallPreset: .presetRecall
        }
    }
}

struct KeyModifiers: OptionSet, Sendable, Hashable {
    let rawValue: Int
    static let shift = KeyModifiers(rawValue: 1)
    static let command = KeyModifiers(rawValue: 2)
    static let option = KeyModifiers(rawValue: 4)
    static let control = KeyModifiers(rawValue: 8)
}

/// Keyboard map. Esc is deliberately NOT panic (pressed by reflex). PANIC and resume-auto need ⇧.
enum KeyMap {
    static let rightArrow: UInt16 = 124
    static let leftArrow: UInt16 = 123

    static let help: [(keys: String, what: String)] = [
        ("B", "Blackout on/off"), ("F", "Freeze on/off"),
        ("⇧P", "PANIC (blackout + Idle scene + FX, freeze, strobe off + auto-pilot off)"),
        ("N / →", "Next scene"), ("Space / T", "Tap tempo"), ("[ / ]", "Nudge −10 / +10 ms"),
        ("A", "Auto-pilot on/off"), ("⇧R", "Resume auto (all aspects; turns auto-pilot back on)"), ("⌘⇧S", "Show Mode on/off"),
    ]
    // App-wide (rekordbox frontmost): see HotKeySettings (default ⌃⌥⌘ + B/F/P/T/N/A, presets ⌃⌥⌘1…8), shown in SETUP.

    static func action(chars: String, keyCode: UInt16, modifiers m: KeyModifiers) -> ShortcutAction? {
        let c = chars.lowercased()
        if m.contains(.command) {
            return m.contains(.shift) && c == "s" ? .showModeToggle : nil
        }
        if m.contains(.control) || m.contains(.option) { return nil }
        if keyCode == rightArrow { return .nextScene }
        switch c {
        case "p": return m.contains(.shift) ? .panic : nil
        case "b": return .blackout
        case "f": return .freeze
        case "n": return .nextScene
        case " ", "t": return .tap
        case "[": return .nudge(ms: -10)
        case "]": return .nudge(ms: 10)
        case "{": return .nudge(ms: -10)
        case "}": return .nudge(ms: 10)
        case "a": return .autoPilotToggle
        // ⇧R only (review U3): resume re-enables auto-pilot and would undo PANIC on a stray key press.
        case "r": return m.contains(.shift) ? .resumeAuto : nil
        default: return nil
        }
    }
}
