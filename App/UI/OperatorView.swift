// Operator window (C1): sidebar (navigation + live status), preview, master, scenes/palette/FX, auto-pilot,
// parameters. The arrangement lives in ModernLayout.swift; the panels are defined here.
// Nothing modal: checklist and setup are tabs, errors go to the message line.
import AppKit
import SwiftUI
import VisCore

enum OperatorTab: String, CaseIterable { case perform = "PERFORM", checklist = "CHECKLIST", setup = "SETUP" }

struct OperatorView: View {
    @ObservedObject var model: AppModel
    @AppStorage(UITheme.storageKey) private var theme: UITheme = .neon

    var body: some View {
        ModernOperatorView(model: model, currentTab: currentTab)
        .id(theme)   // Stage colours are read at build time: rebuild the tree when the theme changes
        .fontDesign(theme.fontDesign)
        .background(Stage.bg)
        .onChange(of: theme) {
            // The operator window only (the audience output window is untouched).
            NSApp.windows.first { $0.title == "COUNTERVISION" }?.backgroundColor = Stage.nsBackground
        }
        .tint(Stage.accent)   // toggles, segmented pickers, sliders
        .preferredColorScheme(.dark)
    }

    private var currentTab: OperatorTab { model.showMode ? .perform : model.tab }
}

struct ShowModeButton: View {
    @ObservedObject var model: AppModel
    var body: some View {
        if model.showMode {
            Text("SHOW MODE — hold to exit (or ⌘⇧S)")
                .font(.system(size: 14, weight: .heavy)).foregroundStyle(.black)
                .padding(.horizontal, 14).frame(height: 36)
                .background(Stage.fail, in: RoundedRectangle(cornerRadius: 6))
                .onLongPressGesture(minimumDuration: ShowModePolicy.exitHoldSeconds) { model.setShowMode(false) }
        } else {
            BigButton(title: "ENTER SHOW MODE", activeColor: Stage.fail, minHeight: 36) { model.setShowMode(true) }
                .frame(width: 220)
        }
    }
}

// MARK: - Status bar (H4, L4, A2)

// Status sections (H4, L4, A2), shown as cards in the sidebar.

struct ClockStatusView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meters: Meters

    @ViewBuilder private var sourceAndBPM: some View {
        Text(model.status.clockSource).font(.system(size: 13, weight: .heavy)).foregroundStyle(.black)
            .padding(.horizontal, 6).background(Stage.color(model.status.clock.severity), in: Capsule())
        Text(meters.clockStale ? "---.-" : String(format: "%.1f", meters.bpm))
            .font(.system(size: 28, weight: .heavy, design: .monospaced)).foregroundStyle(Stage.text)
        Text("BPM").font(.system(size: 11, weight: .bold)).foregroundStyle(Stage.dim)
    }

    private var phase: some View { PhaseMeter(beat: meters.beat, quantum: meters.quantum, stale: meters.clockStale) }

    var body: some View {
        let s = model.status
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) { sourceAndBPM }
            phase
            if s.showLinkPeers {
                HStack(spacing: 8) {
                    Text("Link peers: \(s.peers)").foregroundStyle(s.peers > 0 ? Stage.ok : Stage.warn)
                    if let o = s.offsetMs { Text(String(format: "kick %+.0f ms", o)).foregroundStyle(Stage.dim) }
                }.font(.system(size: 12, weight: .semibold))
            }
            // Locking / coasting are info and must be visible too; only the plain locked line is implied by the BPM.
            if s.clock.severity > .ok {
                Text(s.clock.text).font(.system(size: 13, weight: .bold)).foregroundStyle(Stage.color(s.clock.severity))
            }
            if let r = s.rkbx {
                Text(r.text).font(.system(size: 12, weight: .bold)).foregroundStyle(Stage.color(r.severity)).lineLimit(2)
            }
            if let d = s.rkbxDetail {
                Text(d).font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(Stage.dim)
            }
        }
    }
}

struct AudioStatusView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meters: Meters
    var body: some View {
        let s = model.status
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("AUDIO").font(.system(size: 11, weight: .heavy)).foregroundStyle(Stage.dim)
                LevelMeter(level: meters.level).frame(width: 140)
            }
            let line = s.audioHealth.line(model.rig)
            Text(line.text).font(.system(size: 13, weight: .bold)).foregroundStyle(Stage.color(line.severity)).lineLimit(2)
            if let f = s.fallback { Text(f.text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Stage.color(f.severity)) }
            Text(s.kickDrop).font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(Stage.dim)
                .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            if s.audioHealth.needsPermissionButton && !model.showMode {
                Button("Open System Settings") { model.checklistAction(.openAudioRecordingSettings) }
            }
        }
    }
}

