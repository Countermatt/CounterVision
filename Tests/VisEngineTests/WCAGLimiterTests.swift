import Foundation
import Testing
import Metal
import Synchronization
import VisCore
@testable import VisEngine

/// Column stripes in UV space (so the pattern keeps its screen position across render-rect changes): over
/// uv.x < `width`, columns `col = floor(uv.x × cols)` with odd index show `on` when `phase` is set; all else black.
final class StripeScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    let name = "stripes"
    let cols: Float, width: Float
    init(cols: Float, width: Float) { self.cols = cols; self.width = width }
    var parameters: [SceneParameter] {
        [SceneParameter("phase", default: 0), SceneParameter("cols", default: cols / 4096, range: 0...4096),
         SceneParameter("width", default: width)]
    }
    static let source = """
    fragment float4 stripe_fragment(VisVertexOut in [[stage_in]], constant SceneParams& p [[buffer(1)]]) {
        uint col = uint(in.uv.x * vis_param(p, 1));
        bool lit = in.uv.x < vis_param(p, 2) && (col & 1u) == 1u && vis_param(p, 0) > 0.5;
        return float4(float3(lit ? 1.0 : 0.0), 1.0);
    }
    """
    func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(source: Self.source, name: "stripes")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "stripe_fragment", pixelFormat: context.pixelFormat)
    }
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(cb, target: target) else { return }
        enc.setRenderPipelineState(pso)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

/// rt-review pass 4 of 976736f + the WCAG flash definition (user decision 2026-11-16). Judged on the OUTPUT with
/// the independent CPU `FlashCounter` (exact WCAG thresholds), plus the limiter's own invariant counter
/// (`limiterUnapproved`: displayed rises it had not approved, must be 0).
@Suite(.serialized) struct WCAGLimiterTests {
    typealias Frame = FlashFrequencyTests.Frame
    static func grey(_ v: Float) -> SIMD3<Float> { SIMD3(v, v, v) }

    // MARK: WCAG definition

    /// Full-screen mid-contrast swing 0.3 ↔ 0.8 (sRGB-encoded grey; relative luminance 0.073 ↔ 0.604) at 10 Hz:
    /// not a flash under the old "crosses 0.5" rule, a WCAG flash now.
    @Test(arguments: [Double(60), Double(120)])
    func midContrastSwingIsLimited(fps: Double) throws {
        let frame: Frame = { i, _, _ in WCAGLimiterTests.grey((i * 10 * 2 / Int(fps)) % 2 == 0 ? 0.3 : 0.8) }
        let free = try FlashFrequencyTests.run([64, 36], fps: fps, bypass: true, frame)
        let r = try FlashFrequencyTests.run([64, 36], fps: fps, frame)
        print(String(format: "[wcag] 0.3↔0.8 10 Hz @%.0f: unlimited %.2f (max %d transitions/s) → limited %.2f (max %d/s), dimmed %d, min gain %.3f",
                     fps, free.fraction, free.maxRate, r.fraction, r.maxRate, r.dimmed, r.minGain))
        #expect(free.fraction >= 0.25)
        #expect(r.fraction < 0.25)
        #expect(r.maxRate <= 6, "≤ 3 flashes in any second: \(r.maxRate) transitions")
        #expect(r.dimmed > 0)
        #expect(r.unapproved == 0)
    }

    /// Saturated red ↔ black at 10 Hz. Dark red (sRGB 0.665: Y 0.085 < 0.1, so ONLY the red rule applies; q 0.4)
    /// and full red (Y 0.21: both rules).
    @Test(arguments: [Float(0.665), Float(1)])
    func redBlackFlashIsLimited(red: Float) throws {
        let frame: Frame = { i, _, _ in (i / 3) % 2 == 0 ? SIMD3(red, 0, 0) : .zero }
        let free = try FlashFrequencyTests.run([64, 36], fps: 60, bypass: true, frame)
        let r = try FlashFrequencyTests.run([64, 36], fps: 60, frame)
        print(String(format: "[wcag] red %.3f ↔ black 10 Hz: unlimited %.2f (max %d/s) → limited %.2f (max %d/s), dimmed %d, min gain %.3f",
                     red, free.fraction, free.maxRate, r.fraction, r.maxRate, r.dimmed, r.minGain))
        #expect(free.fraction >= 0.25, "counter must see the red flash")
        #expect(r.fraction < 0.25)
        #expect(r.maxRate <= 6)
        #expect(r.dimmed > 0)
        #expect(r.unapproved == 0)
    }

    /// Equal relative luminance hue change at 10 Hz: green (0, 0.663, 0) ↔ magenta (1, 0, 1), both Y ≈ 0.284,
    /// neither saturated red (R − G − B ≤ 0): not a flash, never dimmed.
    @Test func equalLuminanceHueChangeIsNotLimited() throws {
        let g = WCAG.encoded(0.2848 / 0.7152)
        let frame: Frame = { i, _, _ in (i / 3) % 2 == 0 ? SIMD3(0, g, 0) : SIMD3(1, 0, 1) }
        let r = try FlashFrequencyTests.run([64, 36], fps: 60, frame)
        print(String(format: "[wcag] green %.3f ↔ magenta 10 Hz: counter %.2f (max %d/s), dimmed %d", g, r.fraction, r.maxRate, r.dimmed))
        #expect(r.dimmed == 0)
        #expect(r.maxRate == 0, "no WCAG transition at all")
    }

