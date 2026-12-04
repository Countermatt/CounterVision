// RT-SAFE: histograms are preallocated; the collector is owned by the render thread.
import Synchronization
import VisCore

/// Frame statistics for the UI status bar (published ~4×/s, lock-free).
public struct FrameStatsSnapshot: Sendable, Equatable, BitwiseCopyable {
    public var frames: UInt64 = 0
    public var refreshHz: Float = 0
    public var presentP50: Float = 0, presentP99: Float = 0, presentMax: Float = 0   // ms
    public var gpuP50: Float = 0, gpuP99: Float = 0, gpuMax: Float = 0               // ms
    public var cpuP50: Float = 0, cpuP99: Float = 0, cpuMax: Float = 0               // ms (encode)
    /// Present intervals longer than 1.5 × the refresh interval.
    public var missedFrames: UInt64 = 0
    /// Drawables that were never presented (presentedTime == 0).
    public var droppedDrawables: UInt64 = 0
    /// Display-link callbacks skipped because 3 frames were still on the GPU after the timeout.
    public var inFlightTimeouts: UInt64 = 0
    public var gpuErrors: UInt64 = 0
    public var linkRestarts: UInt64 = 0
    public var qualityLevel: Int32 = 0
    public var renderWidth: Int32 = 0
    public var renderHeight: Int32 = 0
    /// Frames where the flash limiter reduced brightness / allowed flashes (since launch).
    public var limiterClampedFrames: UInt32 = 0
    public var limiterFlashes: UInt32 = 0
    /// True while the flash limiter's area rule is recovering (pixels over the flash budget were re-based to
    /// ≥ 25 % of the output by a render-rect / output-size change, by switching "strobe allowed" off or by a
    /// stricter flash threshold): every over-budget rise is dimmed, for ≤ 1.1 s. Show it in the UI.
    public var limiterRecovering = false
    /// Fraction of output pixels over the flash budget (kept < 25 %).
    public var limiterFlaggedArea: Float = 0
    /// A resolution change (governor or operator-forced quality) is waiting until flashing settles, so the
    /// limiter's flash history isn't re-based; scene quality / post-FX already changed. UI: "applies when
    /// flashing settles". Sticky until the next publish.
    public var scaleChangePending = false
    /// Frames where the clock closure returned a non-finite or backwards beat (engine held the beat).
    public var clockErrors: UInt64 = 0
    /// `encodeFrame` calls rejected because they came from a thread other than the render-thread owner
    /// (or overlapped another call). Should always be 0.
    public var foreignThreadFrames: UInt64 = 0
    /// Retired objects that could not be handed to the retire queue at once (kept and retried; never freed
    /// on the render thread).
    public var retireOverflows: UInt64 = 0
    /// Render thread replaced by the watchdog (hung run loop / GPU stuck).
    public var renderThreadRestarts: UInt64 = 0
    /// True while no frame has been committed for > 0.5 s (filled in by `DisplayRenderer.stats`). The UI
    /// should show this prominently.
    public var stallAlarm: Bool = false
    /// True while the output has been stalled for > 2 s and every frame is rejected by the engine (a render
    /// thread is stuck inside `encodeFrame`; see `RenderWedgeRule`). The watchdog can't fix it: relaunch.
    /// Filled in by `DisplayRenderer.stats`.
    public var renderWedged: Bool = false
    /// What each layer is showing / about to show, by `PreparedScene.id` (published with the snapshot,
    /// so up to ~15 frames old). Read-only mirror of the engine's layer timelines.
    public var layers = LayerSceneStates()
    /// True while freeze holds the output: the screen shows the frozen frame, not `layers` (which keep the
    /// last state before the freeze; scheduled switches wait). `DisplayRenderer.stats` clears `layers`
    /// while the renderer is stopped (nothing on screen).
    public var outputFrozen = false
    public init() {}
}

/// One layer's scene state, by `PreparedScene.id` (0 = none).
public struct LayerSceneState: Sendable, Equatable, BitwiseCopyable {
    /// Scene on screen. During a transition: the outgoing scene (0 = fading in from an empty layer).
    public var activeID: UInt64 = 0
    /// True while a transition runs; `incomingID` is its target (0 = fading out to an empty layer).
    public var transitioning = false
    public var incomingID: UInt64 = 0
    public var transitionProgress: Float = 0
    /// True while a scheduled switch waits for its quantised start; `pendingID` 0 = clear the layer.
    public var hasPending = false
    public var pendingID: UInt64 = 0
    public init() {}
    /// True if `id` is on screen (fully, or as either side of a running transition).
    public func isShowing(_ id: UInt64) -> Bool { id != 0 && (activeID == id || (transitioning && incomingID == id)) }
}

