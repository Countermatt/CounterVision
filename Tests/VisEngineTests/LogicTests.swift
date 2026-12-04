import Foundation
import Testing
import Metal
@testable import VisEngine

final class DummyScene: VisualScene, @unchecked Sendable {
    let name: String
    init(_ n: String) { name = n }
    var parameters: [SceneParameter] { [] }
    func prepare(_ context: ScenePrepareContext) throws {}
    func encode(into commandBuffer: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {}
}

@Suite struct QualityGovernorTests {
    @Test func overBudgetStepsDownAndRecoveryStepsUpWithHysteresis() {
        var g = QualityGovernor()
        let budget = 16.67
        for _ in 0..<5 { g.add(gpuMs: 14.5, budgetMs: budget) }     // 87 %: not yet (needs 6)
        #expect(g.level == 0)
        g.add(gpuMs: 14.5, budgetMs: budget)
        #expect(g.level == 1)
        // Sustained overload keeps stepping down through every rung (cooldown between steps).
        for _ in 0..<400 { g.add(gpuMs: 20, budgetMs: budget) }
        #expect(g.level == QualityGovernor.ladder.count - 1)
        // Order: resolution first, then scene quality, then post-FX.
        let L = QualityGovernor.ladder
        let firstQualityDrop = L.firstIndex { $0.sceneQuality < 2 } ?? 0
        let firstPostOff = L.firstIndex { !$0.postFX } ?? 0
        let firstResDrop = L.firstIndex { $0.resolutionScale < 1 } ?? 0
        #expect(firstResDrop < firstQualityDrop && firstQualityDrop < firstPostOff)

        // Hysteresis band (50–80 %): no change at all.
        let lvl = g.level
        for _ in 0..<1000 { g.add(gpuMs: 11, budgetMs: budget) }    // 66 %
        #expect(g.level == lvl)
        // Stable and light: one step up only after 180 frames + cooldown.
        for _ in 0..<179 { g.add(gpuMs: 5, budgetMs: budget) }
        #expect(g.level == lvl)
        for _ in 0..<10 { g.add(gpuMs: 5, budgetMs: budget) }
        #expect(g.level == lvl - 1)
    }

    @Test func twoMissedFramesStepDownImmediately() {
        var g = QualityGovernor()
        g.add(gpuMs: 18, budgetMs: 16.67)
        g.add(gpuMs: 18, budgetMs: 16.67)
        #expect(g.level == 1)
    }

    @Test func oscillationDoublesTheUpDwell() {
        var g = QualityGovernor()
        for _ in 0..<2 { g.add(gpuMs: 20, budgetMs: 16.67) }       // down to 1
        for _ in 0..<200 { g.add(gpuMs: 5, budgetMs: 16.67) }      // up to 0
        #expect(g.level == 0)
        for _ in 0..<20 { g.add(gpuMs: 20, budgetMs: 16.67) }      // down again right after (oscillation)
        #expect(g.level >= 1)
        let lvl = g.level
        for _ in 0..<200 { g.add(gpuMs: 5, budgetMs: 16.67) }      // 180 no longer enough
        #expect(g.level == lvl)
        for _ in 0..<200 { g.add(gpuMs: 5, budgetMs: 16.67) }      // 360 is
        #expect(g.level == lvl - 1)
    }
}

extension QualityGovernorTests {
    /// Measured: a light scene (6 ms) with 2-frame 20 ms hitches every 200 frames cycled L0↔L1 forever (180
    /// level changes in 10 min, each one a resolution change): the backoff window (120) was shorter than the
    /// minimum up dwell (192). Now the backoff fires, and while it is active short bursts no longer step down
    /// (no ratchet to emergency): the level settles at ≤ 1 with a handful of changes.
    @Test func periodicHitchesDoNotCycleOrRatchet() {
        var g = QualityGovernor()
        #expect(g.tuning.oscillationWindow > g.tuning.upFrames + g.tuning.cooldownFrames)
        var changes = 0, framesBelowL1 = 0, last = 0
        for f in 0..<36000 {
            let full = 6.0, s = g.step
            var ms = full * Double(s.resolutionScale * s.resolutionScale) * pow(0.8, Double(2 - s.sceneQuality))
            if f % 200 < 2 { ms = 20 }
            g.add(gpuMs: ms, budgetMs: 1000.0 / 60)
            if g.level != last { changes += 1; last = g.level }
            if g.level > 1 { framesBelowL1 += 1 }
        }
        #expect(changes <= 6, "\(changes) level changes")
        #expect(g.level <= 1)
        #expect(framesBelowL1 == 0)
    }