struct RenderStatusView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let s = model.status
        VStack(alignment: .leading, spacing: 3) {
            Text(s.render.text).font(.system(size: 13, weight: .bold)).foregroundStyle(Stage.color(s.render.severity))
            Text(s.renderDetail).font(.system(size: 11, weight: .semibold)).foregroundStyle(Stage.dim)
            if let px = s.outputPixels {
                Text(px.text).font(.system(size: 11, weight: .bold)).foregroundStyle(Stage.color(px.severity)).lineLimit(2)
            }
            if let l = s.limiter {
                Text(l.text).font(.system(size: 12, weight: .bold)).foregroundStyle(Stage.color(l.severity))
            }
            if let p = s.scaleChangePending {
                Text(p.text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Stage.color(p.severity))
            }
            HStack(spacing: 8) {
                Text(s.thermal.text).foregroundStyle(Stage.color(s.thermal.severity))
                if let p = s.power { Text(p ? "AC power" : "ON BATTERY").foregroundStyle(p ? Stage.ok : Stage.fail) }
            }.font(.system(size: 11, weight: .bold))
        }
    }
}

/// OUTPUT STALLED / BLACKOUT badges.
struct StatusAlertsView: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let s = model.status
        if s.stall {
            Text("OUTPUT STALLED").font(.system(size: 18, weight: .heavy)).foregroundStyle(.black)
                .padding(8).background(Stage.fail, in: RoundedRectangle(cornerRadius: 6))
        }
        if model.live.master.blackout {
            Text("BLACKOUT").font(.system(size: 18, weight: .heavy)).foregroundStyle(.white)
                .padding(8).background(Color.black, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white, lineWidth: 2))
        }
    }
}

struct MessageLine: View {
    @ObservedObject var model: AppModel
    var body: some View {
        HStack {
            if let m = model.messages.last {
                Circle().fill(Stage.color(m.severity)).frame(width: 10, height: 10)
                Text(m.text).font(.system(size: 13, weight: .semibold)).foregroundStyle(Stage.text).lineLimit(1)
            } else {
                Text("Ready").font(.system(size: 13)).foregroundStyle(Stage.dim)
            }
            Spacer()
            Text(model.lastMIDI).font(.system(size: 11, design: .monospaced)).foregroundStyle(Stage.dim)
        }
        .padding(.horizontal, 10).frame(height: 26)
        .background(Stage.bg2, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Stage.borderSubtle, lineWidth: 1))
    }
}

// MARK: - Perform

struct PreviewPanel: View {
    @ObservedObject var model: AppModel
    @ObservedObject var meters: Meters
    var body: some View {
        Panel(title: "Output preview") {
            ZStack {
                PreviewView(tick: meters.previewTick) { model.acquirePreview() }
                if let failure = model.engineFailure {
                    VStack {
                        Text(model.live.scene).font(.system(size: 18, weight: .bold))
                        Text(failure).foregroundStyle(Stage.fail)
                    }
                } else if model.placement == .none || !model.engineReady {
                    VStack {
                        Text(model.live.scene).font(.system(size: 18, weight: .bold))
                        Text(model.engineReady ? "No output display: preview starts with the output" : "Starting engine…").foregroundStyle(Stage.dim)
                    }
                }
            }
            .aspectRatio(16 / 9, contentMode: .fit)
            .background(Color.black)
            .overlay(RoundedRectangle(cornerRadius: 2).stroke(model.live.master.blackout ? Color.white : Stage.border, lineWidth: 2))
        }
    }
}

struct MasterPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let m = model.live.master
        Panel(title: "Master") {
            HStack(spacing: 8) {
                BigButton(title: "BLACKOUT", subtitle: "B", active: m.blackout, activeColor: .white) { model.toggleBlackout() }
                BigButton(title: "FREEZE", subtitle: "F", active: m.freeze, activeColor: Stage.info) { model.toggleFreeze() }
                BigButton(title: "PANIC", subtitle: "⇧P", activeColor: Stage.fail) { model.panic() }
            }
            LabeledSlider(label: "Brightness", value: Double(m.brightness)) { model.setBrightness(Float($0)) }
            LabeledSlider(label: "Intensity", value: Double(m.intensity)) { model.setIntensity(Float($0)) }
            LabeledSlider(label: "Speed", value: Double(m.speed)) { model.setSpeed(Float($0)) }
            HStack(spacing: 8) {
                BigButton(title: "TAP", subtitle: "Space / T", activeColor: Stage.ok, minHeight: 60) { model.tap() }
                HStack(spacing: 6) {
                    BigButton(title: "◀ −10 ms", minHeight: 60) { model.nudge(ms: -10) }
                    BigButton(title: "+10 ms ▶", minHeight: 60) { model.nudge(ms: 10) }
                }
            }
            Toggle(isOn: Binding(get: { m.strobeAllowed }, set: { model.setStrobeAllowed($0) })) {
                Text("Strobe allowed (venue announced strobe)").font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(m.strobeAllowed ? Stage.fail : Stage.text)
            }
            .disabled(model.showMode && !m.strobeAllowed)   // Show Mode: can turn it OFF, never on
        }
    }
}

