import Foundation
import Testing
import Metal
import VisCore
@testable import VisEngine

/// Report (pass-3 limiter): every built-in scene through the engine for 10 s at 250 BPM, at max inputs, with
/// default parameters and with every parameter at max (Geometric Tunnel then runs at 2 rings/beat). Prints
/// dimmed frames per scene; content that gets dimmed is to be adjusted, not the rule.
/// Glitch, Geometric Tunnel, Kaleido Fractal and Sacred Geometry (dimmed or over budget before their flash-safety
/// rework) are additionally swept over palettes, styles / speeds / segments / shapes and 150–260 BPM and must never
/// be dimmed; every ordered pair of built-in scenes is crossfaded (allPairsCrossfadeNeverDimmed).
@Suite(.serialized) struct SceneDimmingTests {
    final class Counter: @unchecked Sendable { var frame = 0 }

    struct Result { var dimmed = 0; var areaFlashes: UInt32 = 0; var minGain: Float = 1; var maxFlagged: Float = 0 }

    /// 600 frames (10 s at 60 fps) of `scene` at `bpm`; `allMax` sets every parameter to 1 first, then
    /// `overrides` (index, normalised value) are applied.
    static func run(_ factory: FXContent.SceneFactory, bpm: Double, input: FXHarness.Input, allMax: Bool,
                    overrides: [(Int, Float)] = [], changes: [(frame: Int, index: Int, value: Float)] = [],
                    perFrame: ((GPUHarness) -> Void)? = nil) throws -> Result {
        let h = try GPUHarness(internal: [640, 360], bpm: bpm)
        h.engine.controls.autoQuality = false
        let c = Counter()
        let ep = h.epoch
        h.engine.setInputs(FrameInputs(clock: { host, _ in
            var k = ClockState(); k.bpm = bpm; k.beat = max(0, HostTime.delta(host, ep)) * bpm / 60; return k
        }, audio: {
            let f = c.frame; c.frame += 1
            return FXHarness.audio(input, beat: Double(f) / 60 * bpm / 60, frame: f)
        }))
        let scene = factory.make()
        let p = try h.prepareAndShow(scene)
        if allMax { for i in scene.parameters.indices { p.set(i, 1) } }
        for (i, v) in overrides { p.set(i, v) }
        var r = Result()
        for f in 0..<600 {
            for ch in changes where ch.frame == f { p.set(ch.index, ch.value) }
            h.render()
            perFrame?(h)
            if h.engine.limiterGain < 0.9999 { r.dimmed += 1 }
            r.minGain = min(r.minGain, h.engine.limiterGain)
            r.maxFlagged = max(r.maxFlagged, h.engine.limiterFlaggedArea)
        }
        r.areaFlashes = h.engine.limiterAreaFlashes
        return r
    }

