// The ONLY file of the app that knows VisAudio. Owns the AudioEngine and its two feature readers
// (one for the render thread, one for the main-actor UI / auto-pilot), and converts VisAudio types into
// app-owned snapshots (`AudioInputSnapshot`).
//
// Threads: created and reconfigured on the main actor. `start()`/`stop()` are non-blocking.
// `renderReader` is read ONLY inside the FrameInputs.audio closure (render thread); `uiReader` ONLY on main.
// Reader slot 0 (`latestFeatures()`) is never used, so it can never be read from two threads.
import CoreAudio
import Foundation
import VisAudio
import VisCore

/// Render-thread view of the current audio engine. Swapped as a whole (new `FrameInputs`) when the capture
/// configuration changes; the engine retires the old closure off the render thread.
final class RenderAudioTap: @unchecked Sendable {
    private let reader: AudioFeaturesReader?
    init(reader: AudioFeaturesReader?) { self.reader = reader }
    /// Render thread only. Wait-free.
    @inline(__always) func latest() -> AudioFeatures { reader?.latest() ?? AudioFeatures() }
}

struct BackupInputDevice: Equatable, Sendable, Identifiable {
    var id: String { uid }
    var uid: String
    var name: String
    var channels: Int
}

@MainActor
final class AudioAdapter {
    private(set) var engine: AudioEngine
    private var uiReader: AudioFeaturesReader?
    private(set) var renderTap: RenderAudioTap
    private(set) var settings: AudioSettings
    private(set) var rig: RigKind

    init(settings: AudioSettings, rig: RigKind = .rekordbox) {
        self.settings = settings
        self.rig = rig
        let e = Self.makeEngine(settings, rig: rig)
        engine = e
        uiReader = e.makeFeaturesReader()
        renderTap = RenderAudioTap(reader: e.makeFeaturesReader())
    }

    /// Browsers and the Spotify app (audio-producing helper processes included) for the Listening rig.
    nonisolated static let listeningBundlePrefixes = [
        "com.spotify.client",           // Spotify app (+ helpers)
        "com.google.chrome",            // Chrome (audio runs in com.google.Chrome.helper)
        "com.apple.webkit",             // Safari: audio is rendered by com.apple.WebKit.GPU
        "com.apple.safari",
        "org.mozilla.firefox",
        "com.microsoft.edgemac",
        "com.brave.browser",
        "company.thebrowser",           // Arc
        "com.operasoftware.opera",
        "com.vivaldi.vivaldi",
    ]

    private static func makeEngine(_ s: AudioSettings, rig: RigKind) -> AudioEngine {
        var cfg = AudioEngine.Configuration()
        cfg.capture.primary = .rekordboxTap
        cfg.kickHits = s.kickHits
        if rig.capturesSystemApps {
            // Listening: tap the browsers / Spotify on whatever the Mac currently plays through; general-music prior.
            cfg.capture.targetBundlePrefixes = listeningBundlePrefixes
            cfg.capture.tapDeviceMatch = ""
            cfg.capture.fallbackToInputDevice = false
            cfg.beat.preferredRange = 90...180
        } else {
            cfg.capture.tapDeviceMatch = "DDJ-FLX4"
            cfg.capture.fallbackToInputDevice = s.fallbackEnabled && s.fallbackUID != nil
            cfg.capture.fallbackInputUID = s.fallbackUID
        }
        return AudioEngine(configuration: cfg)
    }

    /// Non-blocking (AudioDeviceStart runs on VisAudio's own start threads with a timeout).
    func start() { engine.start() }
    func stop() { engine.stop() }

    private var reconfigureGeneration = 0
    /// Old engine still tearing down (the UI shows "switching input").
    private(set) var switching = false

