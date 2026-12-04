// Shared support for visual-fx content (scenes + post effects): musical uniforms tracker, shader
// compilation with the shared MSL helpers, pipeline builders, palette names.
//
// Threading: `FXShaders` / `FXPipelines` are used from `prepare` only (background queue).
// `FXMusicTracker` is a value type owned by one scene/effect instance and mutated only on the render
// thread inside `encode` (no allocation, no locks).
import Foundation
import Metal
import VisCore

/// V9 palettes, shared by every scene and effect (`palette` parameter, stepped 0…3).
public enum FXPalette: Int, CaseIterable, Sendable {
    case acidNeon = 0
    case ultraviolet = 1
    case monoTechno = 2
    case blackWhite = 3

    public var displayName: String {
        switch self {
        case .acidNeon: "Acid neon"
        case .ultraviolet: "UV / black-light"
        case .monoTechno: "Monochrome techno"
        case .blackWhite: "High-contrast B/W"
        }
    }
    /// Normalised parameter value selecting this palette (for the auto-pilot / UI).
    public var normalized: Float { Float(rawValue) / 3 }
    /// The standard palette parameter every visual-fx scene exposes at index 0.
    public static func parameter(default p: FXPalette = .acidNeon) -> SceneParameter {
        SceneParameter("palette", default: p.normalized, range: 0...3, curve: .stepped(4))
    }
}

/// Twin of `struct FXMusic` in Shaders/SceneCommon.metal (6 × float4 = 96 bytes), bound at buffer 2.
public struct FXMusic: Sendable, Equatable, BitwiseCopyable {
    public var phase: SIMD4<Float> = .zero
    public var phrase: SIMD4<Float> = .zero
    public var snap: SIMD4<Float> = .zero
    public var env: SIMD4<Float> = .zero
    public var env2: SIMD4<Float> = .zero
    public var extra: SIMD4<Float> = .zero
    public init() {}
}

@inline(__always) func fxMod(_ x: Double, _ m: Double) -> Double {
    let r = x - (x / m).rounded(.down) * m
    return r < 0 ? r + m : r
}

/// Per-instance musical state: wrapped beat/bar/phrase positions (Double → Float only after wrapping),
/// onset-count snaps and attack/release-smoothed audio features. RT-SAFE (plain struct).
public struct FXMusicTracker: Sendable {
    private var lastFrame: UInt64 = .max
    private var initialized = false
    private var lastKick: UInt32 = 0, lastSnare: UInt32 = 0, lastHat: UInt32 = 0
    public private(set) var kickSnaps: UInt32 = 0
    /// Kick-like hits for visual triggers (`AudioFeatures.kickHitCount`: strict kicks + rolls / stutters the clock's
    /// detector rejects). Falls back to the strict kicks when the source doesn't publish hits (count stays 0).
    public private(set) var kickHitSnaps: UInt32 = 0
    private var lastKickHit: UInt32 = 0
    public private(set) var snareSnaps: UInt32 = 0
    public private(set) var hatSnaps: UInt32 = 0
    private var kickBeat = -1000.0, snareBeat = -1000.0
    private var kick: Float = 0, snare: Float = 0, hat: Float = 0, acid: Float = 0, sweep: Float = 0
    private var fill: Float = 0, energy: Float = 0, active: Float = 0
    private var acidPhase = 0.0
    public private(set) var music = FXMusic()

    public init() {}

    @inline(__always) private static func follow(_ v: inout Float, _ target: Float, attack: Double, release: Double, dt: Double) {
        let tau = target > v ? attack : release
        let k = Float(1 - exp(-dt / max(tau, 1e-4)))
        v += (target - v) * k
    }

