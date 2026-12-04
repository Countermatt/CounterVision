import AppKit
import Metal
import QuartzCore
import Synchronization
import VisCore

/// Pure decision logic for the render watchdog (CLAUDE.md §3a: on the external display the link
/// intermittently never fired → it must be recreated when frames stop).
///
/// Progress is measured in **committed frames**, not display-link callbacks (a link that calls back but
/// whose frames all time out is just as dead). Escalation:
/// 1. no committed frame for `stallTimeout` → recreate the display link (on the render thread);
/// 2. the render run loop did not service a watchdog ping within `pingTimeout`, or ≥ `timeoutLimit`
///    consecutive in-flight timeouts → start a new render thread (new generation).
public struct DisplayLinkWatchdog: Sendable {
    public enum Action: Equatable, Sendable { case none, recreateLink, restartThread }

    public var stallTimeout = 0.5
    public var restartBackoff = 1.0
    public var pingTimeout = 0.25
    public var timeoutLimit = 10
    public var threadRestartBackoff = 2.0
    private var lastCount: UInt64 = .max
    private var lastProgress = 0.0
    private var lastRestart = -Double.infinity
    private var lastThreadRestart = -Double.infinity
    public init() {}

    /// - Parameters:
    ///   - committedFrames: monotonically increasing count of committed frames.
    ///   - consecutiveTimeouts: in-flight semaphore timeouts since the last committed frame.
    ///   - pingAge: seconds since an unanswered ping was posted to the render run loop (nil = none pending).
    public mutating func check(committedFrames: UInt64, consecutiveTimeouts: Int, pingAge: Double?,
                               now: Double, active: Bool) -> Action {
        guard active else { lastCount = committedFrames; lastProgress = now; return .none }
        if committedFrames != lastCount {
            lastCount = committedFrames
            lastProgress = now
        }
        let threadStuck = (pingAge ?? 0) >= pingTimeout || consecutiveTimeouts >= timeoutLimit
        if threadStuck, now - lastThreadRestart >= threadRestartBackoff {
            lastThreadRestart = now
            lastRestart = now
            lastProgress = now
            return .restartThread
        }
        if now - lastProgress >= stallTimeout, now - lastRestart >= restartBackoff {
            lastRestart = now
            lastProgress = now
            return .recreateLink
        }
        return .none
    }
}

/// Pure per-frame decision of the display driver (rt-review E1 / F1: displayed = measured).
/// - A skipped frame (rejected: non-owner thread / overlapping call) or one whose output wasn't written is
///   NOT presented: the screen keeps the last presented frame, which the flash limiter measured. (The engine
///   also counts a black frame for it, in case: stricter only.)
/// - Only presented frames are progress: they alone advance `committed` / the last-commit time, so the
///   watchdog and `stallAlarm` see a render thread whose frames are all rejected (wedged owner) as stalled.
public struct FrameDisposition: Equatable, Sendable {
    public var present: Bool
    /// Counts as progress for the watchdog / stall alarm.
    public var progress: Bool
    /// Non-skipped frame that isn't presented: report it as dropped to the engine (keeps present stats moving).
    public var reportDropped: Bool

    public init(_ info: FrameInfo) {
        present = !info.skipped && info.outputWritten
        progress = present
        reportDropped = !info.skipped && !info.outputWritten
    }
}

/// "Render thread wedged": the stall alarm has been on for `wedgedAfter` seconds while this renderer keeps
/// producing frames the engine rejects (a previous render thread is stuck inside `encodeFrame` and still holds
/// it): the watchdog can't fix that, only a relaunch can.
public struct RenderWedgeRule: Sendable {
    public static let wedgedAfter = 2.0
    public static let recentRejectWindow = 0.5
    /// - Parameters: times in seconds (same clock); `lastCommit` = last presented frame (0 = none),
    ///   `lastReject` = last rejected frame (0 = none).
    public static func isWedged(running: Bool, lastCommit: Double, lastReject: Double, now: Double) -> Bool {
        guard running, lastCommit > 0, lastReject > 0 else { return false }
        return now - lastCommit > wedgedAfter && now - lastReject <= recentRejectWindow
    }
}

