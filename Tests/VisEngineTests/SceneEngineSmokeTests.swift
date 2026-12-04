import Foundation
import Testing
import Metal
import VisCore
@testable import VisEngine

/// visual-fx content through the real RenderEngine (GPUHarness): two scenes crossfading on two layers and
/// the full six-effect glitch pack in the post chain. Output must stay lit, finite and unclamped.
/// rt-review 6 minor 4: quality pinned to level 0 (auto quality off) so real GPU contention can't step the
/// governor mid-test; render-rect changes are covered on purpose in `scaleStepsWithContent`.
@Suite(.serialized) struct SceneEngineSmokeTests {
    static func setUp() throws -> GPUHarness {
        var audio = AudioFeatures()
        audio.kick = 0.5; audio.low = 0.5; audio.acid = 0.4; audio.silent = false; audio.rms = 0.5
        let h = try GPUHarness(bpm: 175, audio: audio)
        h.engine.controls.autoQuality = false
        h.engine.controls.forcedQuality = 0
        _ = try h.prepareAndShow(GlitchScene(), layer: 0)
        _ = try h.prepareAndShow(SacredGeometryScene(), layer: 1)
        h.engine.controls.setLayer(1, blend: .add)
        h.engine.setPostChain(try h.engine.preparePostChain(FXContent.effectFactories.map { $0.make() }))
        return h
    }

    @Test func contentRunsThroughTheEngine() throws {
        let h = try Self.setUp()
        var clamped = 0
        var minLuma: Float = 1, maxLuma: Float = 0
        for i in 0..<150 {
            if i == 40 {
                let kaleido = try h.engine.prepare(KaleidoFractalScene())
                h.engine.schedule(kaleido, layer: 0, transition: .crossfade(beats: 1, quantize: .beat))
            }
            let info = h.render()
            #expect(info.outputWritten)
            #expect(info.qualityLevel == 0 && info.renderSize == SIMD2(1920, 1080))
            if h.engine.limiterGain < 0.9999 { clamped += 1 }
            let l = h.meanLuma()
            minLuma = min(minLuma, l); maxLuma = max(maxLuma, l)
        }
        print(String(format: "[fx] engine smoke: mean luma %.3f..%.3f, limiter-clamped frames %d", minLuma, maxLuma, clamped))
        #expect(minLuma > 0.01)
        #expect(maxLuma < 0.7)
        #expect(clamped == 0, "content alone must not need the flash limiter")
        h.engine.collectGarbage()
    }

    /// Deliberate render-rect changes (forced levels 0 → 4 (0.7×) → 6 (0.5×) → 0) while Glitch and Feedback
    /// Zoom hold history. Since the visual-fx flash-safety pass (MixDimmingTests) this content keeps < ~8 % of the
    /// pixels over the flash budget (it was ~5–25 %), so the deferral below normally applies at once (delays 0) and
    /// the clamp comparison is trivially equal; the over-gate deferral path needs a deliberately over-budget
    /// fixture (open, governor owner). With the deferral (rt-review 6 M1) each step waits until the flagged area is below the gate (12.5 %, 6.25 %
    /// for 0.5×) or for `maxForcedScaleDefer` (3 s); with `testImmediateScale` it applies at once and exercises the
    /// history merge. Reports clamped / recovery frames for both.
    nonisolated(unsafe) static var clampedByMode: [Bool: [Int]] = [:]   // suite is serialized

    @Test(arguments: [false, true]) func scaleStepsWithContent(immediate: Bool) throws {
        let h = try Self.setUp()
        h.engine.testImmediateScale.store(immediate, ordering: .relaxed)
        let kaleido = try h.engine.prepare(KaleidoFractalScene())
        h.engine.schedule(kaleido, layer: 0, transition: .crossfade(beats: 1, quantize: .beat))
        let steps = [(50, 4), (250, 6), (450, 0)]
        var clamped: [Int] = [], changes: [(Int, SIMD2<Int>)] = [], maxFlagged: Float = 0
        for i in 0..<650 {
            for (f, l) in steps where f == i { h.engine.controls.forcedQuality = l }
            let info = h.render()
            #expect(info.outputWritten)
            if changes.last?.1 != info.renderSize { changes.append((i, info.renderSize)) }
            if h.engine.limiterGain < 0.9999 { clamped.append(i) }
            maxFlagged = max(maxFlagged, h.engine.limiterFlaggedArea)
        }
        let delays = zip(steps, changes.dropFirst()).map { $1.0 - $0.0 }
        print("[fx] scale steps with content (\(immediate ? "immediate" : "deferred")): rects \(changes.map { "\($0.1.x)x\($0.1.y)@\($0.0)" }), apply delays \(delays) frames, flagged max \(String(format: "%.3f", maxFlagged)), clamped frames \(clamped.count) \(clamped.prefix(12)), recovery \(h.engine.limiterRecoverFrames), unapproved \(h.engine.limiterUnapproved)")
        #expect(changes.count == 4, "every forced step applied")
        #expect(h.engine.limiterRecoverFrames == 0, "scale steps on built-in content never reach recovery")
        // Clamps come from the content, not from the scale steps: the same frames with and without deferral.
        Self.clampedByMode[immediate] = clamped
        if let a = Self.clampedByMode[false], let b = Self.clampedByMode[true] { #expect(a == b, "\(a) vs \(b)") }
        #expect(delays.allSatisfy { $0 <= (immediate ? 0 : 182) })
        #expect(h.engine.limiterUnapproved == 0)
        h.engine.collectGarbage()
    }
}
