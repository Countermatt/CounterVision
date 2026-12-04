import Foundation
import Metal
import Synchronization
import VisCore

// MARK: - Parameters

/// A scene parameter. Control-layer values are always normalised 0–1 (CLAUDE.md §10); the engine maps
/// them to `range` with `curve` once per frame and hands the mapped values to the scene.
public struct SceneParameter: Sendable, Equatable {
    public enum Curve: Sendable, Equatable {
        case linear
        /// Exponential (good for speeds / frequencies). `range` must be > 0.
        case exponential
        /// Snaps to `steps` evenly spaced values across `range` (e.g. segment count 3…12 → steps 10).
        case stepped(Int)
    }

    public var name: String
    /// Default, normalised 0–1.
    public var defaultValue: Float
    public var range: ClosedRange<Float>
    public var curve: Curve

    public init(_ name: String, default defaultValue: Float, range: ClosedRange<Float> = 0...1, curve: Curve = .linear) {
        self.name = name
        self.defaultValue = min(max(defaultValue, 0), 1)
        self.range = range
        self.curve = curve
    }

    /// Normalised 0–1 → scene value.
    @inline(__always) public func map(_ n: Float) -> Float {
        let x = min(max(n, 0), 1)
        let lo = range.lowerBound, hi = range.upperBound
        switch curve {
        case .linear: return lo + (hi - lo) * x
        case .exponential:
            guard lo > 0, hi > 0 else { return lo + (hi - lo) * x }
            return lo * pow(hi / lo, x)
        case .stepped(let steps):
            let s = max(steps, 2)
            let k = (x * Float(s - 1)).rounded()
            return lo + (hi - lo) * k / Float(s - 1)
        }
    }
}

// MARK: - Scene protocol (implemented by visual-fx)

/// Passed to `VisualScene.prepare` on a background thread (never the render thread).
///
/// `maxRenderSize` == the size of every engine texture a scene/effect receives (`target`, `source`,
/// `destination`, `FrameContext.inputLayer`). The render rect (`FrameContext.renderSize`) is always inside
/// it at origin (0, 0); scene-owned textures allocated at `maxRenderSize` therefore share the engine's
/// layout and `FrameUniforms.uvScale` applies to them unchanged.
public struct ScenePrepareContext: Sendable {
    public let device: MTLDevice
    /// Compile `.metal` sources from `Sources/VisEngine/Shaders/` (VisCommon.metal is prepended).
    public let shaders: ShaderLibrary
    /// Pixel format of every target texture the scene renders into.
    public let pixelFormat: MTLPixelFormat
    /// Largest render rect the scene will ever see = the engine's texture size (allocate scene-owned
    /// textures at this size, here).
    public let maxRenderSize: SIMD2<Int>
}

