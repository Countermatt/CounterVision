// Pre-gig checklist / first-run screen (H6). Pure evaluation of probed facts.
import Foundation
import VisCore

/// App-side mirror of `VisSync.RigProfile` (keeps App/Logic and its tests free of VisSync). The show's rig is
/// rekordbox today (user focus 2026-11-15); `.ableton` is the hook for the parked Ableton work.
/// Single source of truth: `AppModel.rig`; `EngineHost` maps it to `RigProfile` (Runtime/RigKind+Profile).
enum RigKind: String, Sendable, Equatable, CaseIterable, Codable {
    case rekordbox, ableton
    /// Listening (2026-11-29): music from a browser (Spotify Web, YouTube…) or the Spotify app on this Mac.
    case listening

    var title: String {
        switch self {
        case .rekordbox: "rekordbox + DDJ-FLX4"
        case .ableton: "Ableton Live"
        case .listening: "Listening (Spotify / browser)"
        }
    }

    /// Rigs offered in the selector (Ableton is parked, CLAUDE.md §1b).
    static let selectable: [RigKind] = [.rekordbox, .listening]

    /// Capture follows the browsers / Spotify on the default output instead of rekordbox on the FLX4.
    var capturesSystemApps: Bool { self == .listening }
}

/// Display checks the app can't detect: the operator confirms them (reset every launch and whenever the
/// output moves to a different display, like the Focus reminder).
enum ManualCheck: String, Sendable, Equatable, CaseIterable {
    case justScan, keystoneOff, hdrOff
}

/// Confirmed manual checks, tied to the output display they were made for. Pure; never persisted.
struct ManualChecks: Equatable, Sendable {
    private(set) var confirmed: Set<ManualCheck> = []
    /// Display the confirmations belong to (nil = none placed yet).
    private(set) var displayUUID: String?

    init() {}
    mutating func confirm(_ c: ManualCheck) { confirmed.insert(c) }
    /// Fullscreen output placed on `uuid` (nil = no fullscreen output). A different display clears the
    /// confirmations (another TV / projector); losing the output or replugging the same one keeps them.
    mutating func outputChanged(uuid: String?) {
        guard let uuid else { return }
        if let d = displayUUID, d != uuid { confirmed = [] }
        displayUUID = uuid
    }
}

enum ChecklistAction: Equatable, Sendable {
    case openAudioRecordingSettings
    case openDisplaysSettings
    case confirm(ManualCheck)
    case openLocalNetworkSettings
    case openFocusSettings
    case chooseOutput
    case confirmFocus
    case chooseBackupInput
}

struct ChecklistItem: Equatable, Sendable, Identifiable {
    enum ID: String, Sendable {
        case audioPermission, flx4, rekordboxPlaying, beatLocked, output, power, focus, thermal, backupInput
        /// Output display picture path (flash limiter accuracy: nothing may resample after the engine).
        case outputNative, mirroring, tvJustScan, keystone, hdr
        /// Ableton profile only (Link is disabled in the rekordbox profile, so these would always warn there).
        case abletonLink, localNetwork
        /// rekordbox profile only, optional: rkbx_link master-deck tempo.
        case rkbx
    }
    var id: ID
    var title: String
    var state: Severity
    var detail: String
    var action: ChecklistAction?
    /// Optional items never block "ready".
    var optional = false
}

