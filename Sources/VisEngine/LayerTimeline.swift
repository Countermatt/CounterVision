// RT-SAFE: owned and mutated only by the render thread. No allocation, no locks.

/// Per-layer scene switching state machine: waiting for the quantised start → transitioning → idle.
/// The old scene keeps rendering until the new one has fully taken over, so a swap never produces a
/// frame without output. Never retains the `SwitchRequest` box itself (the engine retires it right after
/// `advance`), so no request object is ever freed on the render thread.
struct LayerTimeline {
    enum Plan {
        case empty
        case single(PreparedScene, sceneTime: Double)
        /// `to == nil` means fade to an empty (black/transparent) layer.
        case blend(from: PreparedScene?, fromTime: Double, to: PreparedScene?, toTime: Double,
                   progress: Float, kind: SceneTransition.Kind, softness: Float)
    }

    /// Objects the render thread must hand to the retire queue (at most 2 per frame).
    struct Retired {
        var a: PreparedScene?
        var b: PreparedScene?
        mutating func add(_ s: PreparedScene?) {
            guard let s else { return }
            if a == nil { a = s } else if b == nil { b = s } else { b = s }  // 3rd never happens (≤1 request/frame)
        }
    }

    /// Safety: never wait more than this for a quantised start (clock stalled / absurd tempo).
    static let maxWaitSeconds = 8.0
    /// Safety: a transition never lasts longer than this, whatever the tempo.
    static let maxTransitionSeconds = 16.0

    private(set) var active: PreparedScene?
    private(set) var activeSince = 0.0
    private var hasPending = false
    private var pendingScene: PreparedScene?
    private var pendingTransition = SceneTransition.immediateCut
    private var pendingSince = 0.0
    private var hasPendingTarget = false
    private(set) var transitioning = false
    private var incoming: PreparedScene?
    private var incomingSince = 0.0
    private var startBeat = 0.0
    private var startTime = 0.0
    private var transition = SceneTransition.immediateCut

    var isIdle: Bool { !hasPending && !transitioning }
    private var lastProgress: Float = 0

    /// Read-only summary for `FrameStatsSnapshot.layers` (ids only; no references leave the render thread).
    var sceneState: LayerSceneState {
        var s = LayerSceneState()
        s.activeID = active?.id ?? 0
        s.transitioning = transitioning
        s.incomingID = transitioning ? (incoming?.id ?? 0) : 0
        s.transitionProgress = transitioning ? lastProgress : 0
        s.hasPending = hasPending
        s.pendingID = hasPending ? (pendingScene?.id ?? 0) : 0
        return s
    }

    /// Advance one frame. `request` is a newly received switch (from the mailbox), if any.
    /// `beat` must be continuous (the engine passes the skip-normalised musical beat, so a multi-beat clock
    /// skip is one beat event); `barOrigin` aligns bar boundaries in that beat space.
    mutating func advance(request: SwitchRequest?, beat: Double, quantum: Double, time: Double,
                          barOrigin: Double = 0) -> (Plan, Retired) {
        var retired = Retired()
        if let request {
            // A newer request supersedes: finish a running transition instantly, drop an unstarted one.
            if transitioning { finishTransition(&retired) }
            if hasPending { retired.add(pendingScene) }
            hasPending = true
            pendingScene = request.scene
            pendingTransition = request.transition
            pendingSince = time
            startBeat = request.transition.startBeat(after: beat, quantum: quantum, origin: barOrigin)
        }
        if hasPending {
            let due = beat >= startBeat - 1e-9 || time - pendingSince >= Self.maxWaitSeconds
            if due {
                hasPending = false
                let scene = pendingScene
                let tr = pendingTransition
                pendingScene = nil
                if tr.kind == .cut || tr.durationBeats <= 0 || active == nil && scene == nil {
                    retired.add(active)
                    active = scene
                    activeSince = time
                } else {
                    transitioning = true
                    lastProgress = 0
                    incoming = scene
                    incomingSince = time
                    transition = tr
                    if beat < startBeat { startBeat = beat }  // started by the wait timeout: count from now
                    startTime = time
                }
            }
        }
        if transitioning {
            let byBeat = (beat - startBeat) / max(transition.durationBeats, 1e-6)
            let byTime = (time - startTime) / Self.maxTransitionSeconds
            let p = max(byBeat, byTime)
            if p >= 1 {
                finishTransition(&retired)
            } else {
                lastProgress = Float(max(p, 0))
                return (.blend(from: active, fromTime: time - activeSince, to: incoming, toTime: time - incomingSince,
                               progress: Float(max(p, 0)), kind: transition.kind, softness: transition.softness), retired)
            }
        }
        if let a = active { return (.single(a, sceneTime: time - activeSince), retired) }
        return (.empty, retired)
    }

    private mutating func finishTransition(_ retired: inout Retired) {
        retired.add(active)
        active = incoming
        activeSince = incomingSince
        incoming = nil
        transitioning = false
    }
}
