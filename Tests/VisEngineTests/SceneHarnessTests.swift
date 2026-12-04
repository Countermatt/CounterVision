import Foundation
import Testing
import Metal
import Synchronization
import VisCore
@testable import VisEngine

/// Direct offscreen harness for visual-fx content: prepares scenes/effects with a real ShaderLibrary and
/// calls `encode` with a hand-built FrameContext (same uniform math as RenderEngine), so scene quality
/// 0/1/2 can be measured at full 1080p (the engine ladder couples low scene quality to 0.7× resolution).
/// Measures mean luma / NaN / Inf on the rgba16Float scene output (before any limiter or saturate).
final class FXHarness: @unchecked Sendable {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let shaders: ShaderLibrary
    let size: SIMD2<Int>
    let sceneTex: MTLTexture
    let postTex: MTLTexture
    let readback: MTLTexture
    private let statsPSO: MTLComputePipelineState
    private let rowSums: MTLBuffer
    private let rowBad: MTLBuffer
    var bpm: Double = 175
    var fps: Double = 60

    static let statsSource = """
    kernel void fxtest_row_stats(texture2d<float> src [[texture(0)]],
                                 device float* sums [[buffer(0)]],
                                 device uint* bad [[buffer(1)]],
                                 constant uint2& size [[buffer(2)]],
                                 uint row [[thread_position_in_grid]]) {
        if (row >= size.y) return;
        float s = 0.0; uint b = 0;
        for (uint x = 0; x < size.x; x++) {
            float4 c = src.read(uint2(x, row));
            if (any(isnan(c)) || any(isinf(c))) { b++; continue; }
            s += vis_luma(saturate(c.rgb));
        }
        sums[row] = s; bad[row] = b;
    }
    """

