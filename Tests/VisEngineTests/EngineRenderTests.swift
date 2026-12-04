import Foundation
import Testing
import Metal
import Synchronization
import VisCore
@testable import VisEngine

/// GPU suites run serialized so they don't distort each other (and the perf numbers).
@Suite(.serialized) struct EngineRenderTests {

    // MARK: pipeline + determinism

    @Test func testSceneRendersNonBlackAndDeterministic() throws {
        var audio = AudioFeatures()
        audio.kick = 0.6; audio.low = 0.5; audio.acid = 0.3
        func run() throws -> (bytes: [UInt8], luma: Float, info: FrameInfo) {
            let h = try GPUHarness(audio: audio)
            _ = try h.prepareAndShow(PulseGeometryScene())
            h.engine.setPostChain(try h.engine.preparePostChain([RGBSplitEffect()]))
            h.frame = 37
            let info = h.render()
            return (h.bytes(), h.meanLuma(), info)
        }
        let a = try run(), b = try run()
        #expect(a.info.renderSize == SIMD2(1920, 1080))
        #expect(a.info.outputWritten)
        #expect(a.luma > 0.02, "mean luma \(a.luma)")
        var lit = 0
        for i in stride(from: 0, to: a.bytes.count, by: 4) where Int(a.bytes[i]) + Int(a.bytes[i + 1]) + Int(a.bytes[i + 2]) > 6 { lit += 1 }
        #expect(lit > a.bytes.count / 4 / 4, "lit pixels \(lit)")
        #expect(a.bytes == b.bytes, "same ClockState/AudioFeatures/time must give identical pixels")
    }

    // MARK: layer blending

    @Test(arguments: [
        (BlendMode.alpha, SIMD3<Float>(0.35, 0.45, 0.55)),
        (BlendMode.add, SIMD3<Float>(0.45, 0.65, 0.85)),
        (BlendMode.screen, SIMD3<Float>(0.40, 0.55, 0.70)),
        (BlendMode.multiply, SIMD3<Float>(0.15, 0.30, 0.45)),
    ])
    func layerBlendMath(mode: BlendMode, expected: SIMD3<Float>) throws {
        let h = try GPUHarness(internal: [8, 8], format: .rgba16Float)
        h.engine.controls.limiterBypass = true
        _ = try h.prepareAndShow(SolidColorScene("base", SIMD4(0.2, 0.4, 0.6, 1)), layer: 0)
        _ = try h.prepareAndShow(SolidColorScene("top", SIMD4(0.5, 0.5, 0.5, 1)), layer: 1)
        h.engine.controls.setLayer(1, blend: mode)
        h.engine.controls.setLayer(1, opacity: 0.5)
        h.render()
        for (x, y) in [(0, 0), (3, 4), (7, 7)] {
            let p = h.pixelHalf(x, y)
            let d = max(abs(p.x - expected.x), abs(p.y - expected.y), abs(p.z - expected.z))
            #expect(d < 0.003, "\(mode) at \(x),\(y): got \(p) expected \(expected)")
        }
    }

    // MARK: flash limiter

    /// Independent flash counter (does not mirror the limiter): frame i is a full-field flash if its mean
    /// luma rose by more than 0.3 in one frame. Allowed flashes rise ≥ 0.5, slewed frames ~0.025.
    /// WCAG rise transitions of a per-frame series of LINEAR values (mean relative luminance by default;
    /// red: `delta: WCAG.deltaRed, darkMax: 2` on mean max(0, R − G − B)). See `WCAG`.
    static func flashFrames(_ y: [Float], delta: Float = WCAG.deltaY, darkMax: Float = WCAG.darkMax) -> [Int] {
        WCAG.riseFrames(y, delta: delta, darkMax: darkMax)
    }
    static func maxPerSlidingSecond(_ frames: [Int], fps: Int = 60) -> Int {
        frames.map { f in frames.filter { $0 >= f && $0 < f + fps }.count }.max() ?? 0
    }

