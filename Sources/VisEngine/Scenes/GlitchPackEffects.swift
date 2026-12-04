import Foundation
import Metal
import simd
import VisCore

/// Shared plumbing for the V8 glitch pack: one fullscreen pass with FXMusic (buffer 2) and two float4
/// of CPU-computed uniforms (buffer 3). Subclasses provide the fragment, parameters and `uniforms`.
/// Render-thread state (`tracker`) is only touched in `encode`.
public class FXPostBase: PostEffect, @unchecked Sendable {
    public let name: String
    public let parameters: [SceneParameter]
    let fragment: String
    var pso: MTLRenderPipelineState?
    var tracker = FXMusicTracker()

    struct U: BitwiseCopyable { var a: SIMD4<Float> = .zero; var b: SIMD4<Float> = .zero }

    /// Degradation ladder may skip it (`PostEffect` requirement; overridable per effect).
    public var skippableUnderLoad: Bool { true }

    init(name: String, fragment: String, parameters: [SceneParameter]) {
        self.name = name
        self.fragment = fragment
        self.parameters = parameters
    }

    public func prepare(_ context: ScenePrepareContext) throws {
        let lib = try FXShaders.library(context, "FXGlitchPack.metal")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: fragment, pixelFormat: context.pixelFormat)
        try prepareExtra(context)
    }
    func prepareExtra(_ context: ScenePrepareContext) throws {}

    /// Per-frame CPU uniforms (render thread, no allocation).
    func uniforms(_ c: FrameContext, _ m: FXMusic) -> U { U() }

    public func encode(into commandBuffer: MTLCommandBuffer, source: MTLTexture, destination: MTLTexture, context: FrameContext) {
        let m = tracker.update(context)
        var u = uniforms(context, m)
        guard let pso, let enc = context.beginFullscreenPass(commandBuffer, target: destination, label: name) else { return }
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(source, index: BindPoint.sourceTexture)
        bindExtra(enc)
        enc.setFXMusic(m)
        enc.setFragmentBytes(&u, length: MemoryLayout<U>.stride, index: 3)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        afterPass(commandBuffer, destination: destination, context: context)
    }
    func bindExtra(_ enc: MTLRenderCommandEncoder) {}
    func afterPass(_ cb: MTLCommandBuffer, destination: MTLTexture, context: FrameContext) {}

    /// Flash budget for onset-driven events (CLAUDE.md §1b): a kick / snare event that moves or inverts full-
    /// contrast content makes ~1–2 luminance transitions per pixel. Events are accepted at most once per
    /// max(¾ beat, `minEventSeconds`): with a kick on every beat, the kick effects (Kaleido Mirror snap, Invert on
    /// Kick) fire on every 2nd kick at any tempo above ~133 BPM, i.e. across the whole 150–260 BPM range (user
    /// decision 2026-11-25), and a detector firing every frame can't drive any effect faster than that. One gated
    /// effect stays at ≤ ~2.2 events/s; kick AND snare effects together (≈ 2.2 + 2.2 events/s) can still exceed
    /// 3 flashes/s on pixels both move — that case is left to the limiter (it dims; content isn't guaranteed safe).
    static let minEventSeconds = 0.45

    /// Rate-limited event counter (render thread, plain values). Returns true when a new event was accepted.
    /// Fails closed: a clock going backwards (Link re-join) re-bases the gate without accepting, and after a gap
    /// in calls (effect disabled / skipped by the degradation ladder) the counter is re-synced, so a change that
    /// happened while the effect was off never fires as a phantom event on re-enable.
    struct EventGate {
        var seen: UInt32 = 0
        var initialized = false
        private(set) var accepted: UInt32 = 0
        private(set) var beat = -1000.0
        private var lastFrame: UInt64 = 0
        /// Beats since the last accepted event (≥ 0, capped at 64).
        func age(_ now: Double) -> Double { min(max(now - beat, 0), 64) }
        @discardableResult
        mutating func update(count: UInt32, now: Double, bpm: Double, frame: UInt64, minBeats: Double = 0.75,
                            minSeconds: Double = FXPostBase.minEventSeconds) -> Bool {
            let contiguous = initialized && (frame == lastFrame &+ 1 || frame == lastFrame)
            lastFrame = frame
            if !contiguous { seen = count; initialized = true; return false }
            guard count != seen else { return false }
            seen = count
            if !now.isFinite { return false }
            if now < beat { beat = now; return false }          // clock went backwards: re-base, don't fire
            let b = bpm.isFinite ? min(max(bpm, 30), 400) : 120
            let minB = max(minBeats, minSeconds * b / 60)
            if now - beat >= minB { accepted &+= 1; beat = now; return true }
            return false
        }
    }

    /// Beat-quantised re-seed: advances on a beat crossing once at least max(1 beat, `minEventSeconds`) has
    /// passed since the last re-seed, so layout changes always land on the beat. Fails closed when the beat
    /// goes backwards (re-bases without re-seeding). Render thread, plain values.
    struct BeatSeed {
        private(set) var seed: UInt32 = 0
        private var lastIdx: Double = .nan
        @discardableResult
        mutating func update(beat: Double, bpm: Double) -> Bool {
            guard beat.isFinite else { return false }
            let idx = beat.rounded(.down)
            if lastIdx.isNaN || idx < lastIdx { lastIdx = idx; return false }
            let b = bpm.isFinite ? min(max(bpm, 30), 400) : 120
            let minBeats = max(1, (FXPostBase.minEventSeconds * b / 60).rounded(.up))
            if idx - lastIdx >= minBeats { seed &+= 1; lastIdx = idx; return true }
            return false
        }
    }

    @inline(__always) static func barTurn(_ c: FrameContext, speed: Double, bars: Double) -> Float {
        let q = max(c.clock.quantum, 1)
        return Float(2 * Double.pi * fxMod(c.clock.beat * speed / (q * bars), 1))
    }
}