/// Pure gate: attach the display link only once the output window is visible on its screen and has
/// stayed so for `settleDelay` (M0 finding). Gives up waiting after `giveUpAfter` and attaches anyway
/// (the watchdog then covers a dead link).
public struct DisplayAttachGate: Sendable {
    public enum Decision: Equatable, Sendable { case wait, attach, attachAnyway }
    public var settleDelay = 0.2
    public var giveUpAfter = 5.0
    private var startedAt: Double?
    private var readySince: Double?
    public init() {}

    public mutating func evaluate(windowReady: Bool, now: Double) -> Decision {
        if startedAt == nil { startedAt = now }
        if windowReady {
            if readySince == nil { readySince = now }
            if let r = readySince, now - r >= settleDelay { return .attach }
        } else {
            readySince = nil
        }
        if let s = startedAt, now - s >= giveUpAfter { return .attachAnyway }
        return .wait
    }
}

/// Drives a `RenderEngine` into a `CAMetalLayer` with `CAMetalDisplayLink` on a dedicated render thread.
///
/// Wiring (app / show-control):
/// ```swift
/// let arbiter = ClockArbiter(link: link, settings: profile.clockSettings)  // ONE for the app's lifetime; `profile`: VisSync.RigProfile (rekordbox ignores Link)
/// let engine = try RenderEngine(device: device, inputs: FrameInputs(
///     clock: { host, audio in arbiter.state(at: host, audio: audio) },
///     audio: { featuresTripleBuffer.latest() }))
/// let layer = CAMetalLayer()             // host it in the output window's content view (wantsLayer)
/// let renderer = try DisplayRenderer(engine: engine, layer: layer)
/// window.makeKeyAndOrderFront(nil)
/// renderer.start(in: window)             // attaches once the window is on its screen
/// // on resize / screen change: layer.drawableSize = …; renderer.displayDidChange(window: window)
/// // UI timer (~4 Hz, main thread): statusBar.update(renderer.stats)   // stallAlarm, counters, p99s
/// ```
/// The app owns `layer.drawableSize` / `contentsScale`. This type never sets `maximumDrawableCount`
/// (throws once a display link uses the layer). One `DisplayRenderer` per engine: previews must consume
/// the engine's output, never call `encodeFrame` themselves (the engine rejects non-owner threads).
///
/// Threads: `start`/`stop`/`displayDidChange` on the main actor; frames on "vis.render"; the watchdog
/// on its own serial queue (never main, so a busy UI can't stall it).
public final class DisplayRenderer: NSObject, @unchecked Sendable {
    public let engine: RenderEngine
    public let layer: CAMetalLayer
    private let queue: MTLCommandQueue
    /// Max 3 frames in flight. Balanced on every path (libdispatch traps if it dies below 3): each
    /// successful wait is matched by exactly one signal (engine completion handler or early-out).
    private let inFlight = DispatchSemaphore(value: 3)
    private let committed = Atomic<UInt64>(0)
    private let lastCommitBits = Atomic<UInt64>(Double(0).bitPattern)   // CACurrentMediaTime of last commit
    private let consecutiveTimeouts = Atomic<Int>(0)
    private let running = Atomic<Bool>(false)
    private let refreshBits = Atomic<UInt64>(Double(60).bitPattern)
    private let restarts = Atomic<UInt64>(0)
    private let threadRestarts = Atomic<UInt64>(0)
    private let pingServiced = Atomic<UInt64>(0)
    /// Each launch / thread restart gets a generation; a render thread runs only while its generation is
    /// current, so a quick stop()→start() (HDMI replug) or a watchdog restart never leaves two live loops.
    private let generation = Atomic<UInt64>(0)
    /// Generation of the render thread that last claimed the engine.
    private let claimedGeneration = Atomic<UInt64>(0)
    /// Frames this renderer committed that the engine rejected (wrong owner thread); never presented (diagnostic).
    private let foreignFrames = Atomic<UInt64>(0)
    private let lastForeignBits = Atomic<UInt64>(Double(0).bitPattern)   // CACurrentMediaTime of last rejected frame
    /// Render-thread bookkeeping: the current thread (for control blocks), how many render threads are
    /// still alive (a watchdog restart can orphan an old one that may still commit a frame when it wakes),
    /// and `stop(completion:)` callbacks waiting for the LAST of them to exit. Locked only at thread
    /// start/exit, stop and control calls — never per frame.
    private let threads = Mutex<ThreadBook>(ThreadBook())
    private let watchdogQueue = DispatchQueue(label: "vis.render.watchdog", qos: .userInitiated)
    private var watchdogTimer: DispatchSourceTimer?      // main actor
    private var attachTask: Task<Void, Never>?           // main actor

