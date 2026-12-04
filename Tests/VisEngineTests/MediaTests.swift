import Foundation
import Testing
import Metal
import Synchronization
import VisCore
@testable import VisEngine

@Suite struct SlideOrderTests {
    @Test func sequenceAndPingPong() {
        var o = SlideOrder(count: 4, seed: 1)
        #expect((0..<6).map { _ in o.next(.sequence) } == [0, 1, 2, 3, 0, 1])
        var p = SlideOrder(count: 4, seed: 1)
        #expect((0..<9).map { _ in p.next(.pingPong) } == [0, 1, 2, 3, 2, 1, 0, 1, 2])
    }

    @Test func randomNoRepeatIsAPermutationPerRoundWithoutBackToBackRepeats() {
        var o = SlideOrder(count: 7, seed: 42)
        var seq: [Int] = []
        for _ in 0..<5 {
            let round = (0..<7).map { _ in o.next(.randomNoRepeat) }
            #expect(Set(round).count == 7)
            seq += round
        }
        for (a, b) in zip(seq, seq.dropFirst()) { #expect(a != b) }
    }

    @Test func randomNeverRepeatsBackToBack() {
        var o = SlideOrder(count: 3, seed: 7)
        let seq = (0..<300).map { _ in o.next(.random) }
        for (a, b) in zip(seq, seq.dropFirst()) { #expect(a != b) }
        #expect(Set(seq).count == 3)
    }
}

/// S5-equivalent offscreen tests (generated 1080p H.264 clips). GPU suites run serialized.
@Suite(.serialized) struct MediaEngineTests {
    static func cutValue(_ m: SlideCutMode) -> Float { Float(m.rawValue) / 6 }

    @Test func deckLoadsClipsAndImagesAndSkipsCorruptFiles() throws {
        try MediaFixtures.ensure()
        let h = try GPUHarness(internal: [64, 36])
        // Content test, not a timing test: the full suite runs suites in parallel and has slowed this load to
        // 126 s with many suites holding ~1 GB decks at once (a clip hit a 120 s timeout). Timeouts: MediaTimeoutTests.
        // rt-review 4: the metadata read timed out too (3 clips "timed out reading the file" at 10 s, deck load
        // 106 s in the parallel full suite; 2 s alone) — every load timeout is lifted here, not just the head decode.
        var cfg = MediaConfiguration()
        cfg.headDecodeTimeout = 600
        cfg.metadataTimeout = 600
        cfg.uploadTimeout = 600
        let media = try MediaEngine(device: h.device, configuration: cfg)
        let deck = try media.loadDeck(at: MediaFixtures.deck)
        let videos = deck.items.filter(\.isVideo), images = deck.items.filter { !$0.isVideo }
        print(String(format: "[media] deck: %d clips, %d images, %.1f MB resident, head %.2f s/clip, loaded in %.2f s; skipped: %@",
                     videos.count, images.count, Double(deck.residentBytes) / 1_048_576, videos.first?.headSeconds ?? 0,
                     deck.loadSeconds, deck.skipped.map { "\($0.file) (\($0.reason))" }.joined(separator: ", ")))
        #expect(videos.filter { $0.name.hasPrefix("clip") }.count == 24)
        #expect(images.count == 2)
        let skippedFiles = Set(deck.skipped.map(\.file))
        #expect(skippedFiles.contains("broken.mp4"))
        #expect(skippedFiles.contains("readme.txt"))
        #expect(skippedFiles.contains("bad-image.jpg"))
        #expect(deck.residentBytes <= media.configuration.memoryBudget)
        #expect(media.residentBytes == deck.residentBytes)
        let maxSize = media.configuration.maxRenderSize   // default 1280×720 (user decision)
        for v in videos { #expect(v.decodedSize.x <= maxSize.x && v.decodedSize.y <= maxSize.y && v.headFrames >= 2) }
        if let big = images.first(where: { $0.name == "photo-large.png" }) {
            // 2400×1600 fitted into 1280×720 → scale 0.45 → 1080×720
            #expect(big.decodedSize == SIMD2(1080, 720), "downscaled to fit the decode size: \(big.decodedSize)")
        }
        media.unload(deck)
        #expect(media.residentBytes == deck.residentBytes, "still held by this test: not freed, so still counted")
    }

    @Test func memoryBudgetIsEnforced() throws {
        try MediaFixtures.ensure()
        let h = try GPUHarness(internal: [64, 36])
        var cfg = MediaConfiguration()
        cfg.memoryBudget = 64 << 20
        let media = try MediaEngine(device: h.device, configuration: cfg)
        let deck = try media.loadDeck(at: MediaFixtures.deck)
        #expect(deck.residentBytes <= cfg.memoryBudget, "\(deck.residentBytes)")
        #expect(deck.skipped.contains { $0.reason.contains("memory budget") } || deck.items.allSatisfy { $0.headFrames >= 2 })
    }

    /// Review E2: a reload of the same folder gets the same budget as the first load (the copy it replaces
    /// is not counted), instead of the budget minus the old copy.
    @Test func reloadGetsTheFullBudget() throws {
        try MediaFixtures.ensure()
        let h = try GPUHarness(internal: [64, 36])
        var cfg = MediaConfiguration()
        cfg.memoryBudget = 24 << 20
        let media = try MediaEngine(device: h.device, configuration: cfg)
        let first = try media.loadDeck(at: MediaFixtures.deck)
        #expect(first.residentBytes > cfg.memoryBudget / 2, "fixture must fill most of the budget: \(first.residentBytes)")
        let reloaded = try media.loadDeck(at: MediaFixtures.deck, replacing: first)
        #expect(reloaded.residentBytes == first.residentBytes)
        #expect(reloaded.count == first.count)
        // Not a replacement: the old copy still counts, so the second copy gets less.
        let extra = try? media.loadDeck(at: MediaFixtures.deck)
        #expect((extra?.residentBytes ?? 0) < first.residentBytes)
        // A deck the engine no longer owns earns no credit.
        media.unload(first)
        let after = try? media.loadDeck(at: MediaFixtures.deck, replacing: first)
        #expect((after?.residentBytes ?? 0) < first.residentBytes)
    }

    @Test func colourConversionAndImages() throws {
        try MediaFixtures.ensure()
        let h = try GPUHarness(internal: [160, 90])
        h.engine.controls.limiterBypass = true
        let media = try MediaEngine(device: h.device)
        let deck = try media.loadDeck(at: MediaFixtures.solid)
        #expect(deck.count == 2)
        let scene = SlideScene(media: media, deck: deck)
        let p = try h.prepareAndShow(scene)
        p.set(SlideScene.Param.order.rawValue, 0)       // sequence: grey clip, then red image
        p.set(SlideScene.Param.randomStart.rawValue, 0)
        h.render()
        let grey = h.pixel(80, 45)
        #expect(abs(grey.x - 0.5) < 0.04 && abs(grey.y - 0.5) < 0.04 && abs(grey.z - 0.5) < 0.04, "NV12 BT.709 grey: \(grey)")
        for _ in 0..<40 { h.render() }                    // 175 BPM → next beat → red image
        let red = h.pixel(80, 45)
        #expect(red.x > 0.97 && red.y < 0.03 && red.z < 0.03, "image: \(red)")
    }

    /// Cut every beat and every ½ beat at 250 BPM for 30 s simulated at 60 fps (1080p): every cut has its
    /// first frame, no starvation, no decoder created during the run, memory within budget.
    @Test(arguments: [SlideCutMode.beat, SlideCutMode.halfBeat, SlideCutMode.quarterBeat])
    func beatCutsAt250BPMNeverMissOrCreateDecoders(mode: SlideCutMode) throws {
        try MediaFixtures.ensure()
        let h = try GPUHarness(internal: [1920, 1080], bpm: 250)
        h.engine.controls.autoQuality = false
        let media = try MediaEngine(device: h.device)
        let deck = try media.loadDeck(at: MediaFixtures.deck)
        let scene = SlideScene(media: media, deck: deck)
        let p = try h.prepareAndShow(scene)
        p.set(SlideScene.Param.cut.rawValue, Self.cutValue(mode))
        let before = media.counters
        let frames = 30 * 60
        let gpu = Mutex<[Double]>([])
        for i in 0..<frames {
            guard let cb = h.queue.makeCommandBuffer() else { Issue.record("cb"); return }
            h.engine.encodeFrame(commandBuffer: cb, output: h.output, presentationHostTime: h.hostTime(frame: i))
            cb.addCompletedHandler { cb in gpu.withLock { $0.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) } }
            cb.commit()
            cb.waitUntilCompleted()
        }
        h.frame = frames
        let st = scene.stats, after = media.counters
        let expectedCuts = Int((30.0 * 250 / 60 / mode.periodBeats(quantum: 4)).rounded())
        let t = gpu.withLock { $0 }.sorted()
        let es = h.engine.stats
        print(String(format: "[media] 250 BPM %@: cuts %llu (expected ~%d), misses %llu, starved %llu, streamed shots %llu, readers created %llu, GPU p50 %.2f p99 %.2f ms, CPU encode p99 %.3f ms",
                     "\(mode)", st.cuts, expectedCuts, st.cutMisses, st.starvedFrames, st.streamedShots,
                     after.readersCreated - before.readersCreated, t[t.count / 2], t[Int(Double(t.count) * 0.99)], es.cpuP99))
        #expect(abs(Int(st.cuts) - expectedCuts) <= 2)
        #expect(st.cutMisses == 0)
        #expect(st.starvedFrames == 0)
        #expect(after.readersCreated == before.readersCreated, "no decoder may be created per cut")
        #expect(after.decodeErrors == before.decodeErrors)
        #expect(media.residentBytes <= media.configuration.memoryBudget)
        #expect(st.framesDrawn == UInt64(frames))
    }

    /// Every bar (shots longer than the cached head) in real time: the streaming decoder is prepared one shot
    /// ahead and keeps up; one reader per streamed shot at most, loops rewind instead of recreating.
    @Test func barCutsStreamInRealTimeWithoutStarving() throws {
        try MediaFixtures.ensure()
        let h = try GPUHarness(internal: [1920, 1080], bpm: 250)
        h.engine.controls.autoQuality = false
        let media = try MediaEngine(device: h.device)
        let deck = try media.loadDeck(at: MediaFixtures.deck)
        let scene = SlideScene(media: media, deck: deck)
        let p = try h.prepareAndShow(scene)
        p.set(SlideScene.Param.cut.rawValue, Self.cutValue(.bar))
        let before = media.counters
        let frames = 12 * 60
        let start = Date()
        for i in 0..<frames {
            let due = start.addingTimeInterval(Double(i) / 60)
            let wait = due.timeIntervalSinceNow
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
            h.render()
        }
        let st = scene.stats, after = media.counters
        print("[media] 250 BPM bar cuts, real time 12 s: cuts \(st.cuts), streamed shots \(st.streamedShots), starved \(st.starvedFrames), random-start fallbacks \(st.randomStartFallbacks), readers \(after.readersCreated - before.readersCreated), loops \(after.loopResets - before.loopResets), frames streamed \(after.framesStreamed - before.framesStreamed)")
        #expect(st.cuts >= 11)
        #expect(st.streamedShots > 0)
        #expect(st.cutMisses == 0)
        #expect(st.starvedFrames == 0)
        #expect(after.readersCreated - before.readersCreated <= st.cuts + 1, "at most one reader per shot (prepared ahead)")
        #expect(after.decodeErrors == before.decodeErrors)
    }

    /// ClockArbiter forward skip 10.98 → 13.01: exactly one cut.
    @Test func beatSkipIsOneCut() throws {
        try MediaFixtures.ensure()
        let calls = Atomic<Int>(0)
        let h = try GPUHarness(internal: [64, 36], clock: { _, _ in
            let i = calls.add(1, ordering: .relaxed).oldValue
            var c = ClockState()
            c.bpm = 120
            c.beat = i < 25 ? 10.5 + 0.02 * Double(i) : 13.01 + 0.02 * Double(i - 25)
            return c
        })
        let media = try MediaEngine(device: h.device)
        let deck = try media.loadDeck(at: MediaFixtures.solid)
        let scene = SlideScene(media: media, deck: deck)
        let p = try h.prepareAndShow(scene)
        p.set(SlideScene.Param.cut.rawValue, Self.cutValue(.beat))
        for _ in 0..<25 { h.render() }      // initial cut + crossing of beat 11? no: 10.5…10.98
        let c0 = scene.stats.cuts
        h.render()                           // 10.98 → 13.01
        #expect(scene.stats.cuts == c0 + 1)
        for _ in 0..<20 { h.render() }      // 13.03 … 13.41: no boundary
        #expect(scene.stats.cuts == c0 + 1)
        // ¼-beat mode: a skip is still one cut
        p.set(SlideScene.Param.cut.rawValue, Self.cutValue(.quarterBeat))
        let c1 = scene.stats.cuts
        h.render()
        #expect(scene.stats.cuts - c1 <= 1)
    }

    @Test func deckSwitchCutsImmediatelyAndOldDeckIsReleasedOffTheRenderThread() throws {
        try MediaFixtures.ensure()
        let h = try GPUHarness(internal: [64, 36])
        let media = try MediaEngine(device: h.device)
        weak var weakA: MediaDeck?
        let scene: SlideScene
        let b = try media.loadDeck(at: MediaFixtures.solid, name: "second")
        do {
            let a = try media.loadDeck(at: MediaFixtures.solid)
            weakA = a
            scene = SlideScene(media: media, deck: a)
            _ = try h.prepareAndShow(scene)
            for _ in 0..<3 { h.render() }
            media.unload(a)
        }
        let cuts = scene.stats.cuts
        scene.setDeck(b)
        h.render()
        #expect(scene.stats.cuts == cuts + 1)
        let deadline = Date().addingTimeInterval(2)
        while weakA != nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        #expect(weakA == nil, "old deck must be released (by the media janitor)")
    }
}
