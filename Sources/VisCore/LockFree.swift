import Synchronization

// RT-SAFE
// Lock-free primitives for crossing thread boundaries without locks or allocation.
// Both types are classes so they can be shared; RT callers should hold them via `Unmanaged`
// (or a captured `unowned(unsafe)` reference) to avoid ARC traffic on the real-time thread.

/// Single-producer / single-consumer ring of `Float` samples. Capacity is rounded up to a power of two.
/// Exactly one thread may call `write`, and exactly one other thread may call `read`.
public final class SPSCFloatRing: @unchecked Sendable {
    public let capacity: Int
    private let mask: Int
    private let buffer: UnsafeMutablePointer<Float>
    private let head = Atomic<Int>(0)  // next write index (producer-owned)
    private let tail = Atomic<Int>(0)  // next read index (consumer-owned)

    public init(minimumCapacity: Int) {
        var c = 1
        while c < max(minimumCapacity, 2) { c <<= 1 }
        capacity = c
        mask = c - 1
        buffer = .allocate(capacity: c)
        buffer.initialize(repeating: 0, count: c)
    }
    deinit { buffer.deallocate() }

    public var availableToRead: Int { head.load(ordering: .acquiring) &- tail.load(ordering: .relaxed) }
    public var availableToWrite: Int { capacity - (head.load(ordering: .relaxed) &- tail.load(ordering: .acquiring)) }

    /// Producer. Writes up to `count` samples; returns how many were written (drops the rest when full).
    @discardableResult
    public func write(_ src: UnsafePointer<Float>, count: Int) -> Int {
        // Wrapping arithmetic + while loop: no trap sites (called from the CoreAudio IO thread).
        let h = head.load(ordering: .relaxed)
        let free = capacity &- (h &- tail.load(ordering: .acquiring))
        let n = count < free ? count : free
        if n <= 0 { return 0 }
        var i = 0
        while i < n { buffer[(h &+ i) & mask] = src[i]; i &+= 1 }
        head.store(h &+ n, ordering: .releasing)
        return n
    }

    /// Consumer. Reads up to `count` samples; returns how many were read.
    @discardableResult
    public func read(into dst: UnsafeMutablePointer<Float>, count: Int) -> Int {
        let t = tail.load(ordering: .relaxed)
        let avail = head.load(ordering: .acquiring) &- t
        let n = count < avail ? count : avail
        if n <= 0 { return 0 }
        var i = 0
        while i < n { dst[i] = buffer[(t &+ i) & mask]; i &+= 1 }
        tail.store(t &+ n, ordering: .releasing)
        return n
    }
}

/// Lock-free triple buffer: one writer publishes the latest value, one reader always gets the newest
/// complete value. Neither side ever blocks. `T` must be a trivial value type (e.g. `AudioFeatures`).
public final class TripleBuffer<T: BitwiseCopyable>: @unchecked Sendable {
    private let slots: UnsafeMutablePointer<T>
    // Bits 0–1: index of the "middle" slot; bit 2: middle holds a value not yet seen by the reader.
    private let middle = Atomic<Int>(1)
    private var writeIndex = 0   // writer-owned
    private var readIndex = 2    // reader-owned

    public init(_ initial: T) {
        slots = .allocate(capacity: 3)
        slots.initialize(repeating: initial, count: 3)
    }
    deinit { slots.deallocate() }

    /// Writer thread only.
    public func publish(_ value: T) {
        slots[writeIndex] = value
        let old = middle.exchange(writeIndex | 4, ordering: .acquiringAndReleasing)
        writeIndex = old & 3
    }

    /// Reader thread only. Returns the newest published value (or the last one read if nothing new).
    public func latest() -> T {
        if middle.load(ordering: .relaxed) & 4 != 0 {
            let old = middle.exchange(readIndex, ordering: .acquiringAndReleasing)
            readIndex = old & 3
        }
        return slots[readIndex]
    }
}

/// Bounded single-producer / single-consumer queue of trivial values (commands, events). No locks, no
/// allocation after `init`. Exactly one thread may `push`, exactly one other thread may `pop`
/// (enforce the producer side with an actor annotation where possible, e.g. `@MainActor`).
public final class SPSCQueue<Element: BitwiseCopyable>: @unchecked Sendable {
    public let capacity: Int
    private let mask: Int
    private let buffer: UnsafeMutablePointer<Element>
    private let head = Atomic<Int>(0)  // next write index (producer-owned)
    private let tail = Atomic<Int>(0)  // next read index (consumer-owned)

    /// `filler` initialises the storage (all pages touched up front).
    public init(minimumCapacity: Int, filler: Element) {
        var c = 1
        while c < max(minimumCapacity, 2) { c <<= 1 }
        capacity = c
        mask = c - 1
        buffer = .allocate(capacity: c)
        buffer.initialize(repeating: filler, count: c)
    }
    deinit { buffer.deallocate() }

    /// Approximate number of queued items (exact from either owning thread for its own side).
    public var count: Int { head.load(ordering: .acquiring) &- tail.load(ordering: .acquiring) }

    /// Producer. Returns false (value dropped) when full.
    @discardableResult
    public func push(_ value: Element) -> Bool {
        let h = head.load(ordering: .relaxed)
        if h &- tail.load(ordering: .acquiring) >= capacity { return false }
        buffer[h & mask] = value
        head.store(h &+ 1, ordering: .releasing)
        return true
    }

    /// Consumer. nil when empty.
    public func pop() -> Element? {
        let t = tail.load(ordering: .relaxed)
        if head.load(ordering: .acquiring) == t { return nil }
        let v = buffer[t & mask]
        tail.store(t &+ 1, ordering: .releasing)
        return v
    }
}
