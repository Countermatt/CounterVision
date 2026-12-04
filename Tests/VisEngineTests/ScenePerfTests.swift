import Foundation
import Testing
import Metal
import Synchronization
import VisCore
@testable import VisEngine

/// perf-reliability measurement harness (opt-in: VIS_PERF=1). GPU frame time per built-in scene, 1080p internal,
/// quality level 0 forced, 250 BPM. Frames are paced to a 60 Hz cadence (like the display link) so GPU clocks
/// behave as in the app; VIS_PERF_UNPACED=1 runs them back to back instead. One command buffer per frame holds
/// the whole engine frame (scene, limiter passes, final pass), so gpuEndTime − gpuStartTime is the frame's GPU time.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["VIS_PERF"] == "1"))
struct ScenePerfTests {
    final class Counter: @unchecked Sendable { var frame = 0 }

    static let paced = ProcessInfo.processInfo.environment["VIS_PERF_UNPACED"] != "1"
    static let onlyScene = ProcessInfo.processInfo.environment["VIS_PERF_SCENE"]

    static func pct(_ t: [Double], _ p: Double) -> Double { t[min(t.count - 1, Int(Double(t.count) * p))] }

    static func thermal() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "?"
        }
    }

    @Test(arguments: [SIMD2(1920, 1080), SIMD2(3840, 2160), SIMD2(5120, 2880)])
    func sceneGPUCost(output: SIMD2<Int>) throws {
        for f in FXContent.sceneFactories where Self.onlyScene == nil || Self.onlyScene == f.name {
            for allMax in [false, true] {
                try Self.measure(f, output: output, allMax: allMax)
            }
        }
    }

    /// Post-FX cost (M1 follow-up): every built-in scene with the app's post chain loaded (all six
    /// `FXContent.effectFactories` prepared, like `EngineHost.prepareAll`), UNPACED, 1080p internal → 1080p and
    /// → 2160p output, forced level 0 (post-FX on). Configurations per scene:
    /// - "fx none": the app default (`LiveState.effects` starts empty; the chain is loaded, nothing enabled),
    /// - each single effect (its cost delta),
    /// - "fx worst-3": the three most expensive effects on that scene (auto-pilot enables 0…3),
    /// - "fx all-6": upper bound (more than auto-pilot ever enables).
    /// Flags anything over 11.6 ms p99 (70 % of the 16.7 ms budget).
    @Test(arguments: [SIMD2(1920, 1080), SIMD2(3840, 2160)])
    func sceneGPUCostWithPostFX(output: SIMD2<Int>) throws {
        let names = FXContent.effectFactories.map(\.name)
        let all = Array(names.indices)
        print("[postfx-perf] unpaced | power \(Self.power()) | Visualiser running: \(Self.appRunning()) | thermal \(Self.thermal())")
        for f in FXContent.sceneFactories where Self.onlyScene == nil || Self.onlyScene == f.name {
            let base = try Self.measure(f, output: output, allMax: false, postFX: [], forceUnpaced: true)
            var deltas: [(Int, Double)] = []
            for i in all {
                let r = try Self.measure(f, output: output, allMax: false, postFX: [i], forceUnpaced: true)
                deltas.append((i, r.p50 - base.p50))
            }
            let worst = deltas.sorted { $0.1 > $1.1 }.prefix(3).map(\.0).sorted()
            let w = try Self.measure(f, output: output, allMax: false, postFX: worst, forceUnpaced: true)
            let a = try Self.measure(f, output: output, allMax: false, postFX: all, forceUnpaced: true)
            print(String(format: "[postfx-summary] %@ | 1080p→%dx%d | none p50 %.3f p99 %.3f | worst-3 (%@) p50 %.3f p99 %.3f%@ | all-6 p50 %.3f p99 %.3f%@ | deltas p50: %@",
                         f.name, output.x, output.y, base.p50, base.p99,
                         worst.map { names[$0] }.joined(separator: "+"), w.p50, w.p99, w.p99 > 11.6 ? " OVER 11.6" : "",
                         a.p50, a.p99, a.p99 > 11.6 ? " OVER 11.6" : "",
                         deltas.map { String(format: "%@ %+.3f", names[$0.0], $0.1) }.joined(separator: ", ")))
        }
        print("[postfx-perf] end | power \(Self.power()) | Visualiser running: \(Self.appRunning()) | thermal \(Self.thermal())")
    }

    static func power() -> String { shell("/usr/bin/pmset", ["-g", "batt"]).split(separator: "\n").first.map(String.init) ?? "?" }
    static func appRunning() -> Bool { !shell("/usr/bin/pgrep", ["-x", "Visualiser"]).isEmpty }
    static func shell(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        do { try p.run() } catch { return "" }
        p.waitUntilExit()
        let d = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    static func measure(_ f: FXContent.SceneFactory, output: SIMD2<Int>, allMax: Bool, postFX: [Int]? = nil,
                        forceUnpaced: Bool = false) throws -> (p50: Double, p99: Double) {
        let paced = forceUnpaced ? false : Self.paced
        let bpm = 250.0
        let h = try GPUHarness(internal: [1920, 1080], output: output, bpm: bpm)
        h.engine.controls.autoQuality = false
        h.engine.controls.forcedQuality = 0
        let c = Counter()
        let ep = h.epoch
        let input: FXHarness.Input = allMax ? .maxed : .typical
        h.engine.setInputs(FrameInputs(clock: { host, _ in
            var k = ClockState(); k.bpm = bpm; k.beat = max(0, HostTime.delta(host, ep)) * bpm / 60; return k
        }, audio: {
            let fr = c.frame; c.frame += 1
            return FXHarness.audio(input, beat: Double(fr) / 60 * bpm / 60, frame: fr)
        }))
        let scene = f.make()
        let p = try h.prepareAndShow(scene)
        if allMax { for i in scene.parameters.indices { p.set(i, 1) } }
        if let fx = postFX {
            let chain = try h.engine.preparePostChain(FXContent.effectFactories.map { $0.make() })
            for i in FXContent.effectFactories.indices { chain.setEnabled(i, fx.contains(i)) }
            h.engine.setPostChain(chain)
        }
        let gpu = Mutex<[Double]>([])
        var cpu: [Double] = []
        var dimmed = 0
        let warm = 60, n = 600
        let th0 = thermal()
        let period = 1.0 / 60
        var next = CFAbsoluteTimeGetCurrent()
        for i in 0..<(warm + n) {
            guard let cb = h.queue.makeCommandBuffer() else { return (-1, -1) }
            let t0 = HostTime.now()
            h.engine.encodeFrame(commandBuffer: cb, output: h.output, presentationHostTime: h.hostTime(frame: i),
                                 refreshInterval: period)
            let t1 = HostTime.now()
            if i >= warm {
                cpu.append(HostTime.delta(t1, t0) * 1000)
                cb.addCompletedHandler { cb in gpu.withLock { $0.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) } }
            }
            cb.commit()
            cb.waitUntilCompleted()
            if i >= warm && h.engine.limiterGain < 0.9999 { dimmed += 1 }
            if paced {
                next += period
                let now = CFAbsoluteTimeGetCurrent()
                if next > now { Thread.sleep(forTimeInterval: next - now) } else { next = now }
            }
        }
        let g = gpu.withLock { $0 }.sorted()
        let cs = cpu.sorted()
        let fxLabel = postFX.map { fx in fx.isEmpty ? " | fx none" : " | fx " + fx.map { FXContent.effectFactories[$0].name }.joined(separator: "+") } ?? ""
        print(String(format: "[scene-perf] %@ | %@ | %@%@ | 1080p→%dx%d | GPU p50 %.3f p99 %.3f max %.3f ms | CPU enc p50 %.3f p99 %.3f ms | dimmed %d/%d | thermal %@→%@",
                     paced ? "paced60" : "unpaced", f.name, allMax ? "allMax" : "default", fxLabel, output.x, output.y,
                     pct(g, 0.5), pct(g, 0.99), g.last ?? 0, pct(cs, 0.5), pct(cs, 0.99), dimmed, n, th0, thermal()))
        return (pct(g, 0.5), pct(g, 0.99))
    }

    /// Limiter-only cost (empty frame vs full-screen strobe) at a 60 Hz cadence; LimiterCostTests is the unpaced twin.
    @Test(arguments: [SIMD2(1920, 1080), SIMD2(3840, 2160), SIMD2(5120, 2880)])
    func limiterCostPaced(output: SIMD2<Int>) throws {
        for strobe in [false, true] {
            let h = try GPUHarness(internal: [1920, 1080], output: output)
            h.engine.controls.autoQuality = false
            h.engine.controls.forcedQuality = 0
            let s: PreparedScene? = strobe ? try h.prepareAndShow(SolidColorScene(SIMD4(0, 0, 0, 1))) : nil
            let gpu = Mutex<[Double]>([])
            var clamped = 0
            var next = CFAbsoluteTimeGetCurrent()
            for i in 0..<660 {
                s?.setGray(i % 2 == 0 ? 0 : 1)
                guard let cb = h.queue.makeCommandBuffer() else { return }
                h.engine.encodeFrame(commandBuffer: cb, output: h.output, presentationHostTime: h.hostTime(frame: i))
                if i >= 60 { cb.addCompletedHandler { cb in gpu.withLock { $0.append((cb.gpuEndTime - cb.gpuStartTime) * 1000) } } }
                cb.commit()
                cb.waitUntilCompleted()
                if i >= 60 && h.engine.limiterGain < 0.9999 { clamped += 1 }
                if Self.paced {
                    next += 1.0 / 60
                    let now = CFAbsoluteTimeGetCurrent()
                    if next > now { Thread.sleep(forTimeInterval: next - now) } else { next = now }
                }
            }
            let g = gpu.withLock { $0 }.sorted()
            print(String(format: "[limiter-perf] %@ | %@ | 1080p→%dx%d | GPU p50 %.3f p99 %.3f max %.3f ms | clamped %d/600",
                         Self.paced ? "paced60" : "unpaced", strobe ? "strobe" : "empty", output.x, output.y,
                         Self.pct(g, 0.5), Self.pct(g, 0.99), g.last ?? 0, clamped))
        }
    }
}