struct ChecklistInputs: Equatable, Sendable {
    var audio = AudioInputSnapshot()
    /// Loudest level seen on the tap since launch (proves the permission works: macOS shows no prompt).
    var maxTapLevelDBFS: Float = -120
    /// Published clock (source, coasting, Link peers) with `locked` already debounced (`LockDebouncer`).
    var clock = ClockState()
    /// Debounced follow-tempo-only flag (`ClockEntryStatus.tempoOnly`).
    var tempoOnly = false
    var flx4MIDIPresent = false
    var rekordboxRunning = false
    var output: OutputPlacement = .none
    /// nil = unknown (no battery info).
    var onACPower: Bool?
    var thermal: ProcessInfo.ThermalState = .nominal
    var focusConfirmed = false
    /// Output pixel-exactness (OutputController, fullscreen only).
    var outputPixelIssue: OutputPixelIssue?
    /// Any online display in a mirror set; nil = unknown.
    var displayMirroring: Bool?
    /// macOS reports HDR (EDR headroom) on the fullscreen output; nil = unknown / no fullscreen output.
    var outputHDR: Bool?
    var manualConfirmed: Set<ManualCheck> = []
    /// Debounced rkbx_link state (`RkbxDisplay.state`) and its port (rekordbox profile).
    var rkbx: RkbxState = .off
    var rkbxPort: UInt16 = 4460
    /// Debounced `RkbxDisplay.unverified`: driving without a kick-confirmed audio grid to check against.
    var rkbxUnverified = false
}

enum Checklist {
    /// Level that counts as "real audio" for the permission proof (M0: master RMS ≈ −30…−19 dBFS).
    static let signalThresholdDBFS: Float = -55

    static let permissionBlockedDetail = "macOS is waiting for a permission decision. In System Settings › Privacy & Security › Screen & System Audio Recording, add COUNTERVISION under \"System Audio Recording Only\", then relaunch. Play a track to verify."
    static let permissionSilentDetail = "Not verified yet — play a track in rekordbox (if it stays silent while music plays: Privacy & Security › Screen & System Audio Recording)"
    static let permissionSilentListeningDetail = "Not verified yet — play something in the browser or Spotify (if it stays silent while music plays: Privacy & Security › Screen & System Audio Recording)"

