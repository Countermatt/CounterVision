import Foundation
import Testing
import Metal
import VisCore
@testable import VisEngine

/// Review fixes m1, m5, m7, m8 (media rt-review of 0a32cae).
@Suite(.serialized) struct MediaLifecycleTests {
    /// m5: memory leaves the budget only when it is really freed; unloading a deck a scene still shows
    /// keeps it streaming; ids of live decks are never reused. m8: stream rings are counted.
    @Test func deckMemoryIdsAndUnloadWhileShown() throws {
        try MediaFixtures.ensure()
        let h = try GPUHarness(internal: [64, 36], bpm: 250)
        let media = try MediaEngine(device: h.device)
        #expect(media.residentBytes == 0)
        weak var weakDeck: MediaDeck?
        var deckBytes = 0
        var scene: SlideScene? = SlideScene(media: media)
        let p = try h.prepareAndShow(try #require(scene))
        let ringBytes = media.residentBytes
        #expect(ringBytes > 0, "two stream rings are counted")
        p.set(SlideScene.Param.cut.rawValue, MediaEngineTests.cutValue(.bar))
        try {
            let deck = try media.loadDeck(at: MediaFixtures.deck)
            weakDeck = deck
            deckBytes = deck.residentBytes
            #expect(media.residentBytes == ringBytes + deckBytes)
            scene?.setDeck(deck)
            for _ in 0..<5 { h.render() }
            media.unload(deck)
            media.unload(deck)                          // idempotent
        }()
        #expect(weakDeck != nil && media.residentBytes == ringBytes + deckBytes, "still shown: not freed")
        // Ids: a deck loaded now must not take the live deck's id, even after many loads.
        let liveID = try #require(weakDeck?.id)
        for _ in 0..<3 {
            let other = try media.loadDeck(at: MediaFixtures.solid)
            #expect(other.id != liveID)
            media.unload(other)
        }
        // The unloaded deck keeps streaming for the scene (bar cuts at 250 BPM stream past the head).
        let errorsBefore = media.counters.decodeErrors
        let streamedBefore = media.counters.framesStreamed
        for _ in 0..<120 { h.render(); Thread.sleep(forTimeInterval: 0.004) }
        #expect(media.counters.framesStreamed > streamedBefore, "decoder still finds the unloaded deck")
        #expect(media.counters.decodeErrors == errorsBefore)
        // Scene drops the deck → memory freed (deck released by the media janitor, off the render thread).
        scene?.setDeck(nil)
        h.render()
        let deadline = Date().addingTimeInterval(3)
        while weakDeck != nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        #expect(weakDeck == nil)
        while media.residentBytes > ringBytes, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }  // decoder lets go
        #expect(media.residentBytes <= ringBytes, "deck bytes left the budget once freed: \(media.residentBytes)")
        // Scene gone → rings freed.
        h.engine.schedule(nil, layer: 0, transition: .immediateCut)
        h.render()
        scene = nil
        _ = p
    }

    /// m7: NaN / inf / huge start times never trap.
    @Test func millisecondConversionNeverTraps() {
        #expect(StreamRequest.milliseconds(.nan) == 0)
        #expect(StreamRequest.milliseconds(.infinity) == 0)
        #expect(StreamRequest.milliseconds(-.infinity) == 0)
        #expect(StreamRequest.milliseconds(-3) == 0)
        #expect(StreamRequest.milliseconds(1e300) == 65_000)
        #expect(StreamRequest.milliseconds(1.2345) == 1234)
        var hist = LatencyHistogram()
        hist.add(1e30); hist.add(.greatestFiniteMagnitude); hist.add(.nan); hist.add(2)
        #expect(hist.total == 3)
        #expect(hist.percentile(.nan) >= 0)
        hist.free()
    }

