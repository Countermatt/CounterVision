// Shared CPU/GPU types for VisEngine.
//
// Every struct here has a byte-identical twin in `Shaders/VisCommon.metal`. Fields are SIMD4<Float>
// (16-byte aligned) so the Swift and MSL layouts match without padding surprises; layout tests in
// `Tests/VisEngineTests/ShaderTypesTests.swift` guard the sizes.
// TODO(M1, lead): move these into a C header target (`ShaderTypes.h`) per CLAUDE.md §10 once
// Package.swift gets a C target; the runtime shader compile would then prepend that header instead.
import Metal

/// Per-frame values every scene / post effect receives at `BindPoint.frameUniforms`.
public struct FrameUniforms: Sendable, Equatable, BitwiseCopyable {
    /// x: engine time (s, presentation-time based), y: beat, z: phase in bar (0 ..< quantum), w: bpm
    public var timeBeat: SIMD4<Float> = .zero
    /// x: beat fraction 0–1, y: bar fraction 0–1, z: quantum (beats per bar), w: dt (s)
    public var beatInfo: SIMD4<Float> = .zero
    /// sub, low, mid, high (0–1)
    public var bands: SIMD4<Float> = .zero
    /// air, rms, peak, acid (0–1)
    public var bands2: SIMD4<Float> = .zero
    /// kick, snare, hat envelopes (0–1), acidSweepRate (signed)
    public var perc: SIMD4<Float> = .zero
    /// xy: render rect size in px, zw: 1 / render rect size
    public var viewport: SIMD4<Float> = .zero
    /// xy: render rect size / texture size (UV of the rect's far corner), zw: texture size in px
    public var uvScale: SIMD4<Float> = .zero
    /// x: quality level (0 low … 2 high), y: layer index, z: aspect (w/h), w: scene time (s since activation)
    public var misc: SIMD4<Float> = .zero
    public init() {}
}

/// 32 scene parameter values (already mapped to the parameter's range), bound at `BindPoint.sceneParams`.
/// MSL: `struct SceneParams { float4 v[8]; }`, read with `vis_param(p, i)`.
public typealias SceneParameterValues = SIMD32<Float>

/// Buffer / texture indices reserved by the engine. Scenes may use any index ≥ `firstFree`.
public enum BindPoint {
    public static let frameUniforms = 0
    public static let sceneParams = 1
    /// Post effects: source texture.
    public static let sourceTexture = 0
    public static let firstFreeBuffer = 2
    public static let firstFreeTexture = 1
}

/// Layer blend modes (R4). Layer textures hold premultiplied colour.
public enum BlendMode: UInt32, Sendable, CaseIterable, BitwiseCopyable {
    case alpha = 0
    case add = 1
    case screen = 2
    case multiply = 3
}

// MARK: Engine-internal GPU structs (mirrored in Engine.metal)

struct CompositeParams: BitwiseCopyable {
    var opacity: Float
    var mode: UInt32
    var pad0: Float = 0
    var pad1: Float = 0
}

struct TransitionParams: BitwiseCopyable {
    var progress: Float
    var kind: UInt32
    var softness: Float
    var pad: Float = 0
}

/// Per-pixel flash measurement / state update (`vis_flash_measure`, `vis_flash_update`). Mirrors
/// `MeasureParams` in Engine.metal (layout guarded by ContractTests). Thresholds are the DETECTION values
/// (WCAG thresholds minus the 8-bit output margin, see `FlashDefinition`).
struct MeasureParams: BitwiseCopyable {
    var uvScale: SIMD4<Float>     // same meaning as FrameUniforms.uvScale, for the limiter's source rect
    var grid: SIMD2<UInt32>       // render-rect size in pixels (one state texel per pixel)
    var brightness: Float
    var blackout: Float
    /// Relative-luminance change of a general transition.
    var deltaY: Float
    /// The darker state of a general transition must be below this.
    var darkMax: Float
    /// Change of linear max(0, R − G − B) of a red transition.
    var deltaRed: Float
    /// Saturated red: R / (R + G + B) ≥ redRatio (either state of a red transition).
    var redRatio: Float
    /// 1 = first frame: fresh state, no transitions.
    var reset: UInt32
    /// Age step this frame in 1/120 s units (transition ages are 8-bit in those units).
    var ageStep: UInt32
    /// 0.22 s buckets elapsed since the last frame (strobe budget).
    var bucketShift: UInt32
    /// 1 = budget from the buckets ("strobe allowed", cap > 3); 0 = exact ages (cap ≤ 3).
    var bucketMode: UInt32
    /// Render rect the previous state was written at (≠ grid after a dynamic-resolution change).
    var prevGrid: SIMD2<UInt32> = .zero
    /// K at which a pixel is over budget: 2 × cap + 1 transitions (> cap flashes).
    var vLimit: UInt32 = 7
    /// 1 = rendered values are linear light (sRGB output formats); 0 = sRGB-encoded.
    var linearContent: UInt32 = 0
    /// 1 = the previous frame was displayed black because the limiter couldn't be encoded.
    var prevBlack: UInt32 = 0
    /// 1 = the main output size differs from the previous frame's (rect-change merge falls back to the geometric
    /// footprint).
    var outChanged: UInt32 = 0
    /// Main output size: each texel is weighted by the output pixels showing it (nearest-texel upscale).
    var outSize: SIMD2<UInt32> = .zero
}

