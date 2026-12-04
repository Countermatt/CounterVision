// System facts for the checklist / status bar, and the Show Mode power assertion. Main actor.
import AppKit
import IOKit.ps

@MainActor
enum SystemProbe {
    static let rekordboxBundlePrefix = "com.pioneerdj.rekordboxdj"

    static var rekordboxRunning: Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier?.hasPrefix(rekordboxBundlePrefix) == true }
    }

    /// true = on AC, false = on battery, nil = unknown (no power-source info).
    static var onACPower: Bool? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return nil }
        return type == kIOPMACPowerKey
    }

    static var thermal: ProcessInfo.ThermalState { ProcessInfo.processInfo.thermalState }

    /// true if any online display is in a mirror set (hardware or software mirroring); nil = unknown.
    static var displayMirroring: Bool? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).contains { CGDisplayIsInMirrorSet($0) != 0 }
    }

    // Settings deep links. The anchors can't be verified from code; when `open` fails we fall back to the
    // Privacy & Security root.
    static func open(_ a: ChecklistAction) {
        let candidates: [String]
        switch a {
        case .openAudioRecordingSettings:
            candidates = ["x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture",
                          "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
                          "x-apple.systempreferences:com.apple.preference.security"]
        case .openLocalNetworkSettings:
            candidates = ["x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork",
                          "x-apple.systempreferences:com.apple.preference.security"]
        case .openDisplaysSettings:
            candidates = ["x-apple.systempreferences:com.apple.Displays-Settings.extension",
                          "x-apple.systempreferences:com.apple.preference.displays"]
        case .openFocusSettings:
            candidates = ["x-apple.systempreferences:com.apple.Focus-Settings.extension",
                          "x-apple.systempreferences:com.apple.preference.notifications"]
        default:
            return
        }
        for c in candidates {
            if let u = URL(string: c), NSWorkspace.shared.open(u) { return }
        }
    }
}

/// Holds the process activity: `.userInitiated` (no App Nap) whenever the output runs; in Show Mode also
/// `.latencyCritical` + `.idleDisplaySleepDisabled` (CLAUDE.md §4). Main actor.
@MainActor
final class ActivityHolder {
    enum Level: Equatable { case none, running, show }
    private var token: NSObjectProtocol?
    private(set) var level: Level = .none

    func set(_ l: Level) {
        guard l != level else { return }
        if let t = token { ProcessInfo.processInfo.endActivity(t); token = nil }
        level = l
        switch l {
        case .none: break
        case .running:
            token = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleDisplaySleepDisabled],
                                                          reason: "COUNTERVISION output running")
        case .show:
            token = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical, .idleDisplaySleepDisabled],
                                                          reason: "COUNTERVISION Show Mode")
        }
    }
}