    // MARK: B1a — dimming-induced joins

    /// Region A (x < 48: 40 %) makes 3 onsets, is held on, then phase-reverses a 4 px checkerboard at 5 Hz;
    /// region B (48 ≤ x < 84: 30 %) is a 5 Hz black/white block from the hold on, forcing dimming (which makes A
    /// fall and rise again: those rises are budgeted like any other). Pixels with > 3 flashes/s < 25 %.
    @Test(arguments: [SIMD3<Float>(0.95, 0.95, 0.95), SIMD3<Float>(1, 0, 0)])
    func dimmingInducedJoinsKeepTheAreaRule(colour: SIMD3<Float>) throws {
        let frame: Frame = { i, x, y in
            if x < 48 {
                if i < 36 { return (i / 6) % 2 == 0 ? colour : .zero }            // 3 onsets
                if i < 90 { return colour }                                        // held on
                let rev = ((i - 90) / 6) % 2 == 1                                  // 5 Hz checker reversal
                return (((x / 4 + y / 4) % 2 == 0) != rev) ? colour : .zero
            }
            if x < 84, i >= 36 { return WCAGLimiterTests.grey(((i - 36) / 6) % 2 == 0 ? 1 : 0) }
            return .zero
        }
        for fps in [60.0, 120.0] {
            let free = try FlashFrequencyTests.run([120, 36], fps: fps, seconds: 4, bypass: true, frame)
            let r = try FlashFrequencyTests.run([120, 36], fps: fps, seconds: 4, frame)
            print(String(format: "[wcag] B1a join (A %@) @%.0f: unlimited %.2f → limited %.2f (max %d/s), dimmed %d, min gain %.3f, recovery frames %u, unapproved %u",
                         "\(colour)", fps, free.fraction, r.fraction, r.maxRate, r.dimmed, r.minGain, r.recoverFrames, r.unapproved))
            #expect(free.fraction >= 0.25)
            #expect(r.recoverFrames == 0, "rt-review 5 M3: normal operation never reaches recovery")
            #expect(r.fraction < 0.25, "\(colour) @\(fps): \(r.fraction)")
            #expect(r.unapproved == 0)
        }
    }

    // MARK: B1b — render-rect change

    /// Odd columns of the left 48 % flash at 10 Hz at full resolution (24 % of the pixels: just under the area
    /// fraction, so they may stay over budget). Then the render rect halves (2× → 1×): every half-res pixel
    /// covers one flashing column, so the region renders as 48 % flashing. The merged state carries the
    /// over-budget columns into every merged pixel (V jumps to ~48 %) and recovery dims until V decays.
    @Test func rectChangeTwoToOneInColumnStripes() throws {
        let h = try GPUHarness(internal: [128, 72], bpm: 175)
        h.engine.controls.autoQuality = false
        h.engine.controls.forcedQuality = 0
        h.engine.testImmediateScale.store(true, ordering: .relaxed)   // exercise the merge, not the deferral
        let p = try h.prepareAndShow(StripeScene(cols: 128, width: 0.48))
        let counter = FlashCounter(fps: 60)
        var maxFlaggedAfter: Float = 0
        var dimmedAfter = 0
        var recoverySpan: (Int, Int)?, minGainRecovering: Float = 1
        for i in 0..<300 {
            if i == 120 { h.engine.controls.forcedQuality = 6 }      // 0.5 scale: 128×72 → 64×36
            p.set(0, (i / 3) % 2 == 0 ? 1 : 0)
            h.render()
            counter.feed(h)
            if i > 120 {
                maxFlaggedAfter = max(maxFlaggedAfter, h.engine.limiterFlaggedArea)
                if h.engine.limiterGain < 0.9999 { dimmedAfter += 1 }
            }
            if h.engine.limiterRecovering {
                recoverySpan = (recoverySpan?.0 ?? i, i)
                minGainRecovering = min(minGainRecovering, h.engine.limiterGain)
            }
        }
        let span = recoverySpan.map { "frames \($0.0)–\($0.1)" } ?? "none"
        print(String(format: "[wcag] B1b stripes 2×→1×: counter %.3f (max %d/s), V after change max %.3f, recovery frames %u (%@), min gain in recovery %.3f, dimmed after %d, unapproved %u",
                     counter.maxFractionOver3PerSecond, counter.maxEventsPerSecond, maxFlaggedAfter,
                     h.engine.limiterRecoverFrames, span, minGainRecovering, dimmedAfter, h.engine.limiterUnapproved))
        #expect(counter.maxFractionOver3PerSecond < 0.25)
        #expect(h.engine.limiterRecoverFrames > 0, "the merged history must put the change frame over the limit")
        #expect(h.engine.limiterRecoverFrames <= 70, "recovery ends once V < the limit (≤ the 1.1 s window)")
        #expect(h.engine.limiterUnapproved == 0)
    }