    static func evaluate(_ i: ChecklistInputs, profile: RigKind = .rekordbox) -> [ChecklistItem] {
        var items: [ChecklistItem] = []
        let health = StatusLogic.audioHealth(i.audio)

        // 1. System Audio Recording permission, proven by a live level.
        let proven = i.maxTapLevelDBFS > signalThresholdDBFS
        let perm: ChecklistItem
        if proven {
            perm = ChecklistItem(id: .audioPermission, title: "System Audio Recording", state: .ok,
                                 detail: profile == .listening ? "Audio from the browser / Spotify received" : "Audio from rekordbox received", action: nil)
        } else if health == .startBlocked {
            // Positive evidence: AudioDeviceStart is blocked while macOS waits for a permission decision.
            perm = ChecklistItem(id: .audioPermission, title: "System Audio Recording", state: .fail,
                                 detail: permissionBlockedDetail, action: .openAudioRecordingSettings)
        } else if health == .noPermission || health == .silent {
            // Review U1: silence before anything plays (soundcheck) looks exactly like a missing permission (the tap
            // delivers exact zeros either way). Not proof: WARN, and the checklist doesn't pop up for it.
            perm = ChecklistItem(id: .audioPermission, title: "System Audio Recording", state: .warn,
                                 detail: profile == .listening ? permissionSilentListeningDetail : permissionSilentDetail,
                                 action: .openAudioRecordingSettings)
        } else {
            perm = ChecklistItem(id: .audioPermission, title: "System Audio Recording", state: .warn,
                                 detail: profile == .listening ? "Not verified yet: play something in the browser or Spotify (macOS shows no prompt)"
                                    : "Not verified yet: play a track in rekordbox (macOS shows no prompt)",
                                 action: .openAudioRecordingSettings)
        }
        items.append(perm)

        // 2. FLX4 connected (MIDI port or audio device present). Not needed when listening.
        if profile != .listening {
            let flx4Audio = i.audio.status != .deviceMissing
            let flx4OK = i.flx4MIDIPresent || (flx4Audio && i.audio.status == .running)
            items.append(ChecklistItem(id: .flx4, title: "DDJ-FLX4 connected", state: flx4OK ? .ok : .fail,
                                       detail: flx4OK ? "Controller found" : "Plug in the DDJ-FLX4 (also unlocks rekordbox PERFORMANCE mode)",
                                       action: nil))
        }

        // 3–4. Host app and clock: profile-dependent.
        switch profile {
        case .rekordbox: items += rekordboxClockItems(i)
        case .ableton: items += abletonClockItems(i)
        case .listening: items += listeningClockItems(i)
        }

        // 5. Output display.
        switch i.output {
        case .fullscreen(let d):
            items.append(ChecklistItem(id: .output, title: "Output display", state: .ok, detail: "Fullscreen on \(d.name)", action: .chooseOutput))
        case .testWindow:
            items.append(ChecklistItem(id: .output, title: "Output display", state: .warn, detail: "No HDMI display: test window on the MacBook screen. Connect the projector / TV (it takes over automatically)", action: .chooseOutput))
        case .none:
            items.append(ChecklistItem(id: .output, title: "Output display", state: .fail, detail: "Connect the HDMI projector / TV (used automatically as soon as it appears)", action: .chooseOutput))
        }

        // 5b. Display picture path (native pixels, no mirroring, TV/projector not resampling, no HDR).
        items += displayItems(i)

        // 6. Power.
        switch i.onACPower {
        case .some(true): items.append(ChecklistItem(id: .power, title: "Power adapter", state: .ok, detail: "Connected", action: nil))
        case .some(false): items.append(ChecklistItem(id: .power, title: "Power adapter", state: .fail, detail: "On battery: plug in the charger (performance budgets assume power)", action: nil))
        case .none: items.append(ChecklistItem(id: .power, title: "Power adapter", state: .info, detail: "Unknown", action: nil))
        }

        // 7. Thermal.
        let t = StatusLogic.thermalLine(i.thermal)
        items.append(ChecklistItem(id: .thermal, title: "Temperature", state: t.severity == .info ? .ok : t.severity, detail: t.text, action: nil))

        // 8. Focus / Do Not Disturb (reminder; not verifiable).
        items.append(ChecklistItem(id: .focus, title: "Focus / Do Not Disturb", state: i.focusConfirmed ? .ok : .warn,
                                   detail: i.focusConfirmed ? "Confirmed" : "Turn on Do Not Disturb so no notification appears on stage",
                                   action: i.focusConfirmed ? nil : .confirmFocus))

        // 9. Backup input (optional).
        let backup: ChecklistItem
        if !i.audio.fallbackEnabled {
            backup = ChecklistItem(id: .backupInput, title: "Backup audio input (optional)", state: .info,
                                   detail: "Audio interface fed from the FLX4 MASTER RCA output", action: .chooseBackupInput, optional: true)
        } else if let l = StatusLogic.fallbackLine(i.audio) {
            backup = ChecklistItem(id: .backupInput, title: "Backup audio input (optional)", state: .warn, detail: l.text,
                                   action: .chooseBackupInput, optional: true)
        } else {
            backup = ChecklistItem(id: .backupInput, title: "Backup audio input (optional)", state: .ok,
                                   detail: "Configured", action: .chooseBackupInput, optional: true)
        }
        items.append(backup)
        return items
    }

    /// rekordbox profile: the clock is the beat tracker on the FLX4 master (tap ch1/2); Link is not used.
    /// Listening: music playing in a browser / Spotify, then the beat locks from the audio (no rkbx_link).
    static func listeningClockItems(_ i: ChecklistInputs) -> [ChecklistItem] {
        let playing = StatusLogic.captureHealthy(i.audio) && !i.audio.silent && i.audio.levelDBFS > signalThresholdDBFS
        let music = ChecklistItem(id: .rekordboxPlaying, title: "Music playing", state: playing ? .ok : .warn,
                                  detail: playing ? "Audio from the browser / Spotify"
                                      : "Play something in a browser (Spotify Web, YouTube…) or the Spotify app, on this Mac's sound output",
                                  action: nil)
        let c = i.clock
        let lock: ChecklistItem
        if c.source == .audio && c.locked {
            lock = ChecklistItem(id: .beatLocked, title: "Beat locked", state: .ok,
                                 detail: "Following the music: \(String(format: "%.1f", c.bpm)) BPM", action: nil)
        } else if i.tempoOnly && c.source == .freeRun && !c.coasting {
            lock = ChecklistItem(id: .beatLocked, title: "Beat locked", state: .warn, detail: "Following tempo only — tap to sync", action: nil)
        } else {
            lock = ChecklistItem(id: .beatLocked, title: "Beat locked", state: .info,
                                 detail: playing ? "Locking…" : "Waiting for music", action: nil)
        }
        return [music, lock]
    }