    /// Soundcheck action: rebuilds the capture with a new backup-input choice. Break-before-make: the new
    /// AudioEngine starts only after the old capture reports `.stopped` (polled off main, bounded at
    /// `stopTimeout`), so two capture sessions never overlap. `completion` (main) gets the new render tap;
    /// the caller re-wires the engine's FrameInputs (same ClockArbiter) with it. `clean == false` means the
    /// old capture did not confirm its stop in time (started anyway).
    /// TODO(VisAudio): replace the polling with `AudioEngine.stop(completion:)` once it exists.
    func reconfigure(_ s: AudioSettings, rig newRig: RigKind? = nil, stopTimeout: Double = 3,
                     completion: @escaping @MainActor (_ tap: RenderAudioTap, _ clean: Bool) -> Void) {
        let r = newRig ?? rig
        guard s != settings || r.capturesSystemApps != rig.capturesSystemApps else { rig = r; return }
        settings = s
        rig = r
        reconfigureGeneration += 1
        let gen = reconfigureGeneration
        let old = engine
        old.stop()
        switching = true
        Task.detached(priority: .utility) {
            let clean = await Self.waitStopped(old, timeout: stopTimeout)
            await MainActor.run { [weak self] in self?.finishReconfigure(gen: gen, clean: clean, completion: completion) }
        }
    }

    nonisolated private static func waitStopped(_ e: AudioEngine, timeout: Double) async -> Bool {
        let deadline = HostTime.now() &+ HostTime.host(seconds: timeout)
        while HostTime.now() < deadline {
            let i = e.captureInfo
            if i.status == .stopped && i.activeSource == .none { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    private func finishReconfigure(gen: Int, clean: Bool, completion: @MainActor (RenderAudioTap, Bool) -> Void) {
        guard gen == reconfigureGeneration else { return }   // a newer change superseded this one
        switching = false
        let e = Self.makeEngine(settings, rig: rig)
        engine = e
        uiReader = e.makeFeaturesReader()
        renderTap = RenderAudioTap(reader: e.makeFeaturesReader())
        e.start()
        completion(renderTap, clean)
    }

    /// Main actor: newest features for the UI and auto-pilot.
    func latestFeatures() -> AudioFeatures { uiReader?.latest() ?? AudioFeatures() }

    func snapshot(now: UInt64) -> AudioInputSnapshot {
        let info = engine.captureInfo
        var s = AudioInputSnapshot()
        s.status = Self.map(info.status)
        s.fallbackStatus = Self.map(info.fallbackStatus)
        s.fallbackEnabled = settings.fallbackEnabled
        switch info.activeSource {
        case .none: s.active = .none
        case .processTap: s.active = .tap
        case .deviceInput: s.active = .input
        }
        s.primarySilent = info.primarySilent
        s.heartbeatAge = info.controlHeartbeatHost == 0 ? nil : HostTime.delta(now, info.controlHeartbeatHost)
        s.sampleRate = info.sampleRate
        let f = latestFeatures()
        s.levelDBFS = f.inputLevelDBFS
        s.silent = f.silent
        s.kickDrop = KickDropStats(medianDB: f.kickDropMedianDB, p10DB: f.kickDropP10DB, shapedShare: f.kickDropShapedShare,
                                   samples: Int(f.kickDropSamples),
                                   shapedThresholdDB: KickShapeThresholds.shapedDropDB,
                                   strongThresholdDB: KickShapeThresholds.strongDropDB)
        s.deviceName = engine.captureDeviceName   // takes a lock: main only
        s.readerMissing = uiReader == nil
        return s
    }

    static func map(_ c: CaptureStatus) -> AudioStatus {
        switch c {
        case .stopped: .stopped
        case .starting: .starting
        case .running: .running
        case .silentNoPermission: .silentNoPermission
        case .startBlocked: .startBlocked
        case .targetNotRunning: .targetNotRunning
        case .deviceMissing: .deviceMissing
        case .notConfigured: .notConfigured
        case .failed(let s): .failed(s)
        }
    }

    /// Eligible backup inputs (never built-in / Bluetooth / iPhone mics or the FLX4). Reads the HAL:
    /// call from a background queue.
    nonisolated static func eligibleBackupInputs() -> [BackupInputDevice] {
        AudioCapture.eligibleFallbackInputs(controllerMatch: "DDJ-FLX4").map {
            BackupInputDevice(uid: $0.uid, name: $0.name, channels: $0.inputChannels)
        }
    }
}