    // MARK: rt-review 5 M3 — governor scale changes wait for the flash history

    /// A 10 Hz burst on odd columns of the left 48 % (24 % of the output: just under the limit) for the first
    /// 70 frames, then dark. A lower scale is asked for at ~frame 60, inside the burst, by the governor (forced
    /// over budget) or by the operator (forced level 1). Either way (rt-review 6 M1a) the resolution waits until
    /// the burst has aged out while scene quality drops at once, so the merged history never puts V over the
    /// limit: no recovery.
    @Test func scaleChangeWaitsForTheFlashHistory() throws {
        for forced in [false, true] {
            let h = try GPUHarness(internal: [128, 72], bpm: 175) { cfg in
                cfg.governorTuning.downFraction = 0       // every frame counts as over budget
                cfg.governorTuning.downFrames = 60
                cfg.governorTuning.cooldownFrames = 0
            }
            if forced { h.engine.controls.autoQuality = false }
            let p = try h.prepareAndShow(StripeScene(cols: 128, width: 0.48))
            let counter = FlashCounter(fps: 60)
            var firstChange: Int?, firstPending: Int?, firstLowQuality: Int?, minGain: Float = 1
            for i in 0..<200 {
                if forced && i == 60 { h.engine.controls.forcedQuality = 1 }
                p.set(0, i < 70 && (i / 3) % 2 == 0 ? 1 : 0)
                let info = h.render()
                counter.feed(h)
                if firstChange == nil, info.renderSize != SIMD2(128, 72) { firstChange = i }
                if firstPending == nil, info.scaleChangePending { firstPending = i }
                if firstLowQuality == nil, info.step.sceneQuality < 2 { firstLowQuality = i }
                minGain = min(minGain, h.engine.limiterGain)
            }
            print(String(format: "[wcag] M3 %@ scale change during a burst: pending from frame %d, scene quality < 2 from %d, resolution applied at frame %d, deferred %d frames, recovery frames %u, min gain %.3f, counter %.3f, unapproved %u",
                         forced ? "forced" : "governor", firstPending ?? -1, firstLowQuality ?? -1, firstChange ?? -1,
                         h.engine.scaleDeferrals, h.engine.limiterRecoverFrames, minGain,
                         counter.maxFractionOver3PerSecond, h.engine.limiterUnapproved))
            #expect(firstChange != nil, "the scale change happens once the burst has aged out")
            #expect(h.engine.scaleDeferrals > 0)
            #expect(firstPending != nil && firstLowQuality == firstPending, "non-resolution step applies at once")
            #expect(h.engine.limiterRecoverFrames == 0, "deferred until the history aged out: no recovery")
            #expect(counter.maxFractionOver3PerSecond < 0.25)
            #expect(h.engine.limiterUnapproved == 0)
        }
    }

