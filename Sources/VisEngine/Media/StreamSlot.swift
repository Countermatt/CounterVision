import Metal
import Synchronization

/// Packed stream request (one atomic word: no torn reads, no references crossing threads).
/// bits 0–19 generation, 20–31 deck id, 32–47 clip index, 48–63 start time in ms. clip 0xFFFF = stop.
struct StreamRequest: Equatable {
    var generation: UInt32   // 20 bits
    var deck: UInt32         // 12 bits
    var clip: UInt32         // 16 bits; 0xFFFF = stop
    var startMs: UInt32      // 16 bits

    static let stopClip: UInt32 = 0xFFFF

    /// Seconds → whole milliseconds in 0…65 000. Never traps: NaN / ±inf / negative → 0, large → 65 000.
    @inline(__always) static func milliseconds(_ seconds: Double) -> UInt32 {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return UInt32(min(seconds * 1000, 65_000).rounded(.down))
    }
    var isStop: Bool { clip == Self.stopClip }
    var start: Double { Double(startMs) / 1000 }

    var packed: UInt64 {
        UInt64(generation & 0xFFFFF) | UInt64(deck & 0xFFF) << 20 | UInt64(clip & 0xFFFF) << 32 | UInt64(startMs & 0xFFFF) << 48
    }
    init(generation: UInt32, deck: UInt32, clip: UInt32, startMs: UInt32) {
        self.generation = generation & 0xFFFFF
        self.deck = deck & 0xFFF
        self.clip = clip & 0xFFFF
        self.startMs = startMs & 0xFFFF
    }
    init(packed p: UInt64) {
        self.init(generation: UInt32(p & 0xFFFFF), deck: UInt32((p >> 20) & 0xFFF), clip: UInt32((p >> 32) & 0xFFFF),
                  startMs: UInt32((p >> 48) & 0xFFFF))
    }
}

/// A streaming decoder slot used for shots longer than their cut-head cache. The render thread posts a
/// request (one atomic word); the media decode thread opens a reader, decodes ahead into a ring of
/// GPU textures it owns and publishes frames (SPSC). Ring slices are reused only after the render thread
/// released them, and the render thread releases a slice only once every engine frame that may have
/// sampled it has COMPLETED on the GPU (`FrameContext.completedFrames`), so the decode-side blit never
/// overwrites a texture the GPU is still sampling — however many times per frame the scene is encoded
/// (self-crossfade, same scene on two layers) and however far the GPU lags.
final class StreamSlot: @unchecked Sendable {
    static let capacity = 12
    /// Engine frames tracked while waiting for GPU completion. When full, the two oldest holds are merged
    /// (min read index, later frame): release only gets later, never earlier.
    static let holdCapacity = 8

    let y: MTLTexture   // r8Unorm 2D array, maxRenderSize
    let c: MTLTexture   // rg8Unorm 2D array, maxRenderSize / 2
    let texSize: SIMD2<Int>

    /// Clip seconds wanted from the request's start, tagged with its generation: bits 0–19 generation,
    /// 20–51 milliseconds (0 = to the clip end). Written before `request` (release), read after it.
    private let spanWord = Atomic<UInt64>(0)
    private let request = Atomic<UInt64>(StreamRequest(generation: 0, deck: 0, clip: StreamRequest.stopClip, startMs: 0).packed)
    let written = Atomic<UInt64>(0)
    let released = Atomic<UInt64>(0)
    private let entryGen: UnsafeMutablePointer<Atomic<UInt32>>
    private let entryPTS: UnsafeMutablePointer<Atomic<UInt64>>

    // Render-thread state
    private var nextGeneration: UInt32 = 0
    private(set) var current = StreamRequest(generation: 0, deck: 0, clip: StreamRequest.stopClip, startMs: 0)
    private var readIndex: UInt64 = 0
    private let holdFrame: UnsafeMutablePointer<UInt64>   // oldest first; preallocated
    private let holdIndex: UnsafeMutablePointer<UInt64>
    private var holdCount = 0

