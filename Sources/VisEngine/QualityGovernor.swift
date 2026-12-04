// RT-SAFE: value type, owned by the render thread. No allocation.

/// One rung of the degradation ladder (P0 R6): internal resolution → scene quality → post-FX.
public struct QualityStep: Sendable, Equatable {
    public var resolutionScale: Float
    /// 2 = high, 1 = medium, 0 = low (scenes cut particles / iterations).
    public var sceneQuality: Int
    public var postFX: Bool
    public init(resolutionScale: Float, sceneQuality: Int, postFX: Bool) {
        self.resolutionScale = resolutionScale
        self.sceneQuality = sceneQuality
        self.postFX = postFX
    }
}

/// Watches GPU frame time and steps the quality ladder down quickly / up slowly (hysteresis).
public struct QualityGovernor: Sendable {
    public static let ladder: [QualityStep] = [
        .init(resolutionScale: 1.0, sceneQuality: 2, postFX: true),   // 0: full
        .init(resolutionScale: 0.85, sceneQuality: 2, postFX: true),  // 1
        .init(resolutionScale: 0.7, sceneQuality: 2, postFX: true),   // 2
        .init(resolutionScale: 0.7, sceneQuality: 1, postFX: true),   // 3: fewer particles
        .init(resolutionScale: 0.7, sceneQuality: 0, postFX: true),   // 4
        .init(resolutionScale: 0.7, sceneQuality: 0, postFX: false),  // 5: skip post-FX
        .init(resolutionScale: 0.5, sceneQuality: 0, postFX: false),  // 6: emergency
    ]

    public struct Tuning: Sendable {
        /// Step down when GPU time exceeds this fraction of the frame budget…
        public var downFraction = 0.80
        /// …for this many consecutive frames.
        public var downFrames = 6
        /// Step down immediately after this many consecutive frames over the full budget. Off while a scale-down
        /// is held (only the window rule, `heldOverFrames`, applies then); widened to `downFrames` (6) while the
        /// oscillation backoff is active.
        public var overBudgetFrames = 2
        /// Step up only after GPU time stays below this fraction…
        public var upFraction = 0.50
        /// …for this many consecutive frames (3 s at 60 Hz).
        public var upFrames = 180
        /// Frames to ignore after a change (old-quality frames still in flight).
        public var cooldownFrames = 12
        /// Oscillation backoff: if a step up is followed by a step down within this many frames, the
        /// required up dwell doubles (capped at `maxUpFrames`). Must exceed the minimum up dwell
        /// (`upFrames + cooldownFrames` = 192) or a periodic hitch cycles the level forever without ever
        /// triggering it (measured: 2-frame hitches every 200 frames → L0↔L1 every 200 frames).
        public var oscillationWindow = 240
        public var maxUpFrames = 1800
        /// While the backoff is active, short over-budget bursts (`overBudgetFrames`) no longer step down: only
        /// sustained load (`downFrames` consecutive frames over `downFraction`) does. Otherwise each later hitch
        /// ratchets one rung lower (the longer up dwell never completes between hitches) down to emergency.
        /// The backoff relaxes after `relaxFrames` frames at level 0 without a step down.
        public var relaxFrames = 1800
        /// In EVERY state (held scale-down or not, backoff or not): step down when at least this many of the last
        /// `heldWindowFrames` counted frames were over the full budget, consecutive or not (rt-review B1: isolated,
        /// alternating or kick-synced over-budget frames must not persist). Tolerance: ≤ `heldOverFrames` − 1
        /// (= 2) over-budget frames per `heldWindowFrames` (60) counted frames, indefinitely. Clamped in `init` to
        /// 1 ≤ window ≤ 64 (one bit per frame in a UInt64) and 1 ≤ heldOverFrames ≤ window.
        public var heldOverFrames = 3
        public var heldWindowFrames = 60
        /// Cooldown after a release forced by the shortfall bound (`rebase(level:shortRelease: true)`): the next
        /// rung must follow quickly if the pixel-scaled estimate was optimistic (fixed-cost scenes). ≥ frames in
        /// flight + 1 (the engine keeps at most 3 in flight), so the held substitute's frames are still skipped.
        public var releaseCooldownFrames = 4
        public init() {}
    }

