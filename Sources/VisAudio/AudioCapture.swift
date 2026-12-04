// Live capture: rekordbox master via a per-device Core Audio process tap on the DDJ-FLX4 (primary), or a
// plain input device (fallback / alternative). Everything here runs on a private serial control queue;
// only `visAudioIOProc` (CaptureIO.swift) runs on the HAL IO thread.
//
// Threads
//   control queue (utility QoS): enumeration, tap/aggregate create/destroy, listeners, 1 s health poll
//   start threads: `AudioDeviceStart`, which can block forever on a tap while the System Audio Recording
//       permission is pending. One live attempt per kind (tap / input); an attempt blocked longer than
//       3 × startTimeout is *parked* (left blocked, its context inactive) and a fresh attempt is allowed,
//       at most `maxParkedStarts` parked per kind. A parked start tears its own session down if it ever
//       returns. Start completion vs. abandonment is decided by one CAS on a single atomic state.
//   HAL IO threads: `visAudioIOProc` (one per running session). Exactly one session is the producer
//       (`context.active`); others only update their health stats (monitor mode).
//
// Session changes are make-before-break: the new session is created and started inactive; the old
// producer is deactivated and observed quiescent (`inFlight == 0`, bounded wait) before the timeline gets
// a new session and the new context is activated; only then is the old one destroyed. A context whose
// callbacks can't be observed quiescent is never freed (parked in `retired`).
//
// Recovery: listeners on the process list, device list, default input, and each session's device
// IsAlive / NominalSampleRate, plus a 1 s poll, call `reevaluate()`.
import CoreAudio
import Foundation
import Synchronization
import VisCore

public enum CaptureSource: Sendable, Equatable, BitwiseCopyable {
    case none
    /// Process tap on the target app's output device (rekordbox → DDJ-FLX4), master channels only.
    case processTap
    /// Plain input device (USB interface fed from the FLX4 MASTER RCA, loopback, or the Mac's input).
    case deviceInput
}

public enum CaptureStatus: Sendable, Equatable, BitwiseCopyable {
    case stopped
    case starting
    case running
    /// Callbacks arrive but no non-zero sample since the session started (≥ `silenceTimeout`).
    /// Most likely the System Audio Recording (tap) / Microphone (input) permission is missing.
    /// NOTE: a paused rekordbox also produces exact zeros → UI: "No audio: check the permission or press play".
    case silentNoPermission
    /// `AudioDeviceStart` has not returned for ≥ `startTimeout` (macOS is waiting for a permission answer;
    /// a relaunch may be required). UI: "macOS is waiting for a permission answer / relaunch may be required".
    case startBlocked
    /// No process with the target bundle id is producing audio (rekordbox not running / never played).
    case targetNotRunning
    /// The tap's output device (or the chosen input device) is not present / not eligible.
    case deviceMissing
    /// Fallback enabled but no eligible device selected.
    case notConfigured
    case failed(OSStatus)
}

public struct CaptureConfiguration: Sendable, Equatable {
    public enum Primary: Sendable, Equatable { case rekordboxTap, deviceInput }
    public var primary: Primary = .rekordboxTap
    /// Bundle id prefix of the app to tap (rekordbox 7 and its helpers).
    public var targetBundlePrefix = "com.pioneerdj.rekordboxdj"
    /// Several apps to tap at once (Listening mode: browsers + Spotify, 2026-11-29). Non-empty: used instead of
    /// `targetBundlePrefix`; a process matching any prefix is tapped.
    public var targetBundlePrefixes: [String] = []
    /// Name or UID substring of the output device to tap. Empty = the system's current default output device (followed
    /// when the user switches speakers / headphones: the tap is rebuilt on the new device).
    public var tapDeviceMatch = "DDJ-FLX4"
    public var tapStreamIndex = 0
    /// Tap-relative master channels (0-based). FLX4: 0/1 = MASTER, 2/3 = HEADPHONE CUE (never use).
    public var masterLeft = 0
    public var masterRight = 1
    /// When the tap is unavailable or silent, capture from the explicitly selected fallback input
    /// (while it has signal). OFF by default: a paused deck must never make the visuals follow the room.
    public var fallbackToInputDevice = false
    /// UID of the fallback input the user selected (e.g. a USB interface fed from the FLX4 MASTER RCA).
    /// Only devices passing `CaptureMatching.isEligibleFallback` are ever used: never a built-in,
    /// Continuity/iPhone or Bluetooth microphone, never the controller's own inputs, never an implicit
    /// default. nil / missing / ineligible ⇒ no fallback (status `.notConfigured` / `.deviceMissing`).
    public var fallbackInputUID: String? = nil
    /// Primary `.deviceInput` mode only: input device name/UID substring; nil = system default input.
    public var inputDeviceMatch: String? = nil
    public var inputLeft = 0
    public var inputRight = 1
    /// Requested IO buffer (frames) on the capture device. Smaller = less latency (FLX4 default is 512).
    public var preferredBufferFrames: UInt32 = 256
    public var startTimeout: Double = 3
    /// Tap silent (no signal above −60 dBFS) for this long → start the fallback input and prefer it while
    /// it has signal. Also the threshold for `.silentNoPermission`.
    public var silenceTimeout: Double = 4
    public var pollInterval: Double = 1
    /// Base interval between session (re-)creation attempts (tap retries back off 2…32 s).
    public var retryInterval: Double = 2
    /// Max bounded wait for an old producer's in-flight callbacks before switching (else retried later).
    public var quiesceTimeout: Double = 0.2
    /// Blocked start attempts kept parked per kind before attempts stop (status stays `.startBlocked`).
    public var maxParkedStarts = 2
    /// Destroyed sessions are kept at least this long (and until quiescent) before their memory is released.
    public var graveyardSeconds: Double = 2
    /// Reported via `CaptureInfo.graveyardCount`; above this the UI should flag excessive churn.
    public var graveyardWarnCount = 32
    public init() {}
}