    public init(engine: RenderEngine, layer: CAMetalLayer) throws {
        guard let q = engine.device.makeCommandQueue() else { throw VisEngineError.allocation("command queue") }
        q.label = "vis.render"
        queue = q
        self.engine = engine
        self.layer = layer
        layer.device = engine.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        super.init()
    }

    public var refreshRate: Double { Double(bitPattern: refreshBits.load(ordering: .relaxed)) }
    public var linkRestarts: UInt64 { restarts.load(ordering: .relaxed) }
    public var renderThreadRestarts: UInt64 { threadRestarts.load(ordering: .relaxed) }
    public var isRunning: Bool { running.load(ordering: .relaxed) }
    /// True while running and no frame has been PRESENTED for more than 0.5 s (rejected / unwritten frames are
    /// not presented and don't count).
    public var stallAlarm: Bool {
        guard isRunning else { return false }
        let last = Double(bitPattern: lastCommitBits.load(ordering: .relaxed))
        return last > 0 && CACurrentMediaTime() - last > 0.5
    }
    /// See `RenderWedgeRule`: stalled for > 2 s while every frame is rejected by the engine → relaunch.
    public var renderWedged: Bool {
        RenderWedgeRule.isWedged(running: isRunning, lastCommit: Double(bitPattern: lastCommitBits.load(ordering: .relaxed)),
                                 lastReject: Double(bitPattern: lastForeignBits.load(ordering: .relaxed)),
                                 now: CACurrentMediaTime())
    }

    /// Latest frame statistics merged with the driver's own counters (single reader: the UI).
    /// Works even while the render thread is stalled (the alarm comes from atomics, not the snapshot).
    public var stats: FrameStatsSnapshot {
        var s = engine.stats
        s.linkRestarts = linkRestarts
        s.renderThreadRestarts = renderThreadRestarts
        s.stallAlarm = stallAlarm
        s.renderWedged = renderWedged
        // Live (atomic), not the snapshot: the snapshot freezes while every frame is rejected.
        s.foreignThreadFrames = engine.foreignThreadFrameCount
        if !isRunning { s.layers = LayerSceneStates() }   // stopped: nothing is on screen
        return s
    }

    // MARK: Lifecycle (main actor)

