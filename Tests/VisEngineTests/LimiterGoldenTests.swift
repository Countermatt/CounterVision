import Foundation
import Testing
import Metal
import VisCore
@testable import VisEngine

/// Reference runs for the Rust port's flash limiter (rust/crates/cv-render: limiter.wgsl). A pattern scene that uses
/// only integer pixel maths and colours that are multiples of 1/256 (exact in rgba16Float), so the Rust test can feed
/// bit-identical frames, runs through the real engine (composite → limiter → nearest-texel final pass) on scripted
/// scenarios ported from the Swift limiter tests. Per case, into `$VIS_LIMITER_GOLDEN`:
///   <case>.frames  per frame `Self.fields` f64: the inputs (time, render rect, pattern, colours, controls) and the
///                  engine's `LimiterState` after the frame
///   <case>.out     per frame the BGRA8 output bytes
///   limiter-manifest.txt  "<case> <outW> <outH> <frames> <fields>"
/// Opt-in: `VIS_LIMITER_GOLDEN=<dir> swift test --skip-build --scratch-path .build-shared --filter LimiterGoldenTests`,
/// then `CV_LIMITER_GOLDEN=<dir> rust/cargo.sh test --release -p cv-render --test limiter_golden -- --nocapture`.
@Suite(.serialized) struct LimiterGoldenTests {
    static let fields = 36