/// `vis_flash_measure` partials: per chunk ΣR, ΣG, ΣB (linear), pixels, pixels in V, 3 spare, then the join
/// histogram J[64] and the refresh histogram R[64] (gain each rise needs to be prevented).
enum FlashPartials {
    static let chunkAxis = 2         // chunks per tile axis (kChunkAxis in Engine.metal)
    static let chunks = 64 * chunkAxis * chunkAxis   // 8×8 tiles × 2×2 chunks = threadgroups of the measure pass
    static let histBins = 64
    static let chunkStride = 8 + 2 * histBins
    static let byteCount = chunks * chunkStride * MemoryLayout<Float>.stride
}

struct LimiterParams: BitwiseCopyable {
    var time: Float            // seconds since the limiter time base (rebased hourly)
    var dt: Float
    var deltaY: Float
    var darkMax: Float
    var deltaRed: Float
    var redRatio: Float
    var partialCount: UInt32
    var sampleCount: UInt32
    var enabled: UInt32
    /// K at which the full field is over budget (2 × cap + 1).
    var vLimit: UInt32
    /// Subtracted from every stored time on this frame (hourly rebase); 0 otherwise.
    var timeShift: Float
    /// V (pixels over budget) must stay below this fraction of the render area (0.25).
    var areaFraction: Float
    /// Threadgroups (16×16) of the per-pixel update pass, dispatched (indirect) only when the frame is dimmed.
    var updateGroupsX: UInt32 = 0
    var updateGroupsY: UInt32 = 0
    /// 1 = the previous frame was displayed black (limiter not encoded).
    var prevBlack: UInt32 = 0
    var pad0: UInt32 = 0
}

/// GPU-resident flash-limiter state (one buffer, written by `vis_limiter`; `unapproved` also by
/// `vis_flash_update`). Mirrors `LimiterState` in Engine.metal (layout guarded by ContractTests).
struct LimiterState: BitwiseCopyable {
    /// Displayed / measured mean relative luminance (linear).
    var displayedLuma: Float = 0
    var gain: Float = 1
    var measuredLuma: Float = 0
    var head: UInt32 = 0
    /// Allowed full-field rises.
    var flashCount: UInt32 = 0
    var clampedFrames: UInt32 = 0
    /// Full-field state flags: 1 = Y rising, 2 = red rising, 4 = red extreme saturated.
    var fullFlags: UInt32 = 0
    /// 1 while in recovery (V re-based to ≥ the limit: every J and R rise is prevented until V < the limit).
    var recover: UInt32 = 0
    /// Displayed / measured mean linear max(0, R − G − B).
    var displayedRed: Float = 0
    var measuredRed: Float = 0
    var fullExtY: Float = 0
    var fullExtQ: Float = 0
    /// Full-field transition times (ring).
    var flashTimes = SIMD32<Float>(repeating: -1000)
    /// 1 if this frame had an allowed full-field rise (diagnostic).
    var flashedThisFrame: UInt32 = 0
    /// Fraction of OUTPUT pixels over budget (> 3 flashes within 1.1 s) before this frame (kept < areaFraction).
    var flaggedArea: Float = 0
    /// Frames the per-pixel area rule dimmed.
    var areaFlashes: UInt32 = 0
    /// Histogram cut of this frame (64 = none): rises needing a gain in a bin ≥ this one were prevented.
    var gainBin: UInt32 = 64
    /// Displayed rises the limiter had not approved (invariant: 0; written by pass 3).
    var unapproved: UInt32 = 0
    /// Frames spent in recovery.
    var recoverFrames: UInt32 = 0
    var fullInit: UInt32 = 0
    var pad0: Float = 0
}

/// `vis_final_fragment`: every output pixel shows ONE texel of the render rect (nearest), see Engine.metal.
struct FinalParams: BitwiseCopyable {
    /// Render rect of the source (texels).
    var rect: SIMD2<UInt32>
    /// Size of THIS target (main output or preview).
    var outSize: SIMD2<UInt32>
    var brightness: Float
    var blackout: Float
    /// 1 = this target stores sRGB-encoded values; 0 = linear (hardware-encoded _srgb formats).
    var encoded: UInt32 = 1
    /// 1 = the internal values are linear light (the MAIN output is an _srgb format).
    var linearContent: UInt32 = 0
}