    public private(set) var level = 0
    public var step: QualityStep { Self.ladder[level] }
    public let tuning: Tuning
    private var overCount = 0
    private var overBudgetCount = 0
    private var underCount = 0
    private var cooldown = 0
    private var requiredUp: Int
    private var framesSinceUp = Int.max / 2
    private var framesAtTop = 0
    public private(set) var changes = 0
    /// Ratio GPU time / budget of the last frame fed (diagnostics).
    public private(set) var lastRatio = 0.0
    /// Over-the-full-budget history, one bit per counted frame (bit 0 = newest). Value type, no allocation.
    private var overHistory: UInt64 = 0
    private var lastBudgetMs = 0.0
    /// Ratios of the last 8 frames counted (not cooldown), for release decisions (`recentMaxRatio`).
    private var recentRatios = SIMD8<Double>(repeating: 0)
    private var recentIndex = 0
    /// Largest GPU/budget ratio of the last 8 counted frames since the last change: release decisions use this,
    /// not one noisy frame. Falls back to the last frame fed when no frame was counted since (cooldown).
    public var recentMaxRatio: Double { recentIndex > 0 ? recentRatios.max() : lastRatio }
    /// Some counted frame since the last change was over the full budget (shortfall-bound release gate).
    public var overBudgetRecently: Bool { overHistory != 0 || (recentIndex > 0 && recentRatios.max() > 1) }
    /// True while the oscillation backoff is in force (up dwell longer than `upFrames`).
    public var backoffActive: Bool { requiredUp > tuning.upFrames }

    public init(tuning: Tuning = Tuning()) {
        var t = tuning
        t.heldWindowFrames = min(max(t.heldWindowFrames, 1), 64)
        t.heldOverFrames = min(max(t.heldOverFrames, 1), t.heldWindowFrames)
        // ≥ 3: the engine keeps up to 3 frames in flight (the held substitute's); never above the normal cooldown
        // (tests that set cooldownFrames = 0 get 0).
        t.releaseCooldownFrames = min(max(t.releaseCooldownFrames, 3), max(t.cooldownFrames, 0))
        self.tuning = t
        requiredUp = t.upFrames
    }