struct ScenePanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Panel(title: "Scene") {
            HStack { AutoBadge(manual: !model.isAuto(.scene)); Spacer(); Text("N / → next").font(.caption).foregroundStyle(Stage.dim) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 8)], spacing: 8) {
                ForEach(model.catalog.scenes, id: \.name) { s in
                    BigButton(title: s.name, subtitle: s.isIdle ? "silence" : String(format: "energy %.0f", s.energy * 100),
                              active: model.live.scene == s.name, enabled: !model.showMode, minHeight: 58) { model.selectScene(s.name) }
                }
            }
        }
    }
}

struct PalettePanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Panel(title: "Palette") {
            HStack { AutoBadge(manual: !model.isAuto(.palette)); Spacer() }
            HStack(spacing: 8) {
                ForEach(model.catalog.palettes, id: \.index) { p in
                    BigButton(title: p.name, active: model.live.palette == p.index, activeColor: Stage.accent2,
                              enabled: !model.showMode, minHeight: 44) { model.setPalette(p.index) }
                }
            }
        }
    }
}

struct EffectsPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Panel(title: "Post-FX") {
            HStack { AutoBadge(manual: !model.isAuto(.effects)); Spacer() }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 8)], spacing: 8) {
                ForEach(model.catalog.effects, id: \.name) { e in
                    BigButton(title: e.name, active: model.live.effects.contains(e.name), activeColor: Stage.accent,
                              enabled: !model.showMode, minHeight: 44) { model.toggleEffect(e.name) }
                }
            }
        }
    }
}

struct AutoPilotPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let a = model.autoSettings
        Panel(title: "Auto-pilot") {
            if let n = model.autoPilotNote {
                Text(n.text).font(.system(size: 13, weight: .bold)).foregroundStyle(Stage.color(n.severity))
            }
            HStack(spacing: 8) {
                BigButton(title: a.enabled ? "AUTO-PILOT ON" : "AUTO-PILOT OFF", subtitle: "A", active: a.enabled,
                          activeColor: Stage.auto, enabled: !model.showMode) { model.setAutoPilot(!a.enabled) }
                BigButton(title: "RESUME AUTO", subtitle: "⇧R", activeColor: Stage.auto) { model.resumeAuto() }
            }
            LabeledSlider(label: "Energy", value: a.energy, enabled: !model.showMode, tint: Stage.accent2) { model.setEnergy($0) }
            LabeledSlider(label: "Chaos", value: a.chaos, enabled: !model.showMode, tint: Stage.fail) { model.setChaos($0) }
            HStack {
                Text("Manual returns to auto after").font(.system(size: 12)).foregroundStyle(Stage.dim)
                Picker("", selection: Binding(get: { a.overrideTimeoutBars }, set: { model.setOverrideTimeout(bars: $0) })) {
                    Text("8 bars").tag(8); Text("16 bars").tag(16); Text("32 bars").tag(32); Text("64 bars").tag(64); Text("never").tag(0)
                }
                .frame(width: 110).disabled(model.showMode)
            }
            AutoPoolPanel(model: model)
            ForEach(model.aspects) { s in
                HStack {
                    AutoBadge(manual: s.manual)
                    Text(s.name).font(.system(size: 13, weight: .semibold))
                    Spacer()
                    if let b = s.barsLeft { Text(String(format: "%.0f bars", b)).font(.caption).foregroundStyle(Stage.dim) }
                    if s.manual { Button("Resume") { model.resume(s.aspect) } }
                }
            }
        }
    }
}

struct ParamsPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let scene = model.live.scene
        Panel(title: "\(scene) parameters") {
            if let info = model.catalog.scene(scene) {
                ForEach(info.params.filter { $0.name != "palette" }, id: \.name) { p in
                    let manual = !model.isAuto(.sceneParam(scene: scene, param: p.name))
                    LabeledSlider(label: p.name, value: Double(model.sceneParamValue(p.name)), enabled: !model.showMode,
                                  badge: manual ? ("M", Stage.manual) : nil) { model.setSceneParam(p.name, Float($0)) }
                }
            }
        }
    }
}