    /// Call once per encode. Idempotent within a frame (a scene encoded twice in one frame, e.g. on two
    /// layers, sees the same state).
    @discardableResult
    public mutating func update(_ c: FrameContext) -> FXMusic {
        if initialized && c.frameIndex == lastFrame { return music }
        let a = c.audio
        let beat = c.clock.beat
        let q = max(c.clock.quantum, 1)
        let dt = min(max(c.dt, 0), 0.1)
        if !initialized {
            // Seed from the first observed counters so a scene that starts mid-set doesn't burst-snap.
            lastKick = a.kickCount; lastSnare = a.snareCount; lastHat = a.hatCount; lastKickHit = a.kickHitCount
            active = a.silent ? 0 : 1
            initialized = true
        }
        let strictKick = a.kickCount != lastKick
        if strictKick { lastKick = a.kickCount; kickSnaps &+= 1; kickBeat = beat }
        if a.kickHitCount != lastKickHit { lastKickHit = a.kickHitCount; kickHitSnaps &+= 1 }
        else if strictKick && a.kickHitCount == 0 { kickHitSnaps &+= 1 }   // source without hit counts
        if a.snareCount != lastSnare {
            lastSnare = a.snareCount; snareSnaps &+= 1; snareBeat = beat
            fill = min(1, fill + 0.22)
        }
        if a.hatCount != lastHat { lastHat = a.hatCount; hatSnaps &+= 1; fill = min(1, fill + 0.06) }
        lastFrame = c.frameIndex

        // Attack/release envelopes (seconds). Inputs are already 0–1; clamp against bad producers.
        func cl(_ x: Float) -> Float { x.isFinite ? min(max(x, 0), 1) : 0 }
        Self.follow(&kick, cl(a.kick), attack: 0.004, release: 0.10, dt: dt)
        Self.follow(&snare, cl(a.snare), attack: 0.004, release: 0.12, dt: dt)
        Self.follow(&hat, cl(a.hat), attack: 0.004, release: 0.06, dt: dt)
        Self.follow(&acid, cl(a.acid), attack: 0.06, release: 0.45, dt: dt)
        let sw = a.acidSweepRate.isFinite ? min(max(a.acidSweepRate, -1), 1) : 0
        Self.follow(&sweep, sw, attack: 0.08, release: 0.3, dt: dt)
        Self.follow(&energy, cl(a.rms), attack: 0.05, release: 0.6, dt: dt)
        Self.follow(&active, a.silent ? 0 : 1, attack: 0.3, release: 2.0, dt: dt)
        // Fill decays over ~1 beat so a snare roll builds it and the gap after a snare is calm.
        let beatSec = 60 / max(c.clock.bpm, 30)
        fill *= Float(exp(-dt / (beatSec * 1.0)))
        // Acid phase accumulates: speed follows the smoothed acid amount + |sweep rate|.
        acidPhase = fxMod(acidPhase + dt * Double(acid) * (2.5 + 3 * Double(abs(sweep))), 16 * .pi)

        let beatFrac = beat - beat.rounded(.down)
        let barPos = beat / q
        let barIdx = barPos.rounded(.down)
        var m = FXMusic()
        m.phase = SIMD4(Float(beatFrac), Float(barPos - barIdx), Float(fxMod(barIdx, 64)), Float(fxMod(beat, 256)))
        let p8 = barPos / 8, p16 = barPos / 16
        let half = beat / 2
        m.phrase = SIMD4(Float(p8 - p8.rounded(.down)), Float(p16 - p16.rounded(.down)),
                         Float(fxMod(p8.rounded(.down), 64)), Float(half - half.rounded(.down)))
        m.snap = SIMD4(Float(kickSnaps % 4096), Float(min(max(beat - kickBeat, 0), 64)),
                       Float(snareSnaps % 4096), Float(min(max(beat - snareBeat, 0), 64)))
        m.env = SIMD4(kick, snare, hat, acid)
        m.env2 = SIMD4(sweep, fill, energy, active)
        m.extra = SIMD4(Float(fxMod(c.sceneTime, 1024)), Float(acidPhase), Float(hatSnaps % 4096), Float(c.frameIndex % 4096))
        music = m
        return m
    }
}

