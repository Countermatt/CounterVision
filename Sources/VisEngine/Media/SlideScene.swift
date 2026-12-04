import Foundation
import Metal
import Synchronization

/// When slides cut (M2, M6).
public enum SlideCutMode: Int, Sendable, CaseIterable {
    case quarterBeat = 0, halfBeat, beat, twoBeats, fourBeats, bar, phrase

    /// Period in beats (`quantum` = beats per bar; a phrase is 8 bars).
    public func periodBeats(quantum: Double) -> Double {
        switch self {
        case .quarterBeat: 0.25
        case .halfBeat: 0.5
        case .beat: 1
        case .twoBeats: 2
        case .fourBeats: 4
        case .bar: max(quantum, 1)
        case .phrase: 8 * max(quantum, 1)
        }
    }
}

/// Counters for one SlideScene (any thread).
public struct SlideStats: Sendable, Equatable {
    public var cuts: UInt64 = 0
    /// Cuts that did not show the planned frame on the cut frame: the prepared stream for a random start
    /// wasn't ready (the shot fell back to the clip start), or the frame shown on the cut was a held /
    /// late frame instead of the one due. 0 in normal operation (heads are cached, streams prepared a shot
    /// ahead); non-zero means the decoder can't keep up (or the GPU upload hangs).
    public var cutMisses: UInt64 = 0
    /// Frames where the frame due for the shot time was not decoded yet (the last frame was held).
    public var starvedFrames: UInt64 = 0
    /// Shots that needed the streaming decoder (longer than their cached head).
    public var streamedShots: UInt64 = 0
    /// Random-start shots whose prepared stream wasn't ready at the cut (played from the cached head instead).
    public var randomStartFallbacks: UInt64 = 0
    public var framesDrawn: UInt64 = 0
}

/// A deck + its order state, built off the render thread by `setDeck` (storage preallocated).
final class DeckBinding: @unchecked Sendable {
    let deck: MediaDeck?
    var order: SlideOrder
    init(deck: MediaDeck?, seed: UInt64) {
        self.deck = deck
        order = SlideOrder(count: deck?.count ?? 0, seed: seed)
    }
}

/// Beat-synced video / image slides as a scene (FEATURES.md §5.4 (media engine)), so it composes as a layer with the
/// generative scenes (blend modes, masks, post-FX, `inputLayer` for the Glitch scene).
///
/// Parameters (normalised 0–1 at the control layer; stepped):
/// 0 `cut` (¼ beat, ½ beat, beat, 2 beats, 4 beats, bar, phrase), 1 `order` (sequence, random,
/// random no-repeat, ping-pong), 2 `randomStart`, 3 `bpmSync` (loop length locked to whole beats),
/// 4 `reverse` (plays the cached head backwards), 5 `fill` (0 = fit/letterbox, 1 = fill/crop).
///
/// Cuts: one per frame at most, from `FrameContext` beat crossings — a ClockArbiter forward skip of
/// several beats is one cut. Slide cuts may follow every beat (user-approved); the engine's flash
/// limiter still caps full-field flashes.
public final class SlideScene: VisualScene, @unchecked Sendable {
    public enum Param: Int { case cut = 0, order, randomStart, bpmSync, reverse, fill }

    public let media: MediaEngine
    public let name: String
    public let parameters: [SceneParameter] = [
        SceneParameter("cut", default: 2.0 / 6, range: 0...6, curve: .stepped(7)),
        SceneParameter("order", default: 2.0 / 3, range: 0...3, curve: .stepped(4)),
        SceneParameter("randomStart", default: 1, range: 0...1, curve: .stepped(2)),
        SceneParameter("bpmSync", default: 0, range: 0...1, curve: .stepped(2)),
        SceneParameter("reverse", default: 0, range: 0...1, curve: .stepped(2)),
        SceneParameter("fill", default: 1, range: 0...1, curve: .stepped(2)),
    ]

    private let seed: UInt64
    private let inbox = Mailbox<DeckBinding>()
    private var pso: MTLRenderPipelineState?
    private var slots: [StreamSlot] = []      // set once in prepare; 2 slots = preload ring