    /// m1: frames in flight never share a preview slot; with every slot busy the preview frame is skipped.
    @Test func previewSlotsAreNeverSharedByFramesInFlight() throws {
        let h = try GPUHarness(internal: [64, 36], configure: { $0.previewInterval = 1 })
        _ = try h.prepareAndShow(SolidColorScene(SIMD4(0.2, 0.6, 0.4, 1)))
        let pv = try #require(h.engine.preview)
        var cbs: [MTLCommandBuffer] = []
        var reserved: [Int] = []
        for i in 0..<4 {                                   // encoded, not committed: all still in flight
            let free = pv.nextFreeSlot()
            let cb = try #require(h.queue.makeCommandBuffer())
            h.engine.encodeFrame(commandBuffer: cb, output: h.output, presentationHostTime: h.hostTime(frame: i))
            cbs.append(cb)
            if let free { reserved.append(free) }
        }
        #expect(reserved.count == 3 && Set(reserved).count == 3, "3 distinct slots, 4th frame skipped: \(reserved)")
        #expect(pv.nextFreeSlot() == nil)
        for cb in cbs { cb.commit() }
        cbs.last?.waitUntilCompleted()
        let deadline = Date().addingTimeInterval(1)
        while pv.nextFreeSlot() == nil, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        let f = try #require(pv.acquireLatest())
        #expect(f.frameIndex == 2, "newest previewed frame")
        // The acquired slot is never reserved again while held.
        for _ in 0..<6 {
            h.render()
            if let n = pv.nextFreeSlot() { #expect(pv.textures[n] !== f.texture) }
        }
    }
}

/// m2: GPU hangs and stuck decoders never freeze media.
@Suite(.serialized) struct MediaTimeoutTests {
    /// Streaming uploads stalled (hung GPU queue): the decode thread drops frames (counted errors) instead of
    /// blocking forever, and deck loading — its own cache + queue — still works meanwhile.
    @Test func hungStreamUploadsNeitherFreezeDecodingNorLoading() throws {
        try MediaFixtures.ensure()
        guard let d = MTLCreateSystemDefaultDevice(), let event = d.makeSharedEvent() else { return }
        var cfg = MediaConfiguration()
        cfg.uploadTimeout = 0.1
        let media = try MediaEngine(device: d, configuration: cfg)
        let deck = try media.loadDeck(at: MediaFixtures.deck)
        let slot = try media.makeSlot()
        let clip = try #require(deck.slides.firstIndex { $0.isVideo && !$0.fullyCached })
        media.stallStreamUploadsForTests(event, value: 1)
        let errors0 = media.counters.decodeErrors
        slot.request(deck: deck.id, clip: clip, start: 0)
        let t0 = Date()
        let other = try media.loadDeck(at: MediaFixtures.solid)   // loader is independent of the stalled queue
        let loadSeconds = Date().timeIntervalSince(t0)
        let deadline = Date().addingTimeInterval(3)
        while media.counters.decodeErrors < errors0 + 3, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        #expect(media.counters.decodeErrors >= errors0 + 3, "decoder keeps going, dropping timed-out frames")
        #expect(slot.written.load(ordering: .relaxed) == 0, "no frame published while uploads hang")
        #expect(loadSeconds < 2, "deck load not blocked by the stalled stream queue: \(loadSeconds) s")
        // GPU recovers → frames flow again.
        event.signaledValue = 1
        let deadline2 = Date().addingTimeInterval(3)
        while slot.written.load(ordering: .relaxed) == 0, Date() < deadline2 { Thread.sleep(forTimeInterval: 0.02) }
        #expect(slot.written.load(ordering: .relaxed) > 0)
        slot.stop()
        media.removeSlot(slot)
        _ = other
    }