/// Chroma Split — richer RGB split: direction (horizontal → radial) turning per 8 bars, magnitude
/// pushed by the kick, per-slice jitter right after snares. q≥1 smears 3 taps per channel.
public final class ChromaSplitEffect: FXPostBase, @unchecked Sendable {
    public init() {
        super.init(name: "Chroma Split", fragment: "fx_chroma_fragment", parameters: [
            SceneParameter("amount", default: 0.4, range: 0...0.03),
            SceneParameter("radial", default: 0.5),
            SceneParameter("kickResponse", default: 0.7),
            SceneParameter("snareJitter", default: 0.5),
        ])
    }
    private var snare = EventGate()

    override func uniforms(_ c: FrameContext, _ m: FXMusic) -> U {
        // Slice jitter: new layout per ACCEPTED snare (EventGate), decaying over ~¼ beat.
        snare.update(count: tracker.snareSnaps, now: c.clock.beat, bpm: c.clock.bpm, frame: c.frameIndex)
        let jitter = snare.accepted > 0 ? Float(exp(-4 * snare.age(c.clock.beat) / 0.25)) * m.env.y : 0
        return U(a: SIMD4(0.35 * sin(Self.barTurn(c, speed: 1, bars: 8)), Float(snare.accepted % 4096), jitter, 0))
    }
}

/// Slice Shift — slice displacement + block shift + channel swap. Glitch level = calm baseline, jumps
/// on each snare (decays over ~0.5 beat), grows with fills, optional hat ticks. New random layout per
/// snare (slices) and per beat (blocks).
public final class SliceShiftEffect: FXPostBase, @unchecked Sendable {
    public init() {
        super.init(name: "Slice Shift", fragment: "fx_slice_fragment", parameters: [
            SceneParameter("amount", default: 0.6),
            SceneParameter("slices", default: 0.4, range: 8...64, curve: .stepped(8)),
            SceneParameter("blockAmount", default: 0.5),
            SceneParameter("blockSize", default: 0.4, range: 16...128, curve: .stepped(8)),
            SceneParameter("calm", default: 0.1, range: 0...0.3),
            SceneParameter("hatTrigger", default: 0.3),
        ])
    }
    /// Snare re-layouts at most every 0.9 s (every 2nd snare on a 2 & 4 pattern above ~133 BPM). A layout shifts
    /// full-contrast slices out and back (2 transitions per pixel); Kaleido Mirror downstream replicates them into
    /// every segment. At the 0.45 s kick-effect rate the onset mix (Kaleido + Sacred + full pack, 260 BPM) sat at
    /// 0.24–0.25 of the pixels over budget and was dimmed; at 0.9 s it is ~0.21 and K + pack drops 0.24 → 0.07.
    static let minLayoutSeconds = 0.9
    private var snare = EventGate()
    private var blocks = BeatSeed()

