// Pre-gig checklist (H6) and setup (output display, backup input, MIDI mappings, shortcuts).
import SwiftUI
import VisAudio

struct ChecklistView: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var meters: Meters

    init(model: AppModel) {
        self.model = model
        meters = model.meters
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                // Plain READY only once audio is proven (review U1 follow-up); unverified audio is warning-coloured.
                let readiness = Checklist.readiness(model.checklist)
                Text(Checklist.readinessTitle(readiness, profile: model.rig))
                    .font(.system(size: 22, weight: .heavy)).foregroundStyle(readiness == .ready ? Stage.ok : Stage.warn)
                Panel(title: "Live audio level (proves the System Audio Recording permission — macOS shows no prompt)") {
                    LevelMeter(level: meters.level).frame(height: 18)
                    Text("Play a track in rekordbox: the bar must move.").font(.system(size: 12)).foregroundStyle(Stage.dim)
                }
                ForEach(model.checklist) { item in
                    HStack(alignment: .top, spacing: 10) {
                        Circle().fill(Stage.color(item.state)).frame(width: 16, height: 16).padding(.top, 3)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.title).font(.system(size: 16, weight: .bold))
                            Text(item.detail).font(.system(size: 13)).foregroundStyle(Stage.dim).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        if let a = item.action { actionButton(a) }
                    }
                    .padding(10)
                    .background(Stage.panel, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
    }

    @ViewBuilder private func actionButton(_ a: ChecklistAction) -> some View {
        switch a {
        case .openAudioRecordingSettings: Button("Open Settings") { model.checklistAction(a) }
        case .openLocalNetworkSettings: Button("Open Settings") { model.checklistAction(a) }
        case .openFocusSettings: Button("Open Focus") { model.checklistAction(a) }
        case .confirmFocus: Button("Done, it's on") { model.checklistAction(a) }
        case .confirm: Button("Done, checked") { model.checklistAction(a) }
        case .openDisplaysSettings: Button("Open Displays") { model.checklistAction(a) }
        case .chooseOutput, .chooseBackupInput: Text("→ SETUP tab").font(.caption).foregroundStyle(Stage.dim)
        }
    }
}

struct SetupView: View {
    @ObservedObject var model: AppModel

    @AppStorage(UITheme.storageKey) private var theme: UITheme = .neon