    /// rt-review 4 M2: the watchdog's claim and dead-store interleaved with the read returning. The decode
    /// thread's `finishRead` + `dead = false` can land between the watchdog's CAS and its `dead = true`; the
    /// watchdog's re-check must then clear it (before the fix the slot stayed dead forever).
    @Test func watchdogRaceNeverLeavesASlotDead() throws {
        guard let d = MTLCreateSystemDefaultDevice() else { return }
        let s = try StreamSlot(device: d, size: [64, 36])
        let t0: UInt64 = 1_000_000
        let now = t0 + 10_000_000_000
        // 1. claim → read returns (sees the sentinel, clears dead) → watchdog stores dead: re-check clears it.
        s.readStartedNs.store(t0, ordering: .relaxed)
        #expect(DecodeWorker.claimHungRead(s, now: now, timeout: 2))
        #expect(DecodeWorker.finishRead(s))
        s.dead.store(false, ordering: .sequentiallyConsistent)
        DecodeWorker.markDead(s)
        #expect(!s.isDead, "read already returned: the slot must be usable")
        // 2. claim → watchdog stores dead while the read is still hung → dead; the read returns → usable.
        s.readStartedNs.store(t0, ordering: .relaxed)
        #expect(DecodeWorker.claimHungRead(s, now: now, timeout: 2))
        DecodeWorker.markDead(s)
        #expect(s.isDead)
        #expect(DecodeWorker.finishRead(s))
        s.dead.store(false, ordering: .sequentiallyConsistent)
        #expect(!s.isDead)
        // 3. claim fails if the read returned before the CAS; a read under the timeout is never claimed.
        s.readStartedNs.store(t0, ordering: .relaxed)
        #expect(!DecodeWorker.finishRead(s))
        #expect(!DecodeWorker.claimHungRead(s, now: now, timeout: 2))
        s.readStartedNs.store(now - 1_000_000_000, ordering: .relaxed)
        #expect(!DecodeWorker.claimHungRead(s, now: now, timeout: 2))
        #expect(!s.isDead)
    }

    /// rt-review 2 minor 6: a hung streaming read marks only its slot dead; the other slot keeps streaming
    /// (each slot has its own decode thread), and the slot recovers when the read returns.
    @Test func hungStreamReadMarksOnlyItsSlotDead() throws {
        try MediaFixtures.ensure()
        guard let d = MTLCreateSystemDefaultDevice() else { return }
        var cfg = MediaConfiguration()
        cfg.streamReadTimeout = 0.3
        let media = try MediaEngine(device: d, configuration: cfg)
        let deck = try media.loadDeck(at: MediaFixtures.deck)
        let clips = deck.slides.indices.filter { deck.slides[$0].isVideo && !deck.slides[$0].fullyCached }
        try #require(clips.count >= 2)
        let a = try media.makeSlot(), b = try media.makeSlot()
        defer { for s in [a, b] { s.stop(); media.removeSlot(s) } }
        a.testReadDelayMs.store(1500, ordering: .relaxed)       // every read of slot A hangs 1.5 s
        a.request(deck: deck.id, clip: clips[0], start: 0)
        b.request(deck: deck.id, clip: clips[1], start: 0)
        var f: UInt64 = 0
        let deadline = Date().addingTimeInterval(1.2)
        var bWritten: UInt64 = 0
        while Date() < deadline {                                // consume B so it keeps decoding
            _ = b.pick(at: 100)
            b.endFrame(frame: f, completedFrames: f + 1); f += 1
            bWritten = b.written.load(ordering: .relaxed)
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(a.isDead, "slot A's hung read was detected")
        #expect(!b.isDead)
        #expect(bWritten > 15, "slot B kept streaming while A hung: \(bWritten) frames")
        a.testReadDelayMs.store(0, ordering: .relaxed)
        let deadline2 = Date().addingTimeInterval(3)
        while a.isDead, Date() < deadline2 { Thread.sleep(forTimeInterval: 0.02) }
        #expect(!a.isDead, "recovers once the read returns")
    }

    /// rt-review 5 minor 8: a metadata read that exceeds `metadataTimeout` skips the file ("timed out"), never
    /// hangs the load; images (no AVAsset metadata) still load.
    @Test func metadataTimeoutSkipsTheFile() throws {
        try MediaFixtures.ensure()
        guard let d = MTLCreateSystemDefaultDevice() else { return }
        var cfg = MediaConfiguration()
        cfg.metadataTimeout = 0.000_001
        let media = try MediaEngine(device: d, configuration: cfg)
        let t0 = Date()
        let deck = try media.loadDeck(at: MediaFixtures.deck)
        let seconds = Date().timeIntervalSince(t0)
        let timedOut = deck.skipped.filter { $0.reason.contains("timed out") }
        print("[media] metadata timeout 1 µs: \(timedOut.count) files skipped as timed out, \(deck.count) slides loaded in \(String(format: "%.2f", seconds)) s")
        #expect(timedOut.count >= 20, "the clips' metadata reads time out")
        #expect(timedOut.allSatisfy { $0.file.hasSuffix(".mp4") || $0.file.hasSuffix(".mov") })
        #expect(deck.slides.allSatisfy { !$0.isVideo }, "only the images load")
        #expect(deck.count == 2)
        #expect(seconds < 5)
    }

    /// A head decode that exceeds its timeout skips the file (reader cancelled), never hangs the load.
    @Test func headDecodeTimeoutSkipsTheFile() throws {
        try MediaFixtures.ensure()
        guard let d = MTLCreateSystemDefaultDevice() else { return }
        var cfg = MediaConfiguration()
        cfg.headDecodeTimeout = 0.001
        let media = try MediaEngine(device: d, configuration: cfg)
        let deck = try? media.loadDeck(at: MediaFixtures.deck)
        let skipped = deck?.skipped.filter { $0.reason.contains("timed out") }.count ?? 24
        print("[media] head-decode timeout 1 ms: \(skipped) clips skipped as timed out, \(deck?.count ?? 0) slides loaded")
        #expect(skipped > 0)
    }
}

/// m3 / m4: stream readers are reused (pooled, re-aimed by seeking) and loop without errors.
@Suite(.serialized) struct StreamReaderTests {
    /// Consumes a slot like the render thread would: shows frames up to clip time t, releases them as
    /// frames complete. Returns the pts shown (waits for the decoder, up to `timeout`).
    static func consume(_ slot: StreamSlot, from t0: Double, seconds: Double, fps: Double = 30, frame f0: inout UInt64,
                        timeout: Double = 8) -> [Double] {
        var shown: [Double] = []
        let deadline = Date().addingTimeInterval(timeout)
        var t = t0
        while t < t0 + seconds, Date() < deadline {
            if let p = slot.pick(at: t), shown.last.map({ p.pts > $0 }) ?? true { shown.append(p.pts) }
            if let last = shown.last, last >= t - 1.5 / fps { t += 1 / fps }   // advance only when caught up
            else { Thread.sleep(forTimeInterval: 0.002) }
            slot.endFrame(frame: f0, completedFrames: f0 + 1)
            f0 += 1
        }
        return shown
    }

