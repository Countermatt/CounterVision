import Foundation
import Metal
import Synchronization
import VisCore

/// Frame inputs, fetched **once per frame** on the render thread: first `audio()`, then
/// `clock(presentationHostTime, thatAudio)`. Both closures must be RT-safe: non-blocking,
/// allocation-free, lock-free (e.g. read a `TripleBuffer` / atomics).
///
/// Clock contract: `beat` must be finite and **monotonic for the engine's whole lifetime, including across
/// `setInputs` swaps** — the app keeps ONE `ClockArbiter` for its lifetime and only re-wires its sources.
/// The engine still guards against violations: a non-finite or backwards beat is replaced by
/// last beat + bpm × dt and counted in `FrameStatsSnapshot.clockErrors`.
public struct FrameInputs: Sendable {
    /// Musical clock evaluated at the frame's *presentation* host time, given this frame's audio snapshot.
    public var clock: @Sendable (_ presentationHostTime: UInt64, _ audio: AudioFeatures) -> ClockState
    /// Latest audio analysis snapshot (called once per frame, before `clock`).
    public var audio: @Sendable () -> AudioFeatures

    public init(clock: @escaping @Sendable (UInt64, AudioFeatures) -> ClockState,
                audio: @escaping @Sendable () -> AudioFeatures) {
        self.clock = clock
        self.audio = audio
    }

    /// Internal free-running clock (last-resort source) and silent audio.
    public static func freeRunning(bpm: Double = 120, epoch: UInt64 = HostTime.now()) -> FrameInputs {
        FrameInputs(clock: { host, _ in
            var c = ClockState()
            c.source = .freeRun
            c.bpm = bpm
            c.beat = max(0, HostTime.delta(host, epoch)) * bpm / 60
            c.confidence = 1
            return c
        }, audio: { AudioFeatures() })
    }
}

public struct EngineConfiguration: Sendable {
    /// Largest internal render size. Output larger than this is upscaled (base M4: 1080p internal).
    public var maxInternalSize = SIMD2<Int>(1920, 1080)
    /// Number of layers (2–4).
    public var layerCount = 2
    /// Output formats with a prebuilt final pipeline (no PSO is ever built per frame). A frame encoded into
    /// any other format is cleared to black (`FrameInfo.outputWritten` false, counted as a GPU error).
    /// rt-review 6 minor 5: validated at init to `audienceOutputFormats` (non-sRGB 8-bit). The scenes' WCAG
    /// caps (SceneCommon.metal) are computed on the rendered values as sRGB-ENCODED display values; that holds
    /// only when the output stores the rendered values as they are (no `_srgb` hardware encode) and the
    /// layer / IOSurface is tagged sRGB (or untagged = display colour space, DisplayRenderer leaves
    /// `CAMetalLayer.colorspace` nil). `_srgb` outputs (values are linear light) and `.rgba16Float` (meaning
    /// depends on the layer's colour space / EDR) would make the scenes' caps wrong (the limiter would still
    /// catch every flash, measured on the displayed values, but would dim built-in scenes); they are dropped.
    public var outputPixelFormats: [MTLPixelFormat] = [.bgra8Unorm, .rgba8Unorm]
    /// Tests only (internal): keep the other formats of `outputPixelFormats` (limiter tests on `_srgb` /
    /// half-float outputs). Never set by the app.
    var allowNonAudienceOutputFormats = false
    /// Flashes per sliding second (CLAUDE.md §1b; WCAG flash definition, see `FlashDefinition`). Default 3.
    /// Validated at init: clamped to 1…3 (a larger value can't loosen the rule; raise it only with
    /// "strobe allowed", see `strobeFlashCap`). Whole flashes; the effective rate is ≈ 2.5–2.7/s.
    public var flashCap: Float = 3
    /// Cap while `MasterControls.strobeAllowed` is on. Clamped to 3…14 at init; the per-pixel area rule
    /// stays on (bucket budget, see Engine.metal).
    public var strobeFlashCap: Float = 12
    /// Pixels over the flash budget must stay below this fraction of the render area (CLAUDE.md §1b: 25 %).
    /// Clamped to 0.01…0.25 at init (can be made stricter, never looser).
    public var flashAreaFraction: Float = 0.25
    /// Shader source folder override (development); nil = bundled resources.
    public var shaderDirectory: URL? = nil
    /// Host time that maps to engine time 0. nil = time of init.
    public var epochHostTime: UInt64? = nil
    public var governorTuning = QualityGovernor.Tuning()
    /// Operator-UI preview size (nil = no preview). See `PreviewOutput`.
    public var previewSize: SIMD2<Int>? = SIMD2(480, 270)
    /// Render the preview every N frames (2 → 30 Hz at 60 Hz output).
    public var previewInterval = 2
    public init() {}
}

/// What counts as a flash (CLAUDE.md §1b, user decision 2026-11-16: WCAG 2.x / WCAG 2.2 Understanding 2.3.1 /
/// Trace Center), evaluated per pixel and for the full-field mean on the displayed linear-light values:
/// - general: a pair of opposing changes in relative luminance Y = 0.2126 R + 0.7152 G + 0.0722 B (linear
///   sRGB / Rec.709) of ≥ `luminanceDelta` (0.1) each, where the darker state is < `darkLimit` (0.8);
/// - red: a pair of opposing transitions of q = max(0, R − G − B) (linear) of ≥ `redDelta` each
///   (WCAG's "(R − G − B) × 320 ≥ 20", 20 / 320 = 0.0625) where either state is saturated red,
///   R / (R + G + B) ≥ `saturatedRedRatio` (0.8).
/// The engine DETECTS with margins for the 8-bit output, so a displayed swing just over the WCAG threshold is
/// never missed (see `detection`). Measured over all 8-bit codes: ±½ code moves Y by ≤ ≈ 0.0045 per state
/// (≤ 0.009 for a pair, inside the 0.01 ΔY margin); q's worst PAIR of states near the 0.0625 threshold moves by
/// ≈ 0.010 in total (inside the 0.0125 Δq margin). darkMax +0.01 covers the 0.0045 of the darker state.
/// Every output pixel shows exactly one internal texel (nearest-texel upscale), so these per-state bounds are
/// the only difference between measured and displayed values.
///
/// Known deviation (documented, deliberate): WCAG counts a flash when the flashing area is large enough
/// ("concurrent" area ≥ 25 % of a 10° field — for a projector we use 25 % of the output). The engine's
/// PER-PIXEL rule does that over a sliding window (pixels over 3 flashes/s < 25 % of the output). On top, the
/// FULL-FIELD mean is run through the same state machine with thresholds max(ΔY, 0.25) / max(Δq, 0.25) — what
/// 25 % of the area swinging fully gives — to catch finely interleaved flashing no single pixel's budget sees.
/// That second rule is not a WCAG reading of "concurrent area" (a 25 %-area swing of less than full contrast,
/// spread over the screen, isn't caught by it); it is an extra, stricter-only safeguard.
public enum FlashDefinition {
    public static let luminanceDelta: Float = 0.1
    public static let darkLimit: Float = 0.8
    public static let redDelta: Float = 0.0625
    public static let saturatedRedRatio: Float = 0.8
    /// Strobe-budget bucket width (6 buckets: 1.1–1.32 s, see Engine.metal).
    static let strobeBucketSeconds = 0.22

    struct Detection { var deltaY: Float; var darkMax: Float; var deltaRed: Float; var redRatio: Float }
    /// Detection thresholds for an operator luminance threshold ≤ 0.1 (`MasterControls.flashThreshold`):
    /// ΔY × 0.9 (0.09), dark limit + 0.01, red Δ × 0.8 (0.05), saturated-red ratio − 0.02.
    static func detection(threshold: Float) -> Detection {
        let t = threshold.isNaN ? luminanceDelta : min(max(threshold, 0.02), luminanceDelta)
        return Detection(deltaY: t * 0.9, darkMax: darkLimit + 0.01, deltaRed: redDelta * 0.8 * t / luminanceDelta,
                         redRatio: saturatedRedRatio - 0.02)
    }
}

/// Returned by `encodeFrame`.
public struct FrameInfo: Sendable {
    public var frameIndex: UInt64
    public var renderSize: SIMD2<Int>
    public var qualityLevel: Int
    public var time: Double
    public var frozen: Bool
    /// False if no final pipeline existed for the output format (the output was cleared to black).
    public var outputWritten: Bool
    /// True if the call was rejected (non-owner thread / overlapping call); output cleared to black.
    public var skipped: Bool
    /// Step actually rendered: `ladder[qualityLevel]`, or its held-resolution substitute while a scale change
    /// waits for the flash history (`scaleChangePending`, see `RenderEngine.resolveStep`).
    public var step: QualityStep
    /// A resolution change is waiting until flashing settles (UI: "applies when flashing settles").
    public var scaleChangePending: Bool
}

