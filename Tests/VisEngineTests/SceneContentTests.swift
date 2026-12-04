import Foundation
import Testing
import Metal
import Synchronization
import VisCore
@testable import VisEngine

/// visual-fx P0 content: every scene / post effect prepares, renders sane output for silence, typical and
/// maxed input, is deterministic, keeps full-field flashes ≤ 3/s at 250 BPM before the limiter, and
/// reports GPU cost at scene quality 0/1/2 at 1080p.
@Suite(.serialized) struct SceneContentTests {
    typealias Make = @Sendable () -> any VisualScene
    typealias MakeFX = @Sendable () -> any PostEffect

    static let sceneNames = FXContent.sceneFactories.map(\.name)
    static let effectNames = FXContent.effectFactories.map(\.name)

    static func makeScene(_ n: String) -> (any VisualScene)? { FXContent.sceneFactories.first { $0.name == n }?.make() }
    static func makeEffect(_ n: String) -> (any PostEffect)? { FXContent.effectFactories.first { $0.name == n }?.make() }

    // MARK: sanity + determinism

    @Test(arguments: sceneNames)
    func sceneRendersSaneAndDeterministic(name: String) throws {
        let h = try FXHarness()
        func run(_ input: FXHarness.Input, frames: Int, quality: Int = 2) throws -> (FXHarness.Stats, [UInt8]) {
            guard let s = Self.makeScene(name) else { throw VisEngineError.functionMissing(name) }
            try s.prepare(h.prepareContext)
            var st = FXHarness.Stats(meanLuma: 0, bad: 0)
            for f in 0..<frames {
                let beat = Double(f) / h.fps * h.bpm / 60
                let ctx = h.context(frame: f, audio: FXHarness.audio(input, beat: beat, frame: f), quality: quality, params: s.parameters)
                st = h.renderFrame(scene: s, effect: nil, ctx: ctx)
            }
            return (st, h.snapshotBytes(h.sceneTex))
        }
        let typical = try run(.typical, frames: 40)
        let again = try run(.typical, frames: 40)
        let silence = try run(.silence, frames: 40)
        let maxed = try run(.maxed, frames: 40)
        let low = try run(.typical, frames: 10, quality: 0)
        print(String(format: "[fx] %@: mean luma typical %.3f silence %.3f maxed %.3f q0 %.3f", name,
                     typical.0.meanLuma, silence.0.meanLuma, maxed.0.meanLuma, low.0.meanLuma))
        let floor: Float = name == "Idle" ? 0.003 : 0.01   // Idle is dark by design (V11)
        #expect(typical.0.meanLuma > floor, "typical is black: \(typical.0.meanLuma)")
        #expect(low.0.meanLuma > floor, "quality 0 is black: \(low.0.meanLuma)")
        #expect(silence.0.meanLuma > 0.003, "silence should still show something: \(silence.0.meanLuma)")
        for (label, r) in [("typical", typical), ("silence", silence), ("maxed", maxed), ("q0", low)] {
            #expect(r.0.bad == 0, "\(label): \(r.0.bad) NaN/Inf pixels")
            #expect(r.0.meanLuma < 0.6, "\(label): too bright \(r.0.meanLuma)")
        }
        #expect(typical.1 == again.1, "fixed inputs must give identical pixels")
    }

    @Test(arguments: effectNames)
    func effectRendersSaneAndDeterministic(name: String) throws {
        let h = try FXHarness()
        func run(_ input: FXHarness.Input, frames: Int, quality: Int = 2) throws -> (FXHarness.Stats, [UInt8]) {
            let base = KaleidoFractalScene()
            try base.prepare(h.prepareContext)
            guard let e = Self.makeEffect(name) else { throw VisEngineError.functionMissing(name) }
            try e.prepare(h.prepareContext)
            var st = FXHarness.Stats(meanLuma: 0, bad: 0)
            for f in 0..<frames {
                let beat = Double(f) / h.fps * h.bpm / 60
                let audio = FXHarness.audio(input, beat: beat, frame: f)
                let ctx = h.context(frame: f, audio: audio, quality: quality, params: base.parameters)
                let ectx = h.context(frame: f, audio: audio, quality: quality, params: e.parameters)
                st = h.renderFrame(scene: base, effect: e, ctx: ctx, effectCtx: ectx)
            }
            return (st, h.snapshotBytes(h.postTex))
        }
        let typical = try run(.typical, frames: 30)
        let again = try run(.typical, frames: 30)
        let silence = try run(.silence, frames: 30)
        let maxed = try run(.maxed, frames: 30)
        print(String(format: "[fx] post %@: mean luma typical %.3f silence %.3f maxed %.3f", name,
                     typical.0.meanLuma, silence.0.meanLuma, maxed.0.meanLuma))
        #expect(typical.0.meanLuma > 0.01)
        for (label, r) in [("typical", typical), ("silence", silence), ("maxed", maxed)] {
            #expect(r.0.bad == 0, "\(label): \(r.0.bad) NaN/Inf pixels")
            #expect(r.0.meanLuma < 0.7, "\(label): too bright \(r.0.meanLuma)")
        }
        #expect(typical.1 == again.1, "fixed inputs must give identical pixels")
    }