/// Shader compilation for visual-fx content: `SceneCommon.metal` + the given file, compiled with the
/// engine's ShaderLibrary (VisCommon.metal prepended). Prepare-time only.
public enum FXShaders {
    public static func library(_ ctx: ScenePrepareContext, _ file: String) throws -> MTLLibrary {
        let dir = ctx.shaders.directory
        let commonURL = dir.appendingPathComponent("SceneCommon.metal")
        let url = dir.appendingPathComponent(file)
        guard let common = try? String(contentsOf: commonURL, encoding: .utf8) else {
            throw VisEngineError.shaderSourceMissing(commonURL.path)
        }
        guard let src = try? String(contentsOf: url, encoding: .utf8) else {
            throw VisEngineError.shaderSourceMissing(url.path)
        }
        return try ctx.shaders.library(source: common + "\n#line 1 \"\(file)\"\n" + src, name: file)
    }

    /// Custom-vertex pipeline (instanced line quads etc.). `additive` = one/one on RGB, alpha untouched.
    public static func pipeline(_ ctx: ScenePrepareContext, library: MTLLibrary, vertex: String, fragment: String,
                                additive: Bool) throws -> MTLRenderPipelineState {
        guard let vf = library.makeFunction(name: vertex) else { throw VisEngineError.functionMissing(vertex) }
        guard let ff = library.makeFunction(name: fragment) else { throw VisEngineError.functionMissing(fragment) }
        let d = MTLRenderPipelineDescriptor()
        d.label = fragment
        d.vertexFunction = vf
        d.fragmentFunction = ff
        guard let ca = d.colorAttachments[0] else { throw VisEngineError.pipeline(name: fragment, message: "no colour attachment 0") }
        ca.pixelFormat = ctx.pixelFormat
        if additive {
            ca.isBlendingEnabled = true
            ca.rgbBlendOperation = .add
            ca.alphaBlendOperation = .add
            ca.sourceRGBBlendFactor = .one
            ca.destinationRGBBlendFactor = .one
            ca.sourceAlphaBlendFactor = .zero
            ca.destinationAlphaBlendFactor = .one
        }
        do { return try ctx.device.makeRenderPipelineState(descriptor: d) } catch {
            throw VisEngineError.pipeline(name: fragment, message: "\(error)")
        }
    }

    /// Scene-owned texture at the largest render size (allocated in prepare only).
    public static func texture(_ ctx: ScenePrepareContext, label: String, size: SIMD2<Int>? = nil) throws -> MTLTexture {
        let s = size ?? ctx.maxRenderSize
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: ctx.pixelFormat, width: max(s.x, 1), height: max(s.y, 1),
                                                          mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]
        td.storageMode = .private
        guard let t = ctx.device.makeTexture(descriptor: td) else { throw VisEngineError.allocation(label) }
        t.label = label
        return t
    }
}

extension MTLRenderCommandEncoder {
    /// Binds `FXMusic` at buffer 2 for vertex + fragment.
    @inline(__always) func setFXMusic(_ m: FXMusic) {
        var mm = m
        setVertexBytes(&mm, length: MemoryLayout<FXMusic>.stride, index: BindPoint.firstFreeBuffer)
        setFragmentBytes(&mm, length: MemoryLayout<FXMusic>.stride, index: BindPoint.firstFreeBuffer)
    }
}

/// Float → Int that never traps (NaN/Inf/out-of-range → clamped; non-finite → `lo`). Render-thread safe.
@inline(__always) func fxIndex(_ v: Float, _ lo: Int, _ hi: Int, round: Bool = true) -> Int {
    guard v.isFinite else { return lo }
    let r = round ? v.rounded() : v.rounded(.down)
    return Int(min(max(r, Float(lo)), Float(hi)))
}

extension FrameContext {
    /// Mapped parameter `i` (no bounds trap: SIMD32 index is always < 32 here).
    @inline(__always) func p(_ i: Int) -> Float { parameters[i & 31] }
}