    /// Feed one completed frame's GPU time. Returns true if the level changed.
    /// Step down on: `overBudgetFrames` consecutive frames over the full budget (`downFrames` while the backoff
    /// is active) or `downFrames` consecutive frames over `downFraction` (both not while holding a scale-down),
    /// or ≥ `heldOverFrames` of the last `heldWindowFrames` counted frames over the full budget (always).
    /// `holdingDownscale`: the engine rendered a held substitute for the last scale-down (resolution kept, see
    /// `RenderEngine.resolveStep`). While it fits the budget (ratio ≤ 1) the governor does not step further
    /// (the 80 % trigger and the consecutive fast path are off); it steps down only when ≥ 3 of the last 60
    /// counted frames (`heldOverFrames` of `heldWindowFrames`) were over the full budget.
    /// `holdingUpscale`: the engine holds a scale-up (renders the lower resolution, cheaper than the level
    /// wanted): no further step up until it applies (see also `noteScaleApplied`).
    @discardableResult
    public mutating func add(gpuMs: Double, budgetMs: Double, holdingDownscale: Bool = false,
                             holdingUpscale: Bool = false) -> Bool {
        framesSinceUp &+= 1
        if level == 0 {
            framesAtTop &+= 1
            if framesAtTop >= tuning.relaxFrames { requiredUp = tuning.upFrames }
        } else {
            framesAtTop = 0
        }
        if cooldown > 0 { cooldown -= 1; return false }
        if budgetMs != lastBudgetMs {          // refresh-rate change: old ratios are against another budget
            if lastBudgetMs != 0 { clearHistory() }
            lastBudgetMs = budgetMs
        }
        let ratio = gpuMs / max(budgetMs, 0.1)
        lastRatio = ratio
        recentRatios[recentIndex & 7] = ratio
        recentIndex &+= 1
        overCount = ratio > tuning.downFraction ? overCount + 1 : 0
        overBudgetCount = ratio > 1.0 ? overBudgetCount + 1 : 0
        underCount = ratio < tuning.upFraction ? underCount + 1 : 0
        let w = tuning.heldWindowFrames
        let mask: UInt64 = w >= 64 ? .max : (UInt64(1) << UInt64(w)) - 1
        overHistory = ((overHistory << 1) | (ratio > 1.0 ? 1 : 0)) & mask

        let fastFrames = backoffActive ? max(tuning.overBudgetFrames, tuning.downFrames) : tuning.overBudgetFrames
        // While holding, only the window rule: a 2-frame hitch on a fitting held substitute must not ratchet the
        // level (each step only changes the substitute; periodic hitches would walk it to the shortfall).
        let down = (!holdingDownscale && (overBudgetCount >= fastFrames || overCount >= tuning.downFrames))
            || overHistory.nonzeroBitCount >= tuning.heldOverFrames
        if down, level < Self.ladder.count - 1 {
            if framesSinceUp < tuning.oscillationWindow {
                requiredUp = min(requiredUp * 2, tuning.maxUpFrames)
                framesSinceUp = Int.max / 2  // count each up→down oscillation once
            }
            level += 1
            framesAtTop = 0
            resetCounters()
            return true
        }
        if underCount >= requiredUp, level > 0, !holdingUpscale {
            level -= 1
            framesSinceUp = 0
            resetCounters()
            return true
        }
        return false
    }

    /// The engine applied a held scale-down (release, see `releaseLevel`), possibly at a different level than
    /// the governor's. Always starts a cooldown (the frames in flight still show the held substitute), also
    /// when the level is unchanged; counts a change only if the level moved. `shortRelease`: released by the
    /// shortfall bound, cooldown `releaseCooldownFrames` (the next rung must follow quickly if still over).
    public mutating func rebase(level newLevel: Int, shortRelease: Bool = false) {
        let l = min(max(newLevel, 0), Self.ladder.count - 1)
        let moved = l != level
        level = l
        framesAtTop = 0
        resetCounters(countChange: moved)
        if shortRelease { cooldown = tuning.releaseCooldownFrames }
    }

    /// The engine applied a governor scale-UP to the render rect (possibly long after the governor decided it,
    /// when the scale-up was held). Restarts the up dwell and the oscillation window from the frame the rect
    /// changed (a step down soon after IS an oscillation, however long the hold lasted), and starts a cooldown:
    /// the under-budget frames counted on the cheaper held substitute do not carry over.
    public mutating func noteScaleApplied() {
        framesSinceUp = 0
        resetCounters(countChange: false)
    }

    // MARK: Held resolution (rt-review 6 M1)

    /// Non-resolution rungs, lightest first: what the ladder gives up besides resolution. A switch, not a
    /// static array (no lazy global initialisation on the render thread).
    static func nonResolutionRung(_ i: Int) -> (sceneQuality: Int, postFX: Bool) {
        switch i {
        case ...0: return (2, true)
        case 1: return (1, true)
        case 2: return (0, true)
        default: return (0, false)
        }
    }
    static var nonResolutionRungCount: Int { 4 }   // computed (no lazy global init on the render thread)
    /// Distinct resolution scales of the ladder, largest first.
    static func resolutionRung(_ i: Int) -> Float {
        switch i {
        case ...0: return 1.0
        case 1: return 0.85
        case 2: return 0.7
        default: return 0.5
        }
    }
    static var resolutionRungCount: Int { 4 }