    // MARK: flash safety (before the engine limiter)

    static func flashFrames(_ l: [Float], rise: Float = 0.3) -> [Int] {
        var out: [Int] = []
        for i in 1..<l.count where l[i] - l[i - 1] > rise { out.append(i) }
        return out
    }
    static func maxPerSlidingSecond(_ frames: [Int], fps: Int = 60) -> Int {
        frames.map { f in frames.filter { $0 >= f && $0 < f + fps }.count }.max() ?? 0
    }

    @discardableResult
    func flashRun(scene make: () -> (any VisualScene)?, effect makeFX: (() -> (any PostEffect)?)?, label: String,
                  input: FXHarness.Input = .typical, sceneOverrides: [String: Float] = [:],
                  effectOverrides: [String: Float] = [:]) throws -> (maxRise: Float, maxLuma: Float, bad: Int) {
        let h = try FXHarness()
        h.bpm = 250
        guard let s = make() else { throw VisEngineError.functionMissing(label) }
        try s.prepare(h.prepareContext)
        let e = makeFX?() ?? nil
        try e?.prepare(h.prepareContext)
        var lumas: [Float] = []
        var bad = 0
        for f in 0..<240 {   // 4 s at 60 fps, 250 BPM: a kick every 14.4 frames
            let beat = Double(f) / h.fps * h.bpm / 60
            let audio = FXHarness.audio(input, beat: beat, frame: f)
            let ctx = h.context(frame: f, audio: audio, quality: 2, params: s.parameters, overrides: sceneOverrides)
            let ectx = e.map { h.context(frame: f, audio: audio, quality: 2, params: $0.parameters, overrides: effectOverrides) }
            let st = h.renderFrame(scene: s, effect: e, ctx: ctx, effectCtx: ectx)
            bad += st.bad
            lumas.append(st.meanLuma)
        }
        var maxRise: Float = 0
        for i in 1..<lumas.count { maxRise = max(maxRise, lumas[i] - lumas[i - 1]) }
        let flashes = Self.flashFrames(lumas)
        let worst = Self.maxPerSlidingSecond(flashes)
        print(String(format: "[fx] flash %@: max frame-to-frame luma rise %.3f, mean %.3f..%.3f, flashes/s worst %d",
                     label, maxRise, lumas.min() ?? 0, lumas.max() ?? 0, worst))
        #expect(worst <= 3, "\(label): \(flashes)")
        #expect(bad == 0, "\(label): \(bad) NaN/Inf pixels")
        return (maxRise, lumas.max() ?? 0, bad)
    }

    static func all(_ params: [SceneParameter], _ v: Float) -> [String: Float] {
        Dictionary(uniqueKeysWithValues: params.map { ($0.name, v) })
    }

    /// Every palette (V9) and both parameter extremes (auto-pilot / MIDI will hit 0 and 1): sane output
    /// and flash-safe at 250 BPM with kicks on every beat. Palette 3 (B/W) hard-thresholds, so it is
    /// the one most likely to turn a kick pulse into a large-area swing.
    @Test(arguments: sceneNames)
    func scenePalettesAndExtremesAreFlashSafe(name: String) throws {
        guard let params = Self.makeScene(name)?.parameters else { return }
        var cases: [(String, [String: Float])] = (0...3).map { ("palette \($0)", ["palette": Float($0) / 3]) }
        cases.append(("all params 0", Self.all(params, 0)))
        cases.append(("all params 1", Self.all(params, 1)))
        for (label, o) in cases {
            let r = try flashRun(scene: { Self.makeScene(name) }, effect: nil, label: "\(name) \(label)", sceneOverrides: o)
            #expect(r.maxLuma < 0.6, "\(name) \(label): too bright \(r.maxLuma)")
            let mx = try flashRun(scene: { Self.makeScene(name) }, effect: nil, label: "\(name) \(label) maxed", input: .maxed, sceneOverrides: o)
            #expect(mx.maxLuma < 0.6, "\(name) \(label) maxed: too bright \(mx.maxLuma)")
        }
    }