    private var themePanel: some View {
        Panel(title: "Colour theme") {
            Picker("", selection: $theme) {
                ForEach(UITheme.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            Text("Operator window only (not the audience output). Status colours keep their meaning in every theme.")
                .font(.system(size: 12)).foregroundStyle(Stage.dim)
        }
    }

    var body: some View {
        ScrollView {
            HStack(alignment: .top, spacing: 8) {
                VStack(spacing: 8) {
                    themePanel
                    rigPanel
                    kickPanel
                    outputPanel
                    backupPanel
                    HotKeysPanel(model: model)
                    shortcutsPanel
                }
                VStack(spacing: 8) {
                    DecksSetupPanel(model: model)
                    FacePhotosSetupPanel(model: model)
                    midiPanel
                }
            }
        }
    }

    private var outputPanel: some View {
        Panel(title: "Output display (remembered by display ID)") {
            ForEach(model.displays, id: \.uuid) { d in
                BigButton(title: d.name, subtitle: d.isBuiltin ? "MacBook screen (test window)" : "external · \(Int(d.frame.width))×\(Int(d.frame.height)) pt",
                          active: model.placement.display?.uuid == d.uuid, minHeight: 44) { model.chooseOutput(uuid: d.uuid) }
            }
            BigButton(title: "Automatic (first external display)", active: model.output.displayUUID == nil, minHeight: 36) {
                model.chooseOutput(uuid: nil)
            }
            Toggle("Test window on the MacBook screen while no external display is connected (this session only)",
                   isOn: Binding(get: { model.output.builtinTestWindow }, set: { model.setBuiltinTestWindow($0) }))
        }
    }

    private var backupPanel: some View {
        Panel(title: "Backup audio input (optional)") {
            Text("An audio interface fed from the FLX4 MASTER RCA output. Used only when the rekordbox tap is silent. Built-in, Bluetooth and iPhone mics are never used.")
                .font(.system(size: 12)).foregroundStyle(Stage.dim).fixedSize(horizontal: false, vertical: true)
            Toggle("Use a backup input", isOn: Binding(get: { model.audioSettings.fallbackEnabled },
                                                       set: { model.setBackupInput(enabled: $0, uid: model.audioSettings.fallbackUID) }))
            Picker("Device", selection: Binding(get: { model.audioSettings.fallbackUID ?? "" },
                                                set: { model.setBackupInput(enabled: model.audioSettings.fallbackEnabled, uid: $0.isEmpty ? nil : $0) })) {
                Text("None").tag("")
                ForEach(model.backupDevices) { d in Text("\(d.name) (\(d.channels) ch)").tag(d.uid) }
                if let uid = model.audioSettings.fallbackUID, !model.backupDevices.contains(where: { $0.uid == uid }) {
                    Text("\(model.audioSettings.fallbackName ?? uid) (not connected)").tag(uid)
                }
            }
            Button("Rescan devices") { model.refreshBackupDevices() }
        }
    }

    private var shortcutsPanel: some View {
        Panel(title: "Keyboard (when COUNTERVISION is the frontmost app)") {
            ForEach(KeyMap.help, id: \.keys) { h in
                HStack {
                    Text(h.keys).font(.system(size: 13, weight: .bold, design: .monospaced)).frame(width: 90, alignment: .leading)
                    Text(h.what).font(.system(size: 13))
                }
            }
        }
    }

    /// Rig: rekordbox + FLX4 (gig) or Listening (Spotify Web / any browser / the Spotify app on this Mac).
    private var rigPanel: some View {
        Panel(title: "Rig") {
            Picker("", selection: Binding(get: { model.rig }, set: { model.setRig($0) })) {
                ForEach(RigKind.selectable, id: \.self) { r in Text(r.title).tag(r) }
            }
            .pickerStyle(.segmented)
            .disabled(model.showMode)
            Text(model.rig == .listening
                 ? "Follows music playing in a browser (Spotify Web, YouTube…) or the Spotify app, on this Mac's current sound output (speakers, headphones, AirPods). Needs the System Audio Recording permission. Tempo range 90–180 BPM."
                 : "Follows rekordbox's master output on the DDJ-FLX4 (and rkbx_link when running).")
                .font(.system(size: 12)).foregroundStyle(Stage.dim)
        }
    }

    /// Visual kick hits (Face / Invert on Kick, Code Rain): classic, the new kick-transient detector, or both.
    private var kickPanel: some View {
        Panel(title: "Kick detection (visual triggers)") {
            Picker("", selection: Binding(get: { model.audioSettings.kickHits }, set: { model.setKickHits($0) })) {
                ForEach(KickHitSource.allCases, id: \.self) { k in Text(k.title).tag(k) }
            }
            .pickerStyle(.segmented)
            .disabled(model.showMode)
            Text(model.audioSettings.kickHits.help)
                .font(.system(size: 12)).foregroundStyle(Stage.dim).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var learnTargets: [MappingTarget] {
        var t: [MappingTarget] = [.masterBrightness, .masterIntensity, .masterSpeed, .autoEnergy, .autoChaos]
        t += MappedAction.allCases.map { .action($0) }
        let params = Set(model.catalog.scenes.flatMap { $0.params.map(\.name) }).subtracting(["palette"]).sorted()
        t += params.map { .sceneParam($0) }
        t += model.catalog.effects.map { .effectToggle($0.name) }
        return t
    }

    private var midiPanel: some View {
        Panel(title: "MIDI mapping (read-only: COUNTERVISION never sends to the controller)") {
            Text("Click a target, then move a control on the FLX4. Faders use soft takeover.")
                .font(.system(size: 12)).foregroundStyle(Stage.dim)
            if let t = model.learnTarget {
                HStack {
                    Text("Waiting for MIDI → \(t.title)").font(.system(size: 14, weight: .bold)).foregroundStyle(Stage.warn)
                    Button("Cancel") { model.armLearn(nil) }
                }
            }
            ForEach(learnTargets, id: \.self) { t in
                HStack {
                    Button(t.title) { model.armLearn(t) }.frame(width: 200, alignment: .leading)
                    if let b = model.bindings.first(where: { $0.target == t }) {
                        Text(b.controlLabel + (b.isInactive ? " (ignored: use a knob/fader)" : ""))
                            .font(.system(size: 12, design: .monospaced)).foregroundStyle(b.isInactive ? Stage.warn : Stage.ok)
                        Button("✕") { model.removeBinding(b) }
                    }
                    Spacer()
                }
            }
        }
    }
}

/// App-wide hotkeys (work while rekordbox is frontmost). Configurable key + modifier set per action.
struct HotKeysPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Panel(title: "Global hotkeys (work while rekordbox is in front)") {
            ForEach(model.hotKeys.bindings, id: \.action) { b in
                HStack(spacing: 8) {
                    Toggle("", isOn: Binding(get: { b.enabled }, set: { model.setHotKeyEnabled(b.action, $0) })).labelsHidden()
                    Text(b.action.title).font(.system(size: 13, weight: .semibold)).frame(width: 120, alignment: .leading)
                    Picker("", selection: Binding(get: { b.modifiers }, set: { model.setHotKey(b.action, key: KeyCodes.key(b.keyCode) ?? "B", modifiers: $0) })) {
                        ForEach(CarbonMods.presets, id: \.self) { m in Text(CarbonMods.symbols(m)).tag(m) }
                    }.frame(width: 90)
                    Picker("", selection: Binding(get: { KeyCodes.key(b.keyCode) ?? "?" }, set: { model.setHotKey(b.action, key: $0, modifiers: b.modifiers) })) {
                        ForEach(KeyCodes.keys, id: \.self) { k in Text(k).tag(k) }
                    }.frame(width: 70)
                    Text(b.label).font(.system(size: 14, weight: .bold, design: .monospaced))
                        .foregroundStyle(model.hotKeyProblems.contains(b.action) ? Stage.fail : Stage.ok)
                    if model.hotKeyProblems.contains(b.action) { Text("unavailable").font(.caption).foregroundStyle(Stage.fail) }
                }
                .disabled(model.showMode)
            }
            Button("Reset to defaults (⌃⌥⌘ + B F P T N A)") { model.resetHotKeys() }.disabled(model.showMode)
            Text("Blackout / panic can also be MIDI-learned to a free FLX4 control (MIDI mapping →).")
                .font(.system(size: 12)).foregroundStyle(Stage.dim)
        }
    }
}