    /// Approximate WCAG 2.x general + red flash counter on the BGRA8 output (test-side estimate of the planned
    /// limiter definition; NOT the engine's limiter). Per sampled pixel: relative luminance Y (sRGB decoded);
    /// a transition = Y moved ≥ 0.1 against its running extreme with the darker state < 0.8; red: (R − G − B)
    /// moved > 0.0625 while either state is saturated red (R / (R + G + B) ≥ 0.8). A flash = 2 transitions.
    /// Flagged = more than 3 flashes (≥ 7 transitions) within the last second.
    struct WCAGCounter {
        static let lut: [Float] = (0..<256).map { i in
            let c = Float(i) / 255
            return c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
        }
        /// Per sampled pixel state (plain struct so the hot loop works on one unsafe buffer).
        struct Px { var e: Float = -1; var d: Int8 = 0; var eR: Float = 0; var dR: Int8 = 0; var sat = false; var head: UInt8 = 0
                    var t: (Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32) = (-9999, -9999, -9999, -9999, -9999, -9999, -9999, -9999) }
        let w: Int, h: Int, stride: Int, n: Int
        var px: [Px]
        var frame: Int32 = 0
        var maxArea: Float = 0
        var framesOver = 0
        init(width: Int, height: Int, stride: Int = 3) {
            w = width; h = height; self.stride = stride
            n = ((width + stride - 1) / stride) * ((height + stride - 1) / stride)
            px = .init(repeating: Px(), count: n)
        }
        /// One axis: running extreme `e` with trend `d` (0 = none yet, ±1); true on a transition of ≥ th whose
        /// darker state passes `darkMax`.
        @inline(__always) static func step(_ v: Float, _ e: inout Float, _ d: inout Int8, _ th: Float, _ darkMax: Float) -> Bool {
            if v > e {
                if d == 1 { e = v; return false }
                if v - e >= th && e < darkMax { d = 1; e = v; return true }
            } else if v < e {
                if d == -1 { e = v; return false }
                if e - v >= th && v < darkMax { d = -1; e = v; return true }
            }
            return false
        }
        mutating func add(_ b: [UInt8], fps: Int32 = 60) {
            var flagged = 0
            let lut = Self.lut
            let (w, h, st, f) = (self.w, self.h, self.stride, self.frame)
            px.withUnsafeMutableBufferPointer { P in
                lut.withUnsafeBufferPointer { L in
                    b.withUnsafeBufferPointer { B in
                        var k = 0, y = 0
                        while y < h {
                            var x = 0
                            while x < w {
                                let i = (y * w + x) * 4
                                let bl = L[Int(B[i])], g = L[Int(B[i + 1])], r = L[Int(B[i + 2])]
                                let Y = 0.2126 * r + 0.7152 * g + 0.0722 * bl
                                let red = r - g - bl
                                let sat = r / max(r + g + bl, 1e-6) >= 0.8
                                var p = P[k]
                                if p.e < 0 { p.e = Y; p.eR = red; p.sat = sat } else {
                                    var t = Self.step(Y, &p.e, &p.d, 0.1, 0.8)
                                    let old = p.eR
                                    if Self.step(red, &p.eR, &p.dR, 0.0625, 2) && (sat || p.sat) { t = true }
                                    if p.eR != old { p.sat = sat }
                                    if t {
                                        switch p.head & 7 {
                                        case 0: p.t.0 = f; case 1: p.t.1 = f; case 2: p.t.2 = f; case 3: p.t.3 = f
                                        case 4: p.t.4 = f; case 5: p.t.5 = f; case 6: p.t.6 = f; default: p.t.7 = f
                                        }
                                        p.head &+= 1
                                    }
                                }
                                let tt = p.t
                                var cnt = (f - tt.0 < fps ? 1 : 0) + (f - tt.1 < fps ? 1 : 0) + (f - tt.2 < fps ? 1 : 0)
                                cnt += (f - tt.3 < fps ? 1 : 0) + (f - tt.4 < fps ? 1 : 0) + (f - tt.5 < fps ? 1 : 0)
                                cnt += (f - tt.6 < fps ? 1 : 0) + (f - tt.7 < fps ? 1 : 0)
                                if cnt >= 7 { flagged += 1 }
                                P[k] = p
                                k += 1; x += st
                            }
                            y += st
                        }
                    }
                }
            }
            let area = Float(flagged) / Float(n)
            maxArea = max(maxArea, area)
            if area >= 0.25 { framesOver += 1 }
            frame += 1
        }
    }

    /// WCAG estimate for Glitch, Geometric Tunnel and Kaleido Fractal (all other params max): palette × style / speed at 150,
    /// 200 (tunnel: partial-cap band of speed 1) and 260 BPM, both inputs. Pixels with > 3 WCAG flashes/s must
    /// stay < 25 % of the area on every frame (only meaningful with the limiter idle, so dimmed == 0 is
    /// asserted too). ~4 min in a debug build: opt-in with VIS_WCAG_SWEEP=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIS_WCAG_SWEEP"] == "1"))
    func glitchAndTunnelUnderWCAGEstimate() throws {
        let steps4: [Float] = [0, 1.0 / 3, 2.0 / 3, 1]
        for factory in FXContent.sceneFactories where Self.neverDimmed.contains(factory.name) {
            var cases: [[(Int, Float)]] = []
            if factory.name == "Kaleido Fractal" {
                cases = Self.kaleidoCases
            } else if factory.name == "Glitch" {
                for pal in steps4 { for style: Float in [0, 0.5, 1] { cases.append([(0, pal), (1, style)]) } }
            } else {
                for pal in steps4 { for speed in steps4 { cases.append([(0, pal), (2, speed)]) } }
            }
            var worst: Float = 0
            for bpm in factory.name == "Glitch" ? [150.0, 260] : [150.0, 200, 260] {
                for input in [FXHarness.Input.maxed, .typical] {
                    for o in cases {
                        var wc: WCAGCounter?
                        let r = try Self.run(factory, bpm: bpm, input: input, allMax: true, overrides: o) { h in
                            if wc == nil { wc = WCAGCounter(width: h.output.width, height: h.output.height) }
                            wc?.add(h.bytes())
                        }
                        let c = wc ?? WCAGCounter(width: 1, height: 1)
                        worst = max(worst, c.maxArea)
                        let desc = o.map { "p\($0.0)=\(String(format: "%.2f", $0.1))" }.joined(separator: " ")
                        if c.maxArea > 0.05 {
                            print(String(format: "[wcag] %@ %.0f BPM %@ %@: max area > 3 flashes/s %.3f, frames ≥ 25 %% %d",
                                         factory.name, bpm, "\(input)", desc, c.maxArea, c.framesOver))
                        }
                        #expect(r.dimmed == 0)
                        #expect(c.framesOver == 0, "\(factory.name) \(bpm) BPM \(input) \(desc): WCAG area \(c.maxArea)")
                    }
                }
            }
            print(String(format: "[wcag] %@ worst max area > 3 flashes/s: %.3f", factory.name, worst))
        }
    }