/// Governor oscillation simulation (no GPU). Load model: GPU ms = cost at the level's resolution scale and scene
/// quality; optionally the resolution part of a step lags `scaleLagFrames` (RenderEngine.governedScale defers a
/// scale change up to 1.2 s = 72 frames while the limiter is busy). Prints every level change.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["VIS_PERF"] == "1"))
struct GovernorSimTests {
    struct LCG { var s: UInt64 = 0x9E3779B97F4A7C15
        mutating func next() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) } }

    /// ms at a ladder step: `full` at level 0, scaled by pixel count, ×0.8 per scene-quality notch below 2, −1 ms without post-FX.
    static func cost(_ full: Double, _ s: QualityStep, scale: Float) -> Double {
        var ms = full * Double(scale * scale)
        ms *= pow(0.8, Double(2 - s.sceneQuality))
        if !s.postFX { ms -= 1 }
        return max(ms, 0.5)
    }

    static func run(_ name: String, frames: Int, scaleLagFrames: Int = 0, load: (Int, QualityStep, Float, inout LCG) -> Double) {
        var g = QualityGovernor()
        var rng = LCG()
        var changes: [(Int, Int)] = []
        var appliedScale: Float = 1, lagStart = -1
        var lastLevel = 0
        for f in 0..<frames {
            let step = g.step
            if step.resolutionScale != appliedScale {
                if lagStart < 0 { lagStart = f }
                if f - lagStart >= scaleLagFrames { appliedScale = step.resolutionScale; lagStart = -1 }
            } else { lagStart = -1 }
            let ms = load(f, step, appliedScale, &rng)
            g.add(gpuMs: ms, budgetMs: 1000.0 / 60)
            if g.level != lastLevel { changes.append((f, g.level)); lastLevel = g.level }
        }
        var gaps: [Int] = []
        for i in 1..<max(changes.count, 1) where changes.count > 1 { gaps.append(changes[i].0 - changes[i - 1].0) }
        var dirFlips = 0
        for i in 2..<max(changes.count, 2) where changes.count > 2 {
            if (changes[i].1 - changes[i - 1].1) * (changes[i - 1].1 - changes[i - 2].1) < 0 { dirFlips += 1 }
        }
        print("[gov-sim] \(name): \(changes.count) changes, min gap \(gaps.min() ?? -1) frames, gaps<30: \(gaps.filter { $0 < 30 }.count), direction flips \(dirFlips), final level \(g.level)")
        print("[gov-sim] \(name): changes (frame→level) \(changes.prefix(24).map { "\($0.0)→\($0.1)" }.joined(separator: " "))")
    }

    @Test func scenarios() {
        // 1. Heavy scene: 15 ms at level 0 (over 80 % of 16.7 ms), steady.
        Self.run("steady 15ms", frames: 3600) { _, s, sc, _ in Self.cost(15, s, scale: sc) }
        // 3. Borderline: 13.5 ms ± 1.5 ms noise.
        Self.run("borderline 13.5±1.5ms", frames: 36000) { _, s, sc, r in Self.cost(13.5, s, scale: sc) + (r.next() - 0.5) * 3 }
        // 4. Scene that is cheap except heavy every other 4 s (scene cycling 6 ms ↔ 15 ms).
        Self.run("alternating 6/15ms every 240f", frames: 36000) { f, s, sc, _ in Self.cost((f / 240) % 2 == 0 ? 6 : 15, s, scale: sc) }
        // 5. Light scene with 2-frame hitches (20 ms) every 200 frames.
        Self.run("6ms + 2-frame 20ms hitch /200f", frames: 36000) { f, s, sc, _ in f % 200 < 2 ? 20 : Self.cost(6, s, scale: sc) }
        // 6. Load just above the up threshold after one step down: 9 ms at level 0 → 0.5 budget = 8.33 ms.
        Self.run("9ms ±4ms noise", frames: 36000) { _, s, sc, r in Self.cost(9, s, scale: sc) + (r.next() - 0.5) * 8 }
    }
}
