// Output display choice (O1), by display UUID so the routing survives HDMI unplug/replug. Pure.
import CoreGraphics

struct DisplayInfo: Equatable, Sendable {
    var uuid: String
    var name: String
    var isBuiltin: Bool
    var frame: CGRect
}

enum OutputPlacement: Equatable, Sendable {
    /// Borderless fullscreen on an external display.
    case fullscreen(DisplayInfo)
    /// Normal window on the MacBook screen (explicit test mode only; never automatic).
    case testWindow(DisplayInfo)
    /// No output (the engine waits; status bar says so).
    case none

    var display: DisplayInfo? {
        switch self {
        case .fullscreen(let d), .testWindow(let d): d
        case .none: nil
        }
    }
}

enum DisplaySelection {
    /// - An external display always wins when one is connected: the preferred UUID if present, else the
    ///   first external (sorted by name/UUID for stability). The preference itself is NOT overwritten (it
    ///   comes back when replugged / at the next venue).
    /// - No external display → MacBook test window only if explicitly allowed this session (the toggle is
    ///   never persisted), else `.none`. The fullscreen output never goes over the operator screen.
    static func choose(preferredUUID: String?, builtinTestWindow: Bool, displays: [DisplayInfo]) -> OutputPlacement {
        let externals = displays.filter { !$0.isBuiltin }.sorted { ($0.name, $0.uuid) < ($1.name, $1.uuid) }
        if let p = preferredUUID, let d = externals.first(where: { $0.uuid == p }) { return .fullscreen(d) }
        if let e = externals.first { return .fullscreen(e) }
        if builtinTestWindow, let b = displays.first(where: \.isBuiltin) ?? displays.first { return .testWindow(b) }
        return .none
    }

    /// Called synchronously in the screen-change handler (before any debounce): true when the display the
    /// output sits on is gone, so the window must be ordered out at once (macOS would otherwise move the
    /// borderless .screenSaver window onto the MacBook screen, over rekordbox).
    static func mustHideNow(placed: OutputPlacement, currentUUIDs: [String]) -> Bool {
        guard let d = placed.display else { return false }
        return !currentUUIDs.contains(d.uuid)
    }

    /// What the output controller must do to go from `old` to `new`.
    enum Transition: Equatable { case nothing, move, show, hide, reattach }

    static func transition(from old: OutputPlacement, to new: OutputPlacement) -> Transition {
        switch (old, new) {
        case (.none, .none): return .nothing
        case (_, .none): return .hide
        case (.none, _): return .show
        default:
            if old == new { return .nothing }
            if old.display?.uuid == new.display?.uuid, sameKind(old, new) { return .reattach }  // mode/frame change
            return .move
        }
    }

    private static func sameKind(_ a: OutputPlacement, _ b: OutputPlacement) -> Bool {
        switch (a, b) {
        case (.fullscreen, .fullscreen), (.testWindow, .testWindow): true
        default: false
        }
    }
}