    static let neverDimmed: Set<String> = ["Glitch", "Geometric Tunnel", "Kaleido Fractal", "Sacred Geometry"]

    /// Kaleido sweep cases (all other parameters max, so rotateSpeed 4 / zoom 2 / acid 1.5 / kickPunch 1):
    /// palette × segments 3 / 12 (segments set the per-pixel crossing rate of the coarse star).
    static let kaleidoCases: [[(Int, Float)]] = {
        var c: [[(Int, Float)]] = []
        for pal: Float in [0, 1.0 / 3, 2.0 / 3, 1] { for seg: Float in [0, 1] { c.append([(0, pal), (1, seg)]) } }
        return c
    }()

    @Test func builtInScenesAtMaxInputs() throws {
        for factory in FXContent.sceneFactories {
            for allMax in [false, true] {
                for input in [FXHarness.Input.maxed, .typical] {
                    let r = try Self.run(factory, bpm: 250, input: input, allMax: allMax)
                    print(String(format: "[dim] %@ %@ %@: dimmed %d/600 frames (area rule %u), min gain %.3f, max pixels ≥4 flashes/s %.3f",
                                 factory.name, allMax ? "all params max" : "default params", "\(input)",
                                 r.dimmed, r.areaFlashes, r.minGain, r.maxFlagged))
                    if Self.neverDimmed.contains(factory.name) {
                        #expect(r.dimmed == 0, "\(factory.name) \(allMax ? "all max" : "defaults") \(input) dimmed")
                    }
                }
            }
        }
    }

    /// Sweep: all other parameters at max; palette × style (Glitch) or palette × speed (+ sides / line width
    /// extremes) (Tunnel) × 150 / 200 / 260 BPM × maxed / typical input. Zero dimmed frames everywhere.
    @Test func glitchAndTunnelNeverDimmed() throws {
        let factories = FXContent.sceneFactories.filter { $0.name == "Glitch" || $0.name == "Geometric Tunnel" }
        #expect(factories.count == 2)
        let steps4: [Float] = [0, 1.0 / 3, 2.0 / 3, 1]
        var worst: Float = 0
        for factory in factories {
            var cases: [[(Int, Float)]] = []
            if factory.name == "Glitch" {
                for pal in steps4 { for style: Float in [0, 0.5, 1] { cases.append([(0, pal), (1, style)]) } }
            } else {
                for pal in steps4 { for speed in steps4 { cases.append([(0, pal), (2, speed)]) } }
                // sides 3 / thin lines, sides 8 / thick lines, at the fastest speed, B/W and acid neon
                for pal: Float in [0, 1] { for sl: Float in [0, 1] { cases.append([(0, pal), (2, 1), (1, sl), (4, sl)]) } }
            }
            for bpm in [150.0, 200, 260] {
                for input in [FXHarness.Input.maxed, .typical] {
                    for o in cases {
                        let r = try Self.run(factory, bpm: bpm, input: input, allMax: true, overrides: o)
                        worst = max(worst, r.maxFlagged)
                        let desc = o.map { "p\($0.0)=\(String(format: "%.2f", $0.1))" }.joined(separator: " ")
                        if r.dimmed > 0 || r.maxFlagged > 0.05 {
                            print(String(format: "[sweep] %@ %.0f BPM %@ %@: dimmed %d, max pixels ≥4 flashes/s %.3f",
                                         factory.name, bpm, "\(input)", desc, r.dimmed, r.maxFlagged))
                        }
                        #expect(r.dimmed == 0, "\(factory.name) \(bpm) BPM \(input) \(desc): dimmed \(r.dimmed)")
                    }
                }
            }
        }
        print(String(format: "[sweep] worst max pixels ≥4 flashes/s over the sweep: %.3f", worst))
    }