/// The render graph: layers (scenes + transitions) → blend composite → post-FX chain →
/// flash limiter → master brightness/blackout/freeze → output (upscaled). Offscreen-capable: the
/// caller supplies the command buffer and output texture (drawable, IOSurface texture, test texture).
///
/// Threading / ownership:
/// - `encodeFrame` and all `// render thread` state: exactly one thread (the render thread) at a time.
/// - `controls`, `PreparedScene.set`, `schedule`, `setPostChain`, `setInputs`, `resetStats`: any thread,
///   lock-free (atomics / mailboxes).
/// - `prepare*` / `load*`: any thread except the render thread (compiles shaders, may block).
/// - `stats`: one reader thread (the UI).
public final class RenderEngine: @unchecked Sendable {
    public let device: MTLDevice
    public let configuration: EngineConfiguration
    public let shaders: ShaderLibrary
    public let controls = MasterControls()
    /// Downscaled copy of the output for the operator UI (nil if disabled in the configuration).
    public let preview: PreviewOutput?
    public let epoch: UInt64
    public static let internalPixelFormat: MTLPixelFormat = .rgba16Float

    // Pipelines (immutable after init)
    private let compositePSO: [MTLRenderPipelineState]   // indexed by BlendMode.rawValue
    private let transitionPSO: MTLRenderPipelineState
    private let finalPSO: [UInt: MTLRenderPipelineState]  // by MTLPixelFormat.rawValue
    private let measurePSO: MTLComputePipelineState
    private let limiterPSO: MTLComputePipelineState
    private let flashUpdatePSO: MTLComputePipelineState
    let engineLibrary: MTLLibrary

    // Targets, allocated once (dynamic resolution renders into a sub-rect; nothing is allocated per frame)
    private let layerTextures: [MTLTexture]
    private let scratchA: MTLTexture   // transition "from" / post ping
    private let scratchB: MTLTexture   // transition "to"   / post pong
    private let accum: MTLTexture
    private let partials: MTLBuffer     // FlashPartials layout, GPU-only
    let limiterState: MTLBuffer         // .shared: tiny; CPU only reads diagnostic counters
    // Per-pixel flash references at the max internal size, GPU-only, ~29 MB at 1080p (see Engine.metal):
    private let flashIndirect: MTLBuffer   // pass-3 indirect dispatch size, written by vis_limiter
    /// Per-pixel flash state, ping-pong: rgba32Uint (16 B/px, packed — see Engine.metal), 33 MB each at 1080p.
    private let flashRefs: [MTLTexture]
    private var flashSet = 0                             // set holding the newest references

    // Cross-thread inboxes
    private let layerInbox: [Mailbox<SwitchRequest>]
    private let postInbox = Mailbox<PreparedPostChain>()
    private let inputsInbox = Mailbox<InputsBox>()
    private let retireQueue = RetireQueue<AnyObject>(capacity: 32)
    private let janitor: DispatchSourceTimer
    /// Render-thread ownership (M9): mach thread port of the owner (0 = unclaimed) and of the thread
    /// currently inside `encodeFrame` (0 = none). A mismatch skips the frame, never traps.
    private let ownerThread = Atomic<UInt32>(0)
    private let insideThread = Atomic<UInt32>(0)
    private let foreignFrames = Atomic<UInt64>(0)
    /// E1 / F1: a rejected (skipped) frame cleared its output to black. Set by the non-owner thread, consumed
    /// (exchange) by the owner's next limited frame → `prevBlack`, so a black frame a caller may have presented
    /// is always counted by the limiter (counting one that was never shown is only stricter).
    private let externalBlackPending = Atomic<Bool>(false)
    /// Skip-path clear pass, reused (no per-frame allocation). Overlapping foreign calls are possible, so it is
    /// guarded by `skipPassBusy`; a caller that loses the race uses a fresh descriptor (rare, never the owner).
    private let skipClearPass = MTLRenderPassDescriptor()
    private let skipPassBusy = Atomic<Bool>(false)
    private let presentSlots = FrameSlots()
    private let gpuSlots = FrameSlots()
    /// 1 + highest frame index whose command buffer completed (0 = none). Written by completion handlers
    /// (atomic max), read by the render thread → `FrameContext.completedFrames`.
    private let completedFrames = CompletedFrameCounter()
    private let nextSceneID = Atomic<UInt64>(1)
    let statsCollector = FrameStatsCollector()
    private let linkRestartCount = Atomic<UInt64>(0)
    private let prepareQueue = DispatchQueue(label: "vis.engine.scene-prepare", qos: .userInitiated)

    // render thread
    private var inputs: FrameInputs
    private var timelines: [LayerTimeline]
    private var postChain: PreparedPostChain?
    private var governor: QualityGovernor
    private var frameIndex: UInt64 = 0
    private var lastTime: Double?
    private var frozenSource: MTLTexture?
    private var frozenRect = SIMD2<Int>(0, 0)
    private var gpuCursor = SlotCursor()
    private var presentCursor = SlotCursor()
    private var lastPresentedTime = 0.0
    private var lastRefreshMs: Float = 16.67
    private var currentLevel = 0
    private var currentRenderSize = SIMD2<Int>(0, 0)
    private var pendingRetire: [AnyObject] = []          // retries; never freed here
    private var lastBeat: Double?
    private var lastBpm = 120.0
    private var skippedBeats = 0.0                       // whole beats removed by forward clock skips
    private var limiterBase = 0.0                        // engine time of the limiter's Float time base
    private var flashGrid = SIMD2<UInt32>(0, 0)          // render rect the per-pixel state belongs to (0 = none yet)
    private var flashOutSize = SIMD2<UInt32>(0, 0)       // main output size of the last limited frame
    private var flashAgeClock = 0                        // engine time in 1/120 s units at the last limited frame
    private var flashBucketClock = 0                     // engine time in strobe-budget buckets at the last limited frame
    private var limiterSkipped = false                   // the last frame couldn't encode the limiter (displayed black)
    /// Limiter clock (engine seconds): never goes backwards (presentation times can step back across a
    /// DisplayRenderer restart / display-link recreation); transition ages and budgets are derived from it.
    private var limiterClock = -Double.infinity
    /// Resolution scale in use (see `resolveStep`): every scale change, governor or operator, goes through it.
    private var appliedScale: Float = 1
    /// Monotonic engine time for the scale-change hold timers (never goes backwards, like `limiterClock`, but
    /// advanced before `resolveStep` on every frame; `limiterClock` is only advanced later, by a limited frame).
    private var deferClock = -Double.infinity
    /// `deferClock` when the current operator-forced scale change started waiting (nil = none waiting).
    private var forcedDeferStart: Double?
    /// `deferClock` when the governor's current held scale-DOWN began (= overload onset: the governor only
    /// steps down when frames are over budget). nil = no held scale-down.
    private var holdDownStart: Double?
    /// `deferClock` when the governor's current held scale-UP began (nil = none).
    private var holdUpStart: Double?
    /// `deferClock` of the last scale-down applied by the shortfall bound (or chained after one): a further
    /// governor scale-down within `shortfallChainWindow` applies without a new hold (rt-review M1-residual).
    private var lastShortfallRelease = -Double.infinity
    /// A counted frame over the full budget was seen during the current held scale-down (shortfall release
    /// gate: a shortfall reached by the 80 % rule with a fitting substitute keeps holding).
    private var holdSawOverBudget = false
    /// The last frame rendered a held substitute for a governor scale-down (fed to the governor, see
    /// `QualityGovernor.add(holdingDownscale:)`).
    private var holdingDownscale = false
    /// The last frame held a governor scale-UP (fed to the governor: no further step up meanwhile).
    private var holdingUpscale = false
    /// Step rendered by the last frame (governor feedback of the test GPU model).
    private var lastStep = QualityGovernor.ladder[0]
    /// Tests only: apply every scale change at once (limiter tests that exercise the history merge).
    let testImmediateScale = Atomic<Bool>(false)
    /// Tests only: replaces the measured GPU time fed to the governor with a model of the rendered step.
    /// Set before the first frame, from the thread that renders. nil in the app.
    nonisolated(unsafe) var testGPUModel: (@Sendable (QualityStep) -> Double)?
    /// Tests: the next N frames behave as if the limiter's compute encoder couldn't be created.
    let testLimiterEncoderFailures = Atomic<Int>(0)
    /// Frames whose limiter couldn't be encoded (displayed black instead).
    private(set) var limiterEncoderFailures = 0
    // Cached pass descriptors (reused every frame; encoders copy them).
    private let compositePass = MTLRenderPassDescriptor()
    private let clearPassA = MTLRenderPassDescriptor()
    private let clearPassB = MTLRenderPassDescriptor()
    private let finalPass = MTLRenderPassDescriptor()
    private let finalClearPass = MTLRenderPassDescriptor()