    /// Sustained overload still steps down while the backoff is active (only short bursts are ignored).
    @Test func backoffStillStepsDownUnderSustainedLoad() {
        var g = QualityGovernor()
        for _ in 0..<2 { g.add(gpuMs: 20, budgetMs: 16.67) }
        for _ in 0..<192 { g.add(gpuMs: 5, budgetMs: 16.67) }
        #expect(g.level == 0)
        for _ in 0..<14 { g.add(gpuMs: 20, budgetMs: 16.67) }
        #expect(g.level == 1 && g.backoffActive)
        let l = g.level
        for _ in 0..<12 + 6 { g.add(gpuMs: 20, budgetMs: 16.67) }
        #expect(g.level == l + 1)
    }

    /// Backoff relaxes after `relaxFrames` at level 0.
    @Test func backoffRelaxesAtTheTop() {
        var g = QualityGovernor()
        for _ in 0..<2 { g.add(gpuMs: 20, budgetMs: 16.67) }
        for _ in 0..<192 { g.add(gpuMs: 5, budgetMs: 16.67) }
        for _ in 0..<14 { g.add(gpuMs: 20, budgetMs: 16.67) }
        #expect(g.backoffActive)
        for _ in 0..<2400 { g.add(gpuMs: 5, budgetMs: 16.67) }     // back up (372) and 30 s at the top
        #expect(g.level == 0 && !g.backoffActive)
    }

    /// While the engine holds a scale-down (substitute rendered), the 80 % trigger is off: a substitute that
    /// fits (≤ 100 %) does not make the governor run ahead; frames over the budget still step down.
    @Test func holdingDownscaleOnlyStepsOnOverBudget() {
        var g = QualityGovernor()
        for _ in 0..<2 { g.add(gpuMs: 20, budgetMs: 16.67) }
        #expect(g.level == 1)
        for _ in 0..<600 { g.add(gpuMs: 15.5, budgetMs: 16.67, holdingDownscale: true) }   // 93 %: fits
        #expect(g.level == 1)
        for _ in 0..<14 { g.add(gpuMs: 18, budgetMs: 16.67, holdingDownscale: true) }      // over: steps
        #expect(g.level == 2)
        for _ in 0..<20 { g.add(gpuMs: 15.5, budgetMs: 16.67) }                            // not holding: 80 % rule
        #expect(g.level == 3)
    }

    /// rt-review B1: while a scale-down is held, isolated or alternating over-budget frames (never 2 or 6 in a
    /// row) still step down: ≥ 3 over the budget within the last 60 frames, also while the backoff is active.
    @Test func holdingStepsDownOnScatteredOverBudgetFramesEvenUnderBackoff() {
        for (name, pattern) in [("1 over / 1 under", [true, false]), ("5 over / 1 under", [true, true, true, true, true, false]),
                                ("1 over / 9 under", [true] + Array(repeating: false, count: 9))] {
            for backoff in [false, true] {
                var g = QualityGovernor()
                if backoff {
                    for _ in 0..<2 { g.add(gpuMs: 20, budgetMs: 16.67) }
                    for _ in 0..<192 { g.add(gpuMs: 5, budgetMs: 16.67) }
                    for _ in 0..<14 { g.add(gpuMs: 20, budgetMs: 16.67) }
                    #expect(g.backoffActive)
                }
                for _ in 0..<12 { g.add(gpuMs: 15, budgetMs: 16.67, holdingDownscale: true) }   // cooldown over
                let l = g.level
                var steppedAt: Int?
                for f in 0..<60 where steppedAt == nil {
                    g.add(gpuMs: pattern[f % pattern.count] ? 17.5 : 15, budgetMs: 16.67, holdingDownscale: true)
                    if g.level > l { steppedAt = f }
                }
                #expect(steppedAt != nil && (steppedAt ?? 99) <= 21, "\(name), backoff \(backoff): stepped at \(steppedAt ?? -1)")
            }
        }
        // …but 2-frame hitches every 200 frames while holding never reach 3 in 60.
        var g = QualityGovernor()
        for _ in 0..<2 { g.add(gpuMs: 20, budgetMs: 16.67) }
        let l = g.level
        for f in 0..<2000 { g.add(gpuMs: f % 200 < 2 ? 20 : 12, budgetMs: 16.67, holdingDownscale: true) }
        #expect(g.level == l)
    }