    // Decode-thread state (see MediaEngine.DecodeWorker)
    var producer = ProducerState()
    /// Registered with the decode worker (its slot thread runs while true).
    let attached = Atomic<Bool>(false)
    /// Uptime (ns) at which the current `copyNextSampleBuffer` started; 0 = not reading; `readHung` = the
    /// read watchdog claimed this read as hung (the decode thread clears it when the read returns).
    let readStartedNs = Atomic<UInt64>(0)
    static let readHung = UInt64.max
    /// Set by the read watchdog when a read hangs; cleared when it returns. Render thread: don't use the slot.
    let dead = Atomic<Bool>(false)
    /// Tests: extra delay (ms) inside every read, to simulate a hung decoder.
    let testReadDelayMs = Atomic<UInt64>(0)
    /// Render thread: the slot's decoder is stuck — don't plan streams on it.
    var isDead: Bool { dead.load(ordering: .relaxed) }
    private let memory: MediaMemory?

    init(device: MTLDevice, size: SIMD2<Int>, memory: MediaMemory? = nil) throws {
        self.memory = memory
        texSize = SIMD2(max(size.x, 2) & ~1, max(size.y, 2) & ~1)
        func make(_ f: MTLPixelFormat, _ w: Int, _ h: Int, _ label: String) throws -> MTLTexture {
            let d = MTLTextureDescriptor()
            d.textureType = .type2DArray
            d.pixelFormat = f
            d.width = w
            d.height = h
            d.arrayLength = Self.capacity
            d.usage = [.shaderRead]
            d.storageMode = .private
            guard let t = device.makeTexture(descriptor: d) else { throw VisEngineError.allocation(label) }
            t.label = label
            return t
        }
        y = try make(.r8Unorm, texSize.x, texSize.y, "stream Y")
        c = try make(.rg8Unorm, texSize.x / 2, texSize.y / 2, "stream CbCr")
        holdFrame = .allocate(capacity: Self.holdCapacity)
        holdFrame.initialize(repeating: 0, count: Self.holdCapacity)
        holdIndex = .allocate(capacity: Self.holdCapacity)
        holdIndex.initialize(repeating: 0, count: Self.holdCapacity)
        entryGen = .allocate(capacity: Self.capacity)
        entryPTS = .allocate(capacity: Self.capacity)
        for i in 0..<Self.capacity {
            (entryGen + i).initialize(to: Atomic<UInt32>(UInt32.max))
            (entryPTS + i).initialize(to: Atomic<UInt64>(0))
        }
        memory?.add(y.allocatedSize + c.allocatedSize)
    }
    deinit {
        memory?.free(y.allocatedSize + c.allocatedSize)
        entryGen.deinitialize(count: Self.capacity); entryGen.deallocate()
        entryPTS.deinitialize(count: Self.capacity); entryPTS.deallocate()
        holdFrame.deallocate()
        holdIndex.deallocate()
    }

    var bytes: Int { y.allocatedSize + c.allocatedSize }

    // MARK: Render thread

    /// Ask the decoder for `clip` of `deck` from `start` seconds. Returns the request's generation.
    @discardableResult
    func request(deck: UInt32, clip: Int, start: Double, span: Double = 0) -> UInt32 {
        nextGeneration = (nextGeneration &+ 1) & 0xFFFFF
        if nextGeneration == 0 { nextGeneration = 1 }
        let spanMs: UInt64 = span.isFinite && span > 0 ? UInt64(min(span * 1000, 4_000_000_000).rounded(.up)) : 0
        spanWord.store(UInt64(nextGeneration) | spanMs << 20, ordering: .relaxed)
        let ms = StreamRequest.milliseconds(start)
        current = StreamRequest(generation: nextGeneration, deck: deck, clip: UInt32(clamping: clip), startMs: ms)
        self.request.store(current.packed, ordering: .releasing)
        return nextGeneration
    }

    /// Stop decoding (closes the reader; buffered frames get released).
    func stop() {
        guard !current.isStop else { return }
        request(deck: 0, clip: Int(StreamRequest.stopClip), start: 0)
    }

    var isIdle: Bool { current.isStop }