    override func uniforms(_ c: FrameContext, _ m: FXMusic) -> U {
        // Snare re-layouts are rate-limited (EventGate: ≥ max(¾ beat, minLayoutSeconds)) and block re-seeds land on beat
        // crossings ≥ max(1 beat, 0.45 s) apart (BeatSeed): a snare roll or a detector firing every frame can't
        // re-randomise full-contrast slices every frame.
        let beat = c.clock.beat
        snare.update(count: tracker.snareSnaps, now: beat, bpm: c.clock.bpm, frame: c.frameIndex, minSeconds: Self.minLayoutSeconds)
        blocks.update(beat: beat, bpm: c.clock.bpm)
        let snareHit = snare.accepted > 0 ? Float(exp(-5 * snare.age(beat))) : 0   // 1 right after a snare, ~0 after 0.5 beat
        let level = max(c.p(4), max(snareHit * min(1, m.env.y + 0.6), m.env2.y * 0.8) + c.p(5) * m.env.z * 0.25)
        let g = min(max(level * c.p(0), 0), 1)
        let layout = Float(snare.accepted % 4096)
        return U(a: SIMD4(g, layout * 7 + 1, Float((blocks.seed &* 13) % 4096) + layout, 0))
    }
}

/// VHS — scanlines, tracking wobble, chroma bleed, grain, and a tape-roll band that sweeps down the
/// frame after each snare.
public final class VHSEffect: FXPostBase, @unchecked Sendable {
    public init() {
        super.init(name: "VHS", fragment: "fx_vhs_fragment", parameters: [
            SceneParameter("scanlines", default: 0.4, range: 0...0.6),
            SceneParameter("wobble", default: 0.4),
            SceneParameter("noise", default: 0.35),
            SceneParameter("bleed", default: 0.5),
            SceneParameter("tapeRoll", default: 0.5),
        ])
    }
    private var snare = EventGate()

    override func uniforms(_ c: FrameContext, _ m: FXMusic) -> U {
        let t = Float(2 * Double.pi * fxMod(c.time * 0.7, 1))
        // Tape roll per ACCEPTED snare (EventGate), with one row-jitter layout per roll (not per frame).
        snare.update(count: tracker.snareSnaps, now: c.clock.beat, bpm: c.clock.bpm, frame: c.frameIndex)
        let age = snare.accepted > 0 ? Float(snare.age(c.clock.beat)) : 64
        let rollPos = min(age / 0.75, 1.2)                 // sweeps top → bottom in 3/4 beat
        let strength = c.p(4) * (age < 0.9 ? 1 - age / 0.9 : 0)
        return U(a: SIMD4(t, rollPos, strength, Float(snare.accepted % 4096)))
    }
}

/// Kaleido Mirror — polar mirror of the composite. One turn per 16 bars × speed, half-segment snap
/// on each kick.
public final class KaleidoMirrorEffect: FXPostBase, @unchecked Sendable {
    public init() {
        super.init(name: "Kaleido Mirror", fragment: "fx_mirror_fragment", parameters: [
            SceneParameter("segments", default: 0.4, range: 2...12, curve: .stepped(11)),
            SceneParameter("rotateSpeed", default: 0.5, range: 0.25...4, curve: .exponential),
            SceneParameter("mix", default: 1),
            SceneParameter("zoom", default: 0.5, range: 0.5...2, curve: .exponential),
        ])
    }
    private var kick = EventGate()

    override func uniforms(_ c: FrameContext, _ m: FXMusic) -> U {
        // The kick snap moves the whole (full-contrast) mirrored image: ≤ 1 accepted snap per max(¾ beat,
        // 0.45 s) (EventGate) — every 2nd kick above ~133 BPM (user decision 2026-11-25).
        kick.update(count: tracker.kickSnaps, now: c.clock.beat, bpm: c.clock.bpm, frame: c.frameIndex)
        let segs = Double(max(c.p(0), 2))
        let ease = 1 - pow(1 - min(max(kick.age(c.clock.beat) / 0.12, 0), 1), 3)
        let snaps = max(Double(kick.accepted % 55_440) - 1 + ease, 0)
        let snap = fxMod(snaps * Double.pi / segs, 2 * Double.pi)
        let rot = Double(Self.barTurn(c, speed: Double(c.p(1)), bars: 16))
        return U(a: SIMD4(Float(fxMod(rot + snap, 2 * Double.pi)), 0, 0, 0))
    }
}