/// Fixed storage for up to `MasterControls.maxLayers` (4) layers; layers the engine doesn't have stay empty.
public struct LayerSceneStates: Sendable, Equatable, BitwiseCopyable {
    public var l0 = LayerSceneState(), l1 = LayerSceneState(), l2 = LayerSceneState(), l3 = LayerSceneState()
    public init() {}
    public static let count = 4
    public subscript(_ i: Int) -> LayerSceneState {
        get { switch i { case 0: l0; case 1: l1; case 2: l2; case 3: l3; default: LayerSceneState() } }
        set { switch i { case 0: l0 = newValue; case 1: l1 = newValue; case 2: l2 = newValue; case 3: l3 = newValue; default: break } }
    }
}

/// Fixed-bin latency histogram: 0.05 ms bins up to 100 ms + overflow. p50/p99 to bin precision.
struct LatencyHistogram {
    static let binMs: Float = 0.05
    static let bins = 2000
    private var counts: UnsafeMutablePointer<UInt32>
    private(set) var total: UInt64 = 0
    private(set) var maxMs: Float = 0

    init() {
        counts = .allocate(capacity: Self.bins + 1)
        counts.initialize(repeating: 0, count: Self.bins + 1)
    }
    /// Must be called exactly once by the owner (struct holds raw storage).
    func free() { counts.deallocate() }

    mutating func add(_ ms: Float) {
        guard ms.isFinite, ms >= 0 else { return }
        let b = Int(min(ms / Self.binMs, Float(Self.bins)))   // clamp in Float: Int(huge) would trap
        counts[b] &+= 1
        total &+= 1
        if ms > maxMs { maxMs = ms }
    }
    mutating func reset() {
        counts.update(repeating: 0, count: Self.bins + 1)
        total = 0
        maxMs = 0
    }
    func percentile(_ p: Float) -> Float {
        guard total > 0 else { return 0 }
        let q = Double(p).isFinite ? min(max(Double(p), 0), 100) : 50
        let target = UInt64((q / 100 * Double(total)).rounded(.up))
        var acc: UInt64 = 0
        for i in 0...Self.bins {
            acc &+= UInt64(counts[i])
            if acc >= max(target, 1) { return i == Self.bins ? maxMs : (Float(i) + 0.5) * Self.binMs }
        }
        return maxMs
    }
}

/// Render-thread-owned statistics. Publishes snapshots through a `TripleBuffer`.
final class FrameStatsCollector: @unchecked Sendable {
    private var present = LatencyHistogram()
    private var gpu = LatencyHistogram()
    private var cpu = LatencyHistogram()
    private var snap = FrameStatsSnapshot()
    private var framesSincePublish = 0
    let published = TripleBuffer(FrameStatsSnapshot())
    let resetRequested = Atomic<Bool>(false)

    deinit { present.free(); gpu.free(); cpu.free() }

    func addPresent(intervalMs: Float, refreshMs: Float) {
        present.add(intervalMs)
        if intervalMs > refreshMs * 1.5 { snap.missedFrames &+= 1 }
    }
    func addDropped() { snap.droppedDrawables &+= 1 }
    func addGPU(ms: Float) { gpu.add(ms) }
    func addCPU(ms: Float) { cpu.add(ms) }
    func addGPUError() { snap.gpuErrors &+= 1 }
    func addInFlightTimeout() { snap.inFlightTimeouts &+= 1 }
    func addClockError() { snap.clockErrors &+= 1 }
    func setForeignThreadFrames(_ n: UInt64) { snap.foreignThreadFrames = n }
    func setRetireOverflows(_ n: UInt64) { snap.retireOverflows = n }
    private var layerStates = LayerSceneStates()
    private var frozen = false
    func setLayer(_ i: Int, _ s: LayerSceneState) { layerStates[i] = s }
    func setFrozen(_ f: Bool) { frozen = f }
    private var limiterRecovering = false
    private var limiterFlaggedArea: Float = 0
    private var scaleChangePending = false
    func setScaleChangePending(_ p: Bool) { scaleChangePending = scaleChangePending || p }
    /// Render thread, every frame: recovery is sticky until the next publish, so a short recovery is never missed.
    func setLimiter(recovering: Bool, flaggedArea: Float) {
        limiterRecovering = limiterRecovering || recovering
        limiterFlaggedArea = flaggedArea.isFinite ? flaggedArea : 0
    }