    /// rt-review B1-residual: NOT holding, backoff active (which needs 6 consecutive over-budget frames for the
    /// fast path): a kick-synced effect [3 over, 15 under] every beat (≈ 200 BPM) still steps down (window rule).
    @Test func kickSyncedOverBudgetStepsDownUnderBackoffWithoutHold() {
        var g = QualityGovernor()
        for _ in 0..<2 { g.add(gpuMs: 20, budgetMs: 16.67) }
        for _ in 0..<192 { g.add(gpuMs: 5, budgetMs: 16.67) }
        for _ in 0..<14 { g.add(gpuMs: 20, budgetMs: 16.67) }
        #expect(g.backoffActive && g.level == 1)
        for _ in 0..<12 { g.add(gpuMs: 10, budgetMs: 16.67) }     // cooldown over
        var steppedAt: Int?
        for f in 0..<120 where steppedAt == nil {
            g.add(gpuMs: f % 18 < 3 ? 20 : 10, budgetMs: 16.67)
            if g.level > 1 { steppedAt = f }
        }
        #expect(steppedAt != nil && (steppedAt ?? 999) <= 3, "stepped at \(steppedAt ?? -1)")
    }

    /// Tuning is clamped (one bit per frame in a UInt64; threshold within the window).
    @Test func heldWindowTuningIsClamped() {
        var t = QualityGovernor.Tuning()
        t.heldWindowFrames = 500
        t.heldOverFrames = 900
        var g = QualityGovernor(tuning: t)
        #expect(g.tuning.heldWindowFrames == 64 && g.tuning.heldOverFrames == 64)
        t.heldWindowFrames = 0
        t.heldOverFrames = 0
        g = QualityGovernor(tuning: t)
        #expect(g.tuning.heldWindowFrames == 1 && g.tuning.heldOverFrames == 1)
        g.add(gpuMs: 20, budgetMs: 16.67)
        #expect(g.level == 1)
    }

    /// A refresh-rate change clears the windowed history (ratios against another budget).
    @Test func budgetChangeClearsTheHistory() {
        var g = QualityGovernor()
        g.add(gpuMs: 10, budgetMs: 8.33)                           // 120 Hz: over
        g.add(gpuMs: 5, budgetMs: 8.33)
        g.add(gpuMs: 10, budgetMs: 8.33)                           // over (2 in the window)
        #expect(g.recentMaxRatio > 1 && g.overBudgetRecently)
        g.add(gpuMs: 10, budgetMs: 16.67)                          // 60 Hz: history cleared, 60 % fits
        #expect(!g.overBudgetRecently && g.recentMaxRatio < 1)
        g.add(gpuMs: 20, budgetMs: 16.67)
        #expect(g.level == 0, "only 1 over-budget frame since the budget changed")
    }

    /// `noteScaleApplied` (held scale-up applied): up dwell, oscillation window and cooldown restart then.
    @Test func noteScaleAppliedRestartsTheUpDwell() {
        var g = QualityGovernor()
        for _ in 0..<2 { g.add(gpuMs: 20, budgetMs: 16.67) }
        for _ in 0..<14 { g.add(gpuMs: 20, budgetMs: 16.67) }
        for _ in 0..<192 { g.add(gpuMs: 3, budgetMs: 16.67) }
        #expect(g.level == 1)
        for _ in 0..<1000 { g.add(gpuMs: 3, budgetMs: 16.67, holdingUpscale: true) }   // long held scale-up
        g.noteScaleApplied()
        let changes = g.changes
        for _ in 0..<191 { g.add(gpuMs: 3, budgetMs: 16.67) }
        #expect(g.level == 1 && g.changes == changes, "no up-step on the dwell counted during the hold")
        for _ in 0..<2 { g.add(gpuMs: 3, budgetMs: 16.67) }
        #expect(g.level == 0)
        // A step down soon after the applied scale-up counts as an oscillation (backoff).
        for _ in 0..<12 { g.add(gpuMs: 3, budgetMs: 16.67) }
        for _ in 0..<2 { g.add(gpuMs: 20, budgetMs: 16.67) }
        #expect(g.level == 1 && g.backoffActive)
    }

    /// Held scale-up: no further step up while it waits (the cheap substitute would run the level ahead).
    @Test func holdingUpscaleSuppressesUpSteps() {
        var g = QualityGovernor()
        for _ in 0..<2 { g.add(gpuMs: 20, budgetMs: 16.67) }
        for _ in 0..<14 { g.add(gpuMs: 20, budgetMs: 16.67) }
        #expect(g.level == 2)
        for _ in 0..<192 { g.add(gpuMs: 3, budgetMs: 16.67) }
        #expect(g.level == 1)
        for _ in 0..<1000 { g.add(gpuMs: 3, budgetMs: 16.67, holdingUpscale: true) }
        #expect(g.level == 1)
    }