    /// rt-review 6 M1b: sustained overload + sustained over-budget content. GPU cost model (budget 16.7 ms):
    /// 18.3 ms × scale² × (q2 1, q1 0.85, q0 0.72) × (post-FX on 1, off 0.9): full quality is over budget, the
    /// held substitute at level 1 (1.0, q1 ≈ 15.6 ms, 93 %) fits. During a 6.7 s, 10 Hz burst on 24 % of the
    /// output the governor steps down once; the resolution is held and, because the substitute fits, the governor
    /// does NOT run ahead (M1 follow-up: the 80 % rule is off while holding): level 1, quality 1, no recovery, the
    /// rect never changes during the burst. After the burst ages out the first rung actually needed applies
    /// (`releaseLevel`: 0.7 q1, level 3), the rendered step is the governor's ladder step, and no frame after the
    /// release is over budget.
    @Test func sustainedOverloadDegradesWithoutResolutionDuringFlashing() throws {
        let h = try GPUHarness(internal: [128, 72], bpm: 175)
        let load = LoadBox()                       // overload starts once the burst is over budget (frame 120)
        let model: @Sendable (QualityStep) -> Double = { s in
            let q: Double = s.sceneQuality >= 2 ? 1 : (s.sceneQuality == 1 ? 0.85 : 0.72)
            return 18.3 * Double(s.resolutionScale * s.resolutionScale) * q * (s.postFX ? 1 : 0.9)
        }
        h.engine.testGPUModel = { s in load.factor * model(s) }
        let p = try h.prepareAndShow(StripeScene(cols: 128, width: 0.48))
        let counter = FlashCounter(fps: 60)
        let burst = 400
        var rectChangedInBurst = 0, minQuality = 2, maxLevelInBurst = 0, pendingFrames = 0, appliedAt: Int?
        var maxFlagged: Float = 0, overAfterRelease = 0, offLadderAfterRelease = 0, appliedLevel = -1
        var last: FrameInfo?
        for i in 0..<(burst + 300) {
            if i == 120 { load.factor = 1 }
            p.set(0, i < burst && (i / 3) % 2 == 0 ? 1 : 0)
            let info = h.render()
            counter.feed(h)
            if i < burst {
                if info.renderSize != SIMD2(128, 72) { rectChangedInBurst += 1 }
                minQuality = min(minQuality, info.step.sceneQuality)
                maxLevelInBurst = max(maxLevelInBurst, h.engine.governorLevel)
                maxFlagged = max(maxFlagged, h.engine.limiterFlaggedArea)
            }
            if info.scaleChangePending { pendingFrames += 1 }
            if appliedAt == nil, info.renderSize != SIMD2(128, 72) { appliedAt = i; appliedLevel = info.qualityLevel }
            if appliedAt != nil {
                if model(info.step) > 1000.0 / 60 { overAfterRelease += 1 }
                if info.step != QualityGovernor.ladder[info.qualityLevel] { offLadderAfterRelease += 1 }
            }
            last = info
        }
        print(String(format: "[wcag] M1 sustained overload + 24%% 10 Hz burst (%d frames): max level in burst %d, min scene quality %d, rect changes in burst %d, pending frames %d, resolution applied at frame %d at level %d (end: level %d, rect %dx%d, quality %d), over budget after release %d, flagged max %.3f, recovery frames %u, counter %.3f, unapproved %u",
                     burst, maxLevelInBurst, minQuality, rectChangedInBurst, pendingFrames, appliedAt ?? -1, appliedLevel,
                     last?.qualityLevel ?? -1, last?.renderSize.x ?? 0, last?.renderSize.y ?? 0, last?.step.sceneQuality ?? -1,
                     overAfterRelease, maxFlagged, h.engine.limiterRecoverFrames, counter.maxFractionOver3PerSecond,
                     h.engine.limiterUnapproved))
        #expect(maxLevelInBurst == 1, "the substitute fits: the governor stops at level 1")
        #expect(minQuality == 1, "degraded via scene quality only as far as needed")
        #expect(rectChangedInBurst == 0, "no render-rect change while the content flashes")
        #expect(h.engine.limiterRecoverFrames == 0, "recovery never reached")
        #expect(appliedAt != nil && (appliedAt ?? 0) > burst, "the resolution applies after the burst ages out")
        #expect(appliedLevel == 3, "release to the first rung needed (0.7 q1)")
        #expect(last?.qualityLevel == h.engine.governorLevel, "governor rebased to the applied level")
        #expect(offLadderAfterRelease == 0, "after release the rendered step is ladder[level]")
        #expect(overAfterRelease == 0, "no over-budget frame after the release")
        #expect(counter.maxFractionOver3PerSecond < 0.25)
        #expect(h.engine.limiterUnapproved == 0)
    }

    /// The hard bounds (documented at `RenderEngine.resolveStep`). Sustained 24 % burst:
    /// - operator-forced level 1 at frame 60 applies after `maxForcedScaleDefer` (3 s = 180 frames);
    /// - governor with every frame over budget (pixel-bound 40 ms × scale² model: the substitute never fits, the non-resolution
    ///   rungs run out) applies `maxScaleDefer` (1.2 s) after the hold began (= overload onset, M1 follow-up;
    ///   before: after the shortfall began, ≈ 1.9 s of over-budget frames), at the first rung that fits by the
    ///   pixel-scaled estimate (2.4× budget at 1.0 → 0.5, not 0.7 which would still be over: rt-review M1).
    /// Either may recover (flash-safe: only dims): the limiter rule holds, nothing unapproved.
    @Test func scaleDeferralIsBounded() throws {
        for forced in [true, false] {
            let h = try GPUHarness(internal: [128, 72], bpm: 175) { cfg in
                cfg.governorTuning.downFraction = 0
                cfg.governorTuning.downFrames = 30
                cfg.governorTuning.cooldownFrames = 0
            }
            let load = LoadBox()
            // Governor: from frame 60 (flash history busy by then) a pixel-bound 40 ms × scale² load: 2.4× the budget
            // at 1.0 whatever the scene quality (shortfall), still over at 0.7 (1.18×), fits at 0.5 (0.6×).
            load.factor = 0
            let model: @Sendable (QualityStep) -> Double = { s in 40 * Double(s.resolutionScale * s.resolutionScale) }
            if forced { h.engine.controls.autoQuality = false } else { h.engine.testGPUModel = { s in load.factor * model(s) } }
            let p = try h.prepareAndShow(StripeScene(cols: 128, width: 0.48))
            let counter = FlashCounter(fps: 60)
            var appliedAt: Int?, holdFrame: Int?, appliedLevel = -1, overAfterRelease = 0
            for i in 0..<360 {
                if forced && i == 60 { h.engine.controls.forcedQuality = 1 }
                if i == 60 { load.factor = 1 }
                p.set(0, (i / 3) % 2 == 0 ? 1 : 0)
                let info = h.render()
                counter.feed(h)
                if holdFrame == nil, info.scaleChangePending { holdFrame = i }
                if appliedAt == nil, info.renderSize != SIMD2(128, 72) { appliedAt = i; appliedLevel = info.qualityLevel }
                if let a = appliedAt, i >= a + 30, !forced, model(info.step) > 1000.0 / 60 { overAfterRelease += 1 }
            }
            print(String(format: "[wcag] bound %@: hold from frame %d, applied at frame %d (level %d), over budget from release+30 %d, recovery frames %u, counter %.3f, unapproved %u",
                         forced ? "forced (3 s)" : "governor (1.2 s after overload onset)", holdFrame ?? -1,
                         appliedAt ?? -1, appliedLevel, overAfterRelease, h.engine.limiterRecoverFrames, counter.maxFractionOver3PerSecond,
                         h.engine.limiterUnapproved))
            let expected = forced ? 60 + 180 : (holdFrame ?? -100) + 72
            #expect(appliedAt != nil && abs((appliedAt ?? 0) - expected) <= 2, "applied at \(appliedAt ?? -1), expected ≈ \(expected)")
            if !forced {
                #expect(appliedLevel == 6, "0.7 would still be over (2.4 × 0.49): first rung that fits is 0.5 (rt-review M1)")
                #expect(overAfterRelease == 0, "no over-budget frame from 30 frames after the release")
            }
            #expect(counter.maxFractionOver3PerSecond < 0.25)
            #expect(h.engine.limiterUnapproved == 0)
        }
    }

