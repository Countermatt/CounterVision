import Foundation
import Testing
import Metal
import Synchronization
import VisCore
@testable import VisEngine

/// Records where it was deallocated.
final class ThreadRecord: Sendable {
    let id = Atomic<UInt32>(0)
}
final class DeinitProbe: Sendable {
    let record: ThreadRecord
    init(_ r: ThreadRecord) { record = r }
    deinit { record.id.store(RenderEngine.currentThreadID(), ordering: .releasing) }
}

/// Records the beats the scene saw (render thread only).
final class BeatRecorderScene: VisualScene, @unchecked Sendable {
    let name = "beat-recorder"
    var parameters: [SceneParameter] { [] }
    var beats: [Double] = []
    func prepare(_ context: ScenePrepareContext) throws {}
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        beats.append(context.clock.beat)
        context.beginFullscreenPass(cb, target: target, clearColor: MTLClearColor(red: 0.2, green: 0.2, blue: 0.2, alpha: 1))?.endEncoding()
    }
}

/// Gray 0.3 everywhere; param 0 selects a bad texel at (3,3): 0 = NaN, 1 = +Inf, 2 = none.
final class BadTexelScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    let name = "bad-texel"
    var parameters: [SceneParameter] { [SceneParameter("mode", default: 0, range: 0...2)] }
    static let source = """
    fragment float4 bad_fragment(VisVertexOut in [[stage_in]], constant SceneParams& p [[buffer(1)]]) {
        uint2 px = uint2(in.position.xy);
        float mode = vis_param(p, 0);
        if (px.x == 3 && px.y == 3) {
            if (mode < 0.5) return float4(as_type<float>(0x7fc00000u));
            if (mode < 1.5) return float4(as_type<float>(0x7f800000u));
        }
        return float4(0.3, 0.3, 0.3, 1.0);
    }
    """
    func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(source: Self.source, name: "bad")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "bad_fragment", pixelFormat: context.pixelFormat)
    }
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(cb, target: target) else { return }
        enc.setRenderPipelineState(pso)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

struct UncheckedBox<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }

/// Runs `body` on a brand-new thread and waits (GCD `sync` would run it on the calling thread).
func onOtherThread<T: Sendable>(_ body: @escaping @Sendable () -> T) -> T {
    let box = Mutex<T?>(nil)
    let done = DispatchSemaphore(value: 0)
    let t = Thread { box.withLock { $0 = body() }; done.signal() }
    t.start()
    done.wait()
    return box.withLock { $0! }
}

/// Flat colour; records which frames had a beat event (render thread only).
final class EventRecorderScene: VisualScene, @unchecked Sendable {
    let name = "events"
    let color: MTLClearColor
    var beatEventFrames: [UInt64] = []
    var barEventFrames: [UInt64] = []
    init(_ c: MTLClearColor) { color = c }
    var parameters: [SceneParameter] { [] }
    func prepare(_ context: ScenePrepareContext) throws {}
    func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        if context.beatEvent { beatEventFrames.append(context.frameIndex) }
        if context.barEvent { barEventFrames.append(context.frameIndex) }
        context.beginFullscreenPass(cb, target: target, clearColor: color)?.endEncoding()
    }
}

@Suite(.serialized) struct RobustnessTests {

