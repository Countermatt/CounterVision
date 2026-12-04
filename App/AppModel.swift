// App wiring + operator intents (main actor). Owns:
//   AudioAdapter (one AudioEngine, FLX4 tap profile) · EngineHost (ONE LinkSession + ONE ClockArbiter +
//   ONE RenderEngine for the app's lifetime) · OutputController (window + DisplayRenderer) · MIDIInput ·
//   AutoPilot · ShowStore.
//
// Every control (UI, keyboard, MIDI, auto-pilot, panic) changes `live` and goes through `commit`, the one
// apply step; operator touches mark the matching auto-pilot aspect manual. The UI never talks to the render
// thread except through lock-free engine controls (EngineHost.apply) and the arbiter's @MainActor queue.
//
// Ticks: a main-queue DispatchSourceTimer at 30 Hz (keeps running while a slider is dragged, unlike a
// default-mode Timer): clock/meters + auto-pilot; every 8th tick (~4 Hz) status, checklist, auto-save.
import AppKit
import VisAudio
import Combine
import VisCore
import VisEngine

/// 30 Hz values, separate so they don't invalidate the whole operator view.
@MainActor
final class Meters: ObservableObject {
    @Published var bpm = 0.0
    @Published var beat = 0.0
    @Published var quantum = 4.0
    @Published var level = 0.0
    @Published var kick = 0.0
    @Published var clockStale = true
    /// Bumped at 30 Hz while an output is placed; the preview view acquires the surface itself.
    @Published var previewTick: UInt64 = 0
}

struct StatusSnapshot: Equatable {
    var clock = StatusLine(severity: .warn, text: "Starting…")
    var clockSource = "—"
    var peers = 0
    /// Link peer count is meaningful only where Link drives the clock (Ableton profile).
    var showLinkPeers = false
    var offsetMs: Double?
    var audioHealth = AudioHealth.starting
    var fallback: StatusLine?
    /// Kick pitch-drop diagnostics (status rate, ~4 Hz).
    var kickDrop = ""
    /// rkbx_link problem line (port in use / disagreement; never for absence) and diagnostics while receiving.
    var rkbx: StatusLine?
    var rkbxDetail: String?
    var render = StatusLine(severity: .warn, text: "Output not running")
    /// Output not pixel-exact (scaled display mode / drawable mismatch): flash limiter accuracy.
    var outputPixels: StatusLine?
    /// Flash limiter recovery (dimming ≤ 1.1 s) and a held resolution change, debounced (`ReleaseDebouncer`).
    var limiter: StatusLine?
    var scaleChangePending: StatusLine?
    var thermal = StatusLine(severity: .ok, text: "Thermal OK")
    var stall = false
    var gpuP99: Float = 0
    /// Rendered size / flash area / output name (`StatusLogic.renderDetail`).
    var renderDetail = "Render — · No output"
    var outputName = "No output"
    var power: Bool?
}

struct AspectStatus: Identifiable, Equatable {
    var id: String { name }
    var name: String
    var manual: Bool
    var barsLeft: Double?
    var aspect: Aspect
}

@MainActor
final class AppModel: ObservableObject {
    let catalog: Catalog
    let meters = Meters()
    private let store: ShowStore
    /// Rig profile: the single source of truth (EngineBuild/EngineHost map it to `RigProfile`). rekordbox for now;
    /// the selector UI is parked with the Ableton work. Change only through `setRig(_:)`.
    @Published private(set) var rig: RigKind = .rekordbox
    /// Debounced `ClockState.locked` for the status line and checklist (raw flag flickers during tempo ramps).
    private var lockDebounce = LockDebouncer()
    /// Debounced "locking: …" reason and the latest raw entry diagnostics (main-thread tick only).
    private var reasonDebounce = HoldDebouncer<LockingReason?>(nil)
    private var lastEntryRaw = ClockEntryRaw()
    private var tempoOnlyDebounce = HoldDebouncer<Bool>(false)
    /// rkbx_link display state (debounced; main-thread tick only).
    private var rkbxDisplay = RkbxDisplay()
    /// Engine flags shown at once and held ~1 s after they drop (status tick only).
    private var limiterDebounce = ReleaseDebouncer()
    private var scalePendingDebounce = ReleaseDebouncer()

    // Intent state
    @Published private(set) var live: LiveState
    @Published private(set) var autoSettings: AutoPilotSettings
    @Published private(set) var showMode = false
    @Published private(set) var output = OutputSettings()
    @Published private(set) var audioSettings = AudioSettings()
    @Published private(set) var bindings: [MIDIBinding] = []
    @Published var learnTarget: MappingTarget? { didSet { mapper.learnTarget = learnTarget; updateMIDIFilter() } }
    @Published var focusConfirmed = false
    /// Display checks the operator confirmed (TV just scan, keystone, HDR); per launch, per output display.
    @Published private(set) var manualChecks = ManualChecks()

    // Status
    @Published private(set) var status = StatusSnapshot()
    @Published private(set) var checklist: [ChecklistItem] = []
    /// Operator window tab (view state lives here: no SwiftUI @State macros with Command Line Tools).
    @Published var tab: OperatorTab = .perform
    @Published private(set) var aspects: [AspectStatus] = []
    @Published private(set) var messages: [StatusLine] = []
    @Published private(set) var displays: [DisplayInfo] = []
    @Published private(set) var placement: OutputPlacement = .none
    @Published private(set) var backupDevices: [BackupInputDevice] = []
    @Published private(set) var engineReady = false
    /// Set when the render engine or the output could not be created at launch (no retry: relaunch). Review U6.
    @Published private(set) var engineFailure: String?
    @Published private(set) var lastMIDI: String = ""
    private var lastMIDIText = ""
    @Published private(set) var decks: [DeckRef] = []
    /// Face on Kick photo folder (path) and what the effect actually loaded.
    @Published private(set) var facePhotoFolder: String?
    /// Saved looks (persisted in the show file).
    @Published private(set) var presets: [VisualPreset] = []
    /// Presets panel UI state (no @State: the CLT toolchain has no SwiftUI macros).
    @Published var presetNameDraft = ""
    @Published var presetPendingDelete: UUID?
    @Published var presetRenaming: UUID?
    @Published var presetRenameDraft = ""
    @Published private(set) var facePhotoStatus: FacePhotoStatus?
    @Published private(set) var deckStatus: [String: DeckStatus] = [:]
    @Published private(set) var slideMisses: UInt64 = 0
    @Published private(set) var hotKeys = HotKeySettings.defaults
    /// Hotkeys that could not be registered (combo taken by another app) or conflict with each other.
    @Published private(set) var hotKeyProblems: Set<HotKeyAction> = []
    @Published private(set) var autoPilotNote: StatusLine?