    /// Starts rendering once `window` is visible on its screen (+ settle delay). Safe to call again
    /// after `stop()`.
    @MainActor public func start(in window: NSWindow) {
        guard !running.load(ordering: .relaxed), attachTask == nil else { return }
        attachTask = Task { @MainActor [weak self, weak window] in
            var gate = DisplayAttachGate()
            while !Task.isCancelled {
                guard let self, let window else { return }
                let ready = window.isVisible && window.screen != nil && window.occlusionState.contains(.visible)
                let d = gate.evaluate(windowReady: ready, now: CACurrentMediaTime())
                if d != .wait {
                    self.attachTask = nil
                    self.launch(refresh: Double(window.screen?.maximumFramesPerSecond ?? 60))
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Call when the output window changed screen / the display was hot-plugged / mode changed.
    /// Re-reads the refresh rate and recreates the display link on the render thread.
    @MainActor public func displayDidChange(window: NSWindow) {
        if let hz = window.screen?.maximumFramesPerSecond, hz > 0 { refreshBits.store(Double(hz).bitPattern, ordering: .relaxed) }
        performOnRenderThread { [weak self] st in self?.attachLink(st) }
    }

    @MainActor public func stop() { stop(completion: nil) }

    /// Stops rendering; `completion` runs on the main actor once every render thread registered before this
    /// call (current and watchdog-orphaned) has left its loop AND every command buffer it committed has
    /// completed on the GPU (an empty fence command buffer committed on the same queue after the last
    /// thread's last frame), with `clean == true`. No render thread can register (and so claim the engine or
    /// encode) after this call: `running` / `generation` flip under the same lock as the snapshot (rt-review
    /// H1). If that hasn't happened within `timeout` seconds (hung render thread / GPU), it runs with
    /// `clean == false` instead. Called exactly once. If no render thread is alive it runs once the queue is idle.
    @MainActor public func stop(timeout: Double = 2,
                                completion: (@MainActor @Sendable (_ clean: Bool) -> Void)?) {
        let finish = completion.map { Self.onceOnMain($0) }
        if let finish {
            DispatchQueue.main.asyncAfter(deadline: .now() + max(timeout, 0)) { finish(false) }
        }
        // Main actor: once cancelled, the attach task can't launch and the timer schedules no new ticks (an
        // in-flight tick is refused by `beginSpawn`: not running / stale session).
        attachTask?.cancel()
        attachTask = nil
        watchdogTimer?.cancel()
        watchdogTimer = nil
        let r = beginStop(waiter: finish)
        if let finish, !r.waiting { fence(finish) }   // no render thread alive: only the GPU queue to drain
        guard r.wasRunning else { return }
        performOnRenderThread { st in
            st.link?.invalidate()
            st.link = nil
            CFRunLoopStop(st.loop)
        }
    }

    /// The locked half of `stop` (rt-review H1). In ONE critical section: `running` → false, bump
    /// `generation` (if it was running), then snapshot `live` for the waiter. Registration
    /// (`registerRenderThread`) checks `running` + `generation` under the same lock, so every render thread
    /// either is in the snapshot or will never register (never claims the engine, never encodes).
    /// - Returns: `wasRunning`; `waiting` = the waiter was queued (some thread alive), else the caller fences.
    func beginStop(waiter: (@Sendable (Bool) -> Void)?) -> (wasRunning: Bool, waiting: Bool) {
        threads.withLock { book in
            let wasRunning = running.exchange(false, ordering: .relaxed)
            if wasRunning { generation.add(1, ordering: .relaxed) }
            guard let waiter, !book.live.isEmpty else { return (wasRunning, false) }
            book.waiters.append(StopWaiter(remaining: Set(book.live), done: waiter))
            return (wasRunning, true)
        }
    }

    /// Commits an empty command buffer on the render queue; it completes after every earlier one.
    private func fence(_ done: @escaping @Sendable (Bool) -> Void) {
        guard let cb = queue.makeCommandBuffer() else { done(false); return }
        cb.label = "vis.render.stop-fence"
        cb.addCompletedHandler { _ in done(true) }
        cb.commit()
    }

    private static func onceOnMain(_ completion: @escaping @MainActor @Sendable (Bool) -> Void) -> @Sendable (Bool) -> Void {
        let box = OnceBox()
        return { clean in
            guard !box.fire() else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(clean) } }
        }
    }

    @MainActor private func launch(refresh: Double) {
        refreshBits.store(max(refresh, 1).bitPattern, ordering: .relaxed)
        lastCommitBits.store(CACurrentMediaTime().bitPattern, ordering: .relaxed)
        let session = beginSession()
        spawnRenderThread(session: session)

        let timer = DispatchSource.makeTimerSource(queue: watchdogQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.1, leeway: .milliseconds(10))
        timer.setEventHandler(handler: makeWatchdogHandler(session: session))
        timer.resume()
        watchdogTimer = timer
    }

    /// Builds the watchdog tick. Deliberately NOT @MainActor: a closure formed inside a @MainActor method
    /// inherits main-actor isolation, and Swift 6 traps (EXC_BREAKPOINT in dispatch_assert_queue) when it
    /// then runs on `watchdogQueue`. The handler only touches atomics and its own captured state.
    /// `session`: the launch it belongs to — a tick still running after `stop` (or after stop → start) can't
    /// spawn a thread into another session.
    private func makeWatchdogHandler(session: UInt64) -> () -> Void {
        var wd = DisplayLinkWatchdog()
        var pingSentAt: Double?
        var pingSeq: UInt64 = 0
        return { [weak self] in
            guard let self else { return }
            let now = CACurrentMediaTime()
            // Ping: a block on the render run loop proves the thread is still servicing its loop.
            if pingSentAt != nil, pingServiced.load(ordering: .acquiring) >= pingSeq { pingSentAt = nil }
            if pingSentAt == nil, running.load(ordering: .relaxed) {
                pingSeq &+= 1
                let seq = pingSeq
                pingSentAt = now
                performOnRenderThread { [weak self] _ in self?.pingServiced.store(seq, ordering: .releasing) }
            }
            // Progress = frames presented (`FrameDisposition.progress`): rejected / unwritten frames aren't counted.
            let action = wd.check(committedFrames: committed.load(ordering: .relaxed),
                                  consecutiveTimeouts: consecutiveTimeouts.load(ordering: .relaxed),
                                  pingAge: pingSentAt.map { now - $0 }, now: now,
                                  active: running.load(ordering: .relaxed))
            switch action {
            case .none: break
            case .recreateLink:
                restarts.add(1, ordering: .relaxed)
                engine.noteLinkRestart()
                performOnRenderThread { [weak self] st in self?.attachLink(st) }
            case .restartThread:
                threadRestarts.add(1, ordering: .relaxed)
                consecutiveTimeouts.store(0, ordering: .relaxed)
                pingSentAt = nil
                spawnRenderThread(session: session)   // the old thread exits its loop if it ever wakes up (stale generation)
            }
        }
    }

    /// Marks a new launch running (main actor, from `launch`). `running` and the session change under the
    /// thread lock so `beginSpawn` / registration see them consistently with `beginStop`.
    /// - Returns: the new session.
    func beginSession() -> UInt64 {
        threads.withLock { book in
            book.session &+= 1
            running.store(true, ordering: .relaxed)
            return book.session
        }
    }

    /// The locked half of a spawn: a new generation only while `session` is the current, running launch.
    /// A watchdog tick that was already executing when `stop` ran (cancel() doesn't stop it) gets nil.
    func beginSpawn(session: UInt64) -> UInt64? {
        threads.withLock { book in
            guard running.load(ordering: .relaxed), book.session == session else { return nil }
            return generation.add(1, ordering: .relaxed).newValue
        }
    }

    /// Starts a new render thread generation (from main at launch, or from the watchdog queue). No-op once
    /// `session` is stopped / superseded.
    private func spawnRenderThread(session: UInt64) {
        guard let gen = beginSpawn(session: session) else { return }
        let t = Thread { [self] in renderThreadMain(generation: gen) }
        t.name = "vis.render"
        t.qualityOfService = .userInteractive
        t.start()
    }

    // MARK: Render thread

    private func renderThreadMain(generation gen: UInt64) {
        guard let rl = CFRunLoopGetCurrent() else { return }
        let st = RenderThreadState(loop: rl, generation: gen)
        guard registerRenderThread(st) else { return }
        RunLoop.current.add(Port(), forMode: .default)  // keeps the run loop alive while the link is recreated
        attachLink(st)
        while running.load(ordering: .relaxed), generation.load(ordering: .relaxed) == gen {
            _ = RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.5))
        }
        st.link?.invalidate()
        st.link = nil
        for f in unregisterRenderThread(st) { fence(f) }
    }