    final class LoadBox: @unchecked Sendable { var factor = 0.5 }   // test thread only (renders synchronously)

    /// A governor scale-UP held by sustained flashing applies after `maxUpScaleDefer` (10 s), not never.
    /// Heavy load without flashing steps the governor down (applied at once), then a sustained 24 % 10 Hz burst
    /// starts and the load falls: the scale-up is held, then applied ≈ 600 frames after the hold began.
    @Test func heldScaleUpIsBounded() throws {
        let h = try GPUHarness(internal: [128, 72], bpm: 175)
        let load = LoadBox()
        load.factor = 1.2
        h.engine.testGPUModel = { s in load.factor * 18.3 * Double(s.resolutionScale * s.resolutionScale) }
        let p = try h.prepareAndShow(StripeScene(cols: 128, width: 0.48))
        let counter = FlashCounter(fps: 60)
        var holdFrame: Int?, upAt: Int?, downSize: SIMD2<Int>?, heldSize: SIMD2<Int>?
        var levelAtUp = -1, levelChangesAfterUp = 0
        for i in 0..<1200 {
            if i == 60 { load.factor = 0.2 }
            p.set(0, i >= 40 && (i / 3) % 2 == 0 ? 1 : 0)
            let info = h.render()
            counter.feed(h)
            if downSize == nil, info.renderSize != SIMD2(128, 72) { downSize = info.renderSize }
            if downSize != nil, holdFrame == nil, info.scaleChangePending { holdFrame = i; heldSize = info.renderSize }
            if let d = heldSize, upAt == nil, info.renderSize != d { upAt = i; levelAtUp = h.engine.governorLevel }
            if let u = upAt, i > u, i <= u + 180, h.engine.governorLevel != levelAtUp { levelChangesAfterUp += 1 }
        }
        print(String(format: "[wcag] held scale-up: down to %dx%d, hold from frame %d, applied at frame %d (level %d), level changes in the 180 frames after %d, recovery frames %u, counter %.3f, unapproved %u",
                     downSize?.x ?? 0, downSize?.y ?? 0, holdFrame ?? -1, upAt ?? -1, levelAtUp, levelChangesAfterUp,
                     h.engine.limiterRecoverFrames, counter.maxFractionOver3PerSecond, h.engine.limiterUnapproved))
        #expect(downSize != nil && holdFrame != nil)
        #expect(upAt != nil && abs((upAt ?? 0) - ((holdFrame ?? -1000) + 600)) <= 2, "applied at \(upAt ?? -1)")
        #expect(upAt != nil && levelChangesAfterUp == 0, "no up-step right after the held scale-up applies (noteScaleApplied)")
        #expect(counter.maxFractionOver3PerSecond < 0.25)
        #expect(h.engine.limiterUnapproved == 0)
    }