    /// Integer test patterns (the WGSL twin is in rust/crates/cv-render/tests/limiter_golden.rs). Params (mapped):
    /// 0 mode, 1–4 a b c d, 5 phase, 6–8 on RGB, 9–11 background RGB.
    final class GoldenPatternScene: VisualScene, @unchecked Sendable {
        private var pso: MTLRenderPipelineState?
        let name = "golden-pattern"
        var parameters: [SceneParameter] {
            (0..<6).map { SceneParameter("i\($0)", default: 0, range: 0...1024) }
                + (0..<6).map { SceneParameter("c\($0)", default: 0) }
        }
        static let source = """
        inline bool golden_on(uint x, uint y, uint w, uint h, uint mode, uint a, uint b, uint c, uint d, uint ph) {
            switch (mode) {
            case 0: return x * 1024u >= a * w && x * 1024u < c * w && y * 1024u >= b * h && y * 1024u < d * h;
            case 1: return x * 1024u < b * w && (((x + d) / max(a, 1u) + (y + d) / max(a, 1u) + ph) & 1u) == 0u;
            case 2: return ((2u * x >= w ? 1u : 0u) + (2u * y >= h ? 2u : 0u)) == ph;
            case 3: return ((x + y * a + ph) % max(c, 1u)) == 0u;
            case 4: return ((x + ph) % max(a, 1u)) == 0u;
            default: return true;
            }
        }
        fragment float4 golden_fragment(VisVertexOut in [[stage_in]], constant FrameUniforms& f [[buffer(0)]],
                                        constant SceneParams& p [[buffer(1)]]) {
            uint x = uint(in.position.x), y = uint(in.position.y);
            uint w = uint(f.viewport.x + 0.5), h = uint(f.viewport.y + 0.5);
            uint i[6];
            for (uint k = 0; k < 6; k++) i[k] = uint(vis_param(p, k) + 0.5);
            bool on = golden_on(x, y, w, h, i[0] % 8u, i[1], i[2], i[3], i[4], i[5]);
            float3 v = on ? float3(vis_param(p, 6), vis_param(p, 7), vis_param(p, 8))
                          : float3(vis_param(p, 9), vis_param(p, 10), vis_param(p, 11));
            // mode 6/7: the "on" pixels are NaN / +Inf on every other column (the limiter must treat them as black).
            if (on && i[0] >= 6u && (x & 1u) == 0u) {
                v = i[0] == 6u ? float3(as_type<float>(0x7fc00000u)) : float3(as_type<float>(0x7f800000u));
            }
            return float4(v, 1.0);
        }
        """
        func prepare(_ context: ScenePrepareContext) throws {
            let lib = try context.shaders.library(source: Self.source, name: "golden-pattern")
            pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "golden_fragment", pixelFormat: context.pixelFormat)
        }
        func encode(into cb: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
            guard let pso, let enc = context.beginFullscreenPass(cb, target: target) else { return }
            enc.setRenderPipelineState(pso)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
        }
    }

    /// One frame's inputs. Colours in 1/256 units (exact in f16).
    struct Spec: Sendable {
        var mode = 5, a = 0, b = 0, c = 0, d = 0, phase = 0
        var on: SIMD3<Int> = [256, 256, 256], bg: SIMD3<Int> = [0, 0, 0]
        var brightness: Float = 1, blackout = false, strobe = false, threshold: Float = 0.1
        var quality: Int? = nil, encoderFailure = false
    }

    struct Case: Sendable { var name: String; var inner: SIMD2<Int>; var output: SIMD2<Int>; var frames: Int; var spec: @Sendable (Int) -> Spec }

    static func toggle(_ f: Int, every n: Int = 3) -> Bool { (f / n) % 2 == 0 }
    static func grey(_ v: Int) -> SIMD3<Int> { [v, v, v] }

    static let cases: [Case] = {
        let small = SIMD2(96, 54), up = SIMD2(144, 81)
        @Sendable func flash(_ f: Int, _ base: Spec = Spec()) -> Spec { var s = base; if !toggle(f) { s.on = s.bg }; return s }
        return [
            Case(name: "full-white-10hz", inner: small, output: up, frames: 180) { flash($0) },
            Case(name: "region-26", inner: small, output: up, frames: 180) { flash($0, Spec(mode: 0, a: 0, b: 0, c: 522, d: 522)) },
            Case(name: "region-24", inner: small, output: up, frames: 180) { flash($0, Spec(mode: 0, a: 0, b: 0, c: 502, d: 502)) },
            Case(name: "checker-45-reversal", inner: small, output: up, frames: 180) { f in
                Spec(mode: 1, a: 4, b: 922, phase: toggle(f) ? 0 : 1)
            },
            Case(name: "quarters-rotate", inner: small, output: up, frames: 240) { f in Spec(mode: 2, phase: (f / 6) % 4) },
            Case(name: "red-10hz", inner: small, output: up, frames: 180) { flash($0, Spec(on: [256, 0, 0])) },
            Case(name: "mid-contrast", inner: small, output: up, frames: 180) { flash($0, Spec(on: grey(232), bg: grey(150))) },
            Case(name: "creeping", inner: small, output: up, frames: 240) { f in Spec(on: grey(min(256, (f % 40) * 8))) },
            Case(name: "dither-4", inner: small, output: up, frames: 180) { f in Spec(mode: 3, a: 1, c: 4, phase: f % 4) },
            Case(name: "lines-scroll", inner: small, output: up, frames: 180) { f in Spec(mode: 4, a: 6, phase: f) },
            Case(name: "skipped-frames", inner: small, output: up, frames: 180) { f in
                var s = flash(f); s.encoderFailure = f == 37 || f == 91; return s
            },
            Case(name: "rect-change", inner: SIMD2(128, 72), output: SIMD2(128, 72), frames: 240) { f in
                var s = Spec(mode: 1, a: 8, b: 614, phase: toggle(f) ? 0 : 1)
                s.quality = (f / 7) % 2 == 0 ? 4 : 0
                return s
            },
            Case(name: "strobe-12", inner: small, output: up, frames: 180) { f in var s = flash(f); s.strobe = true; return s },
            // Strobe on, then off mid-flash: the smaller budget re-bases V over the limit (recovery mode).
            Case(name: "strobe-off-recovery", inner: small, output: up, frames: 240) { f in
                var s = Spec(mode: 1, a: 4, b: 1024, phase: toggle(f) ? 0 : 1); s.strobe = f < 90; return s
            },
            Case(name: "threshold-0.05", inner: small, output: up, frames: 180) { f in
                var s = flash(f, Spec(on: grey(165), bg: grey(150))); s.threshold = 0.05; return s
            },
            Case(name: "brightness-blackout", inner: small, output: up, frames: 180) { f in
                var s = flash(f); s.brightness = 0.5; s.blackout = f >= 60 && f < 70; return s
            },
            Case(name: "output-smaller", inner: small, output: SIMD2(64, 36), frames: 180) { f in
                Spec(mode: 1, a: 3, b: 1024, phase: toggle(f) ? 0 : 1)
            },
            Case(name: "nan-inf", inner: small, output: up, frames: 180) { f in
                flash(f, Spec(mode: f < 90 ? 6 : 7))
            },
        ]
    }()

    @Test func writeLimiterRuns() throws {
        guard let dir = ProcessInfo.processInfo.environment["VIS_LIMITER_GOLDEN"] else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var manifest = ""
        for c in Self.cases {
            let h = try GPUHarness(internal: c.inner, output: c.output, bpm: 175)
            h.engine.controls.autoQuality = false
            h.engine.testImmediateScale.store(true, ordering: .relaxed)
            let scene = GoldenPatternScene()
            let s = try h.prepareAndShow(scene)
            var rows: [Double] = []
            var out = Data()
            for f in 0..<c.frames {
                let sp = c.spec(f)
                let ints = [sp.mode, sp.a, sp.b, sp.c, sp.d, sp.phase]
                for (k, v) in ints.enumerated() { s.set(k, Float(v) / 1024) }
                let cols = [sp.on.x, sp.on.y, sp.on.z, sp.bg.x, sp.bg.y, sp.bg.z]
                for (k, v) in cols.enumerated() { s.set(6 + k, Float(v) / 256) }
                h.engine.controls.brightness = sp.brightness
                h.engine.controls.blackout = sp.blackout
                h.engine.controls.strobeAllowed = sp.strobe
                h.engine.controls.flashThreshold = sp.threshold
                h.engine.controls.forcedQuality = sp.quality ?? 0
                if sp.encoderFailure { h.engine.testLimiterEncoderFailures.store(1, ordering: .relaxed) }
                let time = HostTime.delta(h.hostTime(frame: h.frame), h.epoch)
                let info = h.render()
                let st = h.engine.limiterState.contents().load(as: LimiterState.self)
                let b = { (x: Bool) -> Double in x ? 1 : 0 }
                rows += [
                    time, Double(info.renderSize.x), Double(info.renderSize.y),
                    Double(sp.mode), Double(sp.a), Double(sp.b), Double(sp.c), Double(sp.d), Double(sp.phase),
                    Double(sp.on.x), Double(sp.on.y), Double(sp.on.z), Double(sp.bg.x), Double(sp.bg.y), Double(sp.bg.z),
                    Double(h.engine.controls.brightness), b(sp.blackout), b(sp.strobe), Double(h.engine.controls.flashThreshold),
                    b(sp.encoderFailure),
                    Double(st.gain), Double(st.gainBin), Double(st.recover), Double(st.flaggedArea), Double(st.areaFlashes),
                    Double(st.clampedFrames), Double(st.unapproved), Double(st.flashCount), Double(st.displayedLuma),
                    Double(st.measuredLuma), Double(st.displayedRed), Double(st.measuredRed), Double(st.fullFlags),
                    Double(st.fullExtY), Double(st.fullExtQ), Double(st.recoverFrames),
                ]
                out.append(contentsOf: h.bytes())
            }
            #expect(rows.count == c.frames * Self.fields)
            try rows.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: "\(dir)/\(c.name).frames")) }
            try out.write(to: URL(fileURLWithPath: "\(dir)/\(c.name).out"))
            manifest += "\(c.name) \(c.output.x) \(c.output.y) \(c.frames) \(Self.fields)\n"
        }
        try manifest.write(toFile: "\(dir)/limiter-manifest.txt", atomically: true, encoding: .utf8)
    }
}
