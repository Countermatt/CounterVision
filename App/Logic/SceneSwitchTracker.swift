// Tracks which scene is actually on screen vs. pending on the scene layer, so the app never schedules the
// scene that is already active (an A→A crossfade would encode one instance twice per frame). The engine
// has no "active scene" query, so pending switches are promoted when their quantised start + duration has
// passed (beat), with a time fallback matching LayerTimeline's safety limits (8 s wait + 16 s transition).
import VisEngine

struct SceneSwitchTracker: Sendable, Equatable {
    enum Decision: Equatable, Sendable {
        case none
        case schedule(SceneTransition)
        /// The operator went back to the scene that is still on screen before the pending one started:
        /// supersede the pending request by re-scheduling the active scene with an immediate cut
        /// (a cut A→A never double-encodes).
        case cancelPending
    }

    private(set) var active: String?
    private(set) var pending: String?
    private var pendingStart = 0.0
    private var pendingDone = 0.0
    private var pendingSince = 0.0
    static let maxSeconds = 24.0

    mutating func update(beat: Double, time: Double) {
        guard let p = pending else { return }
        if (beat.isFinite && beat >= pendingDone) || time - pendingSince >= Self.maxSeconds {
            active = p
            pending = nil
        }
    }

    mutating func request(_ scene: String, transition: SceneTransition, beat: Double, quantum: Double, time: Double) -> Decision {
        update(beat: beat, time: time)
        if scene == pending { return .none }
        // A pending switch that already started will be finished instantly by the engine when superseded.
        if let p = pending, beat.isFinite, beat >= pendingStart { active = p; pending = nil }
        if scene == active {
            if pending != nil { pending = nil; return .cancelPending }
            return .none
        }
        let b = beat.isFinite ? beat : 0
        let q = quantum.isFinite && quantum >= 1 ? quantum : 4
        pending = scene
        pendingStart = transition.startBeat(after: b, quantum: q)
        pendingDone = pendingStart + (transition.kind == .cut ? 0 : transition.durationBeats)
        pendingSince = time
        return .schedule(transition)
    }
}