    private var autopilot: AutoPilot
    private var mapper = MIDIMapper()
    private var audio: AudioAdapter?
    private var host: EngineHost?
    private var outputCtl: OutputController?
    private let midi = MIDIInput()
    private let globalKeys = GlobalHotKeys()
    private let idleClock = IdleClockDriver()
    /// The idle clock should run (no renderer driving the arbiter). Main actor.
    private var idleWanted = false
    /// Bumped by every idle start / release: cancels older start retries.
    private var idleRequest: UInt64 = 0
    private var shuttingDown = false
    // System facts, refreshed at ~1 Hz (NSWorkspace / IOKit are not free).
    private var probeRekordbox = false
    private var probeAC: Bool?
    private var probeThermal: ProcessInfo.ThermalState = .nominal
    private var probeMirroring: Bool?
    private let activity = ActivityHolder()
    private var timer: DispatchSourceTimer?
    private var keyMonitor: Any?
    private var tickCount = 0
    private var pendingTransition: SceneTransition?
    private var lastSaved: ShowFile?
    private var maxTapLevel: Float = -120
    private var lastAudioPath: AudioPath = .none
    private var captureHealthy = false
    private var firstRun = false
    private var checklistAutoShown = false
    private var startHost: UInt64 = HostTime.now()
    private var lastClock = ClockSample()
    private var buildTap: RenderAudioTap?

    init(store: ShowStore = ShowStore(url: ShowStore.defaultURL), catalog: Catalog = .fromFXContent()) {
        self.store = store
        self.catalog = catalog
        live = LiveState(scene: catalog.defaultScene)
        autoSettings = AutoPilotSettings()
        autopilot = AutoPilot(catalog: catalog, seed: UInt64(truncatingIfNeeded: Int(HostTime.now() & 0xFFFF_FFFF)))
    }

    // MARK: - Startup / shutdown

    func start() {
        startHost = HostTime.now()
        let (file, outcome) = store.load()
        restore(file)
        switch outcome {
        case .fresh: firstRun = true
        case .loaded: break
        case .migrated(let v): post(.info, "Show file upgraded from version \(v)")
        case .corrupt(let b): post(.warn, "Show file unreadable — defaults loaded" + (b.map { " (backup: \(($0 as NSString).lastPathComponent))" } ?? ""))
        case .newerVersion(let v, let b?):
            post(.warn, "Show file is from a newer version (\(v)) — defaults loaded; that file was copied to \((b as NSString).lastPathComponent)")
        case .newerVersion(let v, nil):
            post(.fail, "Show file is from a newer version (\(v)) and could not be copied — defaults loaded, auto-save OFF (nothing will be saved)")
        }

        if live.master.brightness < 0.05 {
            post(.warn, String(format: "Master brightness is at %.0f %% — the output will look black", live.master.brightness * 100))
        }
        let audio = AudioAdapter(settings: audioSettings, rig: rig)
        self.audio = audio
        audio.start()
        let renderTap = audio.renderTap
        let rig = self.rig
        buildTap = renderTap

        Task.detached(priority: .userInitiated) {
            let result = Result { try EngineBuild.build(audio: renderTap, rig: rig) }
            await MainActor.run { [weak self] in self?.engineBuilt(result) }
        }

        midi.onMessages = { [weak self] ms in for m in ms { self?.handleMIDI(m) } }
        updateMIDIFilter()
        midi.start()
        if let e = midi.lastError { post(.warn, e) }
        installKeyMonitor()
        globalKeys.onAction = { [weak self] a, t in self?.perform(a.shortcut, eventTime: t) }
        registerHotKeys()
        startTimer()
        refreshBackupDevices()
    }

    private func engineBuilt(_ r: Result<EngineCore, Error>) {
        switch r {
        case .failure(let e):
            post(.fail, "Render engine failed to start: \(e)")
            engineFailure = "Render engine failed to start — quit and relaunch"
        case .success(let core):
            let host = EngineHost(core: core, catalog: catalog)
            host.onError = { [weak self] in self?.post(.fail, $0) }
            host.onSceneReady = { [weak self] _ in self?.syncAutopilot(); self?.commit() }
            host.onDeckStatus = { [weak self] path, st in self?.deckStatus[path] = st; self?.syncAutopilot() }
            host.onFacePhotos = { [weak self] n, skipped in self?.facePhotoStatus = FacePhotoStatus(loading: false, count: n, skipped: skipped) }
            if let e = core.mediaError { post(.warn, e) }
            for d in decks { host.loadDeck(d) }
            self.host = host
            if core.rig != rig, !host.setRig(rig) { post(.warn, "Clock command queue full — rig profile not applied") }
            if let t = buildTap { host.setInitialTap(t) }
            host.onAudioRewired = { [weak self] in self?.restartIdleClockIfRunning() }
            if let tap = audio?.renderTap, tap !== buildTap { host.rewireAudio(tap) }  // backup input changed meanwhile
            if facePhotoFolder != nil { facePhotoStatus = FacePhotoStatus(loading: true) }
            host.prepareAll(first: live.scene, effectsEnabled: live.effects,
                            facePhotoFolder: facePhotoFolder.map { URL(fileURLWithPath: $0) })
            pendingTransition = .immediateCut
            commit()
            do {
                let o = try OutputController(engine: core.engine)
                o.preferredUUID = output.displayUUID
                o.builtinTestWindow = output.builtinTestWindow
                o.onPlacementChange = { [weak self] p in self?.placementChanged(p) }
                o.onPixelIssueChange = { [weak self] old, new in
                    guard let self, let o = self.outputCtl else { return }
                    var audience = false
                    if case .fullscreen = o.placement { audience = true }
                    if let l = OutputPixels.message(old: old, new: new, audience: audience) { self.post(l.severity, l.text) }
                }
                o.prepareRendererStart = { [weak self] first in self?.releaseIdleClock(wait: first) ?? true }
                o.didStopRenderer = { [weak self] in self?.startIdleClock() }
                o.onStatus = { [weak self] l in self?.post(l.severity, l.text) }
                outputCtl = o
                o.reevaluate()
                placementChanged(o.placement)
                if o.placement == .none { startIdleClock() }
            } catch {
                post(.fail, "Output failed: \(error)")
                engineFailure = "Output failed — quit and relaunch"
                // No render thread exists (the controller threw before any start): the idle clock is the only
                // consumer, so tap, nudge and the checklist keep working until the relaunch.
                startIdleClock()
            }
            engineReady = true
        }
    }