/// Everything a scene needs for one frame. Built by the engine on the render thread; cheap value type.
public struct FrameContext: Sendable {
    public var clock: ClockState
    public var audio: AudioFeatures
    /// Engine time in seconds at the frame's **presentation** time (not "now").
    public var time: Double
    /// Seconds since this scene became active on its layer.
    public var sceneTime: Double
    public var dt: Double
    public var frameIndex: UInt64
    /// Render rect inside `target` (origin 0,0). Smaller than the texture under dynamic resolution.
    public var renderSize: SIMD2<Int>
    public var outputSize: SIMD2<Int>
    /// Scene quality 0 (low) … 2 (high), lowered by the degradation ladder: cut particles / iterations.
    public var quality: Int
    public var layerIndex: Int
    /// Normalised (0–1) parameter values, in declaration order.
    public var normalizedParameters: SceneParameterValues
    /// Mapped parameter values (`SceneParameter.map`), also bound for shaders at `BindPoint.sceneParams`.
    public var parameters: SceneParameterValues
    /// Bound for shaders at `BindPoint.frameUniforms` by `beginFullscreenPass`.
    public var uniforms: FrameUniforms
    /// True on the frame where the beat crossed at least one integer boundary. A clock forward skip of
    /// several whole beats (ClockArbiter re-alignment) is still ONE event: never count beats by floor deltas.
    public var beatEvent: Bool = false
    /// True on the frame where the bar (`clock.quantum`) boundary was crossed (one event per frame max).
    public var barEvent: Bool = false
    /// Another layer's output for this frame (`MasterControls.setLayer(_:input:)`), e.g. the slides layer for
    /// the Glitch scene. Same texture size / render rect / premultiplied `.rgba16Float` layout as `target`.
    /// Only lower-numbered layers can be inputs (they are rendered first); nil when unset or empty.
    public var inputLayer: LayerInput? = nil
    /// True when this scene / effect was NOT encoded in the previous engine frame (first frame after
    /// activation, disabled, skipped by the ladder, freeze). History-based effects must ignore history then.
    public var previousFrameSkipped: Bool = true
    /// True when the render rect differs from the one this scene / effect last rendered at.
    public var renderSizeChanged: Bool = false
    /// Engine frames with `frameIndex < completedFrames` have finished on the GPU (their command buffers
    /// completed). Resources sampled only by such frames may be overwritten (e.g. decoder ring slices).
    /// Never ahead of the truth; may lag (it is read once at the start of the frame).
    /// HARD INVARIANT: every engine frame is committed on ONE command queue, in frame order (Metal completes
    /// a queue's command buffers in commit order). "Frame N completed ⇒ all earlier frames completed" relies on
    /// it; committing engine frames on several queues would break slice release (StreamSlot).
    public var completedFrames: UInt64 = 0

    public var renderViewport: MTLViewport {
        MTLViewport(originX: 0, originY: 0, width: Double(renderSize.x), height: Double(renderSize.y), znear: 0, zfar: 1)
    }
    public var renderScissor: MTLScissorRect { MTLScissorRect(x: 0, y: 0, width: renderSize.x, height: renderSize.y) }

    /// Starts a render pass on `target` restricted to the render rect, with the fullscreen-triangle
    /// convention, and binds `uniforms` (buffer 0) and `parameters` (buffer 1) for vertex + fragment.
    /// Draw a fullscreen triangle with `encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)`.
    public func beginFullscreenPass(_ commandBuffer: MTLCommandBuffer, target: MTLTexture,
                                    clearColor: MTLClearColor? = nil, label: String? = nil) -> MTLRenderCommandEncoder? {
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        if let c = clearColor {
            rp.colorAttachments[0].loadAction = .clear
            rp.colorAttachments[0].clearColor = c
        } else {
            rp.colorAttachments[0].loadAction = .dontCare
        }
        rp.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) else { return nil }
        if let label { enc.label = label }
        enc.setViewport(renderViewport)
        enc.setScissorRect(renderScissor)
        var u = uniforms
        var p = parameters
        enc.setVertexBytes(&u, length: MemoryLayout<FrameUniforms>.stride, index: BindPoint.frameUniforms)
        enc.setFragmentBytes(&u, length: MemoryLayout<FrameUniforms>.stride, index: BindPoint.frameUniforms)
        enc.setFragmentBytes(&p, length: MemoryLayout<SceneParameterValues>.stride, index: BindPoint.sceneParams)
        return enc
    }
}

/// A texture handed to a scene for reading (Metal textures aren't `Sendable`; this is render-thread only).
public struct LayerInput: @unchecked Sendable {
    public let texture: MTLTexture
    public let layerIndex: Int
}