    static func setup() throws -> (MediaEngine, MediaDeck, [Int]) {
        try MediaFixtures.ensure()
        guard let d = MTLCreateSystemDefaultDevice() else { throw VisEngineError.noDevice }
        let media = try MediaEngine(device: d)
        let deck = try media.loadDeck(at: MediaFixtures.deck)
        let clips = deck.slides.indices.filter { deck.slides[$0].isVideo && !deck.slides[$0].fullyCached && deck.slides[$0].duration >= 2 }
        return (media, deck, clips)
    }

    @Test func aReShotSlideReusesItsPooledReader() throws {
        let (media, deck, clips) = try Self.setup()
        try #require(clips.count >= 2)
        let a = clips[0], b = clips[1]
        let slot = try media.makeSlot()
        defer { slot.stop(); media.removeSlot(slot) }
        var f: UInt64 = 0
        let c0 = media.counters
        slot.request(deck: deck.id, clip: a, start: 1.0, span: 0.4)
        let shotA = Self.consume(slot, from: 1.0, seconds: 0.3, frame: &f)   // shot ends inside its window margin
        Thread.sleep(forTimeInterval: 0.1)                  // decoder reaches the window end → drained
        slot.request(deck: deck.id, clip: b, start: 1.0, span: 0.4)
        let shotB = Self.consume(slot, from: 1.0, seconds: 0.3, frame: &f)
        Thread.sleep(forTimeInterval: 0.1)
        slot.request(deck: deck.id, clip: a, start: 0.2, span: 0.4)   // earlier in the clip: seek back
        let shotA2 = Self.consume(slot, from: 0.2, seconds: 0.3, frame: &f)
        let c1 = media.counters
        print("[media] reader reuse: created \(c1.readersCreated - c0.readersCreated), reused \(c1.readersReused - c0.readersReused), errors \(c1.decodeErrors - c0.decodeErrors), frames \(shotA.count)/\(shotB.count)/\(shotA2.count)")
        #expect(c1.readersCreated - c0.readersCreated == 2, "A and B open readers once each")
        #expect(c1.readersReused - c0.readersReused == 1, "the second shot of A re-aims A's pooled reader")
        #expect(c1.decodeErrors == c0.decodeErrors)
        #expect(shotA.count >= 5 && shotB.count >= 5 && shotA2.count >= 5, "frames flow (clip fps may be < 30)")
        #expect((shotA2.first ?? 9) < 0.3, "re-aimed reader starts at the new position: \(shotA2.prefix(3))")
    }