    // Stats (written by the render thread, read anywhere)
    private let cCuts = Atomic<UInt64>(0), cMisses = Atomic<UInt64>(0), cStarved = Atomic<UInt64>(0)
    private let cStreamed = Atomic<UInt64>(0), cFallbacks = Atomic<UInt64>(0), cDrawn = Atomic<UInt64>(0)

    // Render-thread state
    private var binding: DeckBinding?
    /// Retire-queue backlog (preallocated; never grows on the render thread: a deck switch waits in the
    /// inbox while it is full).
    private var pendingRetire: [AnyObject] = []
    private static let retireCapacity = 16
    private let prepareLock = Mutex<Void>(())
    private var prevBeat: Double?
    private var needCut = true
    private var rng: SplitMix64
    private var shot = Shot()
    private var planned: Planned?
    private var lastEncodedFrame: UInt64 = .max
    private var cutMissed = false

    private struct Shot {
        var clip = -1
        var start = 0.0
        var speed = 1.0
        var reverse = false
        var startTime = 0.0
        var streamFromStart = false
        var slot = -1
        var headHint = 0
        var lastStream = false
        var lastSlice = -1
    }
    private struct Planned {
        var clip: Int
        var start: Double
        var streamFromStart: Bool
        var slot: Int
    }

    public init(media: MediaEngine, deck: MediaDeck? = nil, name: String = "Slides", seed: UInt64 = 0x5EED_511D) {
        self.media = media
        self.name = name
        self.seed = seed
        rng = SplitMix64(seed: seed ^ 0xA5A5)
        pendingRetire.reserveCapacity(Self.retireCapacity)
        if let deck { setDeck(deck) }
    }

    deinit { for s in slots { media.removeSlot(s) } }

    /// Switch decks (any thread; takes effect with an immediate cut on the next frame). nil = empty layer.
    public func setDeck(_ deck: MediaDeck?) {
        _ = inbox.post(DeckBinding(deck: deck, seed: seed &+ UInt64(deck?.id ?? 0)))
    }

    public var stats: SlideStats {
        SlideStats(cuts: cCuts.load(ordering: .relaxed), cutMisses: cMisses.load(ordering: .relaxed),
                   starvedFrames: cStarved.load(ordering: .relaxed), streamedShots: cStreamed.load(ordering: .relaxed),
                   randomStartFallbacks: cFallbacks.load(ordering: .relaxed), framesDrawn: cDrawn.load(ordering: .relaxed))
    }