    /// ClockArbiter forward skip (10.98 → 13.01 in one frame): one beat event, one quantised start, and the
    /// crossfade still lasts a full beat (it is not jumped by the skipped beats).
    @Test func forwardBeatSkipIsOneEventAndOneStart() throws {
        let calls = Atomic<Int>(0)
        let h = try GPUHarness(internal: [16, 16], clock: { _, _ in
            let i = calls.add(1, ordering: .relaxed).oldValue
            var c = ClockState()
            c.bpm = 120
            c.beat = i < 25 ? 10.5 + 0.02 * Double(i) : 13.01 + 0.02 * Double(i - 25)
            return c
        })
        let red = EventRecorderScene(MTLClearColor(red: 1, green: 0, blue: 0, alpha: 1))
        let blue = EventRecorderScene(MTLClearColor(red: 0, green: 0, blue: 1, alpha: 1))
        _ = try h.prepareAndShow(red)
        for _ in 0..<5 { h.render() }
        h.engine.schedule(try h.engine.prepare(blue), layer: 0, transition: .crossfade(beats: 1, quantize: .beat))
        var blueAt: [Float] = Array(repeating: 0, count: 5)
        for _ in 5..<85 { h.render(); blueAt.append(h.pixel(8, 8).z) }   // beat 14 is crossed at frame 75
        let events = Set((red.beatEventFrames + blue.beatEventFrames).filter { $0 < 75 })
        #expect(events == [25], "beat events at \(events.sorted())")
        #expect(red.barEventFrames.filter { $0 < 75 } == [25], "bar 12 crossed once at the skip")
        // Starts at the skip frame (musical beat 11.01), progress 0.01 → still almost all red.
        #expect(blueAt[24] < 0.01 && blueAt[25] < 0.05, "transition started early or jumped: \(blueAt[24]) \(blueAt[25])")
        let blending = blueAt.enumerated().filter { $0.element > 0.02 && $0.element < 0.98 }.map(\.offset)
        #expect(blending.count >= 45 && blending.count <= 50, "crossfade should last ~1 beat (50 frames): \(blending.count)")
        #expect(blueAt[76] > 0.98)
    }


    // B1: replacing inputs never releases the old ones on the render thread.
    @Test func oldInputsAreReleasedOffTheRenderThread() throws {
        let h = try GPUHarness(internal: [16, 16])
        let deinitThread = ThreadRecord()
        do {
            let probe = DeinitProbe(deinitThread)
            h.engine.setInputs(FrameInputs(clock: { _, _ in _ = probe; return ClockState() }, audio: { AudioFeatures() }))
        }
        h.render()                                    // probe inputs become current
        h.engine.setInputs(.freeRunning(epoch: h.epoch))
        h.render()                                    // probe inputs swapped out → retire queue
        let renderThread = RenderEngine.currentThreadID()
        let early = deinitThread.id.load(ordering: .acquiring)
        #expect(early != renderThread)
        let engine = h.engine
        onOtherThread { engine.collectGarbage() }
        let freedOn = deinitThread.id.load(ordering: .acquiring)
        #expect(freedOn != 0, "old inputs never released")
        #expect(freedOn != renderThread, "old inputs were released on the render thread")
    }

    // M1: a misbehaving clock never makes the beat go backwards / non-finite.
    @Test func beatStaysMonotonicWhenTheClockMisbehaves() throws {
        let calls = Atomic<Int>(0)
        let h = try GPUHarness(internal: [16, 16], clock: { _, _ in
            let i = calls.add(1, ordering: .relaxed).oldValue
            var c = ClockState()
            c.bpm = i == 12 ? .nan : 120
            c.beat = i == 10 ? .nan : (i >= 20 ? Double(i) * 0.1 - 5 : Double(i) * 0.1)
            return c
        })
        let scene = BeatRecorderScene()
        _ = try h.prepareAndShow(scene)
        for _ in 0..<30 { h.render() }
        #expect(scene.beats.allSatisfy { $0.isFinite })
        for (a, b) in zip(scene.beats, scene.beats.dropFirst()) { #expect(b >= a, "beat went backwards \(a) → \(b)") }
        let errors = h.engine.stats.clockErrors
        #expect(errors >= 11, "NaN beat, NaN bpm and 10 backwards frames must be counted: \(errors)")
    }

    // M4: NaN / Inf texels cannot poison the limiter or reach the output.
    @Test(arguments: [(Float(0), Float(1)), (Float(0.5), Float(0))])   // (NaN, brightness 1), (Inf, brightness 0)
    func nonFiniteTexelsAreContained(mode: Float, brightness: Float) throws {
        let h = try GPUHarness(internal: [32, 18], format: .rgba16Float)
        let s = try h.prepareAndShow(BadTexelScene())
        s.set(0, mode)
        h.engine.controls.brightness = brightness
        for _ in 0..<5 {
            h.render()
            let px = h.halfPixels()
            #expect(px.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }, "non-finite output")
            #expect(h.engine.limiterGain.isFinite && h.engine.limiterGain >= 0 && h.engine.limiterGain <= 1)
            #expect(h.engine.limiterMeasuredLuma.isFinite)
            if brightness == 0 { #expect(px.allSatisfy { $0.x == 0 && $0.y == 0 && $0.z == 0 }) }
        }
        // Recovery: clean content, full brightness → normal 0.3 grey, unclamped (state not poisoned).
        s.set(0, 1)  // mode 2 (none)
        h.engine.controls.brightness = 1
        for _ in 0..<3 { h.render() }
        let px = h.halfPixels()
        #expect(px.allSatisfy { abs($0.x - 0.3) < 0.01 }, "limiter state poisoned")
        #expect(h.engine.limiterGain == 1)
    }

    // M5: slow ramp + hard cut every beat at 260 BPM, at 60 and 120 Hz.
    @Test(arguments: [60.0, 120.0])
    func rampThenHardCutIsCapped(fps: Double) throws {
        let h = try GPUHarness(internal: [64, 36], bpm: 260)
        h.fps = fps
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(0, 0, 0, 1)))
        let period = 60.0 / 260, ramp = 8 / fps
        var lumas: [Float] = []
        for i in 0..<Int(3 * fps) {
            let phase = (Double(i) / fps).truncatingRemainder(dividingBy: period)
            s.setGray(Float(min(1, phase / ramp)))
            h.render()
            lumas.append(h.meanLuma())
        }
        // Independent counter: a full-field flash = a dark (≤ 0.2) → bright (≥ 0.7) excursion.
        var swings: [Int] = [], wasDark = true
        for (i, l) in lumas.enumerated() {
            if l <= 0.2 { wasDark = true } else if l >= 0.7, wasDark { swings.append(i); wasDark = false }
        }
        let worst = EngineRenderTests.maxPerSlidingSecond(swings, fps: Int(fps))
        #expect(worst <= 3, "\(fps) Hz: swings at \(swings)")
        #expect(swings.count >= 6, "\(fps) Hz: the limiter should still let 3/s through: \(swings)")
    }