    /// Register + claim the engine only if this generation is still current and running, atomically with
    /// respect to other render threads starting (a late-starting stale thread must never steal ownership)
    /// and to `beginStop` (a thread that registers is always in a stop's snapshot). The ONLY way a thread
    /// gets a display link (`attachLink` runs after it), hence the only way into `frame()` / `encodeFrame`
    /// (whose re-claim only ever runs on a registered thread).
    func registerRenderThread(_ st: RenderThreadState) -> Bool {
        threads.withLock { book -> Bool in
            guard running.load(ordering: .relaxed), generation.load(ordering: .relaxed) == st.generation else { return false }
            book.current = st
            book.live.append(st.generation)
            engine.claimRenderThread()                  // M9: this thread is now the only encoder
            claimedGeneration.store(st.generation, ordering: .relaxed)
            return true
        }
    }

    /// Called by a registered thread after its loop (it commits nothing after this point). Never clears a
    /// newer thread's state. Returns the stop waiters now complete (every thread they waited for has exited);
    /// the caller fences them outside the lock.
    func unregisterRenderThread(_ st: RenderThreadState) -> [@Sendable (Bool) -> Void] {
        let gen = st.generation
        return threads.withLock { book -> [@Sendable (Bool) -> Void] in
            if book.current === st { book.current = nil }
            book.live.removeAll { $0 == gen }
            var done: [@Sendable (Bool) -> Void] = []
            for i in book.waiters.indices { book.waiters[i].remaining.remove(gen) }
            book.waiters.removeAll { w in
                guard w.remaining.isEmpty else { return false }
                done.append(w.done)
                return true
            }
            return done
        }
    }