    static func rekordboxClockItems(_ i: ChecklistInputs) -> [ChecklistItem] {
        // "Playing" = master level present right now (not the since-launch maximum, which proves the permission).
        let playing = StatusLogic.captureHealthy(i.audio) && !i.audio.silent && i.audio.levelDBFS > signalThresholdDBFS
        let rb: ChecklistItem
        if playing {
            rb = ChecklistItem(id: .rekordboxPlaying, title: "rekordbox playing", state: .ok,
                               detail: "Master audio present", action: nil)
        } else if !i.rekordboxRunning {
            rb = ChecklistItem(id: .rekordboxPlaying, title: "rekordbox playing", state: .fail,
                               detail: "Start rekordbox in PERFORMANCE mode, playing through the DDJ-FLX4", action: nil)
        } else {
            rb = ChecklistItem(id: .rekordboxPlaying, title: "rekordbox playing", state: .warn,
                               detail: "No master audio: press play on a deck (PERFORMANCE mode, output through the DDJ-FLX4)",
                               action: nil)
        }

        let c = i.clock
        let lock: ChecklistItem
        if c.source == .audio && c.locked {
            lock = ChecklistItem(id: .beatLocked, title: "Beat locked", state: .ok,
                                 detail: "Following the master: \(String(format: "%.1f", c.bpm)) BPM", action: nil)
        } else if c.source == .rkbx && c.locked {
            lock = ChecklistItem(id: .beatLocked, title: "Beat locked", state: .ok,
                                 detail: "Following rekordbox's master deck: \(String(format: "%.1f", c.bpm)) BPM", action: nil)
        } else if i.tempoOnly && c.source == .freeRun && !c.coasting {
            lock = ChecklistItem(id: .beatLocked, title: "Beat locked", state: .warn,
                                 detail: "Following tempo only — tap to sync", action: nil)
        } else if !playing {
            // Pending, not a failure: nothing to lock to until the music plays.
            lock = ChecklistItem(id: .beatLocked, title: "Beat locked", state: .info,
                                 detail: "Waiting for music", action: nil)
        } else {
            lock = ChecklistItem(id: .beatLocked, title: "Beat locked", state: .warn,
                                 detail: "Locking onto the beat… (give it a few bars of a track with a clear kick)", action: nil)
        }
        return [rb, lock, rkbxItem(i)]
    }

    static let rkbxTitle = "rkbx_link (master-deck tempo, optional)"
    static let rkbxDrivingDetail = "Receiving: the clock follows rekordbox's master deck, confirmed by audio"
    static let rkbxUnverifiedDetail = "Receiving: the clock follows rekordbox's master deck (not confirmed by audio yet)"
    static let rkbxAgreeingDetail = "Receiving: rekordbox's grid agrees with the music"
    static let rkbxReceivingDetail = "Receiving: checking rekordbox's grid against the music"
    static let rkbxDisagreeDetail = "rekordbox grid disagrees with the music, following the audio (check the track's beatgrid)"
    static let rkbxAbsentDetail = "Not running (optional): start rkbx_link to follow rekordbox's master deck"
    static let rkbxOffDetail = "Off"
    static func rkbxPortDetail(_ port: UInt16) -> String {
        "rkbx_link port \(port) in use by another app: quit it (optional; the audio clock still works)"
    }