    /// Index of `s`'s non-resolution part in `nonResolutionRungs` (the most degraded rung it matches).
    static func nonResolutionDepth(_ s: QualityStep) -> Int {
        if !s.postFX { return 3 }
        return s.sceneQuality >= 2 ? 0 : (s.sceneQuality == 1 ? 1 : 2)
    }

    /// Level to apply when a held governor scale-down is released (flash history quiet, or the shortfall bound),
    /// given `ratio` = GPU/budget of the substitute rendered during the hold (recent max): among the ladder steps
    /// below `heldScale` that are no more expensive than the substitute in any dimension (lower resolution,
    /// non-resolution part at least as degraded), the first whose pixel-scaled estimate
    /// `ratio × (scale / heldScale)²` is under `fitFraction` (the 80 % down threshold); the last step if none.
    /// Not `ladder[level]`: that restores scene quality / post-FX and can cost more than the substitute that
    /// fitted (40 ms scene: ladder[2] = 0.7 q2 ≈ 19.6 ms vs the held 1.0 q0 ≈ 13.3 ms), and a level that kept
    /// stepping during a shortfall (to 0.5) can be lower than needed; a substitute > 2× the budget skips 0.7
    /// (rt-review M1: ≈ 0.49 × would still be over). The estimate assumes pixel-bound cost (fixed per-frame
    /// work makes it optimistic; the governor keeps stepping if so).
    static func releaseLevel(level: Int, heldScale: Float, ratio: Double, fitFraction: Double = 0.8) -> Int {
        let sub = heldStep(level: level, heldScale: heldScale).step
        let depth = nonResolutionDepth(sub)
        for l in ladder.indices where ladder[l].resolutionScale < heldScale && nonResolutionDepth(ladder[l]) >= depth {
            let k = Double(ladder[l].resolutionScale / heldScale)
            if ratio * k * k < fitFraction { return l }
        }
        return ladder.count - 1
    }

    /// The step to render while the engine HOLDS the resolution at `heldScale` instead of
    /// `ladder[level].resolutionScale` (a render-rect change would re-base the flash limiter's history, see
    /// `RenderEngine.resolveStep`). Every resolution rung the ladder wanted to drop below `heldScale` is
    /// replaced by the next non-resolution rung (scene quality, then post-FX), so overload still degrades at
    /// once. When the hold ends the step is exactly `ladder[level]` again (no state here: clean way back).
    /// `shortfall` > 0: the non-resolution rungs ran out before covering the wanted degradation (the governor
    /// kept stepping down although everything but resolution was already given up).
    /// Holding a HIGHER scale than wanted only; a held LOWER scale (wanted scale up) keeps `ladder[level]`'s
    /// non-resolution part (already cheaper than wanted).
    static func heldStep(level: Int, heldScale: Float) -> (step: QualityStep, shortfall: Int) {
        let wanted = ladder[min(max(level, 0), ladder.count - 1)]
        var d = 0
        for i in 0..<resolutionRungCount {
            let r = resolutionRung(i)
            if r >= wanted.resolutionScale && r < heldScale { d += 1 }
        }
        let depth = nonResolutionDepth(wanted) + d
        let rung = nonResolutionRung(min(depth, nonResolutionRungCount - 1))
        return (QualityStep(resolutionScale: heldScale, sceneQuality: min(rung.sceneQuality, wanted.sceneQuality),
                            postFX: rung.postFX && wanted.postFX),
                max(0, depth - (nonResolutionRungCount - 1)))
    }

    /// Long stable period at full quality relaxes the oscillation backoff.
    public mutating func relaxBackoff() { requiredUp = tuning.upFrames }

    private mutating func clearHistory() {
        overHistory = 0
        recentRatios = SIMD8(repeating: 0)
        recentIndex = 0
    }

    private mutating func resetCounters(countChange: Bool = true) {
        clearHistory()
        overCount = 0
        overBudgetCount = 0
        underCount = 0
        cooldown = tuning.cooldownFrames
        if countChange { changes += 1 }
    }
}