/// A generative scene (R2). Implemented by the visual-fx agent.
///
/// Threading contract:
/// - `parameters` is read once, off the render thread, when the scene is prepared.
/// - `prepare` runs once on a background "scene-prepare" queue: compile shaders, build PSOs, allocate
///   every buffer/texture the scene will ever need. It may block. Throwing keeps the old scene active.
/// - `encode` runs on the render thread once per frame after `prepare` returned (publication goes through
///   an acquire/release mailbox). It must not block, allocate textures/buffers, compile shaders or log.
///   Render only inside `context.renderSize` (use `context.beginFullscreenPass`). The target is
///   `.rgba16Float`, premultiplied alpha; write alpha = 1 for opaque scenes. Its contents are undefined
///   on entry (it is reused), so cover the full render rect or clear.
/// - Scenes are classes and typically `@unchecked Sendable`; after `prepare`, only the render thread
///   touches their mutable state.
public protocol VisualScene: AnyObject, Sendable {
    /// Display name (operator UI).
    var name: String { get }
    /// Up to 32 parameters; extra ones are ignored.
    var parameters: [SceneParameter] { get }
    func prepare(_ context: ScenePrepareContext) throws
    func encode(into commandBuffer: MTLCommandBuffer, target: MTLTexture, context: FrameContext)
}

/// A post effect in the global chain (R5). Same threading contract as `VisualScene`.
/// `source` and `destination` are distinct `.rgba16Float` textures; read only inside the render rect
/// (`vis_sample_rect` in MSL clamps for you) and write the whole render rect.
public protocol PostEffect: AnyObject, Sendable {
    var name: String { get }
    var parameters: [SceneParameter] { get }
    /// Whether the degradation ladder's last step may skip this effect (default true).
    var skippableUnderLoad: Bool { get }
    func prepare(_ context: ScenePrepareContext) throws
    func encode(into commandBuffer: MTLCommandBuffer, source: MTLTexture, destination: MTLTexture, context: FrameContext)
}

public extension PostEffect {
    var skippableUnderLoad: Bool { true }
}

// MARK: - Prepared handles

/// A scene that finished `prepare` and can be scheduled on a layer. Also the UI's handle for live
/// parameter changes: `set(_:_:)` may be called from any thread at any time (lock-free).
public final class PreparedScene: @unchecked Sendable {
    public let scene: any VisualScene
    public let parameters: [SceneParameter]
    /// Normalised values (0–1), one atomic per parameter.
    public let values: AtomicFloatArray
    public let id: UInt64

    init(scene: any VisualScene, id: UInt64) {
        self.scene = scene
        parameters = Array(scene.parameters.prefix(32))
        values = AtomicFloatArray(count: parameters.count)
        self.id = id
        for (i, p) in parameters.enumerated() { values.store(i, p.defaultValue) }
    }

    public var name: String { scene.name }
    /// NaN is ignored (the previous value stays); ±Inf and out-of-range values are clamped to 0–1.
    public func set(_ index: Int, _ normalized: Float) {
        guard !normalized.isNaN else { return }
        values.store(index, min(max(normalized, 0), 1))
    }
    public func set(_ name: String, _ normalized: Float) {
        if let i = parameters.firstIndex(where: { $0.name == name }) { set(i, normalized) }
    }
    public func value(_ index: Int) -> Float { values.load(index) }

    // Render-thread only: continuity tracking for FrameContext.previousFrameSkipped / renderSizeChanged.
    var lastEncodedFrame: UInt64 = .max
    var lastRenderSize = SIMD2<Int>(0, 0)
    @inline(__always) func continuity(frame: UInt64, size: SIMD2<Int>) -> (skipped: Bool, sizeChanged: Bool) {
        let skipped = lastEncodedFrame == .max || frame != lastEncodedFrame &+ 1
        let changed = lastEncodedFrame != .max && size != lastRenderSize
        lastEncodedFrame = frame
        lastRenderSize = size
        return (skipped, changed)
    }

    /// Render thread: snapshot normalised + mapped values. No allocation.
    @inline(__always) func snapshot() -> (normalized: SceneParameterValues, mapped: SceneParameterValues) {
        var n = SceneParameterValues(repeating: 0)
        var m = SceneParameterValues(repeating: 0)
        var i = 0
        for p in parameters {
            let v = values.load(i)
            n[i] = v
            m[i] = p.map(v)
            i += 1
        }
        return (n, m)
    }
}