    // M5: saturated red strobe (luma only 0.21) is capped by the red-dominance term.
    @Test func redStrobeIsCapped() throws {
        let h = try GPUHarness(internal: [64, 36])
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(0, 0, 0, 1)))
        var reds: [Float] = []
        for i in 0..<180 {
            s.setColor(i % 2 == 0 ? SIMD4(0, 0, 0, 1) : SIMD4(1, 0, 0, 1))
            h.render()
            reds.append(h.meanRedQ())
        }
        let flashes = EngineRenderTests.flashFrames(reds, delta: WCAG.deltaRed, darkMax: 2)
        #expect(EngineRenderTests.maxPerSlidingSecond(flashes) <= 3, "red flashes at \(flashes)")
        #expect(flashes.count >= 6)
    }

    // Minor 6: the hourly Float time-base rebase keeps the sliding window intact.
    @Test func flashCapHoldsAcrossTheHourlyTimeRebase() throws {
        let h = try GPUHarness(internal: [64, 36])
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(0, 0, 0, 1)))
        h.frame = 3599 * 60   // t = 3599 s; rebase happens at 3600 s
        var lumas: [Float] = []
        for i in 0..<180 {
            s.setGray(i % 2 == 0 ? 0 : 1)
            h.render()
            lumas.append(h.meanY())
        }
        let flashes = EngineRenderTests.flashFrames(lumas)
        #expect(EngineRenderTests.maxPerSlidingSecond(flashes) <= 3, "flashes at \(flashes)")
        #expect(flashes.count >= 6)
    }

    // M9: a second thread calling encodeFrame is rejected (frame skipped + counted), never traps.
    @Test func foreignThreadFramesAreSkipped() throws {
        let h = try GPUHarness(internal: [16, 16])
        _ = try h.prepareAndShow(SolidColorScene(SIMD4(0.5, 0.5, 0.5, 1)))
        h.render()                                     // this thread becomes the owner
        let engine = h.engine, host = h.hostTime(frame: 1)
        let gpu = UncheckedBox((h.queue, h.output))
        let skipped = onOtherThread { () -> Bool in
            let (queue, output) = gpu.value
            guard let cb = queue.makeCommandBuffer() else { return false }
            let info = engine.encodeFrame(commandBuffer: cb, output: output, presentationHostTime: host)
            cb.commit(); cb.waitUntilCompleted()
            return info.skipped
        }
        #expect(skipped)
        for _ in 0..<20 { h.render() }                 // owner keeps rendering; stats published
        #expect(h.engine.stats.foreignThreadFrames == 1)
        #expect(abs(h.meanLuma() - 0.5) < 0.01)
    }
}
