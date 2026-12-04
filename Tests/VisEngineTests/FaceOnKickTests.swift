import Foundation
import ImageIO
import Metal
import Testing
import UniformTypeIdentifiers
import VisCore
@testable import VisEngine

/// Face on Kick (user request 2026-11-28). Fixture photos are generated into a temp folder (real faces never
/// enter the repo): opaque white and saturated red squares are the worst case for flashes.
@Suite(.serialized) struct FaceOnKickTests {
    static func writePNG(_ url: URL, w: Int, h: Int, rgba: (CGFloat, CGFloat, CGFloat, CGFloat)) throws {
        let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: rgba.0, green: rgba.1, blue: rgba.2, alpha: rgba.3)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let img = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        #expect(CGImageDestinationFinalize(dest))
    }

    static func fixtureFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("face-on-kick-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try writePNG(dir.appendingPathComponent("a-white.png"), w: 600, h: 800, rgba: (1, 1, 1, 1))
        try writePNG(dir.appendingPathComponent("b-red.png"), w: 800, h: 600, rgba: (1, 0, 0, 1))
        try Data("not an image".utf8).write(to: dir.appendingPathComponent("c-broken.png"))
        try Data("ignored".utf8).write(to: dir.appendingPathComponent("notes.txt"))
        return dir
    }

    @Test func loadsImagesSkipsBrokenOnes() throws {
        let dir = try Self.fixtureFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try FXHarness()
        let e = FaceOnKickEffect(folder: dir)
        try e.prepare(h.prepareContext)
        #expect(e.loadedCount == 2)
        #expect(e.skipped == ["c-broken.png"])
    }

    /// No folder / missing folder: prepare succeeds and the effect is a passthrough (same pixels as no effect).
    @Test(arguments: [false, true])
    func noPhotosIsPassthrough(missingFolder: Bool) throws {
        let h = try FXHarness()
        let folder: URL? = missingFolder ? URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)") : nil
        let e = FaceOnKickEffect(folder: folder)
        try e.prepare(h.prepareContext)
        #expect(e.loadedCount == 0)
        let s = IdleScene()
        try s.prepare(h.prepareContext)
        h.bpm = 175
        for f in 0..<60 {
            let beat = Double(f) / h.fps * h.bpm / 60
            let a = FXHarness.audio(.kicksOnly, beat: beat, frame: f)
            let ctx = h.context(frame: f, audio: a, quality: 2, params: s.parameters)
            let ectx = h.context(frame: f, audio: a, quality: 2, params: e.parameters, overrides: SceneContentTests.all(e.parameters, 1))
            let with = h.renderFrame(scene: s, effect: e, ctx: ctx, effectCtx: ectx)
            let without = h.renderFrame(scene: s, effect: nil, ctx: ctx)
            #expect(abs(with.meanLuma - without.meanLuma) < 1e-5 && with.bad == 0)
        }
    }

    /// Worst case: opaque white / red photos at the maximum size and amount, kicks on every beat at 250 BPM, over
    /// the darkest scene (Idle) and a bright one, photo normal and inverted: within the 3 flashes/s budget, no NaN,
    /// and the photos really are drawn.
    @Test(arguments: [0.0 as Float, 1.0])
    func flashSafeAtMaxSize(invert: Float) throws {
        let dir = try Self.fixtureFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let t = SceneContentTests()
        var o = SceneContentTests.all(FaceOnKickEffect().parameters, 1)
        o["invert"] = invert
        let withFaces = try t.flashRun(scene: { IdleScene() }, effect: { FaceOnKickEffect(folder: dir) },
                                       label: "Face on Kick (invert \(Int(invert))) over Idle", input: .kicksOnly, effectOverrides: o)
        let none = try t.flashRun(scene: { IdleScene() }, effect: nil, label: "Idle alone", input: .kicksOnly)
        #expect(withFaces.maxLuma > none.maxLuma + 0.02, "faces not drawn: \(withFaces.maxLuma) vs \(none.maxLuma)")
        _ = try t.flashRun(scene: { KaleidoFractalScene() }, effect: { FaceOnKickEffect(folder: dir) },
                           label: "Face on Kick (invert \(Int(invert))) over Kaleido", input: .kicksOnly, effectOverrides: o)
    }

    /// One face every N kicks (default: every kick, user request 2026-11-28). Kicks on every beat.
    @Test(arguments: [(175.0, nil as Float?, 1), (250.0, nil, 1), (175.0, 2.0, 2), (175.0, 4.0, 4)])
    func oneFaceEveryNKicks(bpm: Double, every: Float?, expected: Int) throws {
        let dir = try Self.fixtureFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try FXHarness()
        h.bpm = bpm
        let s = IdleScene(); try s.prepare(h.prepareContext)
        let e = FaceOnKickEffect(folder: dir); try e.prepare(h.prepareContext)
        var o: [String: Float] = [:]
        if let every { o["every"] = (every - 1) / 3 }   // normalised (stepped 1…4)
        for f in 0..<600 {   // 10 s
            let beat = Double(f) / h.fps * h.bpm / 60
            let a = FXHarness.audio(.kicksOnly, beat: beat, frame: f)
            let ctx = h.context(frame: f, audio: a, quality: 1, params: s.parameters)
            let ectx = h.context(frame: f, audio: a, quality: 1, params: e.parameters, overrides: o)
            h.renderFrame(scene: s, effect: e, ctx: ctx, effectCtx: ectx)
        }
        let kicks = Int(e.kicksSeen), faces = Int(e.facesShown)
        print("face on kick @\(Int(bpm)) every \(expected): \(kicks) kicks → \(faces) faces")
        #expect(kicks > 15)
        #expect(abs(faces - kicks / expected) <= 1, "\(kicks) kicks → \(faces) faces")
    }

    /// Each face stays fully visible for `hold` (default 0.5 s), then fades in 0.1 s (user request 2026-11-28).
    /// 60 BPM, kick every beat, every 2 kicks → a face every 2 s: ~0.5 s on, ~1.4 s off.
    @Test func faceStaysHalfASecond() throws {
        let dir = try Self.fixtureFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try FXHarness()
        h.bpm = 60
        let s = IdleScene(); try s.prepare(h.prepareContext)
        let e = FaceOnKickEffect(folder: dir); try e.prepare(h.prepareContext)
        var runs: [Int] = [], run = 0
        for f in 0..<600 {
            let beat = Double(f) / h.fps * h.bpm / 60
            let a = FXHarness.audio(.kicksOnly, beat: beat, frame: f)
            let ctx = h.context(frame: f, audio: a, quality: 1, params: s.parameters)
            let ectx = h.context(frame: f, audio: a, quality: 1, params: e.parameters, overrides: ["every": 1.0 / 3.0])
            h.renderFrame(scene: s, effect: e, ctx: ctx, effectCtx: ectx)
            if e.lastEnvelope >= 0.999 { run += 1 } else if run > 0 { runs.append(run); run = 0 }
        }
        print("face on kick hold runs (frames @60 fps): \(runs)")
        #expect(runs.count >= 3)
        #expect(runs.allSatisfy { abs($0 - 30) <= 2 }, "\(runs)")
    }

    @Test func neverSkippedUnderLoad() {
        #expect(!FaceOnKickEffect().skippableUnderLoad)
        #expect(InvertOnKickEffect().skippableUnderLoad)
    }

    /// Worst case through the REAL engine + flash limiter: opaque white / red faces on EVERY kick with the shortest
    /// hold (0.2 s, most on/off changes), over the dark Idle scene, 175 and 260 BPM. Must never be dimmed (content
    /// that needs the limiter is fixed, not the rule — CLAUDE.md §1b). 16:9, 16:10 and 4:3 (projectors).
    /// `perBeat` 4 = a kick-like hit on every 16th note (rolls / stutters, "Aztecorum" 2026-11-28).
    @Test(arguments: [(175.0, SIMD2<Int>(640, 360), 1), (260.0, SIMD2<Int>(640, 360), 1), (260.0, SIMD2<Int>(640, 400), 1),
                      (260.0, SIMD2<Int>(640, 480), 1), (175.0, SIMD2<Int>(640, 360), 4), (155.0, SIMD2<Int>(640, 480), 4),
                      // fastest rate the 0.11 s spacing allows (~9 events/s): 16ths at 133 BPM, 16th triplets at 180 BPM
                      (133.0, SIMD2<Int>(640, 360), 4), (133.0, SIMD2<Int>(640, 480), 4),
                      (180.0, SIMD2<Int>(640, 360), 6), (180.0, SIMD2<Int>(640, 480), 6)])
    func everyKickNeverDimmed(bpm: Double, size: SIMD2<Int>, perBeat: Int) throws {
        let dir = try Self.fixtureFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let h = try GPUHarness(internal: size, bpm: bpm)
        h.engine.controls.autoQuality = false
        h.engine.controls.forcedQuality = 0
        let c = MixDimmingTests.Counter()
        let ep = h.epoch
        h.engine.setInputs(FrameInputs(clock: { host, _ in
            var k = ClockState(); k.bpm = bpm; k.beat = max(0, HostTime.delta(host, ep)) * bpm / 60; return k
        }, audio: {
            let f = c.frame; c.frame += 1
            let beat = Double(f) / 60 * bpm / 60
            var au = FXHarness.audio(.kicksOnly, beat: beat, frame: f)
            au.kickHitCount = UInt32((beat * Double(perBeat)).rounded(.down)) + 1   // a hit every 1/perBeat beat
            return au
        }))
        _ = try h.prepareAndShow(IdleScene(), layer: 0)
        let e = FaceOnKickEffect(folder: dir)
        let chain = try h.engine.preparePostChain([e])
        if let p = chain.parameters(of: 0) {
            p.set("opacity", 1); p.set("size", 1); p.set("hold", 0); p.set("every", 0); p.set("rotation", 1)
        }
        h.engine.setPostChain(chain)
        var dimmed = 0
        var maxFlagged: Float = 0
        for _ in 0..<700 {
            h.render()
            if h.engine.limiterGain < 0.9999 { dimmed += 1 }
            maxFlagged = max(maxFlagged, h.engine.limiterFlaggedArea)
        }
        print(String(format: "[face] %d hits/beat %.0f BPM, %dx%d, hold 0.2 s, max size: %d faces, dimmed %d/700, max pixels over budget %.3f",
                     perBeat, bpm, size.x, size.y, Int(e.facesShown), dimmed, maxFlagged))
        #expect(e.facesShown > 20)
        #expect(dimmed == 0, "dimmed \(dimmed)")
        #expect(h.engine.limiterUnapproved == 0)
        h.engine.collectGarbage()
    }

    /// Mipmaps (2026-11-30): each level is the one above resampled to half size (vImage), down to 1×1, and the loaded
    /// texture carries every level.
    @Test func mipLevelsAreBoxAverages() throws {
        // a flat 8×8 image stays flat (same premultiplied value) at 4×4; a half-transparent / half-opaque one keeps
        // its mean coverage
        let flat = [UInt8](repeating: 0, count: 8 * 8 * 4).enumerated().map { i, _ in UInt8([40, 80, 120, 200][i % 4]) }
        let (o, n) = FaceOnKickEffect.halve(flat, side: 8)
        #expect(n == 4 && o.count == 4 * 4 * 4)
        #expect(o.enumerated().allSatisfy { i, v in abs(Int(v) - Int([40, 80, 120, 200][i % 4])) <= 1 })
        var half = [UInt8](repeating: 0, count: 8 * 8 * 4)
        for y in 0..<8 { for x in 4..<8 { for c in 0..<4 { half[(y * 8 + x) * 4 + c] = 255 } } }
        let (h, _) = FaceOnKickEffect.halve(half, side: 8)
        let meanA = stride(from: 3, to: h.count, by: 4).map { Double(h[$0]) }.reduce(0, +) / 16
        #expect(abs(meanA - 127.5) < 12)
        #expect(FaceOnKickEffect.halve([1, 2, 3, 4], side: 1).1 == 1)
        // premultiplied invariant after resampling a hard edge: colour never exceeds alpha
        #expect(stride(from: 0, to: h.count, by: 4).allSatisfy { h[$0] <= h[$0 + 3] && h[$0 + 1] <= h[$0 + 3] && h[$0 + 2] <= h[$0 + 3] })
        #expect(FaceOnKickEffect.mipLevels == 10)   // 768 → 384 → … → 3 → 1
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let (t, count, _) = FaceOnKickEffect.loadPhotos(device: device, folder: try Self.fixtureFolder())
        #expect(count > 0)
        #expect(t?.mipmapLevelCount == FaceOnKickEffect.mipLevels && t?.width == FaceOnKickEffect.slicePixels)
    }

    /// Load time of a real folder at 768 px + mipmaps (env FACE_DIR; private photos stay local, nothing is printed but
    /// counts and time). Must fit the 3 s load budget.
    @Test func realFolderLoadTime() {
        guard let dir = ProcessInfo.processInfo.environment["FACE_DIR"], let device = MTLCreateSystemDefaultDevice() else { return }
        let t0 = Date()
        let (_, count, skipped) = FaceOnKickEffect.loadPhotos(device: device, folder: URL(fileURLWithPath: dir))
        print(String(format: "[face-load] %d photos in %.2f s, %d skipped (%d over the time budget)", count, Date().timeIntervalSince(t0),
                     skipped.count, skipped.filter { $0.contains("time budget") }.count))
    }

    /// No repeats (user request 2026-11-30): with 86 photos, any photo comes back only after ≥ 20 others; with 5 photos,
    /// after all 4 others; with 1 photo, always that one. Every photo still gets shown.
    @Test(arguments: [86, 25, 21, 5, 2, 1])
    func faceComesBackOnlyAfterTwentyOthers(count: Int) {
        let p = NoRepeatPicker(window: FaceOnKickEffect.noRepeatCount, capacity: FaceOnKickEffect.maxPhotos)
        var rng = SystemRandomNumberGenerator()
        var seq: [Int] = []
        for _ in 0..<2000 { seq.append(p.pick(random: Float.random(in: 0..<1, using: &rng), count: count)) }
        let need = min(FaceOnKickEffect.noRepeatCount, count - 1)
        var lastSeen: [Int: Int] = [:], minGap = Int.max
        for (i, s) in seq.enumerated() {
            #expect(s >= 0 && s < count)
            if let j = lastSeen[s] { minGap = min(minGap, i - j - 1) }
            lastSeen[s] = i
        }
        if count > 1 { #expect(minGap >= need, "count \(count): a face came back after \(minGap) others") }
        #expect(Set(seq).count == count)
        #expect(p.pick(random: .nan, count: count) < count && p.pick(random: .infinity, count: count) < count)
    }
}