    public func prepare(_ context: ScenePrepareContext) throws {
        let lib = try context.shaders.library(resource: "Media.metal")
        // Idempotent and serialised: a second prepare (or two concurrent ones) never replaces the PSO or
        // the stream rings a render thread may already be using.
        try prepareLock.withLock { _ in
            if pso == nil {
                pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "vis_slide_fragment", pixelFormat: context.pixelFormat)
            }
            if slots.isEmpty { slots = [try media.makeSlot(), try media.makeSlot()] }
        }
    }

    // MARK: Render thread

    public func encode(into commandBuffer: MTLCommandBuffer, target: MTLTexture, context ctx: FrameContext) {
        // Encoded again in the same engine frame (self-crossfade, same scene on two layers): draw the same
        // shot again; never a second cut / deck switch / stream request within one frame.
        let repeatFrame = ctx.frameIndex == lastEncodedFrame
        lastEncodedFrame = ctx.frameIndex
        flushRetire()
        if !repeatFrame, pendingRetire.count < Self.retireCapacity, let b = inbox.take() {
            if let old = binding { retire(old) }
            binding = b
            for s in slots { s.stop() }
            shot = Shot()
            planned = nil
            needCut = true
        }
        defer { for s in slots { s.endFrame(frame: ctx.frameIndex, completedFrames: ctx.completedFrames) } }
        guard let pso, let deck = binding?.deck, deck.count > 0, slots.count == 2 else {
            ctx.beginFullscreenPass(commandBuffer, target: target, clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0))?.endEncoding()
            return
        }
        let p = ctx.parameters
        let cutMode = SlideCutMode(rawValue: Self.index(p[Param.cut.rawValue], 0, 6)) ?? .beat
        let orderMode = SlideOrderMode(rawValue: Self.index(p[Param.order.rawValue], 0, 3)) ?? .randomNoRepeat
        let randomStart = p[Param.randomStart.rawValue] > 0.5
        let bpmSync = p[Param.bpmSync.rawValue] > 0.5
        let reverse = p[Param.reverse.rawValue] > 0.5
        let fill = p[Param.fill.rawValue] > 0.5

        // Cut detection: at most one cut per frame, whatever the beat jump.
        let beat = ctx.clock.beat
        let period = cutMode.periodBeats(quantum: ctx.clock.quantum)
        var cut = needCut && !repeatFrame
        if !cut, !repeatFrame, let prev = prevBeat {
            cut = period == 1 ? ctx.beatEvent : (beat / period).rounded(.down) > (prev / period).rounded(.down)
        }
        if !repeatFrame { prevBeat = beat }
        let bpm = ctx.clock.bpm > 0 ? ctx.clock.bpm : 120
        if cut {
            needCut = false
            cutMissed = performCut(deck: deck, time: ctx.time, periodSeconds: period * 60 / bpm, bpm: bpm, orderMode: orderMode,
                                   randomStart: randomStart, bpmSync: bpmSync, reverse: reverse)
        }
        guard shot.clip >= 0, shot.clip < deck.count else { return }
        let slide = deck.slides[shot.clip]

        // Pick the frame for the shot time.
        let elapsed = max(0, ctx.time - shot.startTime)
        var useStream = false
        var slice = 0
        var due = true                            // the frame shown is the one due for the shot time
        if !slide.isVideo {
            slice = 0
        } else if shot.reverse {
            let cached = max(min(slide.headEnd, slide.duration), 1 / slide.fps)
            let t = cached - (elapsed * shot.speed).truncatingRemainder(dividingBy: cached) - 1e-6
            slice = slide.headIndex(at: t, hint: 0)
        } else {
            let t = shot.start + elapsed * shot.speed
            if slide.fullyCached {
                let tt = t.truncatingRemainder(dividingBy: max(slide.duration, 1e-3))
                if tt < (slide.headPTS.first ?? 0) + 1e-9 { shot.headHint = 0 }
                slice = slide.headIndex(at: tt, hint: shot.headHint)
                shot.headHint = slice
            } else if !shot.streamFromStart && t < slide.headEnd {
                slice = slide.headIndex(at: t, hint: shot.headHint)
                shot.headHint = slice
            } else if shot.slot >= 0, let f = slots[shot.slot].pick(at: t) {
                useStream = true
                slice = f.slice
                if t - f.pts > 1.5 / slide.fps {
                    due = false
                    if !repeatFrame { cStarved.add(1, ordering: .relaxed) }
                }
            } else {
                // Not decoded yet: hold the last frame (never a black frame).
                due = false
                if !repeatFrame { cStarved.add(1, ordering: .relaxed) }
                if shot.lastSlice >= 0 {
                    useStream = shot.lastStream
                    slice = shot.lastSlice
                } else {
                    slice = slide.headPTS.count - 1
                }
                if useStream, shot.slot < 0 { useStream = false; slice = slide.headPTS.count - 1 }
            }
        }
        if cut, cutMissed || !due || slice < 0 { cMisses.add(1, ordering: .relaxed) }
        shot.lastStream = useStream
        shot.lastSlice = slice

        // Draw.
        guard let enc = ctx.beginFullscreenPass(commandBuffer, target: target, label: name) else { return }
        var u = SlideUniforms()
        let clipAspect = Float(slide.size.x) / Float(max(slide.size.y, 1))
        let rectAspect = Float(ctx.renderSize.x) / Float(max(ctx.renderSize.y, 1))
        var scale = SIMD2<Float>(1, 1)
        if fill {
            if clipAspect > rectAspect { scale.x = rectAspect / clipAspect } else { scale.y = clipAspect / rectAspect }
        } else {
            if clipAspect > rectAspect { scale.y = clipAspect / rectAspect } else { scale.x = rectAspect / clipAspect }
        }
        u.map = SIMD4(scale.x, scale.y, (1 - scale.x) / 2, (1 - scale.y) / 2)
        let a: MTLTexture, b: MTLTexture
        if useStream {
            let s = slots[shot.slot]
            a = s.y
            b = s.c
            u.texScale = SIMD4(Float(slide.size.x) / Float(s.texSize.x), Float(slide.size.y) / Float(s.texSize.y),
                               Float(s.texSize.x), Float(s.texSize.y))
        } else {
            a = slide.headY
            b = slide.headC ?? slide.headY
            u.texScale = SIMD4(1, 1, Float(slide.headY.width), Float(slide.headY.height))
        }
        u.info = SIMD4(slide.isVideo ? 0 : 1, Float(max(slice, 0)), Float(slide.matrix), 0)
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(a, index: 1)
        enc.setFragmentTexture(b, index: 2)
        enc.setFragmentBytes(&u, length: MemoryLayout<SlideUniforms>.stride, index: BindPoint.firstFreeBuffer)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cDrawn.add(1, ordering: .relaxed)
    }

    /// Returns true if a prepared random-start stream wasn't ready (a miss; an unprepared first plan isn't).
    private func performCut(deck: MediaDeck, time: Double, periodSeconds: Double, bpm: Double, orderMode: SlideOrderMode,
                            randomStart: Bool, bpmSync: Bool, reverse: Bool) -> Bool {
        var missed = false
        guard let b = binding else { return false }
        cCuts.add(1, ordering: .relaxed)
        let next = planned ?? plan(clip: b.order.next(orderMode), deck: deck, periodSeconds: periodSeconds, bpm: bpm,
                                    random: randomStart, bpmSync: bpmSync, reverse: reverse)
        planned = nil
        let slide = deck.slides[next.clip]
        var s = Shot()
        s.clip = next.clip
        s.start = next.start
        s.speed = bpmSync ? Self.bpmSpeed(slide, bpm: bpm) : 1
        s.reverse = reverse && slide.isVideo
        s.startTime = time
        if next.streamFromStart {
            if next.slot >= 0, !slots[next.slot].isDead, let first = slots[next.slot].firstBufferedPTS(), first <= next.start + 2 / slide.fps {
                s.streamFromStart = true
                s.slot = next.slot
            } else {
                cFallbacks.add(1, ordering: .relaxed)
                missed = next.slot >= 0
                s.start = 0
            }
        }
        if !s.streamFromStart && !s.reverse && Self.needsTail(slide, start: s.start, span: periodSeconds * s.speed) {
            let tailMs = StreamRequest.milliseconds(slide.headEnd)
            if next.slot >= 0, !slots[next.slot].isDead, slots[next.slot].current.clip == UInt32(next.clip),
               slots[next.slot].current.startMs == tailMs {
                s.slot = next.slot                                    // prepared one shot ahead
            } else if case let free = next.slot >= 0 ? next.slot : (shot.slot == 0 ? 1 : 0), !slots[free].isDead {
                slots[free].request(deck: deck.id, clip: next.clip, start: slide.headEnd,     // late: the head covers the wait
                                    span: Self.streamSpan(slide, from: slide.headEnd, shotStart: s.start, shotSeconds: periodSeconds * s.speed))
                s.slot = free
            }
        }
        if s.slot >= 0 { cStreamed.add(1, ordering: .relaxed) }
        shot = s

        // Plan the following shot and prepare its stream now (preload ring).
        var pl = plan(clip: b.order.next(orderMode), deck: deck, periodSeconds: periodSeconds, bpm: bpm,
                      random: randomStart, bpmSync: bpmSync, reverse: reverse)
        let free = shot.slot == 0 ? 1 : 0
        let freeUsable = !slots[free].isDead      // a hung decoder: plan no stream (the head plays, then holds)
        let ns = deck.slides[pl.clip]
        let nSpeed = bpmSync ? Self.bpmSpeed(ns, bpm: bpm) : 1
        if pl.streamFromStart, freeUsable {
            slots[free].request(deck: deck.id, clip: pl.clip, start: pl.start,
                                span: Self.streamSpan(ns, from: pl.start, shotStart: pl.start, shotSeconds: periodSeconds * nSpeed))
            pl.slot = free
        } else if freeUsable, !pl.streamFromStart, !(reverse && ns.isVideo), Self.needsTail(ns, start: pl.start, span: periodSeconds * nSpeed) {
            slots[free].request(deck: deck.id, clip: pl.clip, start: ns.headEnd,
                                span: Self.streamSpan(ns, from: ns.headEnd, shotStart: pl.start, shotSeconds: periodSeconds * nSpeed))
            pl.slot = free
        }
        planned = pl
        for i in 0..<slots.count where i != shot.slot && i != pl.slot { slots[i].stop() }
        return missed
    }

    private func plan(clip: Int, deck: MediaDeck, periodSeconds: Double, bpm: Double, random: Bool, bpmSync: Bool,
                      reverse: Bool) -> Planned {
        let c = min(max(clip, 0), deck.count - 1)
        let slide = deck.slides[c]
        guard random, slide.isVideo, !reverse else { return Planned(clip: c, start: 0, streamFromStart: false, slot: -1) }
        let span = periodSeconds * (bpmSync ? Self.bpmSpeed(slide, bpm: bpm) : 1)
        if slide.fullyCached {
            return Planned(clip: c, start: rng.unit() * slide.duration, streamFromStart: false, slot: -1)
        }
        let headWindow = slide.headEnd - span * 1.15 - 2 / slide.fps   // same margin as needsTail
        if headWindow > 0 {
            return Planned(clip: c, start: rng.unit() * headWindow, streamFromStart: false, slot: -1)
        }
        let start = rng.unit() * max(0, slide.duration - span)
        return Planned(clip: c, start: start, streamFromStart: start > slide.headEnd * 0.5, slot: -1)
    }

    /// Clip seconds a stream starting at `from` must cover for a shot of `shotSeconds` (clip time) starting at
    /// `shotStart`, with the same 15 % + 2-frame margin as `needsTail`. The decoder reads exactly this window,
    /// so its reader is drained (poolable) when the shot ends; a longer shot (cut mode changed) continues.
    static func streamSpan(_ s: Slide, from: Double, shotStart: Double, shotSeconds: Double) -> Double {
        let end = shotStart + shotSeconds * 1.15 + 2 / max(s.fps, 1)
        let span = end - from
        return span.isFinite ? max(span, 2 / max(s.fps, 1)) : 0
    }

    static func needsTail(_ s: Slide, start: Double, span: Double) -> Bool {
        s.isVideo && !s.fullyCached && start + span * 1.15 + 1 / s.fps > s.headEnd
    }

    /// Speed so that the clip loop spans a whole number of beats.
    static func bpmSpeed(_ s: Slide, bpm: Double) -> Double {
        guard s.isVideo, s.duration > 0, bpm > 0 else { return 1 }
        let beatSec = 60 / bpm
        let n = max(1, (s.duration / beatSec).rounded())
        return min(max(s.duration / (n * beatSec), 0.5), 2)
    }

    @inline(__always) static func index(_ v: Float, _ lo: Int, _ hi: Int) -> Int {
        guard v.isFinite else { return lo }
        return Int(min(max(v.rounded(), Float(lo)), Float(hi)))
    }

    private func retire(_ obj: AnyObject) {
        if let back = media.retireQueue.retire(obj) { pendingRetire.append(back) }
    }
    private func flushRetire() {
        while let last = pendingRetire.last {
            guard media.retireQueue.retire(last) == nil else { return }
            pendingRetire.removeLast()
        }
    }
}

/// Mirrors `SlideUniforms` in Media.metal.
struct SlideUniforms: BitwiseCopyable {
    var map = SIMD4<Float>(1, 1, 0, 0)
    var info = SIMD4<Float>(0, 0, 0, 0)
    var texScale = SIMD4<Float>(1, 1, 1, 1)
}