    /// rt-review round 2, item 3: a hold with shortfall but NO over-budget frame (the step was taken by the 80 %
    /// rule outside a hold: L5 at 0.7 → L6 wants 0.5, heldStep(6, 0.7) has shortfall 1, the substitute fits at
    /// 87 %) keeps holding while the content flashes; it does not force a release + recovery every ~1.2 s.
    @Test func shortfallWithoutOverBudgetFramesKeepsHolding() throws {
        let h = try GPUHarness(internal: [128, 72], bpm: 175)
        h.engine.testImmediateScale.store(true, ordering: .relaxed)     // reach L5 (0.7) at once
        h.engine.testGPUModel = { s in s.postFX ? 30 : 14.5 }          // over until post-FX off, then 87 %
        let p = try h.prepareAndShow(StripeScene(cols: 128, width: 0.48))
        let counter = FlashCounter(fps: 60)
        var immediateOffAt: Int?, holdFrame: Int?, rectAtHold: SIMD2<Int>?, rectChanges = 0
        for i in 0..<600 {
            if immediateOffAt == nil, h.engine.governorLevel == 5 {
                h.engine.testImmediateScale.store(false, ordering: .relaxed)
                immediateOffAt = i
            }
            p.set(0, (i / 3) % 2 == 0 ? 1 : 0)
            let info = h.render()
            counter.feed(h)
            if holdFrame == nil, info.scaleChangePending { holdFrame = i; rectAtHold = info.renderSize }
            if let r = rectAtHold, info.renderSize != r { rectChanges += 1 }
        }
        print(String(format: "[wcag] shortfall without over-budget frames: L5 at frame %d, hold from frame %d, rect changes after %d, level %d, recovery frames %u, counter %.3f, unapproved %u",
                     immediateOffAt ?? -1, holdFrame ?? -1, rectChanges, h.engine.governorLevel, h.engine.limiterRecoverFrames,
                     counter.maxFractionOver3PerSecond, h.engine.limiterUnapproved))
        #expect(immediateOffAt != nil && holdFrame != nil)
        #expect(h.engine.governorLevel == 6)
        #expect(rectChanges == 0, "no release without over-budget frames")
        #expect(h.engine.limiterRecoverFrames == 0)
        #expect(counter.maxFractionOver3PerSecond < 0.25)
        #expect(h.engine.limiterUnapproved == 0)
    }

    /// rt-review round 3, M-A: same, but the L5 → L6 step is taken by a single 2-frame hitch (fast path) on a
    /// fitting L5 (72 %). The hitch frames triggered the step, so they must not count as over-budget frames of
    /// the hold: no shortfall release (and no forced scale-up 10 s later), no recovery.
    @Test func hitchTriggeredShortfallKeepsHolding() throws {
        let h = try GPUHarness(internal: [128, 72], bpm: 175)
        let hitch = LoadBox()
        hitch.factor = 0
        h.engine.testImmediateScale.store(true, ordering: .relaxed)     // reach L5 (0.7) at once
        h.engine.testGPUModel = { s in hitch.factor > 0 ? 20 : (s.postFX ? 30 : 12) }
        let p = try h.prepareAndShow(StripeScene(cols: 128, width: 0.48))
        let counter = FlashCounter(fps: 60)
        var immediateOffAt: Int?, holdFrame: Int?, rectAtHold: SIMD2<Int>?, rectChanges = 0
        for i in 0..<900 {
            if immediateOffAt == nil, h.engine.governorLevel == 5 {
                h.engine.testImmediateScale.store(false, ordering: .relaxed)
                immediateOffAt = i
            }
            if let o = immediateOffAt { hitch.factor = (i == o + 30 || i == o + 31) ? 1 : 0 }
            p.set(0, (i / 3) % 2 == 0 ? 1 : 0)
            let info = h.render()
            counter.feed(h)
            if holdFrame == nil, info.scaleChangePending { holdFrame = i; rectAtHold = info.renderSize }
            if let r = rectAtHold, info.renderSize != r { rectChanges += 1 }
        }
        print(String(format: "[wcag] hitch-triggered shortfall: L5 at frame %d, hold from frame %d, rect changes after %d, level %d, recovery frames %u, counter %.3f, unapproved %u",
                     immediateOffAt ?? -1, holdFrame ?? -1, rectChanges, h.engine.governorLevel, h.engine.limiterRecoverFrames,
                     counter.maxFractionOver3PerSecond, h.engine.limiterUnapproved))
        #expect(immediateOffAt != nil && holdFrame != nil, "the hitch steps L5 → L6 and the scale-down is held")
        #expect(h.engine.governorLevel == 6)
        #expect(rectChanges == 0, "the hitch that triggered the step is not an over-budget frame of the hold")
        #expect(h.engine.limiterRecoverFrames == 0)
        #expect(counter.maxFractionOver3PerSecond < 0.25)
        #expect(h.engine.limiterUnapproved == 0)
    }

    /// rt-review round 2, item 4: cost that does NOT scale with pixels (12 ms fixed + 12 ms × scale²): 1.44× the
    /// budget at 1.0, still over at the 0.7 the pixel-scaled estimate picks (1.07×), fits at 0.5 (0.9×). The
    /// 0.7 → 0.5 step after the shortfall release applies without a second 1.2 s hold: total over budget ≈ 1.3 s.
    @Test func fixedCostShortfallChainIsBounded() throws {
        let h = try GPUHarness(internal: [128, 72], bpm: 175)
        let load = LoadBox()
        load.factor = 0
        let model: @Sendable (QualityStep) -> Double = { s in 12 + 12 * Double(s.resolutionScale * s.resolutionScale) }
        h.engine.testGPUModel = { s in load.factor * model(s) }
        let p = try h.prepareAndShow(StripeScene(cols: 128, width: 0.48))
        let counter = FlashCounter(fps: 60)
        var over = 0, lastOver = -1, sizes: [String] = [], lastSize = SIMD2(0, 0)
        for i in 0..<480 {
            if i == 60 { load.factor = 1 }
            p.set(0, (i / 3) % 2 == 0 ? 1 : 0)
            let info = h.render()
            counter.feed(h)
            if i >= 60, model(info.step) > 1000.0 / 60 { over += 1; lastOver = i }
            if info.renderSize != lastSize { sizes.append("f\(i) \(info.renderSize.x)x\(info.renderSize.y) L\(info.qualityLevel)"); lastSize = info.renderSize }
        }
        print(String(format: "[wcag] fixed-cost shortfall chain: over budget %d frames (%.2f s, last at f%d), rects %@, recovery frames %u, counter %.3f, unapproved %u",
                     over, Double(over) / 60, lastOver, sizes.joined(separator: " → "), h.engine.limiterRecoverFrames,
                     counter.maxFractionOver3PerSecond, h.engine.limiterUnapproved))
        #expect(lastSize == SIMD2(64, 36), "ends at 0.5")
        #expect(over <= 80, "≈ 1.3 s over budget in total, not two 1.2 s holds")
        #expect(counter.maxFractionOver3PerSecond < 0.25)
        #expect(h.engine.limiterUnapproved == 0)
    }