    /// A release always starts a cooldown, also when the applied level equals the governor's.
    @Test func rebaseAlwaysStartsACooldown() {
        var g = QualityGovernor()
        for _ in 0..<2 { g.add(gpuMs: 20, budgetMs: 16.67) }
        for _ in 0..<12 { g.add(gpuMs: 5, budgetMs: 16.67) }       // cooldown over
        let changes = g.changes
        g.rebase(level: g.level)
        #expect(g.changes == changes)
        for _ in 0..<g.tuning.cooldownFrames { g.add(gpuMs: 20, budgetMs: 16.67) }
        #expect(g.level == 1, "in-flight frames ignored during the cooldown")
        for _ in 0..<2 { g.add(gpuMs: 20, budgetMs: 16.67) }
        #expect(g.level == 2)
    }

    /// Release of a held scale-down: the first ladder step below the held scale that is no more expensive than
    /// the substitute in any dimension.
    @Test func releaseLevelIsTheFirstRungActuallyNeeded() {
        let L = QualityGovernor.ladder
        func rel(_ l: Int, _ s: Float, _ r: Double = 0.9) -> Int { QualityGovernor.releaseLevel(level: l, heldScale: s, ratio: r) }
        #expect(rel(1, 1.0) == 3)     // substitute 1.0 q1 → 0.7 q1
        #expect(rel(2, 1.0) == 4)     // 1.0 q0 → 0.7 q0
        #expect(rel(3, 1.0) == 5)     // 1.0 q0 no FX → 0.7 q0 no FX
        #expect(rel(6, 1.0) == 5)     // stepped to 0.5 during a shortfall: 0.7 is the first rung needed
        #expect(rel(2, 0.85) == 3)    // substitute 0.85 q1 → 0.7 q1
        #expect(rel(6, 0.7) == 6)
        // rt-review M1: a substitute far over budget skips rungs that would still be over (pixel-scaled estimate).
        #expect(rel(6, 1.0, 1.5) == 5)        // 1.5 × 0.49 = 0.74 < 0.8
        #expect(rel(6, 1.0, 2.5) == 6)        // 2.5 × 0.49 = 1.23 → 0.5: 2.5 × 0.25 = 0.63
        #expect(rel(1, 1.0, 1.8) == 6)        // L3 (0.7 q1): 0.88 → L6
        for l in 1..<L.count {
            for s: Float in [1.0, 0.85, 0.7] where L[l].resolutionScale < s {
                let r = rel(l, s)
                let sub = QualityGovernor.heldStep(level: l, heldScale: s).step
                #expect(L[r].resolutionScale < s)
                #expect(QualityGovernor.nonResolutionDepth(L[r]) >= QualityGovernor.nonResolutionDepth(sub))
            }
        }
    }
}

@Suite struct LayerTimelineTests {
    func scene(_ n: String) -> PreparedScene { PreparedScene(scene: DummyScene(n), id: 0) }