    public init(device: MTLDevice, configuration: EngineConfiguration = EngineConfiguration(),
                inputs: FrameInputs? = nil) throws {
        self.device = device
        var cfg = configuration
        cfg.layerCount = min(max(cfg.layerCount, 1), MasterControls.maxLayers)
        cfg.maxInternalSize = SIMD2(max(cfg.maxInternalSize.x, 16), max(cfg.maxInternalSize.y, 16))
        // Flash-safety settings can only be made stricter (rt-review 4, M1 / minor 1). NaN → the default.
        cfg.flashCap = cfg.flashCap.isNaN ? 3 : min(max(cfg.flashCap.rounded(.down), 1), 3)
        cfg.strobeFlashCap = cfg.strobeFlashCap.isNaN ? 12 : min(max(cfg.strobeFlashCap.rounded(.down), 3), 14)
        cfg.flashAreaFraction = cfg.flashAreaFraction.isNaN ? 0.25 : min(max(cfg.flashAreaFraction, 0.01), 0.25)
        if !cfg.allowNonAudienceOutputFormats {
            cfg.outputPixelFormats = cfg.outputPixelFormats.filter { Self.audienceOutputFormats.contains($0) }
        }
        self.configuration = cfg
        epoch = cfg.epochHostTime ?? HostTime.now()
        self.inputs = inputs ?? .freeRunning(epoch: epoch)
        preview = try cfg.previewSize.map { try PreviewOutput(device: device, size: $0) }
        let shaders = try ShaderLibrary(device: device, directory: cfg.shaderDirectory)
        self.shaders = shaders
        let lib = try shaders.library(resource: "Engine.metal", mathMode: .safe)
        engineLibrary = lib
        let fmt = Self.internalPixelFormat

        compositePSO = try BlendMode.allCases.map { mode in
            try shaders.fullscreenPipeline(library: lib, fragment: "vis_composite_fragment", pixelFormat: fmt,
                                           label: "composite.\(mode)") { ca in
                ca.isBlendingEnabled = true
                ca.rgbBlendOperation = .add
                ca.alphaBlendOperation = .add
                switch mode {
                case .alpha:
                    ca.sourceRGBBlendFactor = .one; ca.destinationRGBBlendFactor = .oneMinusSourceAlpha
                    ca.sourceAlphaBlendFactor = .one; ca.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                case .add:
                    ca.sourceRGBBlendFactor = .one; ca.destinationRGBBlendFactor = .one
                    ca.sourceAlphaBlendFactor = .zero; ca.destinationAlphaBlendFactor = .one
                case .screen:
                    ca.sourceRGBBlendFactor = .one; ca.destinationRGBBlendFactor = .oneMinusSourceColor
                    ca.sourceAlphaBlendFactor = .zero; ca.destinationAlphaBlendFactor = .one
                case .multiply:
                    ca.sourceRGBBlendFactor = .zero; ca.destinationRGBBlendFactor = .sourceColor
                    ca.sourceAlphaBlendFactor = .zero; ca.destinationAlphaBlendFactor = .one
                }
            }
        }
        transitionPSO = try shaders.fullscreenPipeline(library: lib, fragment: "vis_transition_fragment", pixelFormat: fmt)
        var finals: [UInt: MTLRenderPipelineState] = [:]
        for f in Set(cfg.outputPixelFormats.map(\.rawValue)).union([MTLPixelFormat.bgra8Unorm.rawValue]).compactMap(MTLPixelFormat.init(rawValue:)) {
            finals[f.rawValue] = try shaders.fullscreenPipeline(library: lib, fragment: "vis_final_fragment",
                                                                pixelFormat: f, label: "final.\(f.rawValue)")
        }
        finalPSO = finals
        measurePSO = try shaders.computePipeline(library: lib, function: "vis_flash_measure")
        limiterPSO = try shaders.computePipeline(library: lib, function: "vis_limiter")
        flashUpdatePSO = try shaders.computePipeline(library: lib, function: "vis_flash_update")

        let w = cfg.maxInternalSize.x, h = cfg.maxInternalSize.y
        func makeTarget(_ label: String) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: w, height: h, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            guard let t = device.makeTexture(descriptor: d) else { throw VisEngineError.allocation(label) }
            t.label = label
            return t
        }
        layerTextures = try (0..<cfg.layerCount).map { try makeTarget("layer\($0)") }
        scratchA = try makeTarget("scratchA")
        scratchB = try makeTarget("scratchB")
        accum = try makeTarget("accum")
        guard let pb = device.makeBuffer(length: FlashPartials.byteCount, options: .storageModePrivate) else {
            throw VisEngineError.allocation("flash partials")
        }
        partials = pb
        func makeFlashTexture(_ f: MTLPixelFormat, _ label: String) throws -> MTLTexture {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: f, width: w, height: h, mipmapped: false)
            d.usage = [.shaderRead, .shaderWrite]
            d.storageMode = .private
            guard let t = device.makeTexture(descriptor: d) else { throw VisEngineError.allocation(label) }
            t.label = label
            return t
        }
        guard let ib = device.makeBuffer(length: 16, options: .storageModePrivate) else { throw VisEngineError.allocation("flash indirect") }
        flashIndirect = ib
        flashRefs = try (0..<2).map { try makeFlashTexture(.rgba32Uint, "flash state\($0)") }
        guard let sb = device.makeBuffer(length: MemoryLayout<LimiterState>.stride, options: .storageModeShared) else {
            throw VisEngineError.allocation("limiter state")
        }
        sb.contents().storeBytes(of: LimiterState(), as: LimiterState.self)
        limiterState = sb

        layerInbox = (0..<cfg.layerCount).map { _ in Mailbox<SwitchRequest>() }
        timelines = Array(repeating: LayerTimeline(), count: cfg.layerCount)
        governor = QualityGovernor(tuning: cfg.governorTuning)
        // Touch the lazily-initialised static ladder here, not first on the render thread (the other governor
        // tables are switches).
        lastStep = QualityGovernor.ladder[0]
        pendingRetire.reserveCapacity(64)

        compositePass.colorAttachments[0].texture = accum
        compositePass.colorAttachments[0].loadAction = .clear
        compositePass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        compositePass.colorAttachments[0].storeAction = .store
        for (pass, tex) in [(clearPassA, scratchA), (clearPassB, scratchB)] {
            pass.colorAttachments[0].texture = tex
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.colorAttachments[0].storeAction = .store
        }
        finalPass.colorAttachments[0].loadAction = .dontCare
        finalPass.colorAttachments[0].storeAction = .store
        finalClearPass.colorAttachments[0].loadAction = .clear
        finalClearPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        finalClearPass.colorAttachments[0].storeAction = .store
        skipClearPass.colorAttachments[0].loadAction = .clear
        skipClearPass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        skipClearPass.colorAttachments[0].storeAction = .store

        // Janitor: releases retired scenes/chains/inputs off the render thread, even if the app forgets
        // to call collectGarbage(). Captures only the queue (no retain cycle with self).
        let rq = retireQueue
        janitor = DispatchSource.makeTimerSource(queue: prepareQueue)
        janitor.schedule(deadline: .now() + 0.5, repeating: 0.5, leeway: .milliseconds(100))
        janitor.setEventHandler { rq.drain() }
        janitor.resume()
    }

    deinit { janitor.cancel() }

    static func ceilDiv(_ a: Int, _ b: Int) -> Int { (a + b - 1) / b }

    /// Output formats whose stored values are linear light (the hardware sRGB-encodes on write). Every other
    /// format stores the rendered (sRGB-encoded) values as they are.
    /// Output formats the scenes' flash caps are calibrated for (see `EngineConfiguration.outputPixelFormats`).
    public static let audienceOutputFormats: Set<MTLPixelFormat> = [.bgra8Unorm, .rgba8Unorm]

    static func storesLinear(_ f: MTLPixelFormat) -> Bool {
        f == .bgra8Unorm_srgb || f == .rgba8Unorm_srgb || f == .bgra10_xr_srgb || f == .bgr10_xr_srgb
    }

    // MARK: - Control API (any thread)

    /// Replace the frame inputs (clock / audio). Takes effect on the next frame.
    /// The render thread hands the *previous* inputs back inside the same box to the retire queue, so the old
    /// closures (and whatever they capture) are never released on the render thread.
    public func setInputs(_ inputs: FrameInputs) { _ = inputsInbox.post(InputsBox(inputs)) }

    /// Compile + prepare a scene. Blocking; call from any thread **except** the render thread.
    public func prepare(_ scene: any VisualScene) throws -> PreparedScene {
        collectGarbage()
        do { try scene.prepare(prepareContext) } catch let e as VisEngineError { throw e } catch {
            throw VisEngineError.scenePrepare(name: scene.name, message: "\(error)")
        }
        return PreparedScene(scene: scene, id: nextSceneID.add(1, ordering: .relaxed).newValue)
    }

    public var prepareContext: ScenePrepareContext {
        ScenePrepareContext(device: device, shaders: shaders, pixelFormat: Self.internalPixelFormat,
                            maxRenderSize: configuration.maxInternalSize)
    }

    /// Schedule a prepared scene (or `nil` to clear) on `layer`. Swapped atomically by the render thread at
    /// the transition's quantised start. A newer request supersedes an unstarted one. Lock-free.
    @discardableResult
    public func schedule(_ scene: PreparedScene?, layer: Int, transition: SceneTransition = .cutOnBeat) -> Bool {
        guard layer >= 0, layer < layerInbox.count else { return false }
        _ = layerInbox[layer].post(SwitchRequest(scene: scene, transition: transition))  // superseded request released here
        return true
    }

    /// Prepare on the engine's background queue, then schedule. `completion` runs on that queue.
    /// On failure the current scene stays active (live-safety rule) and the error is reported.
    public func load(_ make: @escaping @Sendable () -> any VisualScene, layer: Int,
                     transition: SceneTransition = .cutOnBeat,
                     completion: (@Sendable (Result<PreparedScene, Error>) -> Void)? = nil) {
        prepareQueue.async { [self] in
            do {
                let p = try prepare(make())
                schedule(p, layer: layer, transition: transition)
                completion?(.success(p))
            } catch {
                completion?(.failure(error))
            }
        }
    }

    /// Prepare a post chain (blocking, off the render thread).
    public func preparePostChain(_ effects: [any PostEffect]) throws -> PreparedPostChain {
        collectGarbage()
        var holders: [PreparedScene] = []
        for e in effects {
            do { try e.prepare(prepareContext) } catch let err as VisEngineError { throw err } catch {
                throw VisEngineError.scenePrepare(name: e.name, message: "\(error)")
            }
            holders.append(PreparedScene(scene: PostEffectParamHolder(e), id: nextSceneID.add(1, ordering: .relaxed).newValue))
        }
        return PreparedPostChain(effects: effects, params: holders)
    }

    /// Swap the post chain at the next frame. Lock-free.
    public func setPostChain(_ chain: PreparedPostChain) { _ = postInbox.post(chain) }

    /// Release scenes / chains / inputs the render thread has retired. Runs automatically every 0.5 s on
    /// the prepare queue; may also be called from any non-render thread.
    public func collectGarbage() { retireQueue.drain() }

    /// Latest statistics. Single reader thread (the UI).
    public var stats: FrameStatsSnapshot { statsCollector.published.latest() }
    public func resetStats() { statsCollector.resetRequested.store(true, ordering: .relaxed) }
    func noteLinkRestart() { linkRestartCount.add(1, ordering: .relaxed) }

    // MARK: - Hooks for the display driver (render thread unless noted)

    /// Metal presented-handler thread: report when `frame`'s drawable was presented (0 = dropped).
    public func recordPresented(frame: UInt64, presentedTime: Double) {
        presentSlots.write(frame: frame, value: presentedTime)
    }
    /// Render thread: a display-link callback was skipped because the GPU was 3 frames behind.
    public func recordInFlightTimeout() { statsCollector.addInFlightTimeout() }

    /// Makes the calling thread the engine's only render thread (M9). `DisplayRenderer` calls this when a
    /// render thread (re)starts. Offscreen users that never call it get the first caller of `encodeFrame`.
    /// Previews / extra outputs must consume the engine's output texture, never call `encodeFrame`.
    public func claimRenderThread() { ownerThread.store(Self.currentThreadID(), ordering: .releasing) }
    /// Frames rejected because they came from a non-owner thread (any thread; monotonic).
    public var foreignThreadFrameCount: UInt64 { foreignFrames.load(ordering: .relaxed) }

    static func currentThreadID() -> UInt32 { max(1, pthread_mach_thread_np(pthread_self())) }

    // MARK: - Frame

    /// Encode one frame into `commandBuffer`, ending with a pass that writes every pixel of `output`.
    /// Commit the command buffers of successive frames on ONE queue, in call order (hard invariant: GPU
    /// completion order = frame order, relied on by `FrameContext.completedFrames` / stream slice release).
    /// Render thread only (see `claimRenderThread`). Never blocks, never allocates GPU resources, never
    /// compiles. `signalOnCompletion` is signalled from the engine's single completion handler (frame pacing).
    ///
    /// If called from a non-owner thread, or while another call is in progress, the frame is skipped
    /// (`FrameInfo.skipped`, `foreignThreadFrames` counter): the output is cleared to black, and the owner's next
    /// frame counts a black frame in the flash limiter (E1: in case the caller presents it). Callers should NOT
    /// present a skipped frame, nor one with `outputWritten == false` (`DisplayRenderer` drops both): what
    /// stays on screen is then the last measured frame.
    @discardableResult
    public func encodeFrame(commandBuffer cb: MTLCommandBuffer, output: MTLTexture,
                            presentationHostTime host: UInt64, refreshInterval: Double = 1.0 / 60,
                            signalOnCompletion: DispatchSemaphore? = nil) -> FrameInfo {
        let me = Self.currentThreadID()
        let owner = ownerThread.load(ordering: .acquiring)
        let claimed = owner == me
            || (owner == 0 && ownerThread.compareExchange(expected: 0, desired: me, ordering: .acquiringAndReleasing).exchanged)
        guard claimed, insideThread.compareExchange(expected: 0, desired: me, ordering: .acquiring).exchanged else {
            foreignFrames.add(1, ordering: .relaxed)
            externalBlackPending.store(true, ordering: .releasing)
            if skipPassBusy.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged {
                skipClearPass.colorAttachments[0].texture = output
                cb.makeRenderCommandEncoder(descriptor: skipClearPass)?.endEncoding()
                skipClearPass.colorAttachments[0].texture = nil   // don't keep the drawable alive
                skipPassBusy.store(false, ordering: .releasing)
            } else {
                let rp = MTLRenderPassDescriptor()   // overlapping foreign calls only (rare, off the owner thread)
                rp.colorAttachments[0].texture = output
                rp.colorAttachments[0].loadAction = .clear
                rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
                rp.colorAttachments[0].storeAction = .store
                cb.makeRenderCommandEncoder(descriptor: rp)?.endEncoding()
            }
            if let sem = signalOnCompletion { cb.addCompletedHandler { _ in sem.signal() } }
            return FrameInfo(frameIndex: .max, renderSize: .zero, qualityLevel: 0, time: 0, frozen: false,
                             outputWritten: false, skipped: true, step: QualityGovernor.ladder[0], scaleChangePending: false)
        }
        defer { insideThread.store(0, ordering: .releasing) }
        return encodeOwnedFrame(cb: cb, output: output, host: host, refreshInterval: refreshInterval, signal: signalOnCompletion)
    }

    private func encodeOwnedFrame(cb: MTLCommandBuffer, output: MTLTexture, host: UInt64, refreshInterval: Double,
                                  signal: DispatchSemaphore?) -> FrameInfo {
        let cpuStart = HostTime.now()
        let frame = frameIndex
        frameIndex &+= 1
        let refreshMs = Float(max(refreshInterval, 0.001) * 1000)
        lastRefreshMs = refreshMs
        flushPendingRetire()

        // 1. Feedback from earlier frames: GPU times → ladder + stats, present intervals → stats.
        gpuCursor.drain(gpuSlots, upTo: frame) { _, ms in
            if ms == -1 { statsCollector.addGPUError() }
            guard ms >= 0 else { return }  // -2 = frozen frame: not representative, skip
            statsCollector.addGPU(ms: Float(ms))
            governor.add(gpuMs: testGPUModel?(lastStep) ?? ms, budgetMs: Double(refreshMs), holdingDownscale: holdingDownscale,
                         holdingUpscale: holdingUpscale)
        }
        presentCursor.drain(presentSlots, upTo: frame) { _, t in
            if t <= 0 { statsCollector.addDropped(); return }
            if lastPresentedTime > 0 { statsCollector.addPresent(intervalMs: Float((t - lastPresentedTime) * 1000), refreshMs: refreshMs) }
            lastPresentedTime = t
        }

        // 2. Inputs + controls, once per frame. Old inputs go back out in the same box (B1).
        if let box = inputsInbox.take() {
            let old = inputs
            inputs = box.inputs
            box.inputs = old
            retire(box)
        }
        let ctl = controls.snapshot(layerCount: configuration.layerCount)
        let ladder = QualityGovernor.ladder
        var level = ctl.flags.contains(.autoQuality) ? governor.level : 0
        if ctl.forcedQuality >= 0 { level = min(ctl.forcedQuality, ladder.count - 1) }
        currentLevel = level
        let time = HostTime.delta(host, epoch)
        let outSize = SIMD2(output.width, output.height)
        let forcedLevel = !(ctl.flags.contains(.autoQuality) && ctl.forcedQuality < 0)
        deferClock = max(deferClock, time)
        let step = resolveStep(level: level, forced: forcedLevel, now: deferClock, outSize: outSize)
        lastStep = step
        let dt = lastTime.map { min(max(time - $0, 0), 0.25) } ?? refreshInterval
        lastTime = time
        let audio = inputs.audio()
        let prevBeat = lastBeat
        let clock = sanitize(inputs.clock(host, audio), dt: dt)
        // Beat / bar events. ClockArbiter may skip FORWARD by whole beats at a beat boundary; that is one
        // beat event, and the skipped whole beats are removed from the musical beat used for quantised
        // starts and transition progress (so a skip never fires several starts or jumps a crossfade).
        var beatEvent = false, barEvent = false
        let qn = max(clock.quantum, 1)
        if let p = prevBeat {
            let crossed = clock.beat.rounded(.down) - p.rounded(.down)
            beatEvent = crossed >= 1
            if crossed >= 2 { skippedBeats += crossed - 1 }
            barEvent = (clock.beat / qn).rounded(.down) > (p / qn).rounded(.down)
        }
        let musicalBeat = clock.beat - skippedBeats

        // 3. Render rect: fit the output aspect inside the internal max, then apply the ladder scale.
        let rect = Self.renderRect(output: outSize, maxInternal: configuration.maxInternalSize, scale: step.resolutionScale)
        currentRenderSize = rect
        let texSize = configuration.maxInternalSize

        var base = FrameUniforms()
        let beatFrac = clock.beat - clock.beat.rounded(.down)
        let q = max(clock.quantum, 1)
        // Float precision (minor 6): time wraps hourly, beat wraps every 4096 beats (a multiple of every bar
        // and 16-bar phrase). Content should prefer beatInfo fractions (see SceneCommon.metal).
        base.timeBeat = SIMD4(Float(time.truncatingRemainder(dividingBy: 3600)),
                              Float(clock.beat.truncatingRemainder(dividingBy: 4096)),
                              Float(clock.phase), Float(clock.bpm))
        base.beatInfo = SIMD4(Float(beatFrac), Float(clock.phase / q), Float(q), Float(dt))
        base.bands = SIMD4(audio.sub, audio.low, audio.mid, audio.high)
        base.bands2 = SIMD4(audio.air, audio.rms, audio.peak, audio.acid)
        base.perc = SIMD4(audio.kick, audio.snare, audio.hat, audio.acidSweepRate)
        base.viewport = SIMD4(Float(rect.x), Float(rect.y), 1 / Float(rect.x), 1 / Float(rect.y))
        base.uvScale = SIMD4(Float(rect.x) / Float(texSize.x), Float(rect.y) / Float(texSize.y), Float(texSize.x), Float(texSize.y))
        base.misc = SIMD4(Float(step.sceneQuality), 0, Float(rect.x) / Float(rect.y), 0)
        var ctx = FrameContext(clock: clock, audio: audio, time: time, sceneTime: 0, dt: dt, frameIndex: frame,
                               renderSize: rect, outputSize: outSize, quality: step.sceneQuality, layerIndex: 0,
                               normalizedParameters: .init(repeating: 0), parameters: .init(repeating: 0), uniforms: base,
                               beatEvent: beatEvent, barEvent: barEvent)
        ctx.completedFrames = completedFrames.value

        let frozen = ctl.flags.contains(.freeze) && frozenSource != nil
        statsCollector.setFrozen(frozen)
        var source: MTLTexture
        var sourceRect: SIMD2<Int>
        if frozen, let fs = frozenSource {
            source = fs
            sourceRect = frozenRect
        } else {
            // 4. Layers. The request box is retired right away; the timeline keeps only its fields.
            var hasContent = (false, false, false, false)
            for i in 0..<timelines.count {
                let req = layerInbox[i].take()
                let (plan, retired) = timelines[i].advance(request: req, beat: musicalBeat, quantum: qn, time: time,
                                                           barOrigin: -skippedBeats)
                if let req { retire(req) }
                if let a = retired.a { retire(a) }
                if let b = retired.b { retire(b) }
                statsCollector.setLayer(i, timelines[i].sceneState)
                ctx.layerIndex = i
                ctx.inputLayer = nil
                if let src = controls.layerInputSource(i) {
                    let had: Bool
                    switch src { case 0: had = hasContent.0; case 1: had = hasContent.1; case 2: had = hasContent.2; default: had = hasContent.3 }
                    if had { ctx.inputLayer = LayerInput(texture: layerTextures[src], layerIndex: src) }
                }
                let drew = encodeLayer(plan, layer: i, cb: cb, ctx: &ctx)
                switch i { case 0: hasContent.0 = drew; case 1: hasContent.1 = drew; case 2: hasContent.2 = drew; default: hasContent.3 = drew }
            }
            // 5. Composite.
            encodeComposite(cb: cb, ctx: ctx, has: hasContent)
            // 6. Post chain (ping-pong scratchA/B; free again after the layer phase).
            if let chain = postInbox.take() {
                if let old = postChain { retire(old) }
                postChain = chain
            }
            source = accum
            if ctl.flags.contains(.postFX), let chain = postChain {
                var dst = scratchA
                for k in 0..<chain.effects.count {
                    guard chain.isEnabled(k) else { continue }
                    let effect = chain.effects[k]
                    if !step.postFX && effect.skippableUnderLoad { continue }
                    let (n, m) = chain.params[k].snapshot()
                    var ectx = ctx
                    let (skipped, sizeChanged) = chain.params[k].continuity(frame: frame, size: rect)
                    ectx.previousFrameSkipped = skipped
                    ectx.renderSizeChanged = sizeChanged
                    ectx.inputLayer = nil
                    ectx.layerIndex = -1
                    ectx.normalizedParameters = n
                    ectx.parameters = m
                    effect.encode(into: cb, source: source, destination: dst, context: ectx)
                    source = dst
                    dst = (dst === scratchA) ? scratchB : scratchA
                }
            }
            sourceRect = rect
            frozenSource = source
            frozenRect = rect
        }
        let srcUV = SIMD4(Float(sourceRect.x) / Float(texSize.x), Float(sourceRect.y) / Float(texSize.y),
                          Float(texSize.x), Float(texSize.y))

        // 7. Flash limiter (one serial compute encoder; see Engine.metal): per-pixel WCAG transitions and 1.1 s
        //    budgets (pass 1 at gain 1, also writes the next state) → area rule + full field → one gain →
        //    pass 3 (indirect: only when dimmed) re-records the state with the displayed values.
        //    Deterministic, no CPU readback.
        let brightness = ctl.brightness
        var blackout: Float = ctl.flags.contains(.blackout) ? 1 : 0
        let grid = SIMD2<UInt32>(UInt32(max(sourceRect.x, 1)), UInt32(max(sourceRect.y, 1)))   // one state texel per pixel
        // E1: a frame rejected on another thread may have been displayed black: step the history through black.
        if externalBlackPending.exchange(false, ordering: .acquiring) { limiterSkipped = true }
        let simulatedFailure = testLimiterEncoderFailures.load(ordering: .relaxed) > 0
        if simulatedFailure { testLimiterEncoderFailures.subtract(1, ordering: .relaxed) }
        if !simulatedFailure, let ce = cb.makeComputeCommandEncoder() {
            ce.label = "flash-limiter"
            let cfg = configuration
            // Monotonic limiter clock (rt-review 5 minor 4): a backwards step holds it (ages advance by 0 — the
            // transitions look younger, conservative); the GPU also counts a negative full-field age as recent.
            limiterClock = max(limiterClock, time)
            let ltime = limiterClock
            var timeShift: Float = 0
            if ltime - limiterBase >= 3600 {          // rebase the limiter's Float time every hour
                let shift = ((ltime - limiterBase) / 3600).rounded(.down) * 3600
                limiterBase += shift
                timeShift = Float(shift)
            }
            // State only restarts on the first frame (private textures start undefined); a render-rect change
            // reads the previous state merged over each pixel's source footprint (conservative, see Engine.metal).
            let resetRefs = flashGrid == .zero
            let prevGrid = resetRefs ? grid : flashGrid
            flashGrid = grid
            // Transition ages / strobe buckets advance by whole units derived from the clock (no rounding drift;
            // frames whose limiter wasn't encoded are covered by the next step).
            let ageClock = Int((ltime * 120).rounded(.down))
            let ageStep = resetRefs ? 0 : UInt32(min(max(ageClock - flashAgeClock, 0), 255))
            flashAgeClock = ageClock
            let bucketClock = Int((ltime / FlashDefinition.strobeBucketSeconds).rounded(.down))
            let bucketShift = resetRefs ? 0 : UInt32(min(max(bucketClock - flashBucketClock, 0), 6))
            flashBucketClock = bucketClock
            let cap = ctl.flags.contains(.strobeAllowed) ? cfg.strobeFlashCap : cfg.flashCap
            let capInt = UInt32(max(cap, 1))
            let d = FlashDefinition.detection(threshold: ctl.flashThreshold)
            let prevBlack: UInt32 = limiterSkipped && !resetRefs ? 1 : 0
            let outSize32 = SIMD2(UInt32(max(output.width, 1)), UInt32(max(output.height, 1)))
            limiterSkipped = false
            var mp = MeasureParams(uvScale: srcUV, grid: grid, brightness: brightness, blackout: blackout,
                                   deltaY: d.deltaY, darkMax: d.darkMax, deltaRed: d.deltaRed, redRatio: d.redRatio,
                                   reset: resetRefs ? 1 : 0, ageStep: ageStep, bucketShift: bucketShift,
                                   bucketMode: capInt > 3 ? 1 : 0, prevGrid: prevGrid, vLimit: 2 * capInt + 1,
                                   linearContent: Self.storesLinear(output.pixelFormat) ? 1 : 0, prevBlack: prevBlack,
                                   outChanged: outSize32 != flashOutSize ? 1 : 0, outSize: outSize32)
            flashOutSize = outSize32
            let prev = flashRefs[flashSet], next = flashRefs[1 - flashSet]
            ce.setComputePipelineState(measurePSO)
            ce.setTexture(source, index: 0)
            ce.setTexture(prev, index: 1)
            ce.setTexture(next, index: 2)
            ce.setBytes(&mp, length: MemoryLayout<MeasureParams>.stride, index: 0)
            ce.setBuffer(partials, offset: 0, index: 1)
            let tgAxis = 8 * FlashPartials.chunkAxis                               // 8×8 tiles × 2×2 chunks
            ce.dispatchThreadgroups(MTLSize(width: tgAxis, height: tgAxis, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            // Full-field mean: a swing must be at least what the area fraction (25 %) swinging fully gives: it catches
            // flashes interleaved finely enough that no pixel exceeds its own budget (e.g. 4 alternating dither
            // groups), without turning a region under the area fraction into a full-field flash. (The per-pixel
            // rule is the primary one; this extra rule needs no quantisation margin.)
            let fullDeltaY = max(d.deltaY, cfg.flashAreaFraction)
            let fullDeltaRed = max(d.deltaRed, cfg.flashAreaFraction)
            var limp = LimiterParams(time: Float(ltime - limiterBase), dt: Float(dt),
                                     deltaY: fullDeltaY, darkMax: d.darkMax, deltaRed: fullDeltaRed, redRatio: d.redRatio,
                                     partialCount: UInt32(FlashPartials.chunks), sampleCount: grid.x * grid.y,
                                     enabled: ctl.flags.contains(.limiterDisabledForTests) ? 0 : 1,
                                     vLimit: 2 * capInt + 1, timeShift: timeShift, areaFraction: cfg.flashAreaFraction,
                                     updateGroupsX: UInt32(Self.ceilDiv(Int(grid.x), 16)),
                                     updateGroupsY: UInt32(Self.ceilDiv(Int(grid.y), 16)), prevBlack: prevBlack)
            ce.setComputePipelineState(limiterPSO)
            ce.setBytes(&limp, length: MemoryLayout<LimiterParams>.stride, index: 0)
            ce.setBuffer(partials, offset: 0, index: 1)
            ce.setBuffer(limiterState, offset: 0, index: 2)
            ce.setBuffer(flashIndirect, offset: 0, index: 3)
            ce.dispatchThreadgroups(MTLSize(width: 1, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
            ce.setComputePipelineState(flashUpdatePSO)   // same textures as pass 1
            ce.setBytes(&mp, length: MemoryLayout<MeasureParams>.stride, index: 0)
            ce.setBuffer(limiterState, offset: 0, index: 1)
            // 0 threadgroups when not dimmed: an empty indirect dispatch is valid (checked with MTL_DEBUG_LAYER=1).
            ce.dispatchThreadgroups(indirectBuffer: flashIndirect, indirectBufferOffset: 0,
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            ce.endEncoding()
            flashSet = 1 - flashSet                         // `next` now holds the newest state
        } else {
            // rt-review 4 minor: the limiter couldn't be encoded → this frame is displayed BLACK (never unlimited)
            // and the per-pixel state (ages, extremes) is kept. The next limited frame first steps every pixel
            // and the full field through this black frame, so the falls it caused and the rises after it are
            // counted.
            blackout = 1
            limiterSkipped = true
            limiterEncoderFailures += 1
            statsCollector.addGPUError()
        }
        // Not handled (rt-review E1 "related", documented): a GPU error on this command buffer leaves `next`
        // unwritten while `flashSet` has already flipped; the completion arrives after later frames have read
        // that state, and resetting the history would be looser, so one frame of history can be lost per GPU
        // error (counted in `gpuErrors`).

        // 8. Final pass → output (nearest-texel upscale, brightness, blackout, limiter gain, non-finite → 0).
        let linearContent = Self.storesLinear(output.pixelFormat)
        let written = encodeFinal(cb: cb, output: output, source: source, rect: sourceRect, brightness: brightness,
                                  blackout: blackout, linearContent: linearContent)
        // E1: the output wasn't written (cleared to black, or stale contents): the limiter measured content that
        // isn't displayed. Count a black frame before the next one (stricter; the caller must not present it).
        if !written { limiterSkipped = true }

        // 8b. Operator preview (same final pass, downscaled) every N frames.
        var previewSlot = -1
        if let pv = preview, configuration.previewInterval > 0, frame % UInt64(configuration.previewInterval) == 0 {
            if let s = pv.reserveSlot() {          // nil = every slot busy: skip this preview frame
                previewSlot = s
                _ = encodeFinal(cb: cb, output: pv.textures[s], source: source, rect: sourceRect,
                                brightness: brightness, blackout: blackout, linearContent: linearContent)
            }
        }

        // 9. One completion handler: GPU timing back via slots (no assumption about the callback thread),
        //    then frame-pacing semaphore.
        let slots = gpuSlots
        let pSlot = previewSlot, pv = preview
        let done = completedFrames
        cb.addCompletedHandler { cb in
            done.complete(frame: frame)
            let value: Double
            if cb.status == .error { value = -1 } else if frozen { value = -2 } else {
                value = max(0, (cb.gpuEndTime - cb.gpuStartTime) * 1000)
            }
            slots.write(frame: frame, value: value)
            if pSlot >= 0, let pv { pv.finish(slot: pSlot, frame: frame, completed: cb.status == .completed) }
            signal?.signal()
        }

        let (clamped, flashes) = limiterCounters()
        statsCollector.setLimiter(recovering: limiterRecovering, flaggedArea: limiterFlaggedArea)
        statsCollector.setScaleChangePending(scaleChangePending)
        statsCollector.setRetireOverflows(UInt64(retireQueue.overflows))
        statsCollector.setForeignThreadFrames(foreignFrames.load(ordering: .relaxed))
        statsCollector.addCPU(ms: Float(HostTime.delta(HostTime.now(), cpuStart) * 1000))
        statsCollector.endFrame(refreshHz: 1000 / refreshMs, quality: currentLevel, renderSize: rect,
                                limiterClamped: clamped, limiterFlashes: flashes,
                                linkRestarts: linkRestartCount.load(ordering: .relaxed))
        return FrameInfo(frameIndex: frame, renderSize: rect, qualityLevel: currentLevel, time: time, frozen: frozen,
                         outputWritten: written, skipped: false, step: step, scaleChangePending: scaleChangePending)
    }

    /// M1: scenes always see a finite, monotonic beat and a sane tempo, whatever the clock closure returns.
    private func sanitize(_ c: ClockState, dt: Double) -> ClockState {
        var c = c
        var bad = false
        if !c.bpm.isFinite || c.bpm <= 0 || c.bpm > 1000 { c.bpm = lastBpm; bad = true }
        if !c.quantum.isFinite || c.quantum < 1 { c.quantum = 4; bad = true }
        if let last = lastBeat, !c.beat.isFinite || c.beat < last {
            c.beat = last + lastBpm * dt / 60
            bad = true
        } else if !c.beat.isFinite {
            c.beat = 0
            bad = true
        }
        if bad { statsCollector.addClockError() }
        lastBeat = c.beat
        lastBpm = c.bpm
        return c
    }

    /// Fit the output aspect inside `maxInternal` (never larger than the output), then scale.
    static func renderRect(output: SIMD2<Int>, maxInternal: SIMD2<Int>, scale: Float) -> SIMD2<Int> {
        var w = Double(max(output.x, 1)), h = Double(max(output.y, 1))
        let fit = min(1, min(Double(maxInternal.x) / w, Double(maxInternal.y) / h))
        w *= fit; h *= fit
        let s = Double(min(max(scale, 0.1), 1))
        return SIMD2(min(max(Int((w * s).rounded()), 8), maxInternal.x), min(max(Int((h * s).rounded()), 8), maxInternal.y))
    }

    // MARK: - Private encoding helpers (render thread)

    /// Hands `obj` to the retire queue; if it is full, keeps it in `pendingRetire` (preallocated) and retries
    /// next frame. Objects are never released on the render thread through this path.
    private func retire(_ obj: AnyObject) {
        if let back = retireQueue.retire(obj) { pendingRetire.append(back) }
    }

    private func flushPendingRetire() {
        while let last = pendingRetire.last {
            guard retireQueue.retire(last) == nil else { return }
            pendingRetire.removeLast()   // the queue now holds a reference: not the last release
        }
    }

    private func encodeScene(_ s: PreparedScene, sceneTime: Double, target: MTLTexture, cb: MTLCommandBuffer, ctx: inout FrameContext) {
        let (n, m) = s.snapshot()
        let (skipped, sizeChanged) = s.continuity(frame: ctx.frameIndex, size: ctx.renderSize)
        ctx.previousFrameSkipped = skipped
        ctx.renderSizeChanged = sizeChanged
        ctx.normalizedParameters = n
        ctx.parameters = m
        ctx.sceneTime = sceneTime
        ctx.uniforms.misc.y = Float(ctx.layerIndex)
        ctx.uniforms.misc.w = Float(sceneTime)
        s.scene.encode(into: cb, target: target, context: ctx)
    }

    private func clear(_ t: MTLTexture, cb: MTLCommandBuffer) {
        let rp = (t === scratchA) ? clearPassA : clearPassB
        cb.makeRenderCommandEncoder(descriptor: rp)?.endEncoding()
    }

    private func encodeLayer(_ plan: LayerTimeline.Plan, layer i: Int, cb: MTLCommandBuffer, ctx: inout FrameContext) -> Bool {
        let target = layerTextures[i]
        switch plan {
        case .empty:
            return false
        case .single(let s, let t):
            encodeScene(s, sceneTime: t, target: target, cb: cb, ctx: &ctx)
            return true
        case .blend(let from, let ft, let to, let tt, let progress, let kind, let softness):
            if let from { encodeScene(from, sceneTime: ft, target: scratchA, cb: cb, ctx: &ctx) } else { clear(scratchA, cb: cb) }
            if let to { encodeScene(to, sceneTime: tt, target: scratchB, cb: cb, ctx: &ctx) } else { clear(scratchB, cb: cb) }
            guard let enc = ctx.beginFullscreenPass(cb, target: target, label: "transition") else { return false }
            var tp = TransitionParams(progress: progress, kind: kind.rawValue, softness: softness)
            enc.setRenderPipelineState(transitionPSO)
            enc.setFragmentTexture(scratchA, index: 0)
            enc.setFragmentTexture(scratchB, index: 1)
            enc.setFragmentBytes(&tp, length: MemoryLayout<TransitionParams>.stride, index: 2)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            return true
        }
    }

    private func encodeComposite(cb: MTLCommandBuffer, ctx: FrameContext, has: (Bool, Bool, Bool, Bool)) {
        guard let enc = cb.makeRenderCommandEncoder(descriptor: compositePass) else { return }
        enc.label = "composite"
        enc.setViewport(ctx.renderViewport)
        enc.setScissorRect(ctx.renderScissor)
        for i in 0..<layerTextures.count {
            let present: Bool
            switch i { case 0: present = has.0; case 1: present = has.1; case 2: present = has.2; default: present = has.3 }
            guard present, controls.layerIsEnabled(i) else { continue }
            let opacity = controls.layerOpacity(i)
            guard opacity > 0 else { continue }
            let mode = controls.layerBlendMode(i)
            var cp = CompositeParams(opacity: opacity, mode: mode.rawValue)
            enc.setRenderPipelineState(compositePSO[Int(mode.rawValue)])
            enc.setFragmentTexture(layerTextures[i], index: 0)
            enc.setFragmentBytes(&cp, length: MemoryLayout<CompositeParams>.stride, index: 2)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        enc.endEncoding()
    }

    /// The ONLY path from the internal image to a visible target (projector output, operator preview): nearest
    /// texel + the limiter's display transform and gain (Engine.metal, "Displayed = measured").
    private func encodeFinal(cb: MTLCommandBuffer, output: MTLTexture, source: MTLTexture, rect: SIMD2<Int>,
                             brightness: Float, blackout: Float, linearContent: Bool) -> Bool {
        guard let pso = finalPSO[output.pixelFormat.rawValue] else {
            // Unknown output format: never present garbage, clear to black instead.
            finalClearPass.colorAttachments[0].texture = output
            cb.makeRenderCommandEncoder(descriptor: finalClearPass)?.endEncoding()
            finalClearPass.colorAttachments[0].texture = nil
            statsCollector.addGPUError()
            return false
        }
        finalPass.colorAttachments[0].texture = output
        defer { finalPass.colorAttachments[0].texture = nil }   // don't keep the drawable alive
        guard let enc = cb.makeRenderCommandEncoder(descriptor: finalPass) else {
            statsCollector.addGPUError()
            return false   // `.dontCare` load: the output holds stale contents → never present it (E1)
        }
        enc.label = "final"
        var fp = FinalParams(rect: SIMD2(UInt32(max(rect.x, 1)), UInt32(max(rect.y, 1))),
                             outSize: SIMD2(UInt32(max(output.width, 1)), UInt32(max(output.height, 1))),
                             brightness: brightness, blackout: blackout,
                             encoded: Self.storesLinear(output.pixelFormat) ? 0 : 1, linearContent: linearContent ? 1 : 0)
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(source, index: 0)
        enc.setFragmentBytes(&fp, length: MemoryLayout<FinalParams>.stride, index: 2)
        enc.setFragmentBuffer(limiterState, offset: 0, index: 3)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        return true
    }

    /// Resolution changes vs the flash limiter (rt-review 5 M3, rt-review 6 M1).
    ///
    /// A render-rect change re-bases the per-pixel flash history (merged conservatively, see `vis_prev_state` in
    /// Engine.metal) and can put V (pixels over the flash budget) over the area limit → RECOVERY: every
    /// over-budget rise is dimmed (gain down to ~0.08, near-black) until V decays, ≤ 1.1 s. Safe (it only dims)
    /// but ugly, so EVERY scale change (governor, operator-forced level, auto-quality switched off) waits while
    /// the flash history is busy:
    /// - busy = recovering, or flagged area ≥ areaFraction / max(2, old/new pixel ratio) (12.5 %, 6.25 % for
    ///   1.0 → 0.5; see `mergeGrowth`). Heuristic: the GPU values are unsynchronised and a few frames stale, and V also counts
    ///   this frame's joins; flash safety never depends on it (the limiter holds the rule in every case).
    /// - while waiting, the resolution stays and the wanted step's non-resolution part applies at once, each
    ///   skipped resolution rung replaced by the next scene-quality / post-FX rung (`QualityGovernor.heldStep`):
    ///   overload still degrades immediately, without re-basing V (CLAUDE.md §3 "degrade, don't drop").
    /// - GOVERNOR scale-down: waits as long as the substitute covers the degradation. While the substitute fits
    ///   (GPU ≤ 100 % of the budget) the governor does not step further (`holdingDownscale`), so the level does
    ///   not run ahead of what is needed. Only if the non-resolution rungs ran out (shortfall: the governor still
    ///   stepped down with scene quality 0 and post-FX off, i.e. frames are still over budget) does it apply,
    ///   `maxScaleDefer` after the hold began (= overload onset; NOTE: the onset of the HOLD, so after a long
    ///   hold whose substitute fitted, a later shortfall releases at once), and only if a frame counted during
    ///   the hold was over the full budget (`holdSawOverBudget`, from `QualityGovernor.overBudgetRecently`,
    ///   whose history the step that started the hold cleared: the frames that triggered the step do not
    ///   count). A shortfall reached by the 80 % rule, or by a short hitch, with a fitting substitute keeps
    ///   holding. If the release still does not fit (cost not pixel-bound), the next governor scale-down within
    ///   `shortfallChainWindow` applies without a new hold: the overload onset carries over, so the chain is
    ///   not two 1.2 s holds.
    ///   Accepted slow cycle under sustained flashing with load near the budget: held scale-up forced after
    ///   `maxUpScaleDefer` (10 s) → overload at the higher resolution → held scale-down → shortfall release
    ///   (1.2 s). The oscillation backoff (dwell doubled per up→down, up to 30 s) bounds it to about 2 rect
    ///   changes per ~40 s, and each change can only dim (recovery), never flash.
    ///   The governor steps down on ≥ 3 over-budget frames in the last 60 counted ones (consecutive or not,
    ///   in every state, backoff ignored: rt-review B1). Held-path tolerance: ≤ 2 over-budget frames per 60
    ///   counted frames, indefinitely.
    ///   Choice: recovery over dropped frames, because
    ///   recovery is flash-safe (only dims, `unapproved` stays 0, tests B1b / M1 sustained) and bounded
    ///   (≤ 1.1 s), while dropped frames under sustained overload are not bounded and stutter the beat.
    ///   On release (history quiet or the bound), while the substitute is still near the budget, the level
    ///   applied is `QualityGovernor.releaseLevel` (first ladder step below the held scale that is no more
    ///   expensive than the substitute AND whose pixel-scaled estimate from the recent max ratio is < 80 %),
    ///   not `ladder[level]`; if the load has gone, `ladder[level]`. The
    ///   governor is rebased to it and starts a cooldown (`releaseDown`).
    /// - GOVERNOR scale-up (load fell): waits up to `maxUpScaleDefer`; nothing is lost by keeping the lower
    ///   resolution meanwhile, but it must not wait forever under sustained flashing. The governor does not
    ///   step further up while it waits (`holdingUpscale`), and when the rect changes `noteScaleApplied`
    ///   restarts its up dwell, oscillation window and cooldown from that frame (no up-step right after the
    ///   release on under-budget frames counted on the cheaper held resolution).
    /// - OPERATOR change (either direction): waits at most `maxForcedScaleDefer`, then applies (may recover,
    ///   flash-safe as above). `scaleChangePending` tells the UI "applies when flashing settles".
    /// Timers run on the monotonic `deferClock`.
    static let maxScaleDefer = 1.2
    static let maxForcedScaleDefer = 3.0
    static let maxUpScaleDefer = 10.0
    static let shortfallChainWindow = 1.0
    private func resolveStep(level: Int, forced: Bool, now: Double, outSize: SIMD2<Int>) -> QualityStep {
        let wanted = QualityGovernor.ladder[level]
        scaleChangePending = false
        holdingDownscale = false
        holdingUpscale = false
        guard wanted.resolutionScale != appliedScale, !testImmediateScale.load(ordering: .relaxed) else {
            return applyScale(wanted)
        }
        let maxI = configuration.maxInternalSize
        let oldRect = Self.renderRect(output: outSize, maxInternal: maxI, scale: appliedScale)
        let newRect = Self.renderRect(output: outSize, maxInternal: maxI, scale: wanted.resolutionScale)
        guard oldRect != newRect else { return applyScale(wanted) }
        let down = wanted.resolutionScale < appliedScale
        // Heuristic inputs (rt-review 6 minor 1): GPU-written, unsynchronised, ~3 frames stale. Safety doesn't
        // depend on them: they only decide WHEN a rect change happens, the limiter enforces the rule regardless.
        let flagged = limiterFlaggedArea
        let busy = limiterRecovering
            || !(flagged < configuration.flashAreaFraction / Self.mergeGrowth(old: oldRect, new: newRect))
        guard busy else {
            if forced { return applyScale(wanted) }
            return down ? releaseDown(level: level) : applyGovernedUp(wanted)
        }
        let held = QualityGovernor.heldStep(level: level, heldScale: appliedScale)
        let substitute = down ? held.step
            : QualityStep(resolutionScale: appliedScale, sceneQuality: wanted.sceneQuality, postFX: wanted.postFX)
        if forced {
            holdDownStart = nil; holdSawOverBudget = false
            holdUpStart = nil
            let start = forcedDeferStart ?? now
            forcedDeferStart = start
            guard now - start < Self.maxForcedScaleDefer else { return applyScale(wanted) }
        } else if down {
            forcedDeferStart = nil
            holdUpStart = nil
            if holdDownStart == nil && now - lastShortfallRelease < Self.shortfallChainWindow {
                lastShortfallRelease = now          // chained after a shortfall release: the onset carries over
                return applyScale(wanted)
            }
            let start = holdDownStart ?? now
            holdDownStart = start
            // Not `lastRatio`: it is not written during the cooldown, so on the first held frame it still holds
            // the frame that TRIGGERED the step (> 1 after a hitch). The history is cleared by that step and
            // covers every frame counted since (rt-review round 3, M-A).
            if governor.overBudgetRecently { holdSawOverBudget = true }
            if held.shortfall > 0 && now - start >= Self.maxScaleDefer && holdSawOverBudget {
                lastShortfallRelease = now
                return releaseDown(level: level, shortfall: true)
            }
            holdingDownscale = true
        } else {
            forcedDeferStart = nil
            holdDownStart = nil; holdSawOverBudget = false
            let start = holdUpStart ?? now
            holdUpStart = start
            guard now - start < Self.maxUpScaleDefer else { return applyGovernedUp(wanted) }
            holdingUpscale = true
        }
        scaleDeferrals += 1
        scaleChangePending = true
        return substitute
    }

    /// Applies a governor scale-down. After a hold: if the held substitute was still near the budget (max GPU
    /// ratio of the last 8 counted frames ≥ `upFraction`), the first rung actually needed (`releaseLevel`, sized
    /// from that ratio); if the load has already gone (< `upFraction`), `ladder[level]`, so a release after the
    /// load ended does not over-degrade (heuristic: `ladder[level]` restores scene quality / post-FX at the
    /// lower resolution; if that is over, the governor steps again). Either way the governor is rebased
    /// (cooldown; short after a `shortfall` release). Without a hold: `ladder[level]`.
    private func releaseDown(level: Int, shortfall: Bool = false) -> QualityStep {
        guard holdDownStart != nil else { return applyScale(QualityGovernor.ladder[level]) }
        let r = governor.recentMaxRatio
        let target = r >= governor.tuning.upFraction
            ? QualityGovernor.releaseLevel(level: level, heldScale: appliedScale, ratio: r,
                                           fitFraction: governor.tuning.downFraction) : level
        governor.rebase(level: target, shortRelease: shortfall)
        currentLevel = target
        return applyScale(QualityGovernor.ladder[target])
    }

    /// Applies a governor scale-up to the render rect and tells the governor when it happened.
    private func applyGovernedUp(_ wanted: QualityStep) -> QualityStep {
        governor.noteScaleApplied()
        return applyScale(wanted)
    }

    private func applyScale(_ s: QualityStep) -> QualityStep {
        appliedScale = s.resolutionScale
        forcedDeferStart = nil
        holdDownStart = nil
        holdUpStart = nil
        holdSawOverBudget = false
        return s
    }

    /// Divisor of the "busy" gate: flagged ≥ areaFraction / mergeGrowth defers a rect change. = max(2, old pixels /
    /// new pixels): the brief's 12.5 % (half the limit), tighter for big downscales (1.0 → 0.5: 6.25 %).
    /// HEURISTIC, not a bound: the true worst case is the product over both axes of the old texels one new
    /// texel's span can touch (⌊ratio⌋ + 2 if unaligned, e.g. 3 × 3 = 9 for 0.85 → a flagged checkerboard could
    /// grow 9×), but that gate (~2.8 %) held every scale change on built-in content (5–25 % flagged) for > 2 s
    /// while immediate changes at ~10 % flagged never recovered; blobs/stripes grow by ≤ the pixel ratio
    /// (stripes 2×→1×: 0.234 → 0.469). A miss costs a ≤ 1.1 s recovery (dims only), never a flash.
    static func mergeGrowth(old: SIMD2<Int>, new: SIMD2<Int>) -> Float {
        let o = Float(max(old.x, 1) * max(old.y, 1)), n = Float(max(new.x, 1) * max(new.y, 1))
        return max(2, o / n)
    }
    /// Tests: frames whose scale change was deferred.
    private(set) var scaleDeferrals = 0
    /// A resolution change is waiting for the flash history (last frame). Render thread; UI via stats.
    private(set) var scaleChangePending = false

    /// True while the area rule is in recovery (V re-based over the limit: every over-budget rise is dimmed).
    /// rt-review 6 minor 1: HEURISTIC input of `resolveStep` — unsynchronised, ~3 frames stale (frames in
    /// flight); flash safety does not depend on it. GPU-written, may lag a frame. Also in `FrameStatsSnapshot.limiterRecovering` for the UI.
    var limiterRecovering: Bool {
        limiterState.contents().load(fromByteOffset: MemoryLayout<LimiterState>.offset(of: \.recover) ?? 28, as: UInt32.self) != 0
    }

    /// Diagnostic counters from the GPU-written limiter state (aligned 32-bit loads; may lag a frame).
    private func limiterCounters() -> (UInt32, UInt32) {
        let p = limiterState.contents()
        let clamped = p.load(fromByteOffset: MemoryLayout<LimiterState>.offset(of: \.clampedFrames) ?? 20, as: UInt32.self)
        let flashes = p.load(fromByteOffset: MemoryLayout<LimiterState>.offset(of: \.flashCount) ?? 16, as: UInt32.self)
        return (clamped, flashes)
    }

    /// Tests: current limiter gain (read after the command buffer completed).
    var limiterGain: Float {
        limiterState.contents().load(fromByteOffset: MemoryLayout<LimiterState>.offset(of: \.gain) ?? 4, as: Float.self)
    }
    var limiterMeasuredLuma: Float {
        limiterState.contents().load(fromByteOffset: MemoryLayout<LimiterState>.offset(of: \.measuredLuma) ?? 8, as: Float.self)
    }
    /// Tests: fraction of pixels over the flash budget (K ≥ 2·cap + 1, see Engine.metal), kept < areaFraction.
    /// rt-review 6 minor 1: also read in the frame path (`resolveStep`) as a HEURISTIC — unsynchronised plain
    /// load of GPU-written shared memory, ~3 frames stale (frames in flight); a torn or stale value only moves
    /// a scale change by a few frames. Flash safety does not depend on it.
    var limiterFlaggedArea: Float {
        limiterState.contents().load(fromByteOffset: MemoryLayout<LimiterState>.offset(of: \.flaggedArea) ?? 180, as: Float.self)
    }
    /// Tests: frames the per-pixel area rule dimmed.
    var limiterAreaFlashes: UInt32 {
        limiterState.contents().load(fromByteOffset: MemoryLayout<LimiterState>.offset(of: \.areaFlashes) ?? 184, as: UInt32.self)
    }
    /// Tests: displayed rises the limiter had not approved (invariant: 0).
    var limiterUnapproved: UInt32 {
        limiterState.contents().load(fromByteOffset: MemoryLayout<LimiterState>.offset(of: \.unapproved) ?? 192, as: UInt32.self)
    }
    /// Tests: frames spent in area-rule recovery (V at / over the limit).
    var limiterRecoverFrames: UInt32 {
        limiterState.contents().load(fromByteOffset: MemoryLayout<LimiterState>.offset(of: \.recoverFrames) ?? 196, as: UInt32.self)
    }
    /// Tests: feed the governor directly / inspect it.
    var governorLevel: Int { governor.level }
}

/// Carries new inputs to the render thread and the previous ones back to the retire queue.
final class InputsBox: @unchecked Sendable {
    var inputs: FrameInputs
    init(_ i: FrameInputs) { inputs = i }
}
