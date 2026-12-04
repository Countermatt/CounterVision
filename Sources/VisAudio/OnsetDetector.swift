// Time-domain band onset detector (analysis thread). One instance each for kick, snare and hat.
//
// Per hop: filter the raw hop into the band, measure its energy (dB, post-AGC) and test
//   rise        = level − min(level over the previous 3 hops)        (sharp attack, ≥ riseDB)
//   aboveRecent = level − max(level over hops k−7 … k−2, ≈ 12–40 ms) (louder than the recent past;
//                 rejects re-triggers on a decaying tail, e.g. bass/acid notes over a kick tail)
//   level       ≥ ref − refWindowDB, where ref is a peak-hold of the band level decaying refDecay dB/s
//                 (only events of the same loudness class as the instrument count)
// On a trigger, the onset time is refined to ~1 ms from the band's envelope over the last 4 hops:
// the first block of the run of blocks ≥ 25 % of the peak block that ends at the peak, minus the
// filter's group delay. All storage is preallocated.
import Accelerate

final class BandOnsetDetector {
    struct Params {
        var riseDB: Float = 6
        var aboveRecentDB: Float = 2
        var refWindowDB: Float = 6
        var refDecayDBPerSecond: Float = 3
        var minLevelDB: Float = -50
        var refractorySeconds: Double = 0.06
        /// Filter group delay + envelope-threshold bias, subtracted from the refined onset.
        var biasSeconds: Double = 0
    }

    let params: Params
    private let filter: BiquadFilter
    private let hop: Int
    private let histLen: Int
    let hist: UnsafeMutablePointer<Float>      // last 4 hops of band-filtered signal
    private let filtHop: UnsafeMutablePointer<Float>
    private let block: Int
    private let sampleRate: Double

    /// Band level, post-AGC dB (absolute thresholds).
    private(set) var level: Float = -120
    /// Band level, pre-AGC dB. The peak-hold reference and the reference gate use this, so AGC gain
    /// changes (e.g. gain rising during a quieter breakdown) don't open the gate.
    private(set) var rawLevel: Float = -120
    private var rawRecent: (Float, Float) = (-120, -120)
    private(set) var rise: Float = 0
    private(set) var aboveRecent: Float = 0
    var ref: Float = -120
    private var prev3: (Float, Float, Float) = (-120, -120, -120)
    private var recent: (Float, Float, Float, Float, Float, Float, Float, Float) = (-120, -120, -120, -120, -120, -120, -120, -120)
    var lastOnset: Int64 = -1_000_000

    init(filter: BiquadFilter, hop: Int, sampleRate: Double, params: Params) {
        self.filter = filter
        self.hop = hop
        self.sampleRate = sampleRate
        self.params = params
        histLen = 4 * hop
        hist = .allocate(capacity: histLen); hist.initialize(repeating: 0, count: histLen)
        filtHop = .allocate(capacity: hop); filtHop.initialize(repeating: 0, count: hop)
        block = max(8, Int((32 * sampleRate / 44_100).rounded()))
    }
    deinit { hist.deallocate(); filtHop.deallocate() }

    /// Level `n` hops ago (1 = previous hop, up to 8).
    func levelAgo(_ n: Int) -> Float {
        switch n {
        case 1: return recent.7
        case 2: return recent.6
        case 3: return recent.5
        case 4: return recent.4
        case 5: return recent.3
        case 6: return recent.2
        case 7: return recent.1
        default: return recent.0
        }
    }

    /// Pre-AGC level `n` hops ago (1 or 2).
    func rawLevelAgo(_ n: Int) -> Float { n <= 1 ? rawRecent.1 : rawRecent.0 }

    /// Filters the hop and updates level / rise / aboveRecent. Does not touch `ref`.
    func step(_ input: UnsafePointer<Float>, gain2: Float) {
        filter.process(input, filtHop, count: hop)
        hist.update(from: hist + hop, count: histLen - hop)
        (hist + histLen - hop).update(from: filtHop, count: hop)
        var ms: Float = 0
        vDSP_measqv(filtHop, 1, &ms, vDSP_Length(hop))
        rawRecent = (rawRecent.1, rawLevel)
        rawLevel = ms.isFinite ? dB(ms) : -120
        level = rawLevel + dB(gain2)
        rise = level - min(prev3.0, min(prev3.1, prev3.2))
        let r = recent
        aboveRecent = level - max(max(max(r.1, r.2), max(r.3, r.4)), max(r.5, r.6))
        prev3 = (prev3.1, prev3.2, level)
        recent = (r.1, r.2, r.3, r.4, r.5, r.6, r.7, level)
    }