    /// Kaleido Fractal sweep: all other parameters max; palette × segments 3 / 12 × 150 / 200 / 260 BPM × maxed /
    /// typical input, plus the default parameters at each tempo. Zero dimmed frames everywhere.
    @Test func kaleidoNeverDimmed() throws {
        guard let factory = FXContent.sceneFactories.first(where: { $0.name == "Kaleido Fractal" }) else {
            Issue.record("Kaleido Fractal not registered"); return
        }
        var worst: Float = 0
        for bpm in [150.0, 200, 260] {
            for input in [FXHarness.Input.maxed, .typical] {
                var runs: [(Bool, [(Int, Float)])] = [(false, [])]
                runs += Self.kaleidoCases.map { (true, $0) }
                for (allMax, o) in runs {
                    let r = try Self.run(factory, bpm: bpm, input: input, allMax: allMax, overrides: o)
                    worst = max(worst, r.maxFlagged)
                    let desc = allMax ? o.map { "p\($0.0)=\(String(format: "%.2f", $0.1))" }.joined(separator: " ") : "defaults"
                    if r.dimmed > 0 || r.maxFlagged > 0.05 {
                        print(String(format: "[sweep] Kaleido %.0f BPM %@ %@: dimmed %d, max pixels over budget %.3f",
                                     bpm, "\(input)", desc, r.dimmed, r.maxFlagged))
                    }
                    #expect(r.dimmed == 0, "Kaleido \(bpm) BPM \(input) \(desc): dimmed \(r.dimmed)")
                }
            }
        }
        print(String(format: "[sweep] Kaleido worst max pixels over budget: %.3f", worst))
    }

    /// Sacred Geometry sweep (moving wireframe as a WCAG layer cap): every shape (0–4 fixed; ≥ 6 bars per run
    /// so all three arrangements are shown) × palette, all other parameters max (speed 4, copies 8, kickSnap 1,
    /// glow, acid), plus defaults, at 150 / 200 / 260 BPM, both inputs. Zero dimmed frames everywhere.
    @Test func sacredNeverDimmed() throws {
        guard let factory = FXContent.sceneFactories.first(where: { $0.name == "Sacred Geometry" }) else {
            Issue.record("Sacred Geometry not registered"); return
        }
        var worst: Float = 0
        for bpm in [150.0, 200, 260] {
            for input in [FXHarness.Input.maxed, .typical] {
                var runs: [(Bool, [(Int, Float)])] = [(false, [])]
                for shape in 0..<5 { for pal: Float in [0, 1.0 / 3, 2.0 / 3, 1] { runs.append((true, [(0, pal), (1, Float(shape) / 5)])) } }
                for (allMax, o) in runs {
                    let r = try Self.run(factory, bpm: bpm, input: input, allMax: allMax, overrides: o)
                    worst = max(worst, r.maxFlagged)
                    let desc = allMax ? o.map { "p\($0.0)=\(String(format: "%.2f", $0.1))" }.joined(separator: " ") : "defaults"
                    if r.dimmed > 0 || r.maxFlagged > 0.05 {
                        print(String(format: "[sweep] Sacred %.0f BPM %@ %@: dimmed %d, max pixels over budget %.3f",
                                     bpm, "\(input)", desc, r.dimmed, r.maxFlagged))
                    }
                    #expect(r.dimmed == 0, "Sacred \(bpm) BPM \(input) \(desc): dimmed \(r.dimmed)")
                }
            }
        }
        print(String(format: "[sweep] Sacred worst max pixels over budget: %.3f", worst))
    }