    @Test func heldStepSubstitutesNonResolutionRungs() {
        let L = QualityGovernor.ladder
        func held(_ l: Int, _ s: Float) -> (QualityStep, Int) { QualityGovernor.heldStep(level: l, heldScale: s) }
        #expect(held(1, 1.0).0 == QualityStep(resolutionScale: 1, sceneQuality: 1, postFX: true))
        #expect(held(2, 1.0).0 == QualityStep(resolutionScale: 1, sceneQuality: 0, postFX: true))
        #expect(held(3, 1.0) == (QualityStep(resolutionScale: 1, sceneQuality: 0, postFX: false), 0))
        #expect(held(4, 1.0).1 == 1)
        #expect(held(2, 0.85).0 == QualityStep(resolutionScale: 0.85, sceneQuality: 1, postFX: true))
        #expect(held(5, 0.7) == (QualityStep(resolutionScale: 0.7, sceneQuality: 0, postFX: false), 0))
        #expect(held(6, 0.7).1 == 1)
        for l in L.indices { #expect(held(l, L[l].resolutionScale) == (L[l], 0), "no hold → the ladder step") }
        #expect(RenderEngine.mergeGrowth(old: [128, 72], new: [64, 36]) == 4)          // gate 6.25 %
        #expect(RenderEngine.mergeGrowth(old: [1920, 1080], new: [1632, 918]) == 2)    // gate 12.5 %
        #expect(RenderEngine.mergeGrowth(old: [64, 36], new: [128, 72]) == 2)
    }

    // MARK: M1 — strobe allowed keeps the area rule

    /// Staggered patterns flashing far above the raised cap (12/s): with "strobe allowed" the per-pixel area rule
    /// still holds at the raised cap (bucket budget), and more than 3 flashes/s get through.
    static let fastScenarios: [(String, SIMD2<Int>, Frame)] = [
        ("40% box, halves staggered 1 frame, 2-frame period", [120, 36], { i, x, _ in
            if x < 24 { return grey(i % 2 == 0 ? 1 : 0) }
            if x < 48 { return grey((i + 1) % 2 == 0 ? 1 : 0) }
            return grey(0)
        }),
        ("checker (4 px) reversed every frame in 3 bands", [120, 36], { i, x, y in
            let band = x * 3 / 120
            let on = ((x / 4 + y / 4) % 2 == 0) != ((i + band) % 2 == 1)
            return grey(on ? 1 : 0)
        }),
        ("bars 20 px moving 20 px/frame", [240, 24], { i, x, _ in grey(((x + 20 * i) / 20) % 2 == 0 ? 1 : 0) }),
    ]

    @Test func strobeAllowedKeepsTheAreaRuleAtTheRaisedCap() throws {
        for (name, size, frame) in Self.fastScenarios {
            let free = try FlashFrequencyTests.run(size, fps: 60, bypass: true, overFlashes: 12, frame)
            let r = try FlashFrequencyTests.run(size, fps: 60, strobe: true, overFlashes: 12, frame)
            let r3 = try FlashFrequencyTests.run(size, fps: 60, strobe: true, overFlashes: 3, frame)
            print(String(format: "[wcag] strobe %@: unlimited %.2f of pixels > 12/s (max %d transitions/s) → limited %.2f (max %d/s), > 3/s %.2f, area-dimmed %u, unapproved %u",
                         name, free.fraction, free.maxRate, r.fraction, r.maxRate, r3.fraction, r.areaFlashes, r.unapproved))
            #expect(free.fraction >= 0.25)
            #expect(r.fraction < 0.25, "\(name): \(r.fraction) of pixels > 12 flashes/s")
            #expect(r.areaFlashes > 0, "\(name): the area rule must still act with strobe allowed")
            #expect(r.maxRate > 7, "\(name): more than 3 flashes/s must pass with strobe allowed")
            #expect(r.unapproved == 0)
        }
    }

    /// Minor 1: a cap above 3 in the configuration can't loosen the rule (clamped to 3); the strobe cap is
    /// clamped to 14; the area fraction can't exceed 25 %.
    @Test func flashConfigurationIsClampedStricter() throws {
        let h = try GPUHarness(internal: [32, 18], configure: { c in
            c.flashCap = 10; c.strobeFlashCap = 100; c.flashAreaFraction = 0.6
        })
        #expect(h.engine.configuration.flashCap == 3)
        #expect(h.engine.configuration.strobeFlashCap == 14)
        #expect(h.engine.configuration.flashAreaFraction == 0.25)
        let c = MasterControls()
        #expect(c.flashThreshold == 0.1)
        c.flashThreshold = 1
        #expect(c.flashThreshold == 0.1, "the operator threshold can only be made stricter")
        c.flashThreshold = .nan
        #expect(c.flashThreshold == 0.1)
    }

    // MARK: minor — encoder failure

    /// Full-screen 10 Hz strobe; once the budget is used up, one frame can't encode the limiter: that frame is
    /// black (never unlimited) and the per-pixel / full-field state survives (later on-frames stay dimmed).
    @Test func limiterEncoderFailureShowsBlackAndKeepsTheState() throws {
        let h = try GPUHarness(internal: [64, 36], bpm: 175)
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(0, 0, 0, 1)))
        let counter = FlashCounter(fps: 60)
        var ys: [Float] = []
        var failedFrameY: Float = -1
        var dimmedOnAfter = 0, onAfter = 0
        for i in 0..<180 {
            let on = (i / 3) % 2 == 0
            s.setGray(on ? 1 : 0)
            if i == 37 { h.engine.testLimiterEncoderFailures.store(1, ordering: .relaxed) }   // an on-frame, budget used
            h.render()
            counter.feed(h)
            let y = h.meanY()
            ys.append(y)
            if i == 37 { failedFrameY = y }
            if (38..<60).contains(i), on { onAfter += 1; if h.engine.limiterGain < 0.9999 { dimmedOnAfter += 1 } }
        }
        let rises = EngineRenderTests.flashFrames(ys)
        print("[wcag] encoder failure: frame Y \(failedFrameY), on-frames after dimmed \(dimmedOnAfter)/\(onAfter), rises \(rises)")
        #expect(failedFrameY == 0, "the unlimited frame is displayed black")
        #expect(h.engine.limiterEncoderFailures == 1)
        #expect(dimmedOnAfter == onAfter && onAfter > 0, "ages kept: the strobe stays limited after the failure")
        #expect(EngineRenderTests.maxPerSlidingSecond(rises) <= 3, "rises at \(rises)")
        #expect(counter.maxFractionOver3PerSecond < 0.25)
        #expect(h.engine.limiterUnapproved == 0)
    }
}