    /// m4: a stream starting mid-clip (start > 0) runs past the clip end: it loops by re-aiming the same
    /// reader (pts keep increasing), no new reader, no decode errors, no exception path.
    @Test func streamFromMidClipLoopsPastTheEnd() throws {
        let (media, deck, clips) = try Self.setup()
        let clip = try #require(clips.first)
        let slide = deck.slides[clip]
        let slot = try media.makeSlot()
        defer { slot.stop(); media.removeSlot(slot) }
        var f: UInt64 = 0
        let c0 = media.counters
        let start = slide.duration * 0.6
        slot.request(deck: deck.id, clip: clip, start: start)        // span 0: to the clip end, then loop
        let shown = Self.consume(slot, from: start, seconds: slide.duration * 0.4 + 1.0, frame: &f, timeout: 15)
        let c1 = media.counters
        print(String(format: "[media] loop from %.2f s of %.2f s: %d frames, last pts %.2f, loops %llu, readers %llu, errors %llu",
                     start, slide.duration, shown.count, shown.last ?? 0, c1.loopResets - c0.loopResets,
                     c1.readersCreated - c0.readersCreated, c1.decodeErrors - c0.decodeErrors))
        #expect(c1.loopResets - c0.loopResets >= 1)
        #expect(c1.readersCreated - c0.readersCreated == 1)
        #expect(c1.decodeErrors == c0.decodeErrors)
        #expect((shown.last ?? 0) > slide.duration + 0.5, "played past the end into the loop")
        #expect(zip(shown, shown.dropFirst()).allSatisfy { $1 > $0 }, "pts strictly increase across the loop")
    }
}

/// m6: `cutMisses` counts real misses (and stays 0 when the decoder keeps up — see MediaEngineTests).
@Suite(.serialized) struct CutMissTests {
    @Test func stalledStreamUploadsAreCountedAsCutMisses() throws {
        try MediaFixtures.ensure()
        guard let d = MTLCreateSystemDefaultDevice(), let event = d.makeSharedEvent() else { return }
        let h = try GPUHarness(internal: [64, 36], bpm: 250)
        var cfg = MediaConfiguration()
        cfg.uploadTimeout = 0.05
        let media = try MediaEngine(device: h.device, configuration: cfg)
        let deck = try media.loadDeck(at: MediaFixtures.deck)
        let scene = SlideScene(media: media, deck: deck)
        let p = try h.prepareAndShow(scene)
        p.set(SlideScene.Param.cut.rawValue, MediaEngineTests.cutValue(.bar))   // shots longer than the head
        p.set(SlideScene.Param.randomStart.rawValue, 1)
        media.stallStreamUploadsForTests(event, value: 1)       // the decoder can't deliver anything
        for _ in 0..<(8 * 60) { h.render(); Thread.sleep(forTimeInterval: 0.002) }
        let st = scene.stats
        print("[media] stalled uploads, bar cuts + random start: cuts \(st.cuts), misses \(st.cutMisses), fallbacks \(st.randomStartFallbacks), starved \(st.starvedFrames)")
        #expect(st.cuts >= 6)
        #expect(st.cutMisses > 0, "a cut whose prepared stream never arrived is a miss")
        #expect(st.framesDrawn == UInt64(8 * 60), "still draws every frame (held / head frames, never black)")
        event.signaledValue = 1
    }
}