    @Test func swapNeverLeavesTheLayerEmpty() {
        var t = LayerTimeline()
        let a = scene("a"), b = scene("b")
        var (plan, _) = t.advance(request: SwitchRequest(scene: a, transition: .immediateCut), beat: 0.2, quantum: 4, time: 0)
        guard case .single(let s, _) = plan else { Issue.record("expected a"); return }
        #expect(s === a)
        // Request b quantised to the next beat: a keeps rendering until beat 1.
        (plan, _) = t.advance(request: SwitchRequest(scene: b, transition: .crossfade(beats: 2)), beat: 0.5, quantum: 4, time: 0.1)
        if case .single(let s, _) = plan { #expect(s === a) } else { Issue.record("a must keep rendering") }
        (plan, _) = t.advance(request: nil, beat: 0.99, quantum: 4, time: 0.2)
        if case .single(let s, _) = plan { #expect(s === a) } else { Issue.record("a must keep rendering") }
        (plan, _) = t.advance(request: nil, beat: 2.0, quantum: 4, time: 0.5)
        if case .blend(let f, _, let to, _, let p, let k, _) = plan {
            #expect(f === a && to === b && abs(p - 0.5) < 1e-6 && k == .crossfade)
        } else { Issue.record("expected blend") }
        var retired: LayerTimeline.Retired
        (plan, retired) = t.advance(request: nil, beat: 3.0, quantum: 4, time: 0.8)
        if case .single(let s, _) = plan { #expect(s === b) } else { Issue.record("expected b") }
        #expect(retired.a === a)
    }

    @Test func newerRequestSupersedes() {
        var t = LayerTimeline()
        let a = scene("a"), b = scene("b"), c = scene("c")
        _ = t.advance(request: SwitchRequest(scene: a, transition: .immediateCut), beat: 0, quantum: 4, time: 0)
        _ = t.advance(request: SwitchRequest(scene: b, transition: SceneTransition(.cut, quantize: .bar)), beat: 0.5, quantum: 4, time: 0)
        let (plan, retired) = t.advance(request: SwitchRequest(scene: c, transition: .cutOnBeat), beat: 0.6, quantum: 4, time: 0.1)
        #expect(retired.a === b, "unstarted b is dropped")
        if case .single(let s, _) = plan { #expect(s === a) } else { Issue.record("a until the beat") }
        let (p2, _) = t.advance(request: nil, beat: 1.0, quantum: 4, time: 0.2)
        if case .single(let s, _) = p2 { #expect(s === c) } else { Issue.record("c on beat 1") }
    }

    @Test func stalledClockStillSwapsAfterTimeout() {
        var t = LayerTimeline()
        let a = scene("a"), b = scene("b")
        _ = t.advance(request: SwitchRequest(scene: a, transition: .immediateCut), beat: 0.5, quantum: 4, time: 0)
        _ = t.advance(request: SwitchRequest(scene: b, transition: .cutOnBeat), beat: 0.5, quantum: 4, time: 0)
        let (p, _) = t.advance(request: nil, beat: 0.5, quantum: 4, time: LayerTimeline.maxWaitSeconds + 0.01)
        if case .single(let s, _) = p { #expect(s === b) } else { Issue.record("timeout swap") }
    }
}

@Suite struct DisplayDriverLogicTests {
    @Test func watchdogRecreatesLinkWhenCommitsStop() {
        var w = DisplayLinkWatchdog()
        var n: UInt64 = 0
        var t = 0.0
        func chk(_ c: UInt64, _ now: Double, timeouts: Int = 0, ping: Double? = nil, active: Bool = true) -> DisplayLinkWatchdog.Action {
            w.check(committedFrames: c, consecutiveTimeouts: timeouts, pingAge: ping, now: now, active: active)
        }
        for _ in 0..<40 { n += 6; t += 0.1; let a = chk(n, t); #expect(a == .none) }
        do { let a = chk(n, t + 0.3); #expect(a == .none) }               // 0.3 s without commits: not yet
        do { let a = chk(n, t + 0.5); #expect(a == .recreateLink) }       // 0.5 s: recreate the link
        do { let a = chk(n, t + 0.8); #expect(a == .none) }               // backoff
        do { let a = chk(n, t + 1.5); #expect(a == .recreateLink) }       // still dead after 1 s: again
        do { let a = chk(n + 1, t + 2.0); #expect(a == .none) }
        do { let a = chk(n + 1, t + 9, active: false); #expect(a == .none) }  // stopped: never acts
    }

    @Test func watchdogEscalatesToNewRenderThread() {
        var w = DisplayLinkWatchdog()
        do { let a = w.check(committedFrames: 1, consecutiveTimeouts: 0, pingAge: 0.1, now: 1, active: true); #expect(a == .none) }
        do { let a = w.check(committedFrames: 1, consecutiveTimeouts: 0, pingAge: 0.26, now: 1.2, active: true); #expect(a == .restartThread) }
        do { let a = w.check(committedFrames: 1, consecutiveTimeouts: 0, pingAge: 0.3, now: 1.5, active: true); #expect(a == .none) } // backoff
        var w2 = DisplayLinkWatchdog()
        do { let a = w2.check(committedFrames: 5, consecutiveTimeouts: 9, pingAge: nil, now: 1, active: true); #expect(a == .none) }
        do { let a = w2.check(committedFrames: 5, consecutiveTimeouts: 10, pingAge: nil, now: 1.1, active: true); #expect(a == .restartThread) }
    }

    @Test func attachWaitsForVisibleWindowPlusSettle() {
        var g = DisplayAttachGate()
        do { let r = g.evaluate(windowReady: false, now: 0); #expect(r == .wait) }
        do { let r = g.evaluate(windowReady: true, now: 0.5); #expect(r == .wait) }
        do { let r = g.evaluate(windowReady: false, now: 0.6); #expect(r == .wait) }          // flicker resets the settle
        do { let r = g.evaluate(windowReady: true, now: 0.7); #expect(r == .wait) }
        do { let r = g.evaluate(windowReady: true, now: 0.95); #expect(r == .attach) }
        var g2 = DisplayAttachGate()
        _ = g2.evaluate(windowReady: false, now: 0)
        do { let r = g2.evaluate(windowReady: false, now: 5.1); #expect(r == .attachAnyway) }
    }
}