    func alternatingRun(low: Float, high: Float, strobe: Bool) throws -> [Int] {
        let h = try GPUHarness(internal: [256, 144])
        h.engine.controls.strobeAllowed = strobe
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(low, low, low, 1)))
        var lumas: [Float] = []
        for i in 0..<180 {  // 3 s at 60 fps of alternation (30 Hz strobe)
            s.setGray(i % 2 == 0 ? low : high)
            h.render()
            lumas.append(h.meanY())
        }
        return Self.flashFrames(lumas)
    }

    /// Black↔white, mid-grey↔white and a white frame every other frame on a 0.45 scene.
    @Test(arguments: [(Float(0), Float(1)), (Float(0.5), Float(1)), (Float(0.45), Float(1))])
    func flashLimiterCapsFullFieldFlashesAt3PerSecond(low: Float, high: Float) throws {
        let flashes = try alternatingRun(low: low, high: high, strobe: false)
        let worst = Self.maxPerSlidingSecond(flashes)
        #expect(worst <= 3, "\(low)↔\(high): flashes at \(flashes)")
        #expect(flashes.count >= 6, "limiter should still let 3/s through over 3 s: \(flashes)")
    }

    @Test func strobeAllowedRaisesTheCap() throws {
        let flashes = try alternatingRun(low: 0, high: 1, strobe: true)
        let worst = Self.maxPerSlidingSecond(flashes)
        #expect(worst > 3 && worst <= 12, "worst \(worst) flashes \(flashes)")
        #expect(MasterControls().strobeAllowed == false, "strobe must default to off at launch")
    }

    /// Approved content (CLAUDE.md §1b): beat pulses and slide cuts on every beat at 250 BPM pass unclamped.
    /// Under the WCAG definition (2026-11-16) a full-screen pulse must stay below ΔY 0.1 to pass every beat
    /// (0.2 → 0.35 encoded = ΔY 0.067); a cut every beat is one transition per beat (≈ 2 flashes/s): passes.
    /// The former 0.15 → 0.55 pulse (ΔY 0.24, 4.2 flashes/s) is a WCAG flash: see `strongBeatPulseIsLimited`.
    @Test(arguments: ["pulse", "slides"])
    func beatPulsesAndSlideCutsAreNotLimited(kind: String) throws {
        let h = try GPUHarness(internal: [256, 144], bpm: 250)
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(0, 0, 0, 1)))
        var clampedFrames = 0
        var worstErr: Float = 0
        for i in 0..<240 {  // 4 s, 16+ beats
            let beat = h.beat(frame: i)
            let frac = Float(beat - beat.rounded(.down))
            let level: Float = kind == "pulse"
                ? 0.2 + 0.15 * exp(-8 * frac)                              // kick pulse 0.2 → 0.35
                : (Int(beat.rounded(.down)) % 2 == 0 ? 0.25 : 0.65)        // slide cut every beat
            s.setGray(level)
            h.render()
            if h.engine.limiterGain < 0.9999 { clampedFrames += 1 }
            worstErr = max(worstErr, abs(h.meanLuma() - level))
        }
        #expect(clampedFrames == 0)
        #expect(worstErr < 0.01)
    }

    /// WCAG: a full-screen kick pulse 0.15 → 0.55 (encoded; ΔY 0.24) on every beat at 250 BPM is > 3 flashes/s.
    @Test func strongBeatPulseIsLimited() throws {
        let h = try GPUHarness(internal: [256, 144], bpm: 250)
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(0, 0, 0, 1)))
        var ys: [Float] = []
        var clamped = 0
        for i in 0..<240 {
            let beat = h.beat(frame: i)
            s.setGray(0.15 + 0.4 * exp(-8 * Float(beat - beat.rounded(.down))))
            h.render()
            if h.engine.limiterGain < 0.9999 { clamped += 1 }
            ys.append(h.meanY())
        }
        let rises = Self.flashFrames(ys)
        #expect(clamped > 0)
        #expect(Self.maxPerSlidingSecond(rises) <= 3, "rises at \(rises)")
    }

    // MARK: master controls

    @Test func freezeHoldsAndBlackoutBlanks() throws {
        let h = try GPUHarness(internal: [32, 18])
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(0.4, 0.4, 0.4, 1)))
        h.render()
        #expect(abs(h.meanLuma() - 0.4) < 0.01)
        h.engine.controls.freeze = true
        s.setGray(0.3)
        let info = h.render()
        #expect(info.frozen)
        #expect(abs(h.meanLuma() - 0.4) < 0.01, "frozen frame must hold")
        h.engine.controls.blackout = true
        h.render()
        #expect(h.meanLuma() < 0.002)
        h.engine.controls.blackout = false
        h.engine.controls.freeze = false
        h.render()
        #expect(abs(h.meanLuma() - 0.3) < 0.01)
        h.engine.controls.brightness = 0.5
        h.render()
        #expect(abs(h.meanLuma() - 0.15) < 0.01)
    }

    // MARK: dynamic resolution

    @Test(arguments: [false, true])
    func degradedResolutionHasNoGarbageAtEdges(postFX: Bool) throws {
        let h = try GPUHarness(internal: [320, 180])
        h.engine.controls.limiterBypass = true
        h.engine.controls.postFXEnabled = postFX
        h.engine.setPostChain(try h.engine.preparePostChain([RGBSplitEffect()]))
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(1, 0, 1, 1)))  // magenta fills the whole texture
        h.render()
        s.setColor(SIMD4(0, 1, 0, 1))
        h.engine.controls.forcedQuality = 2  // 0.7 scale
        let info = h.render()
        #expect(info.renderSize == SIMD2(224, 126))
        let b = h.bytes()
        var worstRed: Float = 0, worstGreen: Float = 1
        for y in 0..<180 { for x in 0..<320 {
            let p = h.pixel(x, y, b)
            worstRed = max(worstRed, p.x); worstGreen = min(worstGreen, p.y)
        } }
        // scanlines (post on) darken by ≤ 30 %; no magenta from outside the rect anywhere
        #expect(worstRed < 0.01, "stale texels leaked: red \(worstRed)")
        #expect(worstGreen > (postFX ? 0.6 : 0.99), "green \(worstGreen)")
    }

    // MARK: scene swap + transitions

    final class Done: Sendable {
        let flag = Atomic<Bool>(false)
        let failed = Atomic<Bool>(false)
    }

    @Test func asyncPreparedCrossfadeSwapNeverDropsOutputAndInterpolates() throws {
        let h = try GPUHarness(internal: [64, 36], bpm: 120)   // 30 frames per beat
        _ = try h.prepareAndShow(SolidColorScene("red", SIMD4(1, 0, 0, 1)))
        for _ in 0..<10 { h.render() }
        let done = Done()
        h.engine.load({ SolidColorScene("blue", SIMD4(0, 0, 1, 1)) }, layer: 0,
                      transition: .crossfade(beats: 1, quantize: .beat)) { r in
            if case .failure = r { done.failed.store(true, ordering: .relaxed) }
            done.flag.store(true, ordering: .releasing)
        }
        var samples: [(frame: Int, beat: Double, r: Float, b: Float)] = []
        var guardFrames = 0
        // Render continuously while the scene compiles on the prepare queue, then through the transition.
        while guardFrames < 5000 {
            h.render()
            let p = h.pixel(32, 18)
            samples.append((h.frame - 1, h.beat(frame: h.frame - 1), p.x, p.z))
            guardFrames += 1
            if done.flag.load(ordering: .acquiring), p.z > 0.999, p.x < 0.001 { break }
        }
        let failed = done.failed.load(ordering: .relaxed)
        #expect(!failed)
        for s in samples { #expect(s.r + s.b > 0.97, "frame \(s.frame) had no output: \(s)") }
        for (a, b) in zip(samples, samples.dropFirst()) {
            #expect(b.r <= a.r + 0.005 && b.b >= a.b - 0.005, "non-monotonic \(a) → \(b)")
        }
        let blending = samples.filter { $0.r > 0.02 && $0.b > 0.02 }
        #expect(blending.count >= 25 && blending.count <= 31, "crossfade should last ~1 beat (30 frames): \(blending.count)")
        if let first = blending.first {
            #expect(abs(first.beat - first.beat.rounded()) < 0.05, "crossfade must start on a beat: \(first.beat)")
        }
        h.engine.collectGarbage()
    }

    @Test func cutOnBeatSwapsExactlyAtTheBeat() throws {
        let h = try GPUHarness(internal: [16, 16], bpm: 120)
        _ = try h.prepareAndShow(SolidColorScene("red", SIMD4(1, 0, 0, 1)))
        for _ in 0..<10 { h.render() }                    // beat 0.33
        let blue = try h.engine.prepare(SolidColorScene("blue", SIMD4(0, 0, 1, 1)))
        h.engine.schedule(blue, layer: 0, transition: .cutOnBeat)
        var firstBlue = -1
        for _ in 0..<40 {
            h.render()
            if firstBlue < 0, h.pixel(8, 8).z > 0.99 { firstBlue = h.frame - 1 }
        }
        #expect(firstBlue == 30, "beat 1.0 is frame 30 at 120 BPM / 60 fps")
    }

    @Test func wipeCoversLeftFirst() throws {
        let h = try GPUHarness(internal: [64, 36], bpm: 120)
        _ = try h.prepareAndShow(SolidColorScene("red", SIMD4(1, 0, 0, 1)))
        h.render()
        let blue = try h.engine.prepare(SolidColorScene("blue", SIMD4(0, 0, 1, 1)))
        h.engine.schedule(blue, layer: 0, transition: .wipe(beats: 1, quantize: .immediate))
        for _ in 0..<16 { h.render() }                     // progress 0.5
        let b = h.bytes()
        #expect(h.pixel(4, 18, b).z > 0.99)
        #expect(h.pixel(60, 18, b).x > 0.99)
    }

    // MARK: degradation ladder wiring (completion handler → slots → governor → render rect)

    @Test func overloadedGPUStepsTheRenderRectDown() throws {
        let h = try GPUHarness(internal: [320, 180]) { cfg in
            cfg.governorTuning.downFraction = 0       // every frame counts as "over budget"
            cfg.governorTuning.downFrames = 1
            cfg.governorTuning.cooldownFrames = 0
        }
        _ = try h.prepareAndShow(PulseGeometryScene())
        var last = h.render()
        #expect(last.qualityLevel == 0 && last.renderSize == SIMD2(320, 180))
        for _ in 0..<20 { last = h.render() }
        #expect(last.qualityLevel > 0, "governor never stepped down")
        #expect(last.renderSize.x < 320 && last.renderSize.y < 180, "\(last.renderSize)")
        h.engine.controls.autoQuality = false
        let manual = h.render()
        #expect(manual.qualityLevel == 0 && manual.renderSize == SIMD2(320, 180))
    }

    // MARK: perf

    // Timing: opt-in (VIS_PERF=1), see review P4.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIS_PERF"] == "1")) func offscreenPerf1080p() throws {
        let h = try GPUHarness()
        h.engine.controls.autoQuality = false               // measure full quality
        _ = try h.prepareAndShow(PulseGeometryScene())
        h.engine.setPostChain(try h.engine.preparePostChain([RGBSplitEffect()]))
        let times = Mutex<[Double]>([])
        let warmup = 30, measured = 300
        // GPU time per frame, one frame at a time: with frames submitted back-to-back, a command buffer's
        // gpuStart→gpuEnd also covers overlap with its neighbours (measured 3.4 → 9.6 ms for the same work),
        // so that number is not the frame's cost. Pipelined throughput is printed separately below.
        for i in 0..<(warmup + measured) {
            guard let cb = h.queue.makeCommandBuffer() else { Issue.record("no cb"); return }
            h.engine.encodeFrame(commandBuffer: cb, output: h.output, presentationHostTime: h.hostTime(frame: i))
            cb.addCompletedHandler { cb in
                if i >= warmup { times.withLock { $0.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) } }
            }
            cb.commit()
            cb.waitUntilCompleted()
        }
        let inFlight = DispatchSemaphore(value: 3)
        let t0 = DispatchTime.now().uptimeNanoseconds
        for i in 0..<measured {
            inFlight.wait()
            guard let cb = h.queue.makeCommandBuffer() else { Issue.record("no cb"); return }
            h.engine.encodeFrame(commandBuffer: cb, output: h.output, presentationHostTime: h.hostTime(frame: warmup + measured + i))
            cb.addCompletedHandler { _ in inFlight.signal() }
            cb.commit()
        }
        for _ in 0..<3 { inFlight.wait() }
        for _ in 0..<3 { inFlight.signal() }  // libdispatch traps if a semaphore dies below its initial value
        let throughput = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6 / Double(measured)
        print(String(format: "VisEngine offscreen 1080p pipelined throughput (3 in flight): %.2f ms/frame", throughput))
        #expect(throughput < 16.67 * 0.7)
        let t = times.withLock { $0 }.sorted()
        #expect(t.count == measured)
        let p50 = t[t.count / 2], p99 = t[min(t.count - 1, Int(Double(t.count) * 0.99))], mx = t.last ?? 0
        print(String(format: "VisEngine offscreen 1080p perf (PulseGeometry + RGBSplit + limiter + final): GPU p50 %.2f ms, p99 %.2f ms, max %.2f ms over %d frames",
                     p50, p99, mx, t.count))
        #expect(p99 < 16.67 * 0.7)
        let st = h.engine.stats
        #expect(st.frames > 0 && st.gpuP99 > 0 && st.cpuP99 > 0, "stats publish path: \(st)")
        print(String(format: "VisEngine CPU encode (debug build): p50 %.3f ms, p99 %.3f ms", st.cpuP50, st.cpuP99))
    }
}