/// Face rotation modes (user request 2026-11-29): upright, a small random tilt (±15°), or any angle (0–360°).
enum FaceRotationMode: CaseIterable, Hashable {
    case off, tilt15, full
    var title: String {
        switch self {
        case .off: "Off"
        case .tilt15: "±15°"
        case .full: "0–360°"
        }
    }
    /// Normalised `rotation` parameter (angle = ±value × 180°).
    var value: Float {
        switch self {
        case .off: 0
        case .tilt15: 15.0 / 180.0
        case .full: 1
        }
    }
    /// Nearest mode for a stored value (anything up to half way counts as the tilt).
    init(value v: Float) {
        self = v < 0.001 ? .off : (v < 0.5 ? .tilt15 : .full)
    }
}

/// Face on Kick: photo opacity (the effect's `opacity`, independent of master Intensity), size and rotation mode, live. Locked in Show Mode like the other parameters.
/// Bouncing Face: speed (0.03–0.6 screen heights per second) and logo mode. Opacity and Size come
/// from the Face on Kick panel.
struct BouncingFacePanel: View {
    @ObservedObject var model: AppModel
    static let effect = "Bouncing Face"
    var body: some View {
        if model.catalog.effect(Self.effect) != nil {
            Panel(title: "Bouncing Face") {
                LabeledSlider(label: "Speed", value: Double(model.effectParamValue(Self.effect, "speed")),
                              enabled: !model.showMode) { model.setEffectParam(Self.effect, "speed", Float($0)) }
                // Logo mode: the COUNTERMATT logo (white) instead of the faces; same speed range as the faces.
                Toggle("Use my logo (white)", isOn: Binding(
                    get: { model.effectParamValue(Self.effect, "logo") > 0.5 },
                    set: { on in MainActor.assumeIsolated { model.setEffectParam(Self.effect, "logo", on ? 1 : 0) } }))
                    .disabled(model.showMode)
                Text("Opacity and Size: Face on Kick panel.").font(.system(size: 11)).foregroundStyle(Stage.dim)
                if !model.live.effects.contains(Self.effect) {
                    Text("Effect is off (turn on \"Bouncing Face\" in Effects).").font(.system(size: 11)).foregroundStyle(Stage.dim)
                }
            }
        }
    }
}

struct FaceOnKickPanel: View {
    @ObservedObject var model: AppModel
    static let effect = "Face on Kick"
    var body: some View {
        if model.catalog.effect(Self.effect) != nil {
            Panel(title: "Face on Kick") {
                Text("Opacity and Size also apply to Bouncing Face.").font(.system(size: 11)).foregroundStyle(Stage.dim)
                LabeledSlider(label: "Opacity", value: Double(model.effectParamValue(Self.effect, "opacity")),
                              enabled: !model.showMode) { model.setEffectParam(Self.effect, "opacity", Float($0)) }
                // Size: the face box from 4 % to 20 % of the screen (capped for flash safety).
                LabeledSlider(label: "Size", value: Double(model.effectParamValue(Self.effect, "size")),
                              enabled: !model.showMode) { model.setEffectParam(Self.effect, "size", Float($0)) }
                // Random rotation: the effect's `rotation` (angle ±rotation × 180°): Off = 0, ±15° = 15/180, 0–360° = 1.
                Picker("Rotation", selection: Binding(
                    get: { FaceRotationMode(value: model.effectParamValue(Self.effect, "rotation")) },
                    set: { m in MainActor.assumeIsolated { model.setEffectParam(Self.effect, "rotation", m.value) } })) {
                    ForEach(FaceRotationMode.allCases, id: \.self) { m in Text(m.title).tag(m) }
                }
                .pickerStyle(.segmented)
                .disabled(model.showMode)
                if !model.live.effects.contains(Self.effect) {
                    Text("Effect is off (turn on \"Face on Kick\" in Effects).").font(.system(size: 11)).foregroundStyle(Stage.dim)
                }
            }
        }
    }
}