    init(size: SIMD2<Int> = [1920, 1080]) throws {
        guard let d = MTLCreateSystemDefaultDevice(), let q = d.makeCommandQueue() else { throw VisEngineError.noDevice }
        device = d; queue = q; self.size = size
        shaders = try ShaderLibrary(device: d)
        func tex(_ storage: MTLStorageMode) throws -> MTLTexture {
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: size.x, height: size.y, mipmapped: false)
            td.usage = [.renderTarget, .shaderRead]
            td.storageMode = storage
            guard let t = d.makeTexture(descriptor: td) else { throw VisEngineError.allocation("fx test tex") }
            return t
        }
        sceneTex = try tex(.private); postTex = try tex(.private); readback = try tex(.shared)
        // Non-fast-math compile so the NaN/Inf check itself is reliable.
        let o = MTLCompileOptions(); o.languageVersion = .version3_1; o.mathMode = .safe
        let header = try String(contentsOf: shaders.directory.appendingPathComponent("VisCommon.metal"), encoding: .utf8)
        let lib = try d.makeLibrary(source: header + "\n" + Self.statsSource, options: o)
        guard let f = lib.makeFunction(name: "fxtest_row_stats") else { throw VisEngineError.functionMissing("fxtest_row_stats") }
        statsPSO = try d.makeComputePipelineState(function: f)
        guard let a = d.makeBuffer(length: size.y * 4, options: .storageModeShared),
              let b = d.makeBuffer(length: size.y * 4, options: .storageModeShared) else { throw VisEngineError.allocation("stats") }
        rowSums = a; rowBad = b
    }

    var prepareContext: ScenePrepareContext {
        ScenePrepareContext(device: device, shaders: shaders, pixelFormat: .rgba16Float, maxRenderSize: size)
    }

    static func mapped(_ params: [SceneParameter], overrides: [String: Float] = [:]) -> (SceneParameterValues, SceneParameterValues) {
        var n = SceneParameterValues(repeating: 0), m = SceneParameterValues(repeating: 0)
        for (i, p) in params.prefix(32).enumerated() {
            let v = overrides[p.name] ?? p.defaultValue
            n[i] = v; m[i] = p.map(v)
        }
        return (n, m)
    }

    /// Same uniform math as RenderEngine.encodeFrame.
    func context(frame: Int, audio: AudioFeatures, quality: Int, params: [SceneParameter],
                 overrides: [String: Float] = [:], renderSize: SIMD2<Int>? = nil, beat: Double? = nil) -> FrameContext {
        let rect = renderSize ?? size
        let time = Double(frame) / fps
        var clock = ClockState()
        clock.bpm = bpm
        clock.beat = beat ?? time * bpm / 60
        let dt = 1 / fps
        var u = FrameUniforms()
        let beatFrac = clock.beat - clock.beat.rounded(.down)
        let q = max(clock.quantum, 1)
        u.timeBeat = SIMD4(Float(time), Float(clock.beat), Float(clock.phase), Float(clock.bpm))
        u.beatInfo = SIMD4(Float(beatFrac), Float(clock.phase / q), Float(q), Float(dt))
        u.bands = SIMD4(audio.sub, audio.low, audio.mid, audio.high)
        u.bands2 = SIMD4(audio.air, audio.rms, audio.peak, audio.acid)
        u.perc = SIMD4(audio.kick, audio.snare, audio.hat, audio.acidSweepRate)
        u.viewport = SIMD4(Float(rect.x), Float(rect.y), 1 / Float(rect.x), 1 / Float(rect.y))
        u.uvScale = SIMD4(Float(rect.x) / Float(size.x), Float(rect.y) / Float(size.y), Float(size.x), Float(size.y))
        u.misc = SIMD4(Float(quality), 0, Float(rect.x) / Float(rect.y), Float(time))
        let (n, m) = Self.mapped(params, overrides: overrides)
        return FrameContext(clock: clock, audio: audio, time: time, sceneTime: time, dt: dt, frameIndex: UInt64(frame),
                            renderSize: rect, outputSize: size, quality: quality, layerIndex: 0,
                            normalizedParameters: n, parameters: m, uniforms: u)
    }

    /// Encodes scene (+ optional effect) for one frame into a new command buffer (not committed).
    func encode(scene: (any VisualScene)?, effect: (any PostEffect)?, ctx: FrameContext,
                effectCtx: FrameContext? = nil, cb: MTLCommandBuffer) -> MTLTexture {
        if let scene { scene.encode(into: cb, target: sceneTex, context: ctx) }
        guard let effect else { return sceneTex }
        effect.encode(into: cb, source: sceneTex, destination: postTex, context: effectCtx ?? ctx)
        return postTex
    }

    struct Stats { var meanLuma: Float; var bad: Int }

    func stats(of tex: MTLTexture, cb: MTLCommandBuffer, rect: SIMD2<Int>? = nil) {
        guard let ce = cb.makeComputeCommandEncoder() else { return }
        var s = SIMD2<UInt32>(UInt32((rect ?? size).x), UInt32((rect ?? size).y))
        ce.setComputePipelineState(statsPSO)
        ce.setTexture(tex, index: 0)
        ce.setBuffer(rowSums, offset: 0, index: 0)
        ce.setBuffer(rowBad, offset: 0, index: 1)
        ce.setBytes(&s, length: 8, index: 2)
        ce.dispatchThreads(MTLSize(width: Int(s.y), height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
        ce.endEncoding()
    }

    func readStats(rect: SIMD2<Int>? = nil) -> Stats {
        let r = rect ?? size
        let sums = rowSums.contents().bindMemory(to: Float.self, capacity: size.y)
        let bad = rowBad.contents().bindMemory(to: UInt32.self, capacity: size.y)
        var s = 0.0, b = 0
        for y in 0..<r.y { s += Double(sums[y]); b += Int(bad[y]) }
        return Stats(meanLuma: Float(s / Double(r.x * r.y)), bad: b)
    }

    /// Renders one frame synchronously and returns stats of the final texture.
    @discardableResult
    func renderFrame(scene: (any VisualScene)?, effect: (any PostEffect)?, ctx: FrameContext, effectCtx: FrameContext? = nil) -> Stats {
        guard let cb = queue.makeCommandBuffer() else { return Stats(meanLuma: -1, bad: -1) }
        let out = encode(scene: scene, effect: effect, ctx: ctx, effectCtx: effectCtx, cb: cb)
        stats(of: out, cb: cb, rect: ctx.renderSize)
        cb.commit(); cb.waitUntilCompleted()
        return readStats(rect: ctx.renderSize)
    }

    /// Copies the last output into shared memory and returns its raw half-float bytes.
    func snapshotBytes(_ tex: MTLTexture) -> [UInt8] {
        guard let cb = queue.makeCommandBuffer(), let blit = cb.makeBlitCommandEncoder() else { return [] }
        blit.copy(from: tex, to: readback)
        blit.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
        var b = [UInt8](repeating: 0, count: size.x * size.y * 8)
        readback.getBytes(&b, bytesPerRow: size.x * 8, from: MTLRegionMake2D(0, 0, size.x, size.y), mipmapLevel: 0)
        return b
    }

    // MARK: synthetic audio

    enum Input { case silence, typical, maxed, kicksOnly }

    /// Deterministic feature stream at `beat`: kick every beat, snare on 2 & 4, hats on 8ths, acid sweeps.
    static func audio(_ kind: Input, beat: Double, frame: Int) -> AudioFeatures {
        var a = AudioFeatures()
        let frac = Float(beat - beat.rounded(.down))
        let b = Int(beat.rounded(.down))
        switch kind {
        case .silence:
            return a
        case .maxed:
            a.sub = 1; a.low = 1; a.mid = 1; a.high = 1; a.air = 1; a.rms = 1; a.peak = 1
            a.kick = 1; a.snare = 1; a.hat = 1; a.acid = 1; a.acidSweepRate = frame % 2 == 0 ? 1 : -1
            a.kickCount = UInt32(frame); a.snareCount = UInt32(frame); a.hatCount = UInt32(frame)
            a.silent = false
            return a
        case .typical, .kicksOnly:
            a.silent = false
            let k = exp(-8 * frac)
            a.kick = k; a.kickCount = UInt32(b + 1)
            a.sub = 0.3 + 0.6 * k; a.low = 0.35 + 0.5 * k; a.rms = 0.55 + 0.2 * k; a.peak = 0.6 + 0.3 * k
            if kind == .kicksOnly { return a }
            a.mid = 0.4; a.high = 0.35; a.air = 0.25
            if b % 2 == 1 { a.snare = exp(-10 * frac) } else { a.snare = 0 }
            a.snareCount = UInt32((b + 1) / 2)
            let hb = beat * 2
            a.hat = exp(-12 * Float(hb - hb.rounded(.down)))
            a.hatCount = UInt32(hb.rounded(.down) + 1)
            a.acid = 0.5 + 0.5 * Float(sin(beat * 0.37))
            a.acidSweepRate = Float(cos(beat * 0.9))
            return a
        }
    }
}

import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

extension FXHarness {
    /// Writes the texture as an 8-bit PNG exactly as the engine's bgra8Unorm output would show it (saturate, no gamma), half size.
    func writePNG(_ tex: MTLTexture, to url: URL) {
        let b = snapshotBytes(tex)
        guard !b.isEmpty else { return }
        let w = size.x / 2, h = size.y / 2
        var out = [UInt8](repeating: 255, count: w * h * 4)
        b.withUnsafeBytes { raw in
            let hp = raw.bindMemory(to: Float16.self)
            for y in 0..<h { for x in 0..<w {
                let i = ((y * 2) * size.x + x * 2) * 4
                for c in 0..<3 {
                    let v = min(max(Float(hp[i + c]), 0), 1)
                    out[(y * w + x) * 4 + c] = UInt8(v * 255)   // as the bgra8Unorm output path: values are display-referred
                }
            } }
        }
        guard let provider = CGDataProvider(data: Data(out) as CFData),
              let img = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dst, img, nil)
        CGImageDestinationFinalize(dst)
    }
}