    func shutdown() {
        shuttingDown = true
        store.saveNow(makeShowFile())
        timer?.cancel()
        globalKeys.unregisterAll()
        outputCtl?.stop()
        _ = releaseIdleClock(wait: true)
        audio?.stop()
        host?.stopRkbx()
        activity.set(.none)
    }

    private func restore(_ f: ShowFile) {
        live = f.liveState(catalog: catalog)
        autoSettings = f.autoPilot
        autopilot.settings = f.autoPilot
        autopilot.observe(scene: live.scene, palette: live.palette, effects: live.effects)
        output = f.output
        audioSettings = f.audio
        rig = f.rig
        decks = f.decks
        facePhotoFolder = f.facePhotoFolder
        presets = f.presets
        hotKeys = f.hotKeys
        mapper = MIDIMapper(bindings: f.midiBindings)
        bindings = f.midiBindings
        // Review U2: a pad on master brightness (older show file) would black out on release. Ignored, reported once.
        for b in mapper.inactiveBindings {
            post(.warn, "MIDI \(b.controlLabel) → \(b.target.title) ignored: use a knob/fader for brightness (remove it in Setup › MIDI mapping)")
        }
        focusConfirmed = false   // Do Not Disturb reminder comes back at every launch (every gig)
        setShowMode(f.showMode, force: true)
        lastSaved = f
    }

    func makeShowFile() -> ShowFile {
        var f = ShowFile()
        f.capture(live)
        f.output = output
        f.audio = audioSettings
        f.autoPilot = autoSettings
        f.midiBindings = mapper.bindings
        f.rig = rig
        f.decks = decks
        f.facePhotoFolder = facePhotoFolder
        f.presets = presets
        f.hotKeys = hotKeys
        f.showMode = showMode
        return f
    }

    // MARK: - The one apply step

    private func commit(transition: SceneTransition? = nil) {
        if let t = transition { pendingTransition = t }
        guard let host else { return }
        if host.apply(live, transition: pendingTransition ?? .cutOnBeat, beat: lastClock.state.beat,
                      quantum: lastClock.state.quantum, time: HostTime.seconds(HostTime.now())) {
            pendingTransition = nil
        }
    }

    // MARK: - Idle clock (no output placed): never at the same time as the renderer

    // Review S3/E3: the idle clock starts only after a CLEAN renderer stop (OutputController / RendererHandover),
    // and never while an older idle thread is still exiting (IdleClockDriver.start refuses → retried here).

    /// Starts the idle clock (renderer confirmed stopped, or none placed). Retries while an older idle thread
    /// is still exiting; a newer `releaseIdleClock` cancels the retries.
    private func startIdleClock() {
        idleWanted = true
        idleRequest &+= 1
        tryStartIdleClock(request: idleRequest, attempt: 1)
    }