/// Kaleido Fractal is dimmed under the WCAG definition (SceneDimmingTests report): scene content or limiter
/// feedback? Same runs as SceneDimmingTests (250 BPM, 10 s), measured on the output with the WCAG counter,
/// once with the limiter bypassed and once limited.
@Suite(.serialized) struct KaleidoWCAGTests {
    final class Probe: @unchecked Sendable {
        var counter = FlashCounter(fps: 60)
        var first = true, dips = 0, dimmed = 0, wasDimmed = false
        var unapproved: UInt32 = 0
    }

    /// ~4 min: opt-in with VIS_WCAG_SWEEP=1. Result 2026-11-16 (unlimited → limited fraction of pixels > 3
    /// flashes/s): defaults 0.52 / 0.44 → 0.20 / 0.19, all max 0.28 / 0.35 → 0.24 / 0.23 (maxed / typical):
    /// the scene's own content exceeds the WCAG rule; the dimming is not limiter feedback.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIS_WCAG_SWEEP"] == "1"))
    func kaleidoUnlimitedVersusLimited() throws {
        guard let factory = FXContent.sceneFactories.first(where: { $0.name == "Kaleido Fractal" }) else { return }
        for allMax in [false, true] {
            for input in [FXHarness.Input.maxed, .typical] {
                var res: [(Float, Int, Int)] = []
                for bypass in [true, false] {
                    let p = Probe()
                    _ = try SceneDimmingTests.run(factory, bpm: 250, input: input, allMax: allMax) { h in
                        if p.first { h.engine.controls.limiterBypass = bypass; p.first = false }
                        p.counter.feed(h)
                        let d = h.engine.limiterGain < 0.9999
                        if d { p.dimmed += 1 }
                        if d && !p.wasDimmed { p.dips += 1 }
                        p.wasDimmed = d
                        p.unapproved = h.engine.limiterUnapproved
                    }
                    res.append((p.counter.maxFractionOver3PerSecond, p.dimmed, p.dips))
                    if !bypass {
                        #expect(p.counter.maxFractionOver3PerSecond < 0.25)
                        #expect(p.unapproved == 0)
                    }
                }
                print(String(format: "[kaleido] %@ %@: unlimited %.3f of pixels > 3 flashes/s → limited %.3f, dimmed %d/600 in %d dips",
                             allMax ? "all max" : "defaults", "\(input)", res[0].0, res[1].0, res[1].1, res[1].2))
            }
        }
    }
}