    /// Call once per frame (render thread).
    func endFrame(refreshHz: Float, quality: Int, renderSize: SIMD2<Int>, limiterClamped: UInt32, limiterFlashes: UInt32,
                  linkRestarts: UInt64) {
        if resetRequested.exchange(false, ordering: .relaxed) {
            present.reset(); gpu.reset(); cpu.reset()
            snap = FrameStatsSnapshot()
        }
        snap.frames &+= 1
        framesSincePublish += 1
        guard framesSincePublish >= 15 else { return }
        framesSincePublish = 0
        snap.refreshHz = refreshHz
        snap.qualityLevel = Int32(quality)
        snap.renderWidth = Int32(renderSize.x)
        snap.renderHeight = Int32(renderSize.y)
        snap.limiterClampedFrames = limiterClamped
        snap.limiterFlashes = limiterFlashes
        snap.linkRestarts = linkRestarts
        snap.layers = layerStates
        snap.outputFrozen = frozen
        snap.limiterRecovering = limiterRecovering
        snap.limiterFlaggedArea = limiterFlaggedArea
        limiterRecovering = false
        snap.scaleChangePending = scaleChangePending
        scaleChangePending = false
        snap.presentP50 = present.percentile(50); snap.presentP99 = present.percentile(99); snap.presentMax = present.maxMs
        snap.gpuP50 = gpu.percentile(50); snap.gpuP99 = gpu.percentile(99); snap.gpuMax = gpu.maxMs
        snap.cpuP50 = cpu.percentile(50); snap.cpuP99 = cpu.percentile(99); snap.cpuMax = cpu.maxMs
        published.publish(snap)
    }
}

/// Lock-free hand-back of per-frame values from Metal callback threads (completion / presented handlers)
/// to the render thread, keyed by frame index. Each slot is written by at most one callback at a time
/// (a slot is reused only `count` frames later, with ≤ 3 frames in flight); no assumption is made about
/// which thread runs the callbacks or whether they run concurrently.
final class FrameSlots: @unchecked Sendable {
    static let count = 8
    private let tags: UnsafeMutablePointer<Atomic<UInt64>>
    private let values: UnsafeMutablePointer<Atomic<UInt64>>

    init() {
        tags = .allocate(capacity: Self.count)
        values = .allocate(capacity: Self.count)
        for i in 0..<Self.count {
            (tags + i).initialize(to: Atomic<UInt64>(UInt64.max))
            (values + i).initialize(to: Atomic<UInt64>(0))
        }
    }
    deinit {
        tags.deinitialize(count: Self.count); tags.deallocate()
        values.deinitialize(count: Self.count); values.deallocate()
    }

    /// Callback thread: publish `value` for `frame`.
    func write(frame: UInt64, value: Double) {
        let i = Int(frame % UInt64(Self.count))
        values[i].store(value.bitPattern, ordering: .relaxed)
        tags[i].store(frame, ordering: .releasing)
    }
    /// Render thread: value for `frame` if it has been written.
    func read(frame: UInt64) -> Double? {
        let i = Int(frame % UInt64(Self.count))
        guard tags[i].load(ordering: .acquiring) == frame else { return nil }
        return Double(bitPattern: values[i].load(ordering: .relaxed))
    }
}

/// Render-thread cursor that consumes `FrameSlots` in frame order and gives up on frames whose
/// callback never arrived after `count - 1` newer frames.
struct SlotCursor {
    private(set) var next: UInt64 = 0
    mutating func drain(_ slots: FrameSlots, upTo current: UInt64, _ body: (UInt64, Double) -> Void) {
        if current > next, current - next >= UInt64(FrameSlots.count - 1) { next = current - UInt64(FrameSlots.count - 2) }
        while next < current, let v = slots.read(frame: next) {
            body(next, v)
            next += 1
        }
    }
}

/// 1 + highest engine frame index whose command buffer completed (0 = none). Any thread writes (completion
/// handlers), any thread reads. Lock-free; never goes backwards.
/// HARD INVARIANT (see `FrameContext.completedFrames`): all engine frames are committed in order on one queue,
/// so the highest completed frame implies every earlier one completed.
final class CompletedFrameCounter: Sendable {
    private let next = Atomic<UInt64>(0)
    var value: UInt64 { next.load(ordering: .acquiring) }
    /// Completion handler: frames of one queue complete in order, but an atomic max keeps it monotonic anyway.
    func complete(frame: UInt64) {
        var cur = next.load(ordering: .relaxed)
        while cur < frame &+ 1 {
            let r = next.compareExchange(expected: cur, desired: frame &+ 1, ordering: .acquiringAndReleasing)
            if r.exchanged { return }
            cur = r.original
        }
    }
}