    /// (Re)creates the display link. Only on the thread owning `st`.
    private func attachLink(_ st: RenderThreadState) {
        guard generation.load(ordering: .relaxed) == st.generation else { return }
        st.link?.invalidate()
        let l = CAMetalDisplayLink(metalLayer: layer)
        let hz = Float(refreshRate)
        l.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        l.preferredFrameLatency = 2
        let proxy = LinkDelegate(owner: self, generation: st.generation)
        l.delegate = proxy
        l.add(to: .current, forMode: .default)
        st.link = l
        st.delegate = proxy
    }

    /// Runs `block` on the current render thread's run loop (no-op if none is running).
    private func performOnRenderThread(_ block: @escaping @Sendable (RenderThreadState) -> Void) {
        guard let st = threads.withLock({ $0.current }) else { return }
        CFRunLoopPerformBlock(st.loop, CFRunLoopMode.defaultMode.rawValue) { block(st) }
        CFRunLoopWakeUp(st.loop)
    }

    /// Display-link callback (render thread). Lock-free: a link from a superseded generation is ignored.
    fileprivate func frame(_ update: CAMetalDisplayLink.Update, generation gen: UInt64) {
        guard generation.load(ordering: .relaxed) == gen else { return }
        // Never block for long: if the GPU is still 3 frames behind after ~2 refresh intervals, skip.
        let interval = 1 / max(refreshRate, 1)
        guard inFlight.wait(timeout: .now() + 2 * interval) == .success else {
            consecutiveTimeouts.add(1, ordering: .relaxed)
            engine.recordInFlightTimeout()
            return
        }
        // The wait may have taken up to 2 refresh intervals: a stop / watchdog restart in between makes this
        // thread stale — it must not encode or commit any more.
        guard generation.load(ordering: .relaxed) == gen else { inFlight.signal(); return }
        // Ownership belongs to the current generation: re-claim if it was claimed by another one.
        if claimedGeneration.load(ordering: .relaxed) != gen {
            // rt-review 4 minor: re-check right BEFORE claiming too, so a thread made stale since the check
            // above never takes ownership away from the current generation's thread in the first place.
            guard generation.load(ordering: .acquiring) == gen else { inFlight.signal(); return }
            engine.claimRenderThread()
            claimedGeneration.store(gen, ordering: .relaxed)
            // A stop / restart may have happened while claiming: a stale thread must not render (the current
            // thread re-claims on its next frame because claimedGeneration ≠ its generation).
            guard generation.load(ordering: .acquiring) == gen else {
                claimedGeneration.store(0, ordering: .relaxed)
                inFlight.signal()
                return
            }
        }
        guard let cb = queue.makeCommandBuffer() else { inFlight.signal(); return }
        let drawable = update.drawable
        let host = HostTime.host(seconds: update.targetPresentationTimestamp)
        let info = engine.encodeFrame(commandBuffer: cb, output: drawable.texture, presentationHostTime: host,
                                      refreshInterval: interval, signalOnCompletion: inFlight)
        let disposition = FrameDisposition(info)
        if info.skipped {                                       // this renderer's rejected frames
            foreignFrames.add(1, ordering: .relaxed)
            lastForeignBits.store(CACurrentMediaTime().bitPattern, ordering: .relaxed)
        }
        if disposition.present {
            let engine = self.engine
            let frame = info.frameIndex
            drawable.addPresentedHandler { d in engine.recordPresented(frame: frame, presentedTime: d.presentedTime) }
            cb.present(drawable)
        } else if disposition.reportDropped {
            engine.recordPresented(frame: info.frameIndex, presentedTime: 0)
        }
        // E1 / F1: a frame that isn't presented is dropped (the drawable goes back to the layer's pool); the
        // screen keeps the last measured frame. Always commit: the completion handler signals `inFlight`.
        cb.commit()
        consecutiveTimeouts.store(0, ordering: .relaxed)
        if disposition.progress {
            committed.add(1, ordering: .relaxed)
            lastCommitBits.store(CACurrentMediaTime().bitPattern, ordering: .relaxed)
        }
    }
}