/// Invert on Kick — inverts a limited-area region (≤ 20 % of the frame by construction, default 12 %)
/// whose shape/position changes on each kick (and double kick / roll hit, ≥ 0.11 s apart); decays over `decay`
/// beats. Not a full-field flash.
public final class InvertOnKickEffect: FXPostBase, @unchecked Sendable {
    public init() {
        super.init(name: "Invert on Kick", fragment: "fx_invert_fragment", parameters: [
            SceneParameter("amount", default: 1),
            SceneParameter("size", default: 0.6, range: 0.04...0.2),
            SceneParameter("mode", default: 0, range: 0...4, curve: .stepped(5)),
            SceneParameter("decay", default: 0.4, range: 0.1...1),
        ])
    }
    private var kick = EventGate()
    private var lastK: UInt32 = 0
    private var prev = SIMD2<Float>(0, 0)
    private var hasPrev = false

    override func uniforms(_ c: FrameContext, _ m: FXMusic) -> U {
        // Every kick and double kick (user decision 2026-11-29, replacing the 2026-11-25 "≤ 1 per max(¾ beat, 0.45 s)"):
        // kick-like hits (incl. rolls), 0.11 s / 0.2-beat spacing, each region placed away from the previous one.
        // Guarded by the real-limiter worst-case test (InvertOnKickLimiterTests: never dimmed).
        kick.update(count: tracker.kickHitSnaps, now: c.clock.beat, bpm: c.clock.bpm, frame: c.frameIndex,
                    minBeats: 0.2, minSeconds: FaceOnKickEffect.debounceSeconds)
        guard kick.accepted > 0 else { return U() }
        let env = Float(exp(-4 * kick.age(c.clock.beat) / Double(max(c.p(3), 0.05))))
        let mode = fxIndex(c.p(2), 0, 4)
        let k = kick.accepted
        func h(_ salt: UInt32) -> Float {
            var x = k &* 0x9E37_79B9 &+ salt &* 0x85EB_CA6B
            x ^= x >> 16; x &*= 0x7feb_352d; x ^= x >> 15; x &*= 0x846c_a68b; x ^= x >> 16
            return Float(x & 0xffffff) / 16_777_216
        }
        let shape = mode == 0 ? Float(fxIndex(h(1) * 4, 0, 3, round: false)) : Float(mode - 1)
        let aspect = Float(c.renderSize.x) / Float(max(c.renderSize.y, 1))
        // Centre: farthest of 3 candidates from the previous region (a pixel isn't flipped on consecutive kicks).
        if k != lastK {
            lastK = k
            var best = SIMD2<Float>(0, 0), bestD: Float = -1
            for (sx, sy) in [(UInt32(2), UInt32(3)), (7, 8), (9, 10)] {
                let p = SIMD2((h(sx) - 0.5) * aspect, h(sy) - 0.5)
                let d = hasPrev ? simd_length_squared(p - prev) : 0
                if d > bestD { bestD = d; best = p }
            }
            prev = best; hasPrev = true
        }
        let cx = prev.x, cy = prev.y
        return U(a: SIMD4(env, shape, cx, cy), b: SIMD4(h(4) * Float.pi, 0, 0, 0))
    }
}

/// Feedback Zoom — the previous output zoomed/rotated/hue-shifted, combined with max() (lighten), so
/// trails stay bounded by the source brightness. Owns one history texture (allocated in prepare at the
/// max render size, same layout as the engine's textures). History is ignored for a frame whenever the
/// effect was skipped (degradation ladder / disabled) or the render rect changed, so stale frames never
/// pop back in. Not skippable-safe for state, but cheap: skippable under load.
public final class FeedbackZoomEffect: FXPostBase, @unchecked Sendable {
    private var history: MTLTexture?
    private var lastFrame: UInt64 = .max
    private var lastSize = SIMD2<Int>(0, 0)