    @Test(arguments: effectNames)
    func effectExtremesAreFlashSafe(name: String) throws {
        guard let params = Self.makeEffect(name)?.parameters else { return }
        for v: Float in [0, 1] {
            for (sceneLabel, mk) in [("Idle", { IdleScene() as any VisualScene }), ("Kaleido", { KaleidoFractalScene() as any VisualScene })] {
                let r = try flashRun(scene: mk, effect: { Self.makeEffect(name) }, label: "\(name) all \(Int(v)) over \(sceneLabel)",
                                     effectOverrides: Self.all(params, v))
                #expect(r.maxLuma < 0.7, "\(name) all \(v) over \(sceneLabel): \(r.maxLuma)")
            }
        }
    }

    @Test(arguments: sceneNames)
    func sceneFlashSafetyAt250BPM(name: String) throws {
        try flashRun(scene: { Self.makeScene(name) }, effect: nil, label: name)
    }

    @Test(arguments: effectNames)
    func effectFlashSafetyAt250BPM(name: String) throws {
        // Over the darkest scene (worst case for inversions) and over the brightest typical scene.
        try flashRun(scene: { IdleScene() }, effect: { Self.makeEffect(name) }, label: "\(name) over Idle")
        try flashRun(scene: { KaleidoFractalScene() }, effect: { Self.makeEffect(name) }, label: "\(name) over Kaleido")
    }

    // MARK: clock re-alignment (beat skips forward 1–3 beats in one frame)

    /// Beat 10.98 → 13.01 in a single frame with kick/snare/hat counters jumping by 2–3: exactly one
    /// snap per counter, and every scene/effect renders without NaN/Inf across the jump.
    @Test func beatSkipTriggersOnceAndStaysFinite() throws {
        func audio(_ beat: Double, counts: UInt32) -> AudioFeatures {
            var a = FXHarness.audio(.typical, beat: beat, frame: 0)
            a.kickCount = counts; a.snareCount = counts / 2; a.hatCount = counts * 2
            return a
        }
        let h = try FXHarness()
        let beats: [Double] = [10.94, 10.96, 10.98, 13.01, 13.03, 13.05]
        let counts: [UInt32] = [11, 11, 11, 14, 14, 14]
        // Tracker: one trigger per frame, however far the counters/beat jumped.
        var tr = FXMusicTracker()
        var snaps: [UInt32] = []
        for (i, b) in beats.enumerated() {
            let ctx = h.context(frame: i, audio: audio(b, counts: counts[i]), quality: 2, params: [], beat: b)
            let m = tr.update(ctx)
            snaps.append(tr.kickSnaps)
            #expect(m.snap.y >= 0 && m.snap.y.isFinite)
        }
        #expect(snaps == [0, 0, 0, 1, 1, 1], "\(snaps)")
        #expect(tr.snareSnaps == 1 && tr.hatSnaps == 1)

        for f in FXContent.sceneFactories {
            let s = f.make()
            try s.prepare(h.prepareContext)
            for (i, b) in beats.enumerated() {
                let ctx = h.context(frame: i, audio: audio(b, counts: counts[i]), quality: 2, params: s.parameters, beat: b)
                let st = h.renderFrame(scene: s, effect: nil, ctx: ctx)
                #expect(st.bad == 0 && st.meanLuma < 0.6, "\(f.name) frame \(i): \(st)")
            }
        }
        let base = KaleidoFractalScene()
        try base.prepare(h.prepareContext)
        for f in FXContent.effectFactories {
            let e = f.make()
            try e.prepare(h.prepareContext)
            for (i, b) in beats.enumerated() {
                let a = audio(b, counts: counts[i])
                let ctx = h.context(frame: i, audio: a, quality: 2, params: base.parameters, beat: b)
                let ectx = h.context(frame: i, audio: a, quality: 2, params: e.parameters, beat: b)
                let st = h.renderFrame(scene: base, effect: e, ctx: ctx, effectCtx: ectx)
                #expect(st.bad == 0 && st.meanLuma < 0.7, "\(f.name) frame \(i): \(st)")
            }
        }
    }

    // MARK: dynamic resolution (render rect smaller than the textures)