struct ThreadBook {
    /// Launch counter (`beginSession`); a watchdog only spawns into its own session.
    var session: UInt64 = 0
    var current: RenderThreadState?
    /// Generations of the render threads alive now.
    var live: [UInt64] = []
    var waiters: [StopWaiter] = []
}

struct StopWaiter {
    var remaining: Set<UInt64>
    let done: @Sendable (Bool) -> Void
}

/// Fires once (any thread).
final class OnceBox: Sendable {
    private let fired = Atomic<Bool>(false)
    /// Returns true if it had already fired.
    func fire() -> Bool { fired.exchange(true, ordering: .acquiringAndReleasing) }
}

/// One render thread's run loop + display link. `loop` is shared with controllers (CFRunLoopPerformBlock /
/// WakeUp / Stop are thread-safe); `link` is touched only on that thread.
final class RenderThreadState: @unchecked Sendable {
    let loop: CFRunLoop
    let generation: UInt64
    var link: CAMetalDisplayLink?
    var delegate: LinkDelegate?   // the link holds its delegate weakly
    init(loop: CFRunLoop, generation: UInt64) {
        self.loop = loop
        self.generation = generation
    }
}

/// Per-generation display-link delegate, so the frame callback can reject stale generations with one
/// atomic load instead of a lock.
final class LinkDelegate: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
    private weak var owner: DisplayRenderer?
    let generation: UInt64
    init(owner: DisplayRenderer, generation: UInt64) {
        self.owner = owner
        self.generation = generation
    }
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        owner?.frame(update, generation: generation)
    }
}