    /// Optional: never `.fail`, never blocks READY. ok = receiving and agreeing with the audio (driving verified, or
    /// not driving but agreeing); warn = disagreeing or port in use; info = absent, still checking, or unverified.
    static func rkbxItem(_ i: ChecklistInputs) -> ChecklistItem {
        let (state, detail): (Severity, String) = switch i.rkbx {
        case .driving: i.rkbxUnverified ? (.info, rkbxUnverifiedDetail) : (.ok, rkbxDrivingDetail)
        case .agreeing: (.ok, rkbxAgreeingDetail)
        case .receiving: (.info, rkbxReceivingDetail)
        case .disagree: (.warn, rkbxDisagreeDetail)
        case .portInUse: (.warn, rkbxPortDetail(i.rkbxPort))
        case .absent: (.info, rkbxAbsentDetail)
        case .off: (.info, rkbxOffDetail)
        }
        return ChecklistItem(id: .rkbx, title: rkbxTitle, state: state, detail: detail, action: nil, optional: true)
    }

    /// Ableton profile (parked): Live is a Link peer; Link needs the Local Network permission.
    static func abletonClockItems(_ i: ChecklistInputs) -> [ChecklistItem] {
        let peers = i.clock.linkPeers
        let live = ChecklistItem(id: .abletonLink, title: "Ableton Live + Link", state: peers > 0 ? .ok : .warn,
                                 detail: peers > 0 ? "Link session with \(peers) peer\(peers == 1 ? "" : "s")"
                                     : "No Link peer: turn on Link in Live's preferences (Link, Tempo & MIDI)",
                                 action: nil)
        let net = ChecklistItem(id: .localNetwork, title: "Local Network (Link)", state: peers > 0 ? .ok : .warn,
                                detail: peers > 0 ? "Allowed (Link peer visible)"
                                    : "If Live has Link on but no peer shows, allow COUNTERVISION in Privacy & Security › Local Network",
                                action: peers > 0 ? nil : .openLocalNetworkSettings)
        return [live, net]
    }

    // Texts (static so tests and reports use the same source).
    static let nativeTitle = "Output display at native resolution (no scaled mode)"
    static let nativeOKDetail = "Output pixels match the display's native pixels"
    static let nativeWaitDetail = "Checked once the HDMI display is connected"
    static let nativeScaledDetail = "Scaled mode: System Settings › Displays › choose the display's native resolution (no \"looks like\" scaling). The flash limiter needs one output pixel per panel pixel"
    static let nativeGuessDetail = "Native resolution not reported by the display; this mode may be scaled. System Settings › Displays › choose the highest plain (non-scaled) resolution"
    static let nativeMismatchDetail = "Output size doesn't match the display yet (re-syncing). If it stays, unplug and replug the HDMI cable"
    static let mirroringTitle = "Display mirroring off"
    static let mirroringOnDetail = "Mirroring is on: System Settings › Displays › set the projector / TV to \"Extended display\" (not \"Mirror\")"
    static let mirroringOffDetail = "Not mirrored"
    static let mirroringUnknownDetail = "Unknown"
    static let justScanTitle = "TV / projector: PC or Game mode, \"Just Scan\""
    static let justScanDetail = "On the TV / projector: picture mode PC or Game, overscan off (\"Just Scan\", \"Screen Fit\", \"1:1\"), motion smoothing off, so it doesn't rescale or blend frames"
    static let keystoneTitle = "Projector keystone off"
    static let keystoneDetail = "Keystone / digital zoom off on the projector (they resample the picture): move or tilt the projector instead"
    static let hdrTitle = "HDR off"
    static let hdrDetail = "HDR off on the TV / projector and in System Settings › Displays (\"High Dynamic Range\")"
    static let hdrDetectedDetail = "macOS reports HDR on the output display: System Settings › Displays › turn off \"High Dynamic Range\", and HDR on the TV / projector"
    static let confirmedDetail = "Confirmed"