/// Latency figures for aligning features with the Link beat grid.
public struct LatencyReport: Sendable, Equatable, BitwiseCopyable {
    public var sampleRate: Double = 0
    /// IO buffer size of the capture device (frames). Adds up to one buffer of delivery delay.
    public var ioBufferFrames: UInt32 = 0
    /// Device input latency + safety offset + stream latency (frames). Subtracted from feature timestamps
    /// (device input only; tap timestamps already mark when rekordbox rendered the audio).
    public var inputLatencyFrames: UInt32 = 0
    /// Tap only (UNVERIFIED assumption, to be calibrated in M1.3): FLX4 output latency + safety offset +
    /// stream latency + buffer (frames) = time from `AudioFeatures.hostTime` until the sound leaves the
    /// FLX4 MASTER output. 0 for device input.
    public var outputLatencyFrames: UInt32 = 0
    public var hopFrames: Int = 0

    public init() {}
    /// Seconds subtracted from the IO timestamps when stamping features.
    public var timestampCompensationSeconds: Double { sampleRate > 0 ? Double(inputLatencyFrames) / sampleRate : 0 }
    /// Seconds from `hostTime` to audible output (tap).
    public var audibleOffsetSeconds: Double { sampleRate > 0 ? Double(outputLatencyFrames) / sampleRate : 0 }
    /// Worst-case wall delay from a sample's timestamp until the analysis thread can see it
    /// (one IO buffer + one hop + 2 ms poll).
    public var deliveryDelaySeconds: Double {
        sampleRate > 0 ? (Double(ioBufferFrames) + Double(hopFrames)) / sampleRate + 0.002 : 0
    }
}

/// Capture state snapshot. Trivial value: readable from any thread (lock-free snapshot, no Mutex).
public struct CaptureInfo: Sendable, Equatable, BitwiseCopyable {
    /// Status of the primary path (tap, or the input device when that is primary).
    public var status: CaptureStatus = .stopped
    /// The primary tap runs but has had no signal for ≥ `silenceTimeout` (rekordbox paused, or no permission).
    public var primarySilent = false
    /// Which path is delivering audio right now.
    public var activeSource: CaptureSource = .none
    /// Status of the fallback input path.
    public var fallbackStatus: CaptureStatus = .stopped
    /// Sample rate / latency of the producing session.
    public var sampleRate: Double = 0
    public var tapChannelCount = 0
    public var latency = LatencyReport()
    /// Host time of the control queue's last health pass (≈ every `pollInterval`). If this stops
    /// advancing, the capture controller is wedged (e.g. a HAL call blocked).
    public var controlHeartbeatHost: UInt64 = 0
    /// Destroyed sessions whose memory is held back (≥ 2 s and quiescent before release), plus stopped
    /// sessions still waiting to be observed quiescent. Bounded by session churn; > `graveyardWarnCount`
    /// means something keeps re-creating sessions.
    public var graveyardCount = 0
    public init() {}
}

/// Pure producer-selection policy (unit-tested).
public enum CapturePolicy {
    public struct Health: Sendable, Equatable {
        public var startHost: UInt64
        public var lastSignalHost: UInt64
        public init(startHost: UInt64, lastSignalHost: UInt64) {
            self.startHost = startHost; self.lastSignalHost = lastSignalHost
        }
        func hasSignal(now: UInt64, window: Double) -> Bool {
            lastSignalHost != 0 && HostTime.delta(now, lastSignalHost) < window
        }
        func silentFor(now: UInt64) -> Double { HostTime.delta(now, max(startHost, lastSignalHost)) }
    }

    /// True when the fallback input should be running: no tap, or the tap silent for ≥ `silenceTimeout`.
    public static func wantsFallback(tap: Health?, now: UInt64, silenceTimeout: Double) -> Bool {
        guard let tap else { return true }
        return tap.silentFor(now: now) >= silenceTimeout
    }

    /// Which session should feed the analyzer. The tap wins whenever it has signal; the fallback input is
    /// preferred while it has signal and the tap is silent (≥ timeout, or already switched).
    public static func producer(tap: Health?, input: Health?, current: CaptureSource, now: UInt64,
                                silenceTimeout: Double, signalWindow: Double = 0.5) -> CaptureSource {
        if let tap, tap.hasSignal(now: now, window: signalWindow) { return .processTap }
        if let input, input.hasSignal(now: now, window: signalWindow) {
            if current == .deviceInput { return .deviceInput }
            if (tap.map { $0.silentFor(now: now) >= silenceTimeout }) ?? true { return .deviceInput }
        }
        if tap != nil { return current == .deviceInput && input != nil ? .deviceInput : .processTap }
        if input != nil { return .deviceInput }
        return .none
    }
}