/// Presets: save the current look under a name, recall it any time (also in Show Mode), update / delete it.
/// Stored in the show file, so they survive quitting and rebooting.
struct PresetsPanel: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Panel(title: "Presets") {
            HStack {
                TextField("Name (optional)", text: $model.presetNameDraft)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                Button("Save current look", action: save)
            }
            .disabled(model.showMode)
            if model.presets.isEmpty {
                Text("No presets yet: set up a look, then save it here.").font(.system(size: 12)).foregroundStyle(Stage.dim)
            }
            ForEach(Array(model.presets.enumerated()), id: \.element.id) { i, p in
                HStack(spacing: 6) {
                    // Slot number = hotkey ⌃⌥⌘<n> / MIDI "Preset <n>" (slots 1–8).
                    Text(i < 8 ? "\(i + 1)" : "·").font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(i < 8 ? Stage.accent : Stage.muted).frame(width: 14)
                    if model.presetRenaming == p.id {
                        TextField("Name", text: $model.presetRenameDraft)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { finishRename(p.id) }
                        Button("OK") { finishRename(p.id) }
                        Button("Cancel") { model.presetRenaming = nil }
                    } else {
                        Button { model.recallPreset(p.id) } label: {
                            Text(p.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .help("Recall: \(p.scene), \(p.effects.count) effect(s)")
                        Text(p.scene).font(.system(size: 11)).foregroundStyle(Stage.dim).lineLimit(1)
                        Button("▲") { model.movePreset(p.id, by: -1) }.disabled(model.showMode || i == 0)
                            .help("Move up (changes its slot number)")
                        Button("▼") { model.movePreset(p.id, by: 1) }.disabled(model.showMode || i == model.presets.count - 1)
                        Button("Rename") { model.presetRenameDraft = p.name; model.presetRenaming = p.id }
                            .disabled(model.showMode)
                        Button("Update") { model.updatePreset(p.id) }
                            .disabled(model.showMode)
                            .help("Overwrite with the current look")
                        Button("Delete") { model.presetPendingDelete = p.id }
                            .disabled(model.showMode)
                    }
                }
            }
            if !model.presets.isEmpty {
                Text("Slots 1–8: hotkeys ⌃⌥⌘1…8 (also while rekordbox is in front) and MIDI-learn targets \"Preset 1…8\".")
                    .font(.system(size: 11)).foregroundStyle(Stage.dim)
            }
        }
        .confirmationDialog("Delete preset “\(pendingName)”?",
                            isPresented: Binding(get: { model.presetPendingDelete != nil },
                                                 set: { if !$0 { model.presetPendingDelete = nil } })) {
            Button("Delete", role: .destructive) {
                if let id = model.presetPendingDelete { model.deletePreset(id) }
                model.presetPendingDelete = nil
            }
        }
    }

    private var pendingName: String {
        model.presets.first { $0.id == model.presetPendingDelete }?.name ?? ""
    }

    private func save() {
        if model.savePreset(named: model.presetNameDraft) { model.presetNameDraft = "" }
    }

    private func finishRename(_ id: UUID) {
        model.renamePreset(id, to: model.presetRenameDraft)
        model.presetRenaming = nil
    }
}

/// What auto-pilot may use (user request 2026-11-30): a checkbox per scene, effect and palette. Unticked = auto-pilot
/// never picks it (and drops an unticked effect at its next FX change); you can still pick it by hand.
struct AutoPoolPanel: View {
    @ObservedObject var model: AppModel
    var body: some View {
        let a = model.autoSettings
        DisclosureGroup("Auto-pilot may use…") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Scenes").font(.system(size: 12, weight: .bold))
                ForEach(model.catalog.playableScenes, id: \.name) { sc in
                    Toggle(sc.name, isOn: Binding(get: { !a.excludedScenes.contains(sc.name) },
                                                  set: { on in MainActor.assumeIsolated { model.setAutoAllowed(scene: sc.name, on) } }))
                }
                Text("FX").font(.system(size: 12, weight: .bold)).padding(.top, 4)
                ForEach(model.catalog.effects, id: \.name) { fx in
                    Toggle(fx.name, isOn: Binding(get: { !a.excludedEffects.contains(fx.name) },
                                                  set: { on in MainActor.assumeIsolated { model.setAutoAllowed(effect: fx.name, on) } }))
                }
                Text("Palettes").font(.system(size: 12, weight: .bold)).padding(.top, 4)
                ForEach(model.catalog.palettes, id: \.index) { p in
                    Toggle(p.name, isOn: Binding(get: { !a.excludedPalettes.contains(p.index) },
                                                 set: { on in MainActor.assumeIsolated { model.setAutoAllowed(palette: p.index, on) } }))
                }
                Text("Unticked: auto-pilot never picks it; you can still choose it by hand.")
                    .font(.system(size: 11)).foregroundStyle(Stage.dim)
            }
            .disabled(model.showMode)
        }
        .font(.system(size: 13, weight: .semibold))
    }
}