    public init() {
        super.init(name: "Feedback Zoom", fragment: "fx_feedback_fragment", parameters: [
            SceneParameter("feedback", default: 0.6, range: 0...0.92),
            SceneParameter("zoom", default: 0.6, range: 0.98...1.05),
            SceneParameter("rotate", default: 0.5, range: -0.02...0.02),
            SceneParameter("hueShift", default: 0.3, range: 0...0.3),
            SceneParameter("kickZoom", default: 0.5),
        ])
    }
    override func prepareExtra(_ context: ScenePrepareContext) throws {
        history = try FXShaders.texture(context, label: "feedback history")
    }
    override func uniforms(_ c: FrameContext, _ m: FXMusic) -> U {
        let valid = lastFrame != .max && c.frameIndex == lastFrame &+ 1 && c.renderSize == lastSize
        let step = Float(min(max(c.dt * 60, 0), 4))       // frame-rate independent (60 Hz reference)
        let gain = valid ? pow(c.p(0), step) : 0
        let zoom = pow(c.p(1) * (1 + 0.02 * c.p(4) * m.env.x), step)
        let rot = c.p(2) * step
        let hue = c.p(3) * step
        return U(a: SIMD4(gain, max(zoom, 0.5), rot, hue))
    }
    override func bindExtra(_ enc: MTLRenderCommandEncoder) {
        if let history { enc.setFragmentTexture(history, index: 1) }
    }
    override func afterPass(_ cb: MTLCommandBuffer, destination: MTLTexture, context: FrameContext) {
        lastFrame = context.frameIndex
        lastSize = context.renderSize
        guard let history, let blit = cb.makeBlitCommandEncoder() else { return }
        let w = min(context.renderSize.x, destination.width, history.width)
        let h = min(context.renderSize.y, destination.height, history.height)
        blit.copy(from: destination, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: history, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
    }
}

/// Code Rain (user request 2026-11-28) — falling columns of procedural glyphs, tempo-synced (cells per beat), heads
/// brighten on kicks. Composed as a WCAG layer cap over the statically dimmed source (see FXGlitchPack.metal).
/// Render-thread state: none beyond the tracker (time comes from the clock).
public final class CodeRainEffect: FXPostBase, @unchecked Sendable {
    /// `dim` is slewed (τ 0.4 s) and fades in from 0 after a gap (enable, governor return), so neither a knob move
    /// nor switching the effect on steps the whole frame's luminance. Never skipped under load (~0.2 ms).
    private var dimNow: Float = 0
    override public var skippableUnderLoad: Bool { false }

    public init() {
        super.init(name: "Code Rain", fragment: "fx_rain_fragment", parameters: [
            SceneParameter("amount", default: 1),
            SceneParameter("density", default: 0.6, range: 0.1...1),
            SceneParameter("speed", default: 0.5, range: 1...8, curve: .exponential),   // cells per beat
            SceneParameter("size", default: 0.4, range: 10...36),                        // cell px at 1080p
            SceneParameter("dim", default: 0.5, range: 0...0.85),                        // darkens what's behind
            SceneParameter("hue", default: 0),                                           // 0 = green
            // Beat pump (user request 2026-11-28 "follow the BPM more"): 0 = smooth fall, 1 = each beat surges then
            // settles (fast-out ease of the beat fraction); continuous and monotonic, so no jumps.
            SceneParameter("pulse", default: 0.8),
            SceneParameter("glow", default: 0.7),   // letters glow on every beat / kick (halo + brightening)
            // Reversed-column glitch (user request 2026-11-30; replaced the 2026-11-29 colour inversion): random
            // columns fall upward for 3–10 kicks, then back. 0 = off; 1 = most columns get a turn (≈ 12 % at a time).
            SceneParameter("reverse", default: 0.6),
        ])
    }

    override func uniforms(_ c: FrameContext, _ m: FXMusic) -> U {
        let beat = c.clock.beat.isFinite ? c.clock.beat : 0
        let speed = Double(c.p(2))
        let resScale = Float(c.renderSize.y) / 1080
        let cellPx = max(c.p(3) * resScale, 4)
        let rows = Float(c.renderSize.y) / cellPx
        // Rain time in cells: whole beats + an eased beat fraction (pump), wrapped at 4096 (one reshuffle of the
        // columns every 4096 cells, minutes apart).
        let pulse = Double(min(max(c.p(6), 0), 1))
        let whole = beat.rounded(.down), frac = beat - whole
        let pumped = whole + (1 - pulse) * frac + pulse * (1 - pow(1 - frac, 3))
        let t = Float(fxMod(pumped * speed, 4096))
        let beatFlash = Float(pow(1 - frac, 4))   // 1 on the beat, gone by mid-beat
        let glyphClock = Float(fxMod(beat, 4096))
        if c.previousFrameSkipped { dimNow = 0 }
        let target = min(max(c.p(4), 0), 0.85)
        let k = Float(1 - exp(-max(c.dt, 0) / 0.4))
        dimNow += (target - dimNow) * (k.isFinite ? k : 1)
        // Kick counter for the reversed-column glitch (every kick, close kicks included). Wraps at 2^20 kicks.
        let kicks = Float(tracker.kickHitSnaps % (1 << 20))
        return U(a: SIMD4(t, m.env.x, cellPx, glyphClock), b: SIMD4(rows, dimNow, beatFlash, kicks))
    }
}