    private func tryStartIdleClock(request: UInt64, attempt: Int) {
        guard idleWanted, request == idleRequest, !shuttingDown, let step = host?.idleClockStep() else { return }
        if idleClock.start(step: step) {
            if attempt > Self.idleStartFailAfter { post(.info, "Idle clock running again") }
            return
        }
        if attempt == Self.idleStartFailAfter { post(.fail, "Previous idle clock thread did not exit — clock coasting (retrying)") }
        let delay = attempt < Self.idleStartFailAfter ? 0.1 : 1.0
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            MainActor.assumeIsolated { self?.tryStartIdleClock(request: request, attempt: attempt + 1) }
        }
    }
    private static let idleStartFailAfter = 20

    /// Stops the idle clock before the renderer starts. True only once its thread has exited (no more arbiter
    /// calls from it). `wait`: first attempt may block ≤ 0.5 s (as before); retries are non-blocking polls.
    private func releaseIdleClock(wait: Bool) -> Bool {
        idleWanted = false
        idleRequest &+= 1
        return idleClock.stop(timeout: wait ? 0.5 : 0)
    }

    private func restartIdleClockIfRunning() {
        guard idleClock.isRunning else { return }
        _ = idleClock.stop()   // ≤ 0.5 s; if it did not exit, startIdleClock() retries until it has
        startIdleClock()
    }

    /// Rig profile switch (soundcheck action; locked in Show Mode). Hook for the parked Ableton selector: the
    /// clock switch (settings + Link enable) runs off the frame path in `EngineHost.setRig`. Input re-setup
    /// (audio capture target, MIDI clock, OSC) for Ableton is still to do with that work.
    func setRig(_ r: RigKind) {
        guard !showMode, r != rig else { return }
        if let h = host, !h.setRig(r) { post(.warn, "Clock command queue full — rig profile not changed"); return }
        let captureChanges = r.capturesSystemApps != rig.capturesSystemApps
        rig = r
        if captureChanges, let audio {
            // Listening ↔ rekordbox: re-target the capture (browsers / Spotify on the default output ↔ rekordbox on the
            // FLX4); the clock keeps running on its own meanwhile (phase-continuous handover, like a backup-input change).
            post(.info, "Switching audio to \(r.title)…")
            audio.reconfigure(audioSettings, rig: r) { [weak self] tap, clean in
                guard let self else { return }
                self.host?.rewireAudio(tap)
                self.post(clean ? .info : .warn, clean ? "Audio: \(r.title)" : "Old audio capture did not confirm its stop within 3 s; started the new one anyway")
            }
        }
        lockDebounce = LockDebouncer()
        reasonDebounce = HoldDebouncer<LockingReason?>(nil)
        tempoOnlyDebounce = HoldDebouncer<Bool>(false)
        rkbxDisplay = RkbxDisplay()
    }

    private func clockCommand(_ ok: Bool) {
        if !ok { post(.warn, "Clock command queue full — command dropped") }
    }

    private var beatNow: (beat: Double, quantum: Double) { (lastClock.state.beat, lastClock.state.quantum) }

    private func touch(_ a: Aspect) {
        autopilot.touch(a, beat: beatNow.beat, quantum: beatNow.quantum)
        refreshAspects()
    }

    private func allowed(_ a: ControlAction) -> Bool {
        let ok = ShowModePolicy.isAllowed(a, showMode: showMode)
        if !ok { post(.info, "Locked in Show Mode") }
        return ok
    }

    // MARK: - Operator intents (UI / keyboard / MIDI)

    // MARK: - Presets (saved looks)

    /// Saves the current look as a new preset (empty name → "Preset N"). Returns false when the limit is reached.
    @discardableResult
    func savePreset(named name: String) -> Bool {
        guard allowed(.presetEdit) else { return false }
        guard presets.count < VisualPreset.maxCount else {
            post(.warn, "Preset limit reached (\(VisualPreset.maxCount)): delete one first"); return false
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        presets.append(VisualPreset(name: trimmed.isEmpty ? "Preset \(presets.count + 1)" : trimmed, from: live))
        return true
    }

    /// Recalls the preset in list slot `slot` (0-based) — hotkeys ⌃⌥⌘1…8 and MIDI "Preset 1…8".
    func recallPresetSlot(_ slot: Int) {
        guard slot >= 0, slot < presets.count else { post(.info, "No preset in slot \(slot + 1)"); return }
        recallPreset(presets[slot].id)
    }

    /// Moves a preset one place up / down (its slot = its hotkey / MIDI number).
    func movePreset(_ id: UUID, by delta: Int) {
        guard allowed(.presetEdit), let i = presets.firstIndex(where: { $0.id == id }) else { return }
        let j = min(max(i + delta, 0), presets.count - 1)
        guard j != i else { return }
        presets.swapAt(i, j)
    }

    /// Overwrites a preset with the current look (keeps its name and place).
    func updatePreset(_ id: UUID) {
        guard allowed(.presetEdit), let i = presets.firstIndex(where: { $0.id == id }) else { return }
        var p = VisualPreset(name: presets[i].name, from: live)
        p.id = id
        presets[i] = p
    }

    func renamePreset(_ id: UUID, to name: String) {
        guard allowed(.presetEdit), let i = presets.firstIndex(where: { $0.id == id }) else { return }
        presets[i].name = VisualPreset.clean(name)
    }

    func deletePreset(_ id: UUID) {
        guard allowed(.presetEdit) else { return }
        presets.removeAll { $0.id == id }
    }

    /// Applies a saved look (scene cut on the beat). Counts as a manual change: auto-pilot holds the scene, palette,
    /// effects and the preset's scene parameters for the override time, like touching them by hand.
    func recallPreset(_ id: UUID) {
        guard allowed(.presetRecall), let p = presets.first(where: { $0.id == id }) else { return }
        let next = p.applied(to: live, catalog: catalog, decks: decks)
        touch(.scene); touch(.palette); touch(.effects)
        for name in (next.sceneParams[next.scene] ?? [:]).keys { touch(.sceneParam(scene: next.scene, param: name)) }
        let sceneChanged = next.scene != live.scene
        live = next
        syncAutopilot()
        commit(transition: sceneChanged ? .cutOnBeat : nil)
        post(.info, "Preset “\(p.name)” recalled")
    }

    func selectScene(_ name: String) {
        guard allowed(.scene), catalog.scene(name) != nil else { return }
        touch(.scene)
        live.scene = name
        syncAutopilot()
        commit(transition: .cutOnBeat)
    }

    func nextScene() {
        guard allowed(.nextScene) else { return }
        touch(.scene)
        live.scene = autopilot.nextSceneName(after: live.scene)
        syncAutopilot()
        commit(transition: .cutOnBeat)
    }

    func setPalette(_ i: Int) {
        guard allowed(.palette) else { return }
        touch(.palette)
        live.palette = i
        syncAutopilot()
        commit()
    }

    func nextPalette() {
        let n = max(catalog.palettes.count, 1)
        setPalette((live.palette + 1) % n)
    }

    func toggleEffect(_ name: String) {
        guard allowed(.effects) else { return }
        touch(.effects)
        if live.effects.contains(name) { live.effects.remove(name) } else { live.effects.insert(name) }
        syncAutopilot()
        commit()
    }

    func setSceneParam(_ name: String, _ v: Float, fromMIDI: Bool = false) {
        guard fromMIDI || allowed(.sceneParam) else { return }
        touch(.sceneParam(scene: live.scene, param: name))
        if name == "palette" { live.palette = Int((v * Float(max(catalog.palettes.count - 1, 1))).rounded()); touch(.palette) }
        else { live.sceneParams[live.scene, default: [:]][name] = min(max(v, 0), 1) }
        syncAutopilot()
        commit()
    }

    func sceneParamValue(_ name: String) -> Float {
        name == "palette" ? catalog.paletteNormalized(live.palette) : live.sceneParam(live.scene, name, catalog: catalog)
    }

    func effectParamValue(_ effect: String, _ name: String) -> Float {
        live.effectParam(effect, name, catalog: catalog)
    }

    func setEffectParam(_ effect: String, _ name: String, _ v: Float) {
        guard allowed(.effectParam) else { return }
        live.effectParams[effect, default: [:]][name] = min(max(v, 0), 1)
        commit()
    }

    func setBrightness(_ v: Float) { guard allowed(.masterBrightness) else { return }; live.master.brightness = clamp01(v); commit() }
    func setIntensity(_ v: Float) { guard allowed(.masterIntensity) else { return }; live.master.intensity = clamp01(v); commit() }
    func setSpeed(_ v: Float) { guard allowed(.masterSpeed) else { return }; live.master.speed = clamp01(v); commit() }

    func toggleBlackout() { guard allowed(.blackout) else { return }; live.master.blackout.toggle(); commit() }
    func toggleFreeze() { guard allowed(.freeze) else { return }; live.master.freeze.toggle(); commit() }

    /// Turning strobe OFF is always possible (also in Show Mode); turning it on is locked there.
    func setStrobeAllowed(_ on: Bool) {
        guard !on || allowed(.strobeAllowed) else { return }
        live.master.strobeAllowed = on
        commit()
    }

    /// PANIC: blackout, freeze off, strobe off, all FX off, Idle scene (immediate),
    /// auto-pilot off (so nothing comes back on its own). Un-blackout to see the Idle scene.
    func panic() {
        guard allowed(.panic) else { return }
        live.master.blackout = true
        live.master.freeze = false
        live.master.strobeAllowed = false
        live.effects = []
        if catalog.scene(Catalog.idleSceneName) != nil { live.scene = Catalog.idleSceneName }
        autoSettings.enabled = false
        autopilot.settings = autoSettings
        syncAutopilot()
        commit(transition: .immediateCut)
        post(.warn, "PANIC: blackout, Idle scene, auto-pilot off")
    }

    func tap(host hostTime: UInt64 = HostTime.now()) {
        guard allowed(.tap) else { return }
        if let h = host { clockCommand(h.tap(at: hostTime)) }
    }

    func nudge(ms: Double) { guard allowed(.nudge) else { return }; if let h = host { clockCommand(h.nudge(ms: ms)) } }

    // Auto-pilot
    func setAutoPilot(_ on: Bool) {
        guard allowed(.autoPilotToggle) else { return }
        autoSettings.enabled = on
        autopilot.settings = autoSettings
        refreshAspects()
    }
    func setEnergy(_ v: Double) { guard allowed(.autoPilotDials) else { return }; autoSettings.energy = min(max(v, 0), 1); autopilot.settings = autoSettings }
    func setChaos(_ v: Double) { guard allowed(.autoPilotDials) else { return }; autoSettings.chaos = min(max(v, 0), 1); autopilot.settings = autoSettings }
    /// Allow / forbid auto-pilot to use a scene, an effect or a palette (manual picks are never limited).
    func setAutoAllowed(scene: String, _ on: Bool) {
        guard allowed(.autoPilotDials) else { return }
        if on { autoSettings.excludedScenes.remove(scene) } else { autoSettings.excludedScenes.insert(scene) }
        autopilot.settings = autoSettings
    }
    func setAutoAllowed(effect: String, _ on: Bool) {
        guard allowed(.autoPilotDials) else { return }
        if on { autoSettings.excludedEffects.remove(effect) } else { autoSettings.excludedEffects.insert(effect) }
        autopilot.settings = autoSettings
    }
    func setAutoAllowed(palette: Int, _ on: Bool) {
        guard allowed(.autoPilotDials) else { return }
        if on { autoSettings.excludedPalettes.remove(palette) } else { autoSettings.excludedPalettes.insert(palette) }
        autopilot.settings = autoSettings
    }
    func setOverrideTimeout(bars: Int) { guard allowed(.autoPilotDials) else { return }; autoSettings.overrideTimeoutBars = bars; autopilot.settings = autoSettings }
    func resumeAuto() {
        guard allowed(.resumeAuto) else { return }
        autopilot.overrides.resumeAll()
        if !autoSettings.enabled { autoSettings.enabled = true; autopilot.settings = autoSettings }
        refreshAspects()
    }
    func resume(_ a: Aspect) { guard allowed(.resumeAuto) else { return }; autopilot.overrides.resume(a); refreshAspects() }
    func isAuto(_ a: Aspect) -> Bool { autopilot.isAuto(a) }

    // Show Mode
    func toggleShowMode() { setShowMode(!showMode) }
    func setShowMode(_ on: Bool, force: Bool = false) {
        if !force { guard allowed(on ? .showModeEnter : .showModeExit) else { return } }
        showMode = on
        learnTarget = nil
        updateActivity()
    }

    // Output
    func chooseOutput(uuid: String?) {
        guard allowed(.outputDisplay) else { return }
        output.displayUUID = uuid
        output.displayName = displays.first { $0.uuid == uuid }?.name
        // Picking the MacBook screen = session-only test window; a connected external display still wins.
        if let d = displays.first(where: { $0.uuid == uuid }), d.isBuiltin { output.builtinTestWindow = true; output.displayUUID = nil; output.displayName = nil }
        applyOutputPrefs()
    }
    func setBuiltinTestWindow(_ on: Bool) {
        guard allowed(.outputDisplay) else { return }
        output.builtinTestWindow = on
        applyOutputPrefs()
    }
    private func applyOutputPrefs() {
        guard let o = outputCtl else { return }
        o.preferredUUID = output.displayUUID
        o.builtinTestWindow = output.builtinTestWindow
        o.reevaluate()
    }
    private func placementChanged(_ p: OutputPlacement) {
        placement = p
        if case .fullscreen(let d) = p { manualChecks.outputChanged(uuid: d.uuid) }
        displays = OutputController.displays()
        updateActivity()
        switch p {
        case .none: post(.warn, "No output display — connect HDMI")
        case .fullscreen(let d): post(.info, "Output on \(d.name)")
        case .testWindow: post(.info, "Output in test window")
        }
    }

    // Backup audio input (soundcheck action: rebuilds capture; the clock keeps running)
    func refreshBackupDevices() {
        Task.detached(priority: .utility) {
            let list = AudioAdapter.eligibleBackupInputs()
            await MainActor.run { [weak self] in self?.backupDevices = list }
        }
    }
    func setBackupInput(enabled: Bool, uid: String?) {
        guard allowed(.audioSettings) else { return }
        var s = audioSettings
        s.fallbackEnabled = enabled
        s.fallbackUID = uid
        s.fallbackName = backupDevices.first { $0.uid == uid }?.name
        audioSettings = s
        guard let audio else { return }
        post(.info, "Switching audio input…")
        audio.reconfigure(s) { [weak self] tap, clean in
            guard let self else { return }
            self.host?.rewireAudio(tap)
            self.post(clean ? .info : .warn, clean ? "Audio input switched" : "Old audio capture did not confirm its stop within 3 s; started the new one anyway")
        }
    }

    /// Detector behind the visual kick hits (Setup › Kick detection). Rebuilds the audio engine like a backup-input
    /// change (break-before-make; the clock coasts on its own meanwhile).
    func setKickHits(_ k: KickHitSource) {
        guard allowed(.audioSettings), k != audioSettings.kickHits else { return }
        var s = audioSettings
        s.kickHits = k
        audioSettings = s
        guard let audio else { return }
        post(.info, "Switching kick detection…")
        audio.reconfigure(s) { [weak self] tap, clean in
            guard let self else { return }
            self.host?.rewireAudio(tap)
            self.post(clean ? .info : .warn, clean ? "Kick detection: \(k.title)" : "Old audio capture did not confirm its stop within 3 s; started the new one anyway")
        }
    }

    // MIDI
    func armLearn(_ t: MappingTarget?) { guard allowed(.midiLearn) else { return }; learnTarget = t }
    func removeBinding(_ b: MIDIBinding) { guard allowed(.midiLearn) else { return }; mapper.remove(b); bindings = mapper.bindings; updateMIDIFilter() }

    private func updateMIDIFilter() {
        midi.setFilter(MIDIFilter(bindings: mapper.bindings, learnArmed: learnTarget != nil))
    }

    private func handleMIDI(_ m: MIDIMessage) {
        // Not published here: the readout refreshes at the 4 Hz status tick (no UI invalidation per message).
        lastMIDIText = "\(m.source) ch\(Int(m.channel) + 1) \(m.kind == .cc ? "CC" : "note") \(m.number) = \(m.value)"
        if showMode { mapper.learnTarget = nil }
        let outs = mapper.handle(m) { [self] t in currentValue(t) }
        for o in outs {
            switch o {
            case .learned(let b):
                learnTarget = nil
                bindings = mapper.bindings
                updateMIDIFilter()
                post(.info, "Mapped \(b.controlLabel) → \(b.target.title)")
            case .learnRefused(_, let reason): post(.warn, reason)   // learn stays armed for a knob / fader
            case .set(let t, let v): applyMapped(t, v)
            case .toggleEffect(let e): if !showMode { toggleEffect(e) }
            case .trigger(let a, let h): trigger(a, hostTime: h)
            }
        }
    }

    private func currentValue(_ t: MappingTarget) -> Float? {
        switch t {
        case .masterBrightness: live.master.brightness
        case .masterIntensity: live.master.intensity
        case .masterSpeed: live.master.speed
        case .autoEnergy: Float(autoSettings.energy)
        case .autoChaos: Float(autoSettings.chaos)
        case .sceneParam(let p): sceneParamValue(p)
        case .effectToggle, .action: nil
        }
    }

    /// Hardware mappings are performance controls: they stay active in Show Mode for the master group;
    /// scene parameters too (the operator mapped them deliberately). Dials follow the lock.
    private func applyMapped(_ t: MappingTarget, _ v: Float) {
        switch t {
        case .masterBrightness: setBrightness(v)
        case .masterIntensity: setIntensity(v)
        case .masterSpeed: setSpeed(v)
        case .autoEnergy: setEnergy(Double(v))
        case .autoChaos: setChaos(Double(v))
        case .sceneParam(let p): setSceneParam(p, v, fromMIDI: true)
        case .effectToggle, .action: break
        }
    }

    private func trigger(_ a: MappedAction, hostTime: UInt64) {
        switch a {
        case .tap: tap(host: hostTime)
        case .blackoutToggle: toggleBlackout()
        case .panic: panic()
        case .freezeToggle: toggleFreeze()
        case .nextScene: nextScene()
        case .nextPalette: if allowed(.palette) { nextPalette() }
        case .resumeAuto: resumeAuto()
        case .autoPilotToggle: setAutoPilot(!autoSettings.enabled)
        default: if let s = a.presetSlot { recallPresetSlot(s) }
        }
    }

    // MARK: - Global hotkeys (C4): app-wide, also while rekordbox is frontmost.

    private func registerHotKeys() {
        let failed = Set(globalKeys.register(hotKeys))
        let problems = failed.union(hotKeys.conflicts)
        hotKeyProblems = problems
        if !problems.isEmpty {
            post(.warn, "Hotkeys not available: " + problems.map(\.title).sorted().joined(separator: ", ") + " (combo used elsewhere)")
        }
    }

    func setHotKey(_ a: HotKeyAction, key: String, modifiers: UInt32) {
        guard allowed(.hotKeys), let s = hotKeys.setting(a, key: key, modifiers: modifiers) else { return }
        hotKeys = s
        registerHotKeys()
    }

    func setHotKeyEnabled(_ a: HotKeyAction, _ on: Bool) {
        guard allowed(.hotKeys), let i = hotKeys.bindings.firstIndex(where: { $0.action == a }) else { return }
        hotKeys.bindings[i].enabled = on
        registerHotKeys()
    }

    func resetHotKeys() {
        guard allowed(.hotKeys) else { return }
        hotKeys = .defaults
        registerHotKeys()
    }

    // MARK: - Keyboard (C4). Local monitor: works while Visualiser is the frontmost app.

    private func installKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            var mods = KeyModifiers()
            if e.modifierFlags.contains(.shift) { mods.insert(.shift) }
            if e.modifierFlags.contains(.command) { mods.insert(.command) }
            if e.modifierFlags.contains(.option) { mods.insert(.option) }
            if e.modifierFlags.contains(.control) { mods.insert(.control) }
            let chars = e.charactersIgnoringModifiers ?? ""
            let code = e.keyCode, isRepeat = e.isARepeat, ts = e.timestamp
            let consumed: Bool = MainActor.assumeIsolated {
                guard let self else { return false }
                // Text fields keep their keys (except ⌘ shortcuts).
                if NSApp.keyWindow?.firstResponder is NSTextView, !mods.contains(.command) { return false }
                guard let a = KeyMap.action(chars: chars, keyCode: code, modifiers: mods) else { return false }
                if !isRepeat { self.perform(a, eventTime: ts) }
                return true
            }
            return consumed ? nil : e
        }
    }

    func perform(_ a: ShortcutAction, eventTime: TimeInterval? = nil) {
        switch a {
        case .blackout: toggleBlackout()
        case .freeze: toggleFreeze()
        case .panic: panic()
        case .nextScene: nextScene()
        case .tap: tap(host: eventTime.map { HostTime.host(seconds: $0) } ?? HostTime.now())
        case .nudge(let ms): nudge(ms: ms)
        case .autoPilotToggle: setAutoPilot(!autoSettings.enabled)
        case .resumeAuto: resumeAuto()
        case .showModeToggle: toggleShowMode()
        case .recallPreset(let s): recallPresetSlot(s)
        }
    }

    // MARK: - Tick

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: .main)
        t.schedule(deadline: .now() + 0.1, repeating: 1.0 / 30, leeway: .milliseconds(4))
        t.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.tick() } }
        t.resume()
        timer = t
    }

    private func tick() {
        tickCount &+= 1
        let now = HostTime.now()
        let features = audio?.latestFeatures() ?? AudioFeatures()
        var stale = true
        if let host {
            let c = host.latestClock()
            if c.host != 0 {
                lastClock = ClockSample(host: c.host, state: StatusLogic.sanitized(c.state, previous: lastClock.state))
                stale = HostTime.delta(now, c.host) > 0.5
            }
            lockDebounce.update(lastClock.state, now: HostTime.seconds(now))
            let diag = host.diagnostics()
            lastEntryRaw = ClockEntryRaw(diag)
            reasonDebounce.update(LockingReason.from(lastEntryRaw), now: HostTime.seconds(now))
            tempoOnlyDebounce.update(lastEntryRaw.tempoOnly, now: HostTime.seconds(now))
            rkbxDisplay.update(RkbxRaw(diag), driving: !stale && lastClock.state.source == .rkbx, now: HostTime.seconds(now))
            if placement != .none { meters.previewTick &+= 1 }
        }
        if !stale && autoSettings.enabled {
            let input = AutoPilotInput(beat: lastClock.state.beat, quantum: lastClock.state.quantum, bpm: lastClock.state.bpm,
                                       time: HostTime.seconds(now), low: features.low, rms: features.rms, silent: features.silent,
                                       kickCount: features.kickCount, captureHealthy: captureHealthy,
                                       linkPeers: lastClock.state.linkPeers)
            let (actions, events) = autopilot.step(input)
            if !actions.isEmpty { applyAuto(actions) }
            for e in events {
                switch e {
                case .captureLost:
                    autoPilotNote = StatusLine(severity: .warn, text: "Auto-pilot holding: no audio capture (not silence)")
                    post(.warn, autoPilotNote?.text ?? "")
                case .captureRestored: autoPilotNote = nil
                default: break
                }
            }
        }
        // Meters (cheap, 30 Hz)
        meters.clockStale = stale
        meters.bpm = lastClock.state.bpm
        meters.beat = lastClock.state.beat
        meters.quantum = lastClock.state.quantum
        meters.level = StatusLogic.meter(features.inputLevelDBFS)
        meters.kick = Double(features.kick)
        // Permission proof counts only audio that came through the tap (not the backup input).
        if lastAudioPath == .tap, !features.silent, features.inputLevelDBFS > maxTapLevel { maxTapLevel = features.inputLevelDBFS }

        if tickCount % 8 == 0 { slowTick(now: now, stale: stale) }
    }

    private func applyAuto(_ actions: [AutoPilotAction]) {
        var transition: SceneTransition?
        for a in actions {
            switch a {
            case .scene(let n, let t): live.scene = n; transition = t
            case .palette(let p): live.palette = p
            case .effects(let e): live.effects = e
            case .sceneParam(let s, let p, let v): live.sceneParams[s, default: [:]][p] = v
            case .slideDeck(let d): live.slides.deck = d
            case .slideCut(let c): live.slides.cut = c
            }
        }
        commit(transition: transition)
    }

    private func syncAutopilot() {
        autopilot.observe(scene: live.scene, palette: live.palette, effects: live.effects)
        autopilot.observeSlides(enabled: live.slides.enabled, decks: host?.loadedDeckPaths ?? [],
                                deck: live.slides.deck, cut: live.slides.cut)
    }

    // MARK: - Slides

    func addDeck(folder: URL) {
        guard allowed(.decks) else { return }
        let ref = DeckRef(path: folder.path, name: folder.lastPathComponent)
        if !decks.contains(ref) { decks.append(ref) }
        host?.loadDeck(ref)
        if live.slides.deck == nil { live.slides.deck = ref.path }
        commit()
    }

    /// Face on Kick photo folder (nil = none). Re-prepares the post chain off the frame path.
    func setFacePhotoFolder(_ folder: URL?) {
        guard allowed(.decks) else { return }
        facePhotoFolder = folder?.path
        facePhotoStatus = folder == nil ? nil : FacePhotoStatus(loading: true)
        host?.reloadPostChain(effectsEnabled: live.effects, facePhotoFolder: folder)
        commit()
    }

    func removeDeck(_ ref: DeckRef) {
        guard allowed(.decks) else { return }
        decks.removeAll { $0 == ref }
        deckStatus[ref.path] = nil
        if live.slides.deck == ref.path { live.slides.deck = decks.first?.path }
        host?.unloadDeck(ref.path)
        syncAutopilot()
        commit()
    }

    func setSlidesEnabled(_ on: Bool) {
        guard allowed(.slides) else { return }
        live.slides.enabled = on
        syncAutopilot()
        commit()
    }

    func selectDeck(_ path: String) {
        guard allowed(.slides) else { return }
        touch(.slides)
        live.slides.deck = path
        syncAutopilot()
        commit()
    }

    func setSlideCut(_ c: SlideCut) {
        guard allowed(.slides) else { return }
        touch(.slides)
        live.slides.cut = c
        syncAutopilot()
        commit()
    }

    func setSlideMix(_ m: SlideMix) {
        guard allowed(.slides) else { return }
        live.slides.mix = m
        commit()
    }

    private func slowTick(now: UInt64, stale: Bool) {
        if tickCount % 32 == 0 || tickCount == 8 {
            probeRekordbox = SystemProbe.rekordboxRunning
            probeAC = SystemProbe.onACPower
            probeThermal = SystemProbe.thermal
            probeMirroring = SystemProbe.displayMirroring
        }
        var s = StatusSnapshot()
        let c = lockDebounce.applied(to: lastClock.state)
        let snap = audio?.snapshot(now: now) ?? AudioInputSnapshot()
        lastAudioPath = snap.active
        captureHealthy = StatusLogic.captureHealthy(snap)
        let entry = ClockEntryStatus(reason: reasonDebounce.value, raw: lastEntryRaw, tempoOnly: tempoOnlyDebounce.value,
                                     rkbx: rkbxDisplay)
        s.clock = StatusLogic.clockLine(c, stale: stale || host == nil, profile: rig, entry: entry,
                                        captureHealthy: captureHealthy)
        s.clockSource = StatusLogic.clockBadge(c, entry: entry)
        s.peers = c.linkPeers
        s.showLinkPeers = rig == .ableton
        s.offsetMs = c.linkAudioOffsetMs
        s.audioHealth = StatusLogic.audioHealth(snap)
        s.fallback = StatusLogic.fallbackLine(snap)
        s.kickDrop = StatusLogic.kickDropLine(snap.kickDrop)
        s.rkbx = StatusLogic.rkbxLine(rkbxDisplay, profile: rig)
        s.rkbxDetail = rig == .rekordbox ? StatusLogic.rkbxDetail(rkbxDisplay.raw) : nil
        s.outputName = placement.display?.name ?? "No output"
        s.renderDetail = StatusLogic.renderDetail(width: 0, height: 0, flaggedArea: 0, output: s.outputName)
        if let o = outputCtl {
            let st = o.stats
            let fps = st.presentP50 > 0 ? Double(1000 / st.presentP50) : 0
            s.render = StatusLogic.renderLine(fps: fps, frameP99: st.presentP99, gpuP99: st.gpuP99, refreshHz: st.refreshHz, stall: st.stallAlarm,
                                              missed: st.missedFrames, running: o.isRunning)
            if o.isRunning && st.renderWedged {   // E1: every frame rejected for > 2 s; the watchdog can't fix it
                s.render = StatusLine(severity: .fail, text: "RENDER THREAD WEDGED — relaunch the app")
            }
            s.stall = st.stallAlarm
            s.gpuP99 = st.gpuP99
            s.outputPixels = o.pixelLine
            // A stopped renderer keeps its last snapshot: its flags must not keep the lines on.
            let t = HostTime.seconds(now)
            let recovering = limiterDebounce.update(o.isRunning && st.limiterRecovering, now: t)
            let pending = scalePendingDebounce.update(o.isRunning && st.scaleChangePending, now: t)
            s.limiter = StatusLogic.limiterLine(recovering: recovering)
            s.scaleChangePending = StatusLogic.scaleChangePendingLine(pending)
            if !recovering && status.limiter != nil { post(.info, StatusLogic.limiterRecoveredMessage) }  // recovery ended
            if o.isRunning {
                s.renderDetail = StatusLogic.renderDetail(width: st.renderWidth, height: st.renderHeight,
                                                          flaggedArea: st.limiterFlaggedArea, output: s.outputName)
            }
        }
        s.thermal = StatusLogic.thermalLine(probeThermal)
        s.power = probeAC
        if s != status { status = s }

        var ci = ChecklistInputs()
        ci.audio = snap
        ci.maxTapLevelDBFS = maxTapLevel
        ci.clock = c
        ci.tempoOnly = entry.tempoOnly
        ci.flx4MIDIPresent = midi.flx4Present
        ci.rekordboxRunning = probeRekordbox
        ci.output = placement
        ci.onACPower = s.power
        ci.thermal = probeThermal
        ci.focusConfirmed = focusConfirmed
        if case .fullscreen = placement { ci.outputPixelIssue = outputCtl?.pixelIssue; ci.outputHDR = outputCtl?.outputHDR }
        ci.displayMirroring = probeMirroring
        ci.manualConfirmed = manualChecks.confirmed
        ci.rkbx = rkbxDisplay.state
        ci.rkbxPort = rkbxDisplay.port
        ci.rkbxUnverified = rkbxDisplay.unverified
        let items = Checklist.evaluate(ci, profile: rig)
        if items != checklist { checklist = items }
        // Once, ~6 s after launch (audio status settled): open the checklist if something essential fails.
        if !checklistAutoShown, HostTime.delta(now, startHost) > 6 {
            checklistAutoShown = true
            if !showMode, Checklist.shouldAutoShow(items, firstRun: firstRun) { tab = .checklist }
        }

        refreshAspects()
        if lastMIDIText != lastMIDI { lastMIDI = lastMIDIText }
        if let st = host?.slideStats, st.cutMisses != slideMisses { slideMisses = st.cutMisses }
        if let e = store.lastError { post(.warn, e) }
        let f = makeShowFile()
        if f != lastSaved { lastSaved = f; store.scheduleSave(f) }
    }

    private func refreshAspects() {
        let (b, q) = beatNow
        var list: [AspectStatus] = [.scene, .palette, .effects, .slides].map {
            AspectStatus(name: $0.description, manual: !autopilot.isAuto($0), barsLeft: autopilot.overrides.barsLeft($0, beat: b, quantum: q), aspect: $0)
        }
        for a in autopilot.overrides.manualAspects {
            if case .sceneParam = a {
                list.append(AspectStatus(name: a.description, manual: true, barsLeft: autopilot.overrides.barsLeft(a, beat: b, quantum: q), aspect: a))
            }
        }
        if list != aspects { aspects = list }
    }

    private func updateActivity() {
        if showMode { activity.set(.show) } else if placement != .none { activity.set(.running) } else { activity.set(.none) }
    }

    /// Operator preview: acquired by the preview view itself while it updates its layer, so the slot being
    /// displayed stays protected until the next acquire (see PreviewOutput).
    func acquirePreview() -> IOSurface? { host?.previewSurface()?.surface }

    // MARK: - Messages (status bar; never modal)

    func post(_ sev: Severity, _ text: String) {
        if messages.last?.text == text { return }
        messages.append(StatusLine(severity: sev, text: text))
        if messages.count > 30 { messages.removeFirst(messages.count - 30) }
    }

    func checklistAction(_ a: ChecklistAction) {
        switch a {
        case .confirmFocus: focusConfirmed = true
        case .confirm(let c): manualChecks.confirm(c)
        case .chooseOutput, .chooseBackupInput: tab = .setup
        default: SystemProbe.open(a)
        }
    }

    private func clamp01(_ v: Float) -> Float { v.isFinite ? min(max(v, 0), 1) : 0 }
}