/// A prepared post chain, swapped atomically like scenes. `setEnabled` is lock-free from any thread.
public final class PreparedPostChain: @unchecked Sendable {
    public let effects: [any PostEffect]
    let params: [PreparedScene]   // reuse the parameter storage/mapping of PreparedScene
    let enabled: AtomicFloatArray

    init(effects: [any PostEffect], params: [PreparedScene]) {
        self.effects = effects
        self.params = params
        enabled = AtomicFloatArray(count: effects.count, initial: 1)
    }
    public func setEnabled(_ index: Int, _ on: Bool) { enabled.store(index, on ? 1 : 0) }
    public func isEnabled(_ index: Int) -> Bool { enabled.load(index) > 0.5 }
    /// Parameter handle for effect `index` (same API as a scene).
    public func parameters(of index: Int) -> PreparedScene? { index >= 0 && index < params.count ? params[index] : nil }
}

/// Adapts a PostEffect to the parameter storage of PreparedScene.
final class PostEffectParamHolder: VisualScene, @unchecked Sendable {
    let effect: any PostEffect
    init(_ e: any PostEffect) { effect = e }
    var name: String { effect.name }
    var parameters: [SceneParameter] { effect.parameters }
    func prepare(_ context: ScenePrepareContext) throws {}
    func encode(into commandBuffer: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {}
}

// MARK: - Transitions (R3)

public struct SceneTransition: Sendable, Equatable {
    public enum Kind: UInt32, Sendable { case cut = 0, crossfade = 1, wipe = 2 }
    public enum Quantize: Sendable, Equatable {
        case immediate
        /// Start on the next beat (or now if exactly on one).
        case beat
        /// Start on the next bar line (`ClockState.quantum`).
        case bar
        /// Start on the next multiple of `n` beats.
        case beats(Double)
    }
    public var kind: Kind
    /// Duration in beats (ignored for `.cut`).
    public var durationBeats: Double
    public var quantize: Quantize
    /// Wipe edge softness (fraction of the width).
    public var softness: Float

    public init(_ kind: Kind, beats: Double = 1, quantize: Quantize = .beat, softness: Float = 0.08) {
        self.kind = kind
        durationBeats = max(0, beats)
        self.quantize = quantize
        self.softness = softness
    }
    public static let cutOnBeat = SceneTransition(.cut, beats: 0, quantize: .beat)
    public static let immediateCut = SceneTransition(.cut, beats: 0, quantize: .immediate)
    public static func crossfade(beats: Double, quantize: Quantize = .beat) -> SceneTransition { .init(.crossfade, beats: beats, quantize: quantize) }
    public static func wipe(beats: Double, quantize: Quantize = .beat) -> SceneTransition { .init(.wipe, beats: beats, quantize: quantize) }

    /// First beat at or after `beat` where the transition may start. Boundaries lie at `origin + k × step`
    /// (the engine passes a non-zero origin when it works in skip-normalised beats, to keep bars aligned).
    public func startBeat(after beat: Double, quantum: Double, origin: Double = 0) -> Double {
        let step: Double
        switch quantize {
        case .immediate: return beat
        case .beat: step = 1
        case .bar: step = max(quantum, 1)
        case .beats(let n): step = max(n, 1.0 / 64)
        }
        let k = ((beat - origin) / step - 1e-9).rounded(.up)
        return origin + k * step
    }
}

/// Request posted from the UI/prepare side to a layer.
final class SwitchRequest: @unchecked Sendable {
    let scene: PreparedScene?          // nil = clear the layer
    let transition: SceneTransition
    init(scene: PreparedScene?, transition: SceneTransition) {
        self.scene = scene
        self.transition = transition
    }
}