    static func displayItems(_ i: ChecklistInputs) -> [ChecklistItem] {
        var items: [ChecklistItem] = []
        var fullscreen = false
        if case .fullscreen = i.output { fullscreen = true }

        // Native resolution (detected).
        let native: ChecklistItem
        switch (fullscreen, i.outputPixelIssue) {
        case (false, _):
            native = ChecklistItem(id: .outputNative, title: nativeTitle, state: .info, detail: nativeWaitDetail, action: nil)
        case (true, nil):
            native = ChecklistItem(id: .outputNative, title: nativeTitle, state: .ok, detail: nativeOKDetail, action: nil)
        case (true, .scaledMode(_, _, let certain)?):
            native = ChecklistItem(id: .outputNative, title: nativeTitle, state: certain ? .fail : .warn,
                                   detail: certain ? nativeScaledDetail : nativeGuessDetail, action: .openDisplaysSettings)
        case (true, .drawableMismatch?):
            native = ChecklistItem(id: .outputNative, title: nativeTitle, state: .warn, detail: nativeMismatchDetail, action: nil)
        }
        items.append(native)

        // Mirroring (detected; with mirroring on the TV may not even show up as a separate display).
        switch i.displayMirroring {
        case .some(true):
            items.append(ChecklistItem(id: .mirroring, title: mirroringTitle, state: .fail, detail: mirroringOnDetail,
                                       action: .openDisplaysSettings))
        case .some(false):
            items.append(ChecklistItem(id: .mirroring, title: mirroringTitle, state: .ok, detail: mirroringOffDetail, action: nil))
        case .none:
            items.append(ChecklistItem(id: .mirroring, title: mirroringTitle, state: .info, detail: mirroringUnknownDetail, action: nil))
        }

        // Manual checks (the TV / projector side can't be read from the Mac).
        func manual(_ id: ChecklistItem.ID, _ c: ManualCheck, _ title: String, _ detail: String) -> ChecklistItem {
            let ok = i.manualConfirmed.contains(c)
            return ChecklistItem(id: id, title: title, state: ok ? .ok : .warn, detail: ok ? confirmedDetail : detail,
                                 action: ok ? nil : .confirm(c))
        }
        items.append(manual(.tvJustScan, .justScan, justScanTitle, justScanDetail))
        items.append(manual(.keystone, .keystoneOff, keystoneTitle, keystoneDetail))
        // HDR: the macOS side is a heuristic (EDR headroom). It can only raise the item, never clear the TV-side
        // confirmation requirement.
        if i.outputHDR == true {
            items.append(ChecklistItem(id: .hdr, title: hdrTitle, state: .warn, detail: hdrDetectedDetail,
                                       action: .openDisplaysSettings))
        } else {
            items.append(manual(.hdr, .hdrOff, hdrTitle, hdrDetail))
        }
        return items
    }

    /// No blocking (non-optional FAIL) item. Says nothing about whether the audio permission is proven: use
    /// `readiness` for the header.
    static func isReady(_ items: [ChecklistItem]) -> Bool {
        !items.contains { !$0.optional && $0.state == .fail }
    }

    enum Readiness: Equatable, Sendable {
        case notReady
        /// Nothing blocks, but the System Audio Recording permission is not proven by a level yet (silence looks
        /// exactly like a missing permission, review U1 follow-up). Never shown as plain READY.
        case readyAudioUnverified
        case ready
    }

    /// Checklist header state. Plain `.ready` only once the audio-permission item is OK (proven by a level).
    /// Informational only: nothing (Show Mode included) is blocked by it.
    static func readiness(_ items: [ChecklistItem]) -> Readiness {
        guard isReady(items) else { return .notReady }
        let permOK = items.contains { $0.id == .audioPermission && $0.state == .ok }
        return permOK ? .ready : .readyAudioUnverified
    }

    static func readinessTitle(_ r: Readiness, profile: RigKind = .rekordbox) -> String {
        switch r {
        case .ready: return "READY TO PLAY"
        case .notReady: return "NOT READY YET"
        case .readyAudioUnverified:
            return profile == .listening ? "READY — audio not verified: play something"
                : "READY — audio not verified: play a track"
        }
    }

    /// Show the checklist automatically at launch on first run, or while the audio permission item FAILs (only
    /// on positive evidence such as a blocked start; plain silence is a WARN and never pops it up, review U1).
    static func shouldAutoShow(_ items: [ChecklistItem], firstRun: Bool) -> Bool {
        firstRun || items.contains { $0.id == .audioPermission && $0.state == .fail }
    }
}
