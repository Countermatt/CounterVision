// RT-SAFE: value types, storage preallocated at init; `next` never allocates.

/// Slide order (M3).
public enum SlideOrderMode: Int, Sendable, CaseIterable {
    case sequence = 0
    case random = 1          // uniform, never the same slide twice in a row
    case randomNoRepeat = 2  // shuffled permutation, every slide once per round, no repeat across rounds
    case pingPong = 3        // 0, 1, …, n−1, n−2, …, 1, 0, 1, …
}

/// Deterministic PRNG (SplitMix64).
public struct SplitMix64: Sendable {
    public var state: UInt64
    public init(seed: UInt64) { state = seed }
    @inline(__always) public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Uniform in 0..<n (n ≥ 1).
    @inline(__always) public mutating func below(_ n: Int) -> Int { n <= 1 ? 0 : Int(next() % UInt64(n)) }
    /// Uniform in [0, 1).
    @inline(__always) public mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
}

/// Produces slide indices. Owned by the render thread (inside `SlideScene`).
public struct SlideOrder: Sendable {
    public let count: Int
    private var rng: SplitMix64
    private var position = -1
    private var direction = 1
    private var bag: [Int]
    private var bagIndex: Int
    private(set) var last = -1

    public init(count: Int, seed: UInt64) {
        self.count = max(count, 0)
        rng = SplitMix64(seed: seed)
        bag = Array(0..<max(count, 0))
        bagIndex = bag.count
    }

    public mutating func next(_ mode: SlideOrderMode) -> Int {
        guard count > 1 else { last = 0; return 0 }
        let v: Int
        switch mode {
        case .sequence:
            position = (position + 1) % count
            v = position
        case .random:
            var r = rng.below(count - 1)
            if last >= 0, r >= last { r += 1 }          // skip the previous slide
            v = last < 0 ? rng.below(count) : r
        case .randomNoRepeat:
            if bagIndex >= bag.count {
                for i in stride(from: bag.count - 1, to: 0, by: -1) { bag.swapAt(i, rng.below(i + 1)) }  // in place
                if bag[0] == last { bag.swapAt(0, 1 + rng.below(bag.count - 1)) }
                bagIndex = 0
            }
            v = bag[bagIndex]
            bagIndex += 1
        case .pingPong:
            if position < 0 { position = 0; direction = 1 } else {
                if position + direction >= count || position + direction < 0 { direction = -direction }
                position += direction
            }
            v = position
        }
        last = v
        if mode != .sequence && mode != .pingPong { position = v }
        return v
    }

    /// Next index without consuming randomness side effects for other modes (used to keep sequence
    /// position coherent when switching modes). Not needed by callers; kept internal.
    var currentPosition: Int { position }
}