public final class AudioCapture: @unchecked Sendable {
    // @unchecked Sendable: all mutable state below is confined to `queue`; `infoSnapshot` is lock-free
    // and `nameLock` is only for the UI string.
    public let configuration: CaptureConfiguration
    private let ring: SPSCFloatRing
    private let timeline: CaptureTimeline
    private let queue = DispatchQueue(label: "visaudio.capture.control", qos: .utility)
    /// HAL listener deliveries land here and only hop to `queue`; listeners are added/removed on `queue`,
    /// so a removal never happens from inside a delivery on the same queue.
    private let listenerQueue = DispatchQueue(label: "visaudio.capture.listeners", qos: .utility)
    private let infoSnapshot = AtomicSnapshot(CaptureInfo())
    private var infoShadow = CaptureInfo()   // queue-confined copy
    private let nameLock = Mutex("")
    private let onChange: (@Sendable (CaptureInfo) -> Void)?

    private var wantRunning = false
    private var tap: Session?
    private var input: Session?
    /// The session whose context is active (writes the ring). Always `tap`, `input`, or nil.
    private var producer: Session?
    /// A former producer that was deactivated but not yet observed quiescent. No context is activated
    /// until it is (single ring producer).
    private var draining: Session?
    private var stuckTap: Session?
    private var stuckTapSince: UInt64 = 0
    private var stuckInput: Session?
    private var stuckInputSince: UInt64 = 0
    private var parkedStarts: [Session] = []
    /// Stopped sessions whose callbacks were not yet observed quiescent: destroyed later, never early.
    private var retired: [Session] = []
    /// Destroyed sessions, kept alive (context + scratch memory) until ≥ `graveyardSeconds` old AND
    /// quiescent: the C IO proc dereferences its client pointer before `inFlight` is incremented, and
    /// HAL Stop/DestroyIOProcID are not documented as synchronous.
    private var graveyard: [(session: Session, since: UInt64)] = []
    /// Test seam: runs on the control queue for each (real or simulated) listener delivery.
    var listenerHook: (() -> Void)?
    private var lastTapAttempt: UInt64 = 0
    private var lastInputAttempt: UInt64 = 0
    private var tapFailures = 0
    private var tapKey: [AudioObjectID] = []
    private var timer: DispatchSourceTimer?
    private var systemListeners: [Listener] = []

    /// `onChange` is called on the control queue whenever `info` changes (heartbeat-only changes excluded).
    public init(ring: SPSCFloatRing, timeline: CaptureTimeline, configuration: CaptureConfiguration = .init(),
                onChange: (@Sendable (CaptureInfo) -> Void)? = nil) {
        self.ring = ring
        self.timeline = timeline
        self.configuration = configuration
        self.onChange = onChange
    }

    /// Final teardown, performed on the control queue (never blocking HAL calls on whatever thread drops
    /// the last reference). The sessions' memory is deliberately leaked: after teardown nothing can prove
    /// that a late IO callback is not still about to dereference its context.
    deinit {
        timer?.cancel()
        var seen = Set<ObjectIdentifier>()
        var all: [Session] = []
        for s in [tap, input, producer, draining].compactMap({ $0 }) + retired + graveyard.map(\.session)
            where seen.insert(ObjectIdentifier(s)).inserted { all.append(s) }
        let doomed = Doomed(sessions: all, listeners: systemListeners + all.flatMap(\.listeners))
        for s in all { s.listeners.removeAll() }
        let lq = listenerQueue
        queue.async {
            for l in doomed.listeners {
                var addr = l.address
                AudioObjectRemovePropertyListenerBlock(l.object, &addr, lq, l.block)
            }
            for s in doomed.sessions {
                s.context.active.store(false, ordering: .sequentiallyConsistent)
                s.destroy()
            }
            _ = Unmanaged.passRetained(doomed)   // leak on purpose (bounded: once per controller)
        }
    }

    private final class Doomed: @unchecked Sendable {
        let sessions: [Session]
        let listeners: [Listener]
        init(sessions: [Session], listeners: [Listener]) { self.sessions = sessions; self.listeners = listeners }
    }

    /// Input devices the UI may offer as the tap fallback (picker). Reads the HAL: call from the main
    /// thread or a background queue, never from the render/audio threads. Persist the chosen `uid` in
    /// `CaptureConfiguration.fallbackInputUID`.
    public static func eligibleFallbackInputs(controllerMatch: String = CaptureConfiguration().tapDeviceMatch) -> [InputDeviceInfo] {
        CaptureMatching.eligibleFallbackInputs(HAL.inputDevices(), controllerMatch: controllerMatch)
    }

    /// Lock-free snapshot; safe from any thread (render thread included).
    public var info: CaptureInfo { infoSnapshot.load() }
    /// Name of the producing device, for the UI (takes a lock: never call from the render/audio threads).
    public var deviceName: String { nameLock.withLock { $0 } }