/// Opt-in contact sheet: `FX_DUMP_DIR=/tmp/fx swift test --filter SceneDumpTests` writes PNGs per scene/effect.
@Suite(.serialized) struct SceneDumpTests {
    @Test func dumpFrames() throws {
        guard let dir = ProcessInfo.processInfo.environment["FX_DUMP_DIR"] else { return }
        let h = try FXHarness()
        h.bpm = 175
        let frames = [45, 52, 200, 420]
        for f in FXContent.sceneFactories {
            for input in [FXHarness.Input.typical, .silence] {
                let s = f.make()
                try s.prepare(h.prepareContext)
                for i in 0...frames.max()! {
                    let beat = Double(i) / h.fps * h.bpm / 60
                    let ctx = h.context(frame: i, audio: FXHarness.audio(input, beat: beat, frame: i), quality: 2, params: s.parameters)
                    h.renderFrame(scene: s, effect: nil, ctx: ctx)
                    if frames.contains(i) && (input == .typical || i == 200) {
                        h.writePNG(h.sceneTex, to: URL(fileURLWithPath: "\(dir)/\(f.name)-\(input)-\(i).png"))
                    }
                }
            }
        }
        for f in FXContent.effectFactories {
            let s = SacredGeometryScene()
            let e = f.make()
            try s.prepare(h.prepareContext); try e.prepare(h.prepareContext)
            for i in 0...121 {
                let beat = Double(i) / h.fps * h.bpm / 60
                let a = FXHarness.audio(.typical, beat: beat, frame: i)
                let ctx = h.context(frame: i, audio: a, quality: 2, params: s.parameters)
                let ectx = h.context(frame: i, audio: a, quality: 2, params: e.parameters)
                h.renderFrame(scene: s, effect: e, ctx: ctx, effectCtx: ectx)
                if i == 41 || i == 121 { h.writePNG(h.postTex, to: URL(fileURLWithPath: "\(dir)/post-\(f.name)-\(i).png")) }
            }
        }
    }
}