    /// Peak-hold reference (pre-AGC dB): rises instantly, decays at `refDecayDBPerSecond`.
    func updateRef(with value: Float, dt: Double) {
        ref = max(value, ref - params.refDecayDBPerSecond * Float(dt))
        if !ref.isFinite { ref = value.isFinite ? value : -120 }
    }

    /// Gate test for the current hop (before refractory, which needs the refined onset).
    func isCandidate(refWindowDB: Float? = nil) -> Bool {
        rise >= params.riseDB && aboveRecent >= params.aboveRecentDB
            && rawLevel >= ref - (refWindowDB ?? params.refWindowDB) && level > params.minLevelDB
    }

    /// Sample index of the onset (see file header). `hopEnd` = sample index just after the current hop.
    func estimateOnset(hopEnd: Int64) -> Int64 {
        let nBlocks = histLen / block
        var peakVal: Float = 0, peakIdx = 0
        for b in 0..<nBlocks {
            var m: Float = 0
            vDSP_maxmgv(hist + b * block, 1, &m, vDSP_Length(block))
            if m > peakVal { peakVal = m; peakIdx = b }
        }
        var first = peakIdx
        let thr = 0.25 * peakVal
        while first > 0 {
            var m: Float = 0
            vDSP_maxmgv(hist + (first - 1) * block, 1, &m, vDSP_Length(block))
            if m < thr { break }
            first -= 1
        }
        return hopEnd - Int64(histLen) + Int64(first * block) - Int64((params.biasSeconds * sampleRate).rounded())
    }

    /// True when `onset` is outside the refractory period after the last accepted onset.
    func outsideRefractory(_ onset: Int64) -> Bool {
        Double(onset - lastOnset) > params.refractorySeconds * sampleRate
    }

    func reset() {
        filter.reset()
        hist.update(repeating: 0, count: histLen)
        level = -120; rawLevel = -120; rawRecent = (-120, -120); rise = 0; aboveRecent = 0; ref = -120
        prev3 = (-120, -120, -120)
        recent = (-120, -120, -120, -120, -120, -120, -120, -120)
        lastOnset = -1_000_000
    }
}

extension BiquadFilter {
    /// RBJ cookbook high-pass section.
    static func highpassSection(cutoff: Double, q: Double, sampleRate: Double) -> [Double] {
        let w0 = 2 * Double.pi * cutoff / sampleRate
        let alpha = sin(w0) / (2 * q)
        let c = cos(w0)
        let a0 = 1 + alpha
        return [(1 + c) / 2 / a0, -(1 + c) / a0, (1 + c) / 2 / a0, (-2 * c) / a0, (1 - alpha) / a0]
    }

    /// 4th-order Butterworth high-pass.
    static func butterworthHighpass4(cutoff: Double, sampleRate: Double) -> BiquadFilter {
        BiquadFilter(coefficients: highpassSection(cutoff: cutoff, q: 0.54119610, sampleRate: sampleRate)
                     + highpassSection(cutoff: cutoff, q: 1.30656296, sampleRate: sampleRate))
    }

    /// Band-pass as 4th-order Butterworth HP at `low` followed by 4th-order Butterworth LP at `high`.
    static func butterworthBandpass(low: Double, high: Double, sampleRate: Double) -> BiquadFilter {
        BiquadFilter(coefficients: highpassSection(cutoff: low, q: 0.54119610, sampleRate: sampleRate)
                     + highpassSection(cutoff: low, q: 1.30656296, sampleRate: sampleRate)
                     + lowpassSection(cutoff: high, q: 0.54119610, sampleRate: sampleRate)
                     + lowpassSection(cutoff: high, q: 1.30656296, sampleRate: sampleRate))
    }
}
