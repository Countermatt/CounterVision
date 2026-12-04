import Foundation
import Testing
import Metal
import VisCore
@testable import VisEngine

/// M2: stream ring slices are released only after every engine frame that may sample them completed on
/// the GPU, independent of how many times per frame the scene is encoded.
@Suite(.serialized) struct SliceReleaseTests {
    /// Two encodes per frame, GPU completion lagging 3 frames (triple buffering). Entry i has pts = i.
    @Test(arguments: [1, 2, 3])
    func slicesAreNeverReleasedWhileAFrameInFlightUsesThem(encodesPerFrame: Int) throws {
        guard let d = MTLCreateSystemDefaultDevice() else { return }
        let slot = try StreamSlot(device: d, size: [64, 36])
        let gen = slot.request(deck: 1, clip: 0, start: 0)
        var published = 0
        var used: [UInt64: Int] = [:]          // frame → oldest entry it sampled
        for f in UInt64(0)..<200 {
            while slot.canWrite {               // decoder keeps the ring full
                slot.publish(generation: gen, pts: Double(published))
                published += 1
            }
            let completed = f >= 3 ? f - 2 : 0  // frames f-2, f-1, f still in flight
            let t = Double(f) * 0.5             // shows a new entry every other frame
            for _ in 0..<encodesPerFrame {
                if let p = slot.pick(at: t) { used[f] = min(used[f] ?? .max, Int(p.pts)) }
                slot.endFrame(frame: f, completedFrames: completed)
            }
            let released = slot.released.load(ordering: .relaxed)
            for (frame, entry) in used where frame >= completed {
                #expect(UInt64(entry) >= released, "frame \(frame) (in flight) samples entry \(entry) but \(released) are released")
            }
        }
        // Liveness: once the GPU caught up, everything before the current read position is released.
        slot.endFrame(frame: 200, completedFrames: 201)
        #expect(slot.released.load(ordering: .relaxed) >= UInt64(used[199] ?? 0))
    }

    /// Completion stalls far longer than the hold ring: nothing is released early.
    @Test func holdRingOverflowNeverReleasesEarly() throws {
        guard let d = MTLCreateSystemDefaultDevice() else { return }
        let slot = try StreamSlot(device: d, size: [64, 36])
        let gen = slot.request(deck: 1, clip: 0, start: 0)
        var published = 0
        for f in UInt64(0)..<40 {
            while slot.canWrite { slot.publish(generation: gen, pts: Double(published)); published += 1 }
            _ = slot.pick(at: Double(f) * 0.25)
            slot.endFrame(frame: f, completedFrames: 0)    // GPU never completes
            #expect(slot.released.load(ordering: .relaxed) == 0)
        }
    }

    static func runSlides(sameSceneOnTwoLayers: Bool, selfCrossfade: Bool) throws -> SlideStats {
        try MediaFixtures.ensure()
        let h = try GPUHarness(internal: [64, 36], bpm: 250)
        let media = try MediaEngine(device: h.device)
        let deck = try media.loadDeck(at: MediaFixtures.deck)
        let scene = SlideScene(media: media, deck: deck)
        let p = try h.prepareAndShow(scene)
        p.set(SlideScene.Param.cut.rawValue, MediaEngineTests.cutValue(.beat))
        if sameSceneOnTwoLayers { h.engine.schedule(p, layer: 1, transition: .immediateCut) }
        for i in 0..<240 {                      // 4 s at 250 BPM: ~16-17 beat cuts
            if selfCrossfade && i == 30 {
                h.engine.schedule(p, layer: 0, transition: .crossfade(beats: 8, quantize: .immediate))
            }
            h.render()
        }
        return scene.stats
    }

    /// The same SlideScene on two layers, and crossfading into itself: one cut per beat (not two), one
    /// shot shown, no misses.
    @Test(arguments: [(true, false), (false, true)])
    func sceneEncodedTwicePerFrameCutsOncePerBeat(twoLayers: Bool, selfCrossfade: Bool) throws {
        let single = try Self.runSlides(sameSceneOnTwoLayers: false, selfCrossfade: false)
        let st = try Self.runSlides(sameSceneOnTwoLayers: twoLayers, selfCrossfade: selfCrossfade)
        print("[media] twice per frame (layers \(twoLayers), self-crossfade \(selfCrossfade)): cuts \(st.cuts) vs single \(single.cuts), misses \(st.cutMisses), drawn \(st.framesDrawn)")
        #expect(st.cuts == single.cuts)
        #expect(st.cutMisses == 0)
        #expect(st.framesDrawn > 240)
    }
}