    /// Starts capture asynchronously (never blocks the caller).
    public func start() {
        queue.async { [self] in
            guard !wantRunning else { return }
            wantRunning = true
            installSystemListeners()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + configuration.pollInterval, repeating: configuration.pollInterval)
            t.setEventHandler { [weak self] in self?.reevaluate() }
            t.resume()
            timer = t
            reevaluate()
        }
    }

    /// Stops capture asynchronously. `completion` runs on the control queue when done.
    public func stop(completion: (@Sendable () -> Void)? = nil) {
        queue.async { [self] in
            wantRunning = false
            timer?.cancel(); timer = nil
            removeSystemListeners()
            producer?.context.active.store(false, ordering: .sequentiallyConsistent)
            producer = nil
            if let t = tap { retire(t) }
            if let i = input { retire(i) }
            tap = nil; input = nil
            update { $0.status = .stopped; $0.activeSource = .none; $0.fallbackStatus = .stopped; $0.primarySilent = false }
            completion?()
        }
    }

    // MARK: - Info

    private func update(_ body: (inout CaptureInfo) -> Void) {
        var new = infoShadow
        body(&new)
        let old = infoShadow
        infoShadow = new
        infoSnapshot.publish(new)
        var a = old, b = new
        a.controlHeartbeatHost = 0; b.controlHeartbeatHost = 0
        if a != b { onChange?(new) }
    }

    // MARK: - Listeners

    private struct Listener {
        let object: AudioObjectID
        var address: AudioObjectPropertyAddress
        let block: AudioObjectPropertyListenerBlock
    }

    /// The block HAL calls on `listenerQueue`: it only hops to the control queue.
    func makeListenerBlock() -> AudioObjectPropertyListenerBlock {
        { [weak self] _, _ in
            guard let self else { return }
            self.queue.async { [weak self] in
                guard let self else { return }
                self.listenerHook?()
                self.reevaluate()
            }
        }
    }

    /// Control queue only.
    private func addListener(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> Listener? {
        var addr = HAL.address(sel)
        let block = makeListenerBlock()
        guard AudioObjectAddPropertyListenerBlock(obj, &addr, listenerQueue, block) == noErr else { return nil }
        return Listener(object: obj, address: addr, block: block)
    }

    /// Control queue only (never inside a delivery: deliveries run on `listenerQueue`).
    private func remove(_ l: Listener) {
        var addr = l.address
        AudioObjectRemovePropertyListenerBlock(l.object, &addr, listenerQueue, l.block)
    }

    /// Test seam: delivers a simulated HAL notification exactly like the HAL would (on `listenerQueue`).
    func simulateListenerDelivery() {
        final class Box: @unchecked Sendable {
            let block: AudioObjectPropertyListenerBlock
            init(_ b: @escaping AudioObjectPropertyListenerBlock) { block = b }
        }
        let box = Box(makeListenerBlock())
        listenerQueue.async {
            var addr = HAL.address(kAudioHardwarePropertyDevices)
            box.block(1, &addr)
        }
    }

    /// Test seam: models a HAL listener removal, which waits for in-flight deliveries on the listener queue.
    func modelListenerRemoval() { listenerQueue.sync {} }

    /// Test seam: heartbeat stamping without HAL access.
    func stampHeartbeat() { update { $0.controlHeartbeatHost = HostTime.now() } }

    private func installSystemListeners() {
        for sel in [kAudioHardwarePropertyProcessObjectList, kAudioHardwarePropertyDevices,
                    kAudioHardwarePropertyDefaultInputDevice] {
            if let l = addListener(HAL.system, sel) { systemListeners.append(l) }
        }
    }

    private func removeSystemListeners() {
        systemListeners.forEach(remove)
        systemListeners.removeAll()
    }

    // MARK: - Session

    private final class Session {
        let source: CaptureSource
        let ioDevice: AudioObjectID        // aggregate (tap) or input device
        let watchedDevice: AudioObjectID   // FLX4 (tap) or input device
        let tap: AudioObjectID
        let processes: [AudioObjectID]
        let sampleRate: Double
        let context: IOContext             // must outlive the IO proc
        let latency: LatencyReport
        let tapChannels: Int
        let name: String
        var procID: AudioDeviceIOProcID?
        var started = false
        var startHost: UInt64 = 0
        var listeners: [Listener] = []
        private var destroyed = false

        init(source: CaptureSource, ioDevice: AudioObjectID, watchedDevice: AudioObjectID, tap: AudioObjectID,
             processes: [AudioObjectID], sampleRate: Double, context: IOContext, latency: LatencyReport,
             tapChannels: Int, name: String) {
            self.source = source; self.ioDevice = ioDevice; self.watchedDevice = watchedDevice; self.tap = tap
            self.processes = processes; self.sampleRate = sampleRate; self.context = context
            self.latency = latency; self.tapChannels = tapChannels; self.name = name
        }

        var health: CapturePolicy.Health {
            CapturePolicy.Health(startHost: startHost, lastSignalHost: context.lastSignalHost.load(ordering: .relaxed))
        }

        /// Stops the device (synchronous: no callback runs after it returns). Never while a start is blocked.
        func stopIO() {
            context.active.store(false, ordering: .sequentiallyConsistent)
            if let procID, started { AudioDeviceStop(ioDevice, procID) }
            started = false
        }

        /// Destroys IO proc → aggregate → tap. Idempotent. Call only after `stopIO` and quiescence.
        /// The object itself (context, scratch) must then go to the graveyard, not be released.
        func destroy() {
            guard !destroyed else { return }
            destroyed = true
            stopIO()
            if let procID { AudioDeviceDestroyIOProcID(ioDevice, procID) }
            procID = nil
            if source == .processTap {
                if ioDevice != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(ioDevice) }
                if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
            }
        }
    }

    /// Bounded wait (control queue) until no callback is inside the context.
    private func waitQuiescent(_ ctx: IOContext) -> Bool {
        let deadline = HostTime.now() + HostTime.host(seconds: configuration.quiesceTimeout)
        while !ctx.isQuiescent {
            if HostTime.now() >= deadline { return false }
            usleep(500)
        }
        return true
    }

    /// Stops and destroys a session; parks it in `retired` if its callbacks can't be observed quiescent.
    private func retire(_ s: Session) {
        if producer === s { producer = nil }
        if draining === s { draining = nil }   // retire() itself waits/keeps it in `retired` below
        s.listeners.forEach(remove)
        s.listeners.removeAll()
        s.stopIO()
        if waitQuiescent(s.context) { bury(s) } else { retired.append(s) }
    }

    /// Destroy the HAL objects, then keep the Swift objects in the graveyard (never released early).
    private func bury(_ s: Session) {
        s.destroy()
        graveyard.append((s, HostTime.now()))
    }

    private func sweepRetired(now: UInt64) {
        retired.removeAll { s in
            guard s.context.isQuiescent else { return false }
            bury(s)
            return true
        }
        // Release only after ≥ graveyardSeconds AND quiescent at release time.
        graveyard.removeAll { e in
            HostTime.delta(now, e.since) >= configuration.graveyardSeconds && e.session.context.isQuiescent
        }
        let count = graveyard.count + retired.count
        if count != infoShadow.graveyardCount { update { $0.graveyardCount = count } }
    }

    /// Makes `s` the producer: deactivate the old one, wait for its in-flight callbacks, begin a timeline
    /// session, activate `s`. Returns false (nothing active) if the old producer did not quiesce in time.
    @discardableResult
    private func activate(_ s: Session?, now: UInt64) -> Bool {
        if let s, producer === s { return true }
        let old = producer ?? draining
        guard let s else {
            // Nothing to activate: deactivate, no need to wait (draining is checked before any activation).
            if let old {
                old.context.active.store(false, ordering: .sequentiallyConsistent)
                draining = old.context.isQuiescent ? nil : old
            }
            producer = nil
            update { $0.activeSource = .none }
            return true
        }
        if let old {
            old.context.active.store(false, ordering: .sequentiallyConsistent)
            producer = nil
            // Not quiescent yet: remember it, activate nothing, retry on the next pass.
            if !waitQuiescent(old.context) {
                draining = old
                update { $0.activeSource = .none }
                return false
            }
        }
        draining = nil
        // A retired (stopped) context that was not observed quiescent may still be finishing a write.
        guard retired.allSatisfy({ $0.context.isQuiescent }) else {
            update { $0.activeSource = .none }
            return false
        }
        // Same device, old one still delivering ⇒ no real gap: keep the beat tracker's phase.
        let continuous = old.map { $0.source == s.source && $0.watchedDevice == s.watchedDevice
            && $0.health.hasSignal(now: now, window: 0.5) } ?? false
        timeline.beginSession(sampleRate: s.sampleRate,
                              latencyTicks: HostTime.host(seconds: s.latency.timestampCompensationSeconds),
                              continuous: continuous)
        s.context.active.store(true, ordering: .sequentiallyConsistent)
        producer = s
        nameLock.withLock { $0 = s.name }
        update {
            $0.activeSource = s.source
            $0.sampleRate = s.sampleRate
            $0.tapChannelCount = s.tapChannels
            $0.latency = s.latency
        }
        return true
    }

    /// Replace `old` by `new` (make-before-break): hand over the producer role first, then destroy `old`.
    private func replace(_ old: Session?, with new: Session, now: UInt64) {
        if let old {
            if producer === old { activate(new, now: now) }
            retire(old)
        }
    }

    // MARK: - Start with timeout (single atomic state + CAS)

    private final class StartAttempt: @unchecked Sendable {
        static let pending: UInt8 = 0, completed: UInt8 = 1, abandoned: UInt8 = 2
        let done = DispatchSemaphore(value: 0)
        let state = Atomic<UInt8>(StartAttempt.pending)
        let status = Atomic<Int32>(0)
    }

    private final class SessionBox: @unchecked Sendable {
        let session: Session
        init(_ s: Session) { session = s }
    }

    /// Runs `AudioDeviceStart` on its own thread. Returns nil on timeout: the attempt is then abandoned and
    /// the start thread retires the session itself if/when the call returns.
    private func startWithTimeout(_ s: Session) -> OSStatus? {
        guard let procID = s.procID else { return kAudioHardwareBadObjectError }
        let attempt = StartAttempt()
        let dev = s.ioDevice
        let box = SessionBox(s)
        // Strong capture on purpose: a blocked start keeps this controller alive until it returns.
        Thread.detachNewThread { [self] in
            let st = AudioDeviceStart(dev, procID)
            attempt.status.store(st, ordering: .releasing)
            if attempt.state.compareExchange(expected: StartAttempt.pending, desired: StartAttempt.completed,
                                             ordering: .acquiringAndReleasing).exchanged {
                attempt.done.signal()
            } else {
                queue.async { [self] in lateStartReturned(box.session, status: st) }
            }
        }
        if attempt.done.wait(timeout: .now() + configuration.startTimeout) == .success {
            return attempt.status.load(ordering: .acquiring)
        }
        if attempt.state.compareExchange(expected: StartAttempt.pending, desired: StartAttempt.abandoned,
                                         ordering: .acquiringAndReleasing).exchanged {
            return nil
        }
        attempt.done.wait()   // completed between the timeout and the CAS; the signal is already pending
        return attempt.status.load(ordering: .acquiring)
    }

    /// An abandoned start finally returned (control queue).
    /// A late start returning noErr usually means the permission was just granted: adopt the session if it
    /// still matches what we want (tap comes up on this pass), otherwise retire it and retry immediately.
    private func lateStartReturned(_ s: Session, status: OSStatus) {
        s.started = (status == noErr)
        if stuckTap === s { stuckTap = nil }
        if stuckInput === s { stuckInput = nil }
        parkedStarts.removeAll { $0 === s }
        let ok = status == noErr && wantRunning
        // The device really started just now, not when the abandoned attempt began: restart the health clock so
        // the silence / callback checks don't count the blocked time (false no-permission, review A5).
        if ok { s.startHost = HostTime.now() }
        if ok, s.source == .processTap, tap == nil, s.processes + [s.watchedDevice] == tapKey {
            tap = s                    // inactive; `reevaluate` hands it the producer role
            tapFailures = 0
        } else if ok, s.source == .deviceInput, input == nil {
            input = s
        } else {
            retire(s)
            if ok { tapFailures = 0; lastTapAttempt = 0; lastInputAttempt = 0 }
        }
        reevaluate()
    }

    // MARK: - Policy

    struct CaptureError: Error { let status: CaptureStatus }

    private func reevaluate() {
        guard wantRunning else { return }
        let now = HostTime.now()
        let cfg = configuration
        update { $0.controlHeartbeatHost = now }
        sweepRetired(now: now)

        // M3: a start blocked for 3 × timeout is parked; a fresh attempt is allowed (bounded).
        if let s = stuckTap, HostTime.delta(now, stuckTapSince) >= 3 * cfg.startTimeout,
           parkedStarts.filter({ $0.source == .processTap }).count < cfg.maxParkedStarts {
            parkedStarts.append(s)
            stuckTap = nil
        }
        if let s = stuckInput, HostTime.delta(now, stuckInputSince) >= 3 * cfg.startTimeout,
           parkedStarts.filter({ $0.source == .deviceInput }).count < cfg.maxParkedStarts {
            parkedStarts.append(s)
            stuckInput = nil
        }

        if cfg.primary == .deviceInput {
            ensureInput(now: now, isPrimary: true)
            activate(input, now: now)
            return
        }

        let procs = HAL.processes()
        let prefixes = cfg.targetBundlePrefixes.isEmpty ? [cfg.targetBundlePrefix] : cfg.targetBundlePrefixes
        let targets = CaptureMatching.targetProcesses(procs.map { ($0.object, $0.bundleID) }, bundlePrefixes: prefixes)
        let outs = HAL.devices(withChannelsIn: kAudioObjectPropertyScopeOutput)
        let tapDev: AudioObjectID?
        if cfg.tapDeviceMatch.isEmpty {
            let d: AudioObjectID = HAL.get(HAL.system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
            tapDev = d != kAudioObjectUnknown && outs.contains(where: { $0.id == d }) ? d : nil
        } else {
            tapDev = CaptureMatching.device(outs.map { ($0.id, $0.name, $0.uid) }, match: cfg.tapDeviceMatch)
        }

        if let tapDev, !targets.isEmpty {
            maintainTap(targets: targets, device: tapDev, now: now)
        } else {
            if let t = tap { tap = nil; retire(t) }
            update { $0.status = targets.isEmpty ? .targetNotRunning : .deviceMissing; $0.primarySilent = false }
        }

        // Fallback input: when there is no tap or the tap has been silent too long.
        let wantFallback = cfg.fallbackToInputDevice
            && CapturePolicy.wantsFallback(tap: tap?.health, now: now, silenceTimeout: cfg.silenceTimeout)
        if wantFallback {
            ensureInput(now: now, isPrimary: false)
        } else if let i = input, producer !== i || tap?.health.hasSignal(now: now, window: 0.5) == true {
            if producer === i { activate(tap, now: now) }
            input = nil
            retire(i)
            update { $0.fallbackStatus = .stopped }
        }

        let choice = CapturePolicy.producer(tap: tap?.health, input: input?.health,
                                            current: producer?.source ?? .none, now: now,
                                            silenceTimeout: cfg.silenceTimeout)
        switch choice {
        case .processTap: activate(tap, now: now)
        case .deviceInput: activate(input, now: now)
        case .none: activate(nil, now: now)
        }
    }

    private func maintainTap(targets: [AudioObjectID], device: AudioObjectID, now: UInt64) {
        let cfg = configuration
        var needNew = true
        if let t = tap {
            let lost = !Set(t.processes).isSubset(of: Set(targets))       // rekordbox quit / relaunched
            let grew = Set(targets) != Set(t.processes)                    // new helper process
            let silent = t.health.silentFor(now: now) >= cfg.silenceTimeout
            // New helpers are picked up only at a natural moment (tap silent), never mid-song.
            needNew = lost || (grew && silent) || t.watchedDevice != device || !healthy(t, now: now)
            if !needNew {
                let neverAudio = t.context.lastNonZeroHost.load(ordering: .relaxed) == 0
                update {
                    $0.status = neverAudio && silent ? .silentNoPermission : .running
                    $0.primarySilent = silent
                }
                return
            }
        }
        if stuckTap != nil || parkedStarts.filter({ $0.source == .processTap }).count >= cfg.maxParkedStarts {
            update { $0.status = .startBlocked }
            return
        }
        let key = targets + [device]
        if key != tapKey { tapKey = key; tapFailures = 0 }
        let backoff = cfg.retryInterval * Double(1 << min(tapFailures, 4))   // 2, 4, 8, 16, 32 s
        guard lastTapAttempt == 0 || HostTime.delta(now, lastTapAttempt) >= backoff else { return }
        lastTapAttempt = now
        if tap == nil { update { $0.status = .starting } }
        switch createTapSession(targets: targets, device: device) {
        case .success(let s):
            tapFailures = 0
            let old = tap
            tap = s
            replace(old, with: s, now: now)
            update { $0.status = .running; $0.primarySilent = false }
        case .failure(let e):
            // A blocked start is not a failure (it is parked and may still succeed): no backoff growth.
            if e.status != .startBlocked { tapFailures += 1 }
            update { $0.status = e.status }
        }
    }

    private func healthy(_ s: Session, now: UInt64) -> Bool {
        guard s.started, HAL.isAlive(s.watchedDevice) else { return false }
        let nominal: Float64 = HAL.get(s.ioDevice, kAudioDevicePropertyNominalSampleRate, Float64(0))
        if nominal > 0 && abs(nominal - s.sampleRate) > 1 { return false }
        if HostTime.delta(now, s.startHost) < 3 { return true }
        let last = s.context.lastCallbackHost.load(ordering: .relaxed)
        return last != 0 && HostTime.delta(now, last) < 2
    }

    private func ensureInput(now: UInt64, isPrimary: Bool) {
        let cfg = configuration
        func setStatus(_ st: CaptureStatus) {
            update { if isPrimary { $0.status = st } else { $0.fallbackStatus = st } }
        }
        // Never a second live start thread for the input while one is blocked; parked ones are capped.
        if stuckInput != nil || parkedStarts.filter({ $0.source == .deviceInput }).count >= cfg.maxParkedStarts {
            setStatus(.startBlocked); return
        }
        let dev: AudioObjectID?
        if isPrimary {
            let ins = HAL.devices(withChannelsIn: kAudioObjectPropertyScopeInput).map { ($0.id, $0.name, $0.uid) }
            if let m = cfg.inputDeviceMatch {
                dev = CaptureMatching.device(ins, match: m)
            } else {
                let d: AudioObjectID = HAL.get(HAL.system, kAudioHardwarePropertyDefaultInputDevice, AudioObjectID(0))
                dev = d == kAudioObjectUnknown ? nil : d
            }
        } else {
            // Fallback: the explicitly selected, eligible device only. Never an implicit default.
            dev = CaptureMatching.fallbackInput(selectedUID: cfg.fallbackInputUID, inputs: HAL.inputDevices(),
                                                controllerMatch: cfg.tapDeviceMatch)?.id
        }
        guard let dev else {
            if let i = input { input = nil; retire(i) }
            let unset = !isPrimary && (cfg.fallbackInputUID ?? "").isEmpty
            setStatus(unset ? .notConfigured : .deviceMissing)
            return
        }
        if let s = input, s.watchedDevice == dev, healthy(s, now: now) {
            let neverAudio = s.context.lastNonZeroHost.load(ordering: .relaxed) == 0
            setStatus(neverAudio && HostTime.delta(now, s.startHost) >= cfg.silenceTimeout ? .silentNoPermission : .running)
            return
        }
        guard lastInputAttempt == 0 || HostTime.delta(now, lastInputAttempt) >= cfg.retryInterval else { return }
        lastInputAttempt = now
        setStatus(.starting)
        switch createInputSession(device: dev) {
        case .success(let s):
            let old = input
            input = s
            replace(old, with: s, now: now)
            setStatus(.running)
        case .failure(let e):
            setStatus(e.status)
        }
    }

    // MARK: - Session creation (started INACTIVE; `activate` hands over the producer role)

    private func createTapSession(targets: [AudioObjectID], device: AudioObjectID) -> Result<Session, CaptureError> {
        let cfg = configuration
        let dev = HAL.device(device)
        let desc = CATapDescription(__processes: targets.map { NSNumber(value: $0) },
                                    andDeviceUID: dev.uid, withStream: cfg.tapStreamIndex)
        desc.isMixdown = false
        desc.isPrivate = true
        desc.muteBehavior = .unmuted
        desc.name = "visualiser-master-tap"

        var tapID = AudioObjectID(kAudioObjectUnknown)
        var err = AudioHardwareCreateProcessTap(desc, &tapID)
        guard err == noErr, tapID != kAudioObjectUnknown else { return .failure(.init(status: .failed(err))) }

        let fmt: AudioStreamBasicDescription = HAL.get(tapID, kAudioTapPropertyFormat, AudioStreamBasicDescription())
        let tapChannels = Int(fmt.mChannelsPerFrame)
        guard tapChannels > max(cfg.masterLeft, cfg.masterRight) else {
            AudioHardwareDestroyProcessTap(tapID)
            return .failure(.init(status: .failed(kAudioHardwareUnsupportedOperationError)))
        }

        let aggDict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Visualiser Master Tap",
            kAudioAggregateDeviceUIDKey: "visualiser.tap." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: dev.uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: dev.uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                               kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        var agg = AudioObjectID(kAudioObjectUnknown)
        err = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &agg)
        guard err == noErr, agg != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(tapID)
            return .failure(.init(status: .failed(err)))
        }
        guard HAL.streamsAreFloat32(agg, scope: kAudioObjectPropertyScopeInput) else {
            AudioHardwareDestroyAggregateDevice(agg); AudioHardwareDestroyProcessTap(tapID)
            return .failure(.init(status: .failed(kAudioDeviceUnsupportedFormatError)))
        }
        HAL.set(agg, kAudioDevicePropertyBufferFrameSize, cfg.preferredBufferFrames)

        var sr: Float64 = HAL.get(agg, kAudioDevicePropertyNominalSampleRate, Float64(0))
        if !(sr > 0) || !sr.isFinite { sr = fmt.mSampleRate }
        if !(sr > 0) || !sr.isFinite { sr = 44_100 }

        var lat = LatencyReport()
        lat.sampleRate = sr
        lat.ioBufferFrames = HAL.get(agg, kAudioDevicePropertyBufferFrameSize, UInt32(0))
        lat.outputLatencyFrames = HAL.latencyFrames(device, scope: kAudioObjectPropertyScopeOutput)
            &+ HAL.get(device, kAudioDevicePropertyBufferFrameSize, UInt32(0))
        lat.hopFrames = AnalyzerConfiguration(sampleRate: sr).hopSize

        let ctx = IOContext(ring: ring, timeline: timeline,
                            selection: ChannelSelection(tapChannelCount: tapChannels, left: cfg.masterLeft, right: cfg.masterRight),
                            sampleRate: sr, active: false)
        let s = Session(source: .processTap, ioDevice: agg, watchedDevice: device, tap: tapID, processes: targets,
                        sampleRate: sr, context: ctx, latency: lat, tapChannels: tapChannels, name: dev.name)
        return finishStart(s)
    }

    private func createInputSession(device: AudioObjectID) -> Result<Session, CaptureError> {
        let cfg = configuration
        let dev = HAL.device(device)
        guard HAL.streamsAreFloat32(device, scope: kAudioObjectPropertyScopeInput) else {
            return .failure(.init(status: .failed(kAudioDeviceUnsupportedFormatError)))
        }
        HAL.set(device, kAudioDevicePropertyBufferFrameSize, cfg.preferredBufferFrames)
        var sr: Float64 = HAL.get(device, kAudioDevicePropertyNominalSampleRate, Float64(0))
        if !(sr > 0) || !sr.isFinite { sr = 48_000 }
        var lat = LatencyReport()
        lat.sampleRate = sr
        lat.ioBufferFrames = HAL.get(device, kAudioDevicePropertyBufferFrameSize, UInt32(0))
        lat.inputLatencyFrames = HAL.latencyFrames(device, scope: kAudioObjectPropertyScopeInput)
        lat.hopFrames = AnalyzerConfiguration(sampleRate: sr).hopSize
        let ctx = IOContext(ring: ring, timeline: timeline,
                            selection: .deviceInput(left: cfg.inputLeft, right: cfg.inputRight),
                            sampleRate: sr, active: false)
        let s = Session(source: .deviceInput, ioDevice: device, watchedDevice: device, tap: kAudioObjectUnknown,
                        processes: [], sampleRate: sr, context: ctx, latency: lat, tapChannels: 0, name: dev.name)
        return finishStart(s)
    }

    /// Creates the IO proc and starts the device (with timeout). The context stays inactive.
    private func finishStart(_ s: Session) -> Result<Session, CaptureError> {
        var procID: AudioDeviceIOProcID?
        let client = Unmanaged.passUnretained(s.context).toOpaque()   // `s` keeps the context alive
        let err = AudioDeviceCreateIOProcID(s.ioDevice, visAudioIOProc, client, &procID)
        guard err == noErr, let procID else {
            s.destroy()
            return .failure(.init(status: .failed(err)))
        }
        s.procID = procID
        s.startHost = HostTime.now()
        for sel in [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate] {
            if let l = addListener(s.watchedDevice, sel) { s.listeners.append(l) }
        }
        guard let st = startWithTimeout(s) else {
            // Blocked (permission prompt pending?). The start thread retires it if the call ever returns.
            if s.source == .processTap { stuckTap = s; stuckTapSince = HostTime.now() }
            else { stuckInput = s; stuckInputSince = HostTime.now() }
            return .failure(.init(status: .startBlocked))
        }
        guard st == noErr else {
            s.listeners.forEach(remove); s.listeners.removeAll()
            s.destroy()
            return .failure(.init(status: .failed(st)))
        }
        s.started = true
        return .success(s)
    }
}