    @Test(arguments: sceneNames)
    func sceneHonoursSmallerRenderRect(name: String) throws {
        let h = try FXHarness()
        guard let s = Self.makeScene(name) else { return }
        try s.prepare(h.prepareContext)
        var st = FXHarness.Stats(meanLuma: 0, bad: 0)
        for f in 0..<8 {
            let beat = Double(f) / h.fps * h.bpm / 60
            let ctx = h.context(frame: f, audio: FXHarness.audio(.typical, beat: beat, frame: f), quality: 1,
                                params: s.parameters, renderSize: [1344, 756])
            st = h.renderFrame(scene: s, effect: nil, ctx: ctx)
        }
        #expect(st.bad == 0 && st.meanLuma > 0.005 && st.meanLuma < 0.6, "\(st)")
    }

    // MARK: perf

    static func percentile(_ t: [Double], _ p: Double) -> Double {
        guard !t.isEmpty else { return 0 }
        let s = t.sorted()
        return s[min(s.count - 1, Int(Double(s.count) * p))]
    }

    func measure(h: FXHarness, frames: Int = 300, encode: (Int, MTLCommandBuffer) -> Void) -> [Double] {
        let times = Mutex<[Double]>([])
        let inFlight = DispatchSemaphore(value: 3)
        let warmup = 20
        for i in 0..<(warmup + frames) {
            inFlight.wait()
            guard let cb = h.queue.makeCommandBuffer() else { break }
            encode(i, cb)
            cb.addCompletedHandler { cb in
                if i >= warmup { times.withLock { $0.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) } }
                inFlight.signal()
            }
            cb.commit()
        }
        for _ in 0..<3 { inFlight.wait() }
        for _ in 0..<3 { inFlight.signal() }
        return times.withLock { $0 }
    }

    // Timing: opt-in (VIS_PERF=1), fails when another suite or the app uses the GPU (review P4).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIS_PERF"] == "1")) func perfTable1080p() throws {
        let h = try FXHarness()
        var lines: [String] = ["[fx-perf] device \(h.device.name), 1080p rgba16F, 300 frames, typical input @175 BPM, GPU ms (p50 / p99)"]
        lines.append("[fx-perf] scene + Slice Shift post        |   q0 p50 /  p99 |   q1 p50 /  p99 |   q2 p50 /  p99")
        var worstQ2: Double = 0
        for f in FXContent.sceneFactories {
            var row = "[fx-perf] " + f.name.padding(toLength: 32, withPad: " ", startingAt: 0)
            for q in 0...2 {
                let s = f.make()
                let e = SliceShiftEffect()
                try s.prepare(h.prepareContext); try e.prepare(h.prepareContext)
                let t = measure(h: h) { i, cb in
                    let beat = Double(i) / h.fps * h.bpm / 60
                    let a = FXHarness.audio(.typical, beat: beat, frame: i)
                    let ctx = h.context(frame: i, audio: a, quality: q, params: s.parameters)
                    let ectx = h.context(frame: i, audio: a, quality: q, params: e.parameters)
                    _ = h.encode(scene: s, effect: e, ctx: ctx, effectCtx: ectx, cb: cb)
                }
                let p50 = Self.percentile(t, 0.5), p99 = Self.percentile(t, 0.99)
                if q == 2 { worstQ2 = max(worstQ2, p99) }
                row += String(format: " | %6.2f / %6.2f", p50, p99)
                #expect(t.count == 300)
                if q == 0 { #expect(p99 < 8, "\(f.name) q0 p99 \(p99) ms") }
            }
            lines.append(row)
        }
        // Post effects alone (scene rendered once beforehand).
        lines.append("[fx-perf] post effect alone (q2)           |  p50 /  p99")
        let base = KaleidoFractalScene()
        try base.prepare(h.prepareContext)
        h.renderFrame(scene: base, effect: nil, ctx: h.context(frame: 0, audio: FXHarness.audio(.typical, beat: 0, frame: 0), quality: 2, params: base.parameters))
        for f in FXContent.effectFactories {
            let e = f.make()
            try e.prepare(h.prepareContext)
            let t = measure(h: h) { i, cb in
                let beat = Double(i) / h.fps * h.bpm / 60
                let ctx = h.context(frame: i, audio: FXHarness.audio(.typical, beat: beat, frame: i), quality: 2, params: e.parameters)
                e.encode(into: cb, source: h.sceneTex, destination: h.postTex, context: ctx)
            }
            lines.append("[fx-perf] " + f.name.padding(toLength: 32, withPad: " ", startingAt: 0)
                         + String(format: " | %5.2f / %5.2f", Self.percentile(t, 0.5), Self.percentile(t, 0.99)))
        }
        print(lines.joined(separator: "\n"))
        print(String(format: "[fx-perf] worst q2 p99 %.2f ms", worstQ2))
    }
}
