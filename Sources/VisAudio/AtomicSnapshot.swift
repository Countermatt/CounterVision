// Multi-reader snapshot of a small trivial value. One writer (any thread, never blocks), any number of
// readers on any threads (lock-free, no Mutex shared with the writer).
//
// Two slots, each stored as atomic 64-bit words with its own sequence counter. The writer always writes
// the slot that is NOT current and then flips `current`, so a reader only ever has to retry if the
// writer published twice while it was copying (control-queue writes are ≤ a few per second).
import Synchronization

final class AtomicSnapshot<T: BitwiseCopyable>: @unchecked Sendable {
    private let words: Int
    private let storage: UnsafeMutablePointer<Atomic<UInt64>>   // 2 × words
    private let seqs: UnsafeMutablePointer<Atomic<UInt64>>      // per slot
    private let current = Atomic<Int>(0)
    private let fallback: T

    init(_ initial: T) {
        words = (MemoryLayout<T>.size + 7) / 8
        storage = .allocate(capacity: 2 * max(words, 1))
        for i in 0..<(2 * max(words, 1)) { (storage + i).initialize(to: Atomic<UInt64>(0)) }
        seqs = .allocate(capacity: 2)
        seqs.initialize(to: Atomic<UInt64>(0))
        (seqs + 1).initialize(to: Atomic<UInt64>(0))
        fallback = initial
        store(initial, slot: 0)
    }

    deinit {
        storage.deinitialize(count: 2 * max(words, 1)); storage.deallocate()
        seqs.deinitialize(count: 2); seqs.deallocate()
    }

    private func store(_ value: T, slot: Int) {
        let seq = seqs + slot
        let s = seq.pointee.load(ordering: .relaxed)
        seq.pointee.store(s &+ 1, ordering: .relaxed)
        atomicMemoryFence(ordering: .releasing)
        withUnsafeBytes(of: value) { raw in
            for w in 0..<words {
                var word: UInt64 = 0
                let n = min(8, raw.count - w * 8)
                withUnsafeMutableBytes(of: &word) { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[(w * 8)..<(w * 8 + n)]))
                }
                (storage + slot * words + w).pointee.store(word, ordering: .relaxed)
            }
        }
        seq.pointee.store(s &+ 2, ordering: .releasing)
    }

    /// Writer (one thread at a time).
    func publish(_ value: T) {
        let next = 1 - current.load(ordering: .relaxed)
        store(value, slot: next)
        current.store(next, ordering: .releasing)
    }

    /// Any thread. Lock-free.
    func load() -> T {
        var last = fallback
        for _ in 0..<1000 {
            let slot = current.load(ordering: .acquiring)
            let seq = seqs + slot
            let s1 = seq.pointee.load(ordering: .acquiring)
            if s1 & 1 != 0 { continue }
            var out = fallback
            withUnsafeMutableBytes(of: &out) { dst in
                for w in 0..<words {
                    var word = (storage + slot * words + w).pointee.load(ordering: .relaxed)
                    let n = min(8, dst.count - w * 8)
                    withUnsafeBytes(of: &word) { src in
                        UnsafeMutableRawBufferPointer(rebasing: dst[(w * 8)..<(w * 8 + n)])
                            .copyMemory(from: UnsafeRawBufferPointer(rebasing: src[0..<n]))
                    }
                }
            }
            atomicMemoryFence(ordering: .acquiring)
            if seq.pointee.load(ordering: .relaxed) == s1 { return out }
            last = out
        }
        // Practically unreachable (needs 1000 consecutive writer races): return the last value read.
        return last
    }
}