    /// Newest frame of the current request with pts ≤ t (slice, pts). Skips stale entries.
    func pick(at t: Double) -> (slice: Int, pts: Double)? {
        let w = written.load(ordering: .acquiring)
        let gen = current.generation
        var best: (Int, Double)?
        var i = readIndex
        while i < w {
            let k = Int(i % UInt64(Self.capacity))
            if entryGen[k].load(ordering: .relaxed) != gen {
                if best == nil { readIndex = i + 1 }
                i += 1
                continue
            }
            let pts = Double(bitPattern: entryPTS[k].load(ordering: .relaxed))
            guard pts <= t else { break }
            best = (k, pts)
            readIndex = i
            i += 1
        }
        return best
    }

    /// Earliest buffered pts of the current request (nil = nothing decoded yet).
    func firstBufferedPTS() -> Double? {
        let w = written.load(ordering: .acquiring)
        var i = readIndex
        while i < w {
            let k = Int(i % UInt64(Self.capacity))
            if entryGen[k].load(ordering: .relaxed) == current.generation {
                return Double(bitPattern: entryPTS[k].load(ordering: .relaxed))
            }
            i += 1
        }
        return nil
    }

    /// Call after every encode of the owning scene, for every slot (displayed or not), with the engine
    /// frame index and `FrameContext.completedFrames`. Any number of calls per frame is fine. Skips stale
    /// entries and releases slices no frame still in flight can be sampling.
    func endFrame(frame: UInt64, completedFrames: UInt64) {
        // Skip leading entries that are not of the current request (they are never shown).
        let w = written.load(ordering: .acquiring)
        while readIndex < w, entryGen[Int(readIndex % UInt64(Self.capacity))].load(ordering: .relaxed) != current.generation {
            readIndex += 1
        }
        // This frame needs everything from readIndex on (min over all its encodes).
        if holdCount > 0, holdFrame[holdCount - 1] == frame {
            holdIndex[holdCount - 1] = min(holdIndex[holdCount - 1], readIndex)
        } else {
            if holdCount == Self.holdCapacity {
                holdIndex[1] = min(holdIndex[0], holdIndex[1])
                for i in 1..<holdCount { holdFrame[i - 1] = holdFrame[i]; holdIndex[i - 1] = holdIndex[i] }
                holdCount -= 1
            }
            holdFrame[holdCount] = frame
            holdIndex[holdCount] = readIndex
            holdCount += 1
        }
        // Drop holds of frames the GPU has finished.
        var drop = 0
        while drop < holdCount, holdFrame[drop] < completedFrames { drop += 1 }
        if drop > 0 {
            for i in drop..<holdCount { holdFrame[i - drop] = holdFrame[i]; holdIndex[i - drop] = holdIndex[i] }
            holdCount -= drop
        }
        var rel = readIndex
        for i in 0..<holdCount { rel = min(rel, holdIndex[i]) }
        if rel > released.load(ordering: .relaxed) { released.store(rel, ordering: .releasing) }
    }

    // MARK: Decode thread

    func loadRequest() -> StreamRequest { StreamRequest(packed: request.load(ordering: .acquiring)) }
    /// Seconds of clip wanted by request `generation` (0 = to the end / unknown).
    func span(for generation: UInt32) -> Double {
        let w = spanWord.load(ordering: .relaxed)
        guard UInt32(w & 0xFFFFF) == generation else { return 0 }
        return Double(w >> 20) / 1000
    }
    var canWrite: Bool { written.load(ordering: .relaxed) &- released.load(ordering: .acquiring) < UInt64(Self.capacity) }
    var writeSlice: Int { Int(written.load(ordering: .relaxed) % UInt64(Self.capacity)) }

    /// Publish the frame just blitted (GPU-complete) into `writeSlice`.
    func publish(generation: UInt32, pts: Double) {
        let w = written.load(ordering: .relaxed)
        let k = Int(w % UInt64(Self.capacity))
        entryPTS[k].store(pts.bitPattern, ordering: .relaxed)
        entryGen[k].store(generation, ordering: .relaxed)
        written.store(w &+ 1, ordering: .releasing)
    }
}