    /// Crossfade A → B (both default parameters) on one layer: A for `warm` frames (Glitch history, Kaleido
    /// rotation etc. populated), then a beat-quantised crossfade of `beats`, then B for `tail` frames.
    static func runCrossfade(_ a: FXContent.SceneFactory, _ b: FXContent.SceneFactory, bpm: Double, input: FXHarness.Input,
                             beats: Double, warm: Int = 150, tail: Int = 150) throws -> Result {
        let h = try GPUHarness(internal: [640, 360], bpm: bpm)
        h.engine.controls.autoQuality = false
        let c = Counter()
        let ep = h.epoch
        h.engine.setInputs(FrameInputs(clock: { host, _ in
            var k = ClockState(); k.bpm = bpm; k.beat = max(0, HostTime.delta(host, ep)) * bpm / 60; return k
        }, audio: {
            let f = c.frame; c.frame += 1
            return FXHarness.audio(input, beat: Double(f) / 60 * bpm / 60, frame: f)
        }))
        _ = try h.prepareAndShow(a.make())
        let next = try h.engine.prepare(b.make())
        let fadeFrames = Int((beats + 1) * 60 / bpm * 60) + 2   // quantise wait (≤ 1 beat) + the fade
        var r = Result()
        for f in 0..<(warm + fadeFrames + tail) {
            if f == warm { h.engine.schedule(next, layer: 0, transition: .crossfade(beats: beats, quantize: .beat)) }
            h.render()
            if h.engine.limiterGain < 0.9999 { r.dimmed += 1 }
            r.minGain = min(r.minGain, h.engine.limiterGain)
            r.maxFlagged = max(r.maxFlagged, h.engine.limiterFlaggedArea)
        }
        r.areaFlashes = h.engine.limiterAreaFlashes
        h.engine.collectGarbage()
        return r
    }

    /// Every ordered pair of built-in scenes crossfaded (1 and 4 beats) at 150 / 200 / 260 BPM with typical
    /// and maxed input: zero dimmed frames (the per-scene sweeps above cover the scenes on their own).
    @Test func allPairsCrossfadeNeverDimmed() throws {
        let scenes = FXContent.sceneFactories
        var worst: Float = 0, worstDesc = ""
        for a in scenes {
            for b in scenes where b.name != a.name {
                for bpm in [150.0, 200, 260] {
                    for input in [FXHarness.Input.typical, .maxed] {
                        for beats in [1.0, 4.0] {
                            let r = try Self.runCrossfade(a, b, bpm: bpm, input: input, beats: beats)
                            let desc = String(format: "%@ → %@ %.0f BPM %@ %.0f-beat fade", a.name, b.name, bpm, "\(input)", beats)
                            if r.maxFlagged > worst { worst = r.maxFlagged; worstDesc = desc }
                            if r.dimmed > 0 || r.maxFlagged > 0.05 {
                                print(String(format: "[pairs] %@: dimmed %d, max pixels over budget %.3f", desc, r.dimmed, r.maxFlagged))
                            }
                            #expect(r.dimmed == 0, "\(desc): dimmed \(r.dimmed)")
                        }
                    }
                }
            }
        }
        print(String(format: "[pairs] worst max pixels over budget: %.3f (%@)", worst, worstDesc))
    }

    /// Kaleido coarse-rotation catch-up (rt-review pass 6): rotateSpeed max for 4 s (coarse star rate-capped, the
    /// fine rotation runs ahead), then min, so the coarse star catches up. On B/W at 260 BPM (hard-thresholded star,
    /// the largest luminance swing) the catch-up must stay within the cap rate: zero dimmed frames.
    @Test func kaleidoRotateSpeedDropNeverDimmed() throws {
        guard let factory = FXContent.sceneFactories.first(where: { $0.name == "Kaleido Fractal" }) else {
            Issue.record("Kaleido Fractal not registered"); return
        }
        let bw = FXPalette.blackWhite.normalized
        for input in [FXHarness.Input.maxed, .typical] {
            for seg: Float in [0, 1] {
                for zoom: Float in [0, 1] {
                    let r = try Self.run(factory, bpm: 260, input: input, allMax: true,
                                         overrides: [(0, bw), (1, seg), (2, 1), (3, zoom)],
                                         changes: [(frame: 240, index: 2, value: 0)])
                    let desc = String(format: "segments p=%.0f zoom p=%.0f", seg, zoom)
                    if r.dimmed > 0 || r.maxFlagged > 0.05 {
                        print(String(format: "[sweep] Kaleido speed drop %@ %@: dimmed %d, max pixels over budget %.3f",
                                     "\(input)", desc, r.dimmed, r.maxFlagged))
                    }
                    #expect(r.dimmed == 0, "Kaleido speed drop 260 BPM \(input) \(desc): dimmed \(r.dimmed)")
                }
            }
        }
    }
}
