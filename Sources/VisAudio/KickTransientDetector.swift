// RT-SAFE (analysis thread). Kick-transient detector (prompt.md task, 2026-11-30): finds kick ATTACKS in dense
// electronic music (psytrance / mentalcore / tekno / hard techno / hardcore) while ignoring continuous bass energy.
//
// Per hop (the analyzer's hop, ≈ 5.8 ms), on the raw (pre-AGC) mono signal:
//   A. band filter (Butterworth band-pass `lowHz`–`highHz`)  → E  = band energy, dB (optionally power-smoothed)
//   B. energy derivative                                     → D  = max(0, E_t − E_{t−lag})            (dB)
//   C. low-frequency "spectral" flux from an IIR filterbank   → F  = mean_b max(0, E_b,t − E_b,t−lag)   (dB)
//      (narrow bands across ~35–200 Hz: the flux idea at time-domain latency; an FFT fine enough for 35–120 Hz
//      needs a ≥ 2048-point window = ≥ 46 ms of latency, see KICK_DETECTION.md)
//   D. click                                                 → C  = max(0, E_click,t − E_click,t−lag)  (dB, 1.5–6 kHz)
//   E. amplitude above typical                               → A  = max(0, E − median(E over the window))
//   onset function O = wD·D + wF·F + wC·C + wA·A   (mode `.amplitude` / `.derivative` / `.flux` = that feature alone)
//   F. adaptive threshold: median(O) + k·MAD(O) over the last `thresholdWindowSeconds`, never below `thresholdFloor`
//   G. decision: O ≥ threshold, armed, band level within `levelWindowDB` of its peak-hold reference, above
//      `minLevelDBFS`, outside the refractory period
//   H. duplicates: refractory (`refractorySeconds`) AND re-arm hysteresis (O must fall below `rearmFraction` ×
//      threshold first), so the decay / oscillation of one kick can't retrigger even past the refractory period.
//   I. output: `KickEvent` (sequence, onset + report sample, confidence, intensity, feature values, latency) and the
//      continuous `intensity` (0–1, band level vs its reference) / `pulse` (1 on a kick, τ 90 ms decay).
//
// All buffers are allocated in `init`; `process` does not allocate, lock, log or message ObjC.
import Accelerate

/// Which detector drives the visual kick hits (`AudioFeatures.kickHitCount`: Face / Invert on Kick, Code Rain).
/// The clock never uses them. User-selectable in Setup (2026-11-30); `.classic` is the default (see KICK_DETECTION.md).
public enum KickHitSource: String, Sendable, Equatable, CaseIterable, Codable {
    /// The clock's kick detector + the loose roll hits (unchanged behaviour).
    case classic
    /// KickTransientDetector only.
    case transient
    /// Both: every classic hit plus transient hits whose onset is more than 70 ms after the last counted hit (so one
    /// kick seen by both detectors counts once, whichever reports first).
    case both
}

public struct KickDetectorConfiguration: Sendable, Equatable {
    public enum Mode: String, Sendable, CaseIterable {
        /// Band energy above its adaptive threshold (rising edge only). Baseline 1 of the prompt.
        case amplitude
        /// Positive energy derivative only. Baseline 2.
        case derivative
        /// Low-frequency filterbank flux only. Baseline 3.
        case flux
        /// Weighted combination of all features. The detector used by the app.
        case combined
    }
    public var mode: Mode = .combined
    /// Main band (Hz). Prompt default 35–120; 45–180 keeps a side-chained 30–45 Hz sub out and the kick's attack
    /// (sweep from ~150–220 Hz) in (see KICK_DETECTION.md for the measured comparison).
    public var lowHz: Double = 45
    public var highHz: Double = 180
    /// Butterworth order of each side of the band-pass: 2 or 4.
    public var filterOrder: Int = 4
    /// Power average of the band energies (main + filterbank) over this many hops: 3 ≈ one 55 Hz period, so the
    /// sine phase of a sub / kick body doesn't ripple the per-hop energy by 2–5 dB (measured on real masters).
    public var envelopeSmoothingHops: Int = 3
    /// Rises are measured against the MINIMUM of the previous this-many hops (like the clock's onset detector): a real
    /// kick's body climbs 8–10 dB over ~4–5 hops (≈ 25 ms), not within one lag.
    public var derivativeLagHops: Int = 4
    /// Filterbank band edges (Hz), ascending: n edges → n − 1 bands.
    public var fluxBandEdges: [Double] = [35, 50, 70, 100, 140, 200]
    /// Bands whose lower edge is ≥ this count as the "upper" low band (kick attack) in `fluxHighDB`.
    public var fluxSplitHz: Double = 95
    /// Click band (Hz): a kick's beater / distortion transient (a sub or bass note has none).
    public var clickLowHz: Double = 1500
    public var clickHighHz: Double = 6000
    /// Feature weights of the combined onset function.
    public var weightDerivative: Float = 1
    public var weightFlux: Float = 0
    /// Separate weights of the upper (≥ `fluxSplitHz`) and lower filterbank flux. A negative lower weight penalises
    /// rises that stay below ~95 Hz (bass-note fundamentals) relative to a kick's high-starting sweep.
    public var weightFluxHigh: Float = 0.5
    public var weightFluxLow: Float = 0
    public var weightClick: Float = 0
    public var weightAmplitude: Float = 0
    /// A kick needs a low-frequency rise: the kick-band derivative ≥ this (dB) or the upper filterbank flux ≥
    /// `minFluxHighDB`. Keeps a snare / clap / hat (click without kick-band energy) from firing on the click alone.
    public var minDerivativeDB: Float = 3
    public var minFluxHighDB: Float = 6
    /// Adaptive threshold: median + k·MAD of the onset function over this window.
    public var thresholdWindowSeconds: Double = 1.5
    public var thresholdK: Float = 4
    /// The threshold never drops below this (onset-function units ≈ dB): quiet passages don't become hypersensitive.
    public var thresholdFloor: Float = 8
    /// 0…1: 0.5 = as configured; higher = more sensitive (k scaled by 1.5 − sensitivity).
    public var sensitivity: Float = 0.5
    /// Refractory period (s). 70 ms keeps 16th kick rolls up to ~210 BPM (user decision 2026-11-29: every kick,
    /// close kicks included); the prompt's 120–220 ms is available but drops rolls.
    public var refractorySeconds: Double = 0.07
    /// Re-arm hysteresis: after a kick, O must fall below this fraction of the threshold before the next kick.
    public var rearmFraction: Float = 0.5
    /// Rises are measured from max(previous level, band reference − `riseFloorDB`) and capped at `riseFloorDB`: a
    /// sound rising out of near-silence counts by its loudness vs the band's recent peak, not by its distance from the
    /// noise floor (otherwise a faint bass-note click reads as a 100 dB rise).
    public var riseFloorDB: Float = 30
    /// Band level must be within this of its peak-hold reference (decaying `referenceDecayDBPerSecond`).
    public var levelWindowDB: Float = 10
    public var referenceDecayDBPerSecond: Float = 1.5
    /// Absolute floor of the band level (pre-AGC dBFS).
    public var minLevelDBFS: Float = -75
    /// A candidate (onset ≥ threshold) whose band level is still below the window may wait this many hops for the
    /// level to arrive: at the attack hop a kick's body is still rising (measured: −11.7 dB, then −5 dB one hop later).
    /// Costs at most this many hops of latency, only on such kicks. A snare / clap body never reaches the window.
    public var levelPendingHops: Int = 2

    public init() {}

    /// The prompt's literal starting point (35–120 Hz, 150 ms refractory), kept for comparison.
    public static var promptDefaults: KickDetectorConfiguration {
        var c = KickDetectorConfiguration(); c.lowHz = 35; c.highHz = 120; c.refractorySeconds = 0.15; return c
    }

    /// Single-feature baselines (prompt §3: amplitude / derivative / flux alone), each with the threshold floor that
    /// scored best on the evaluation set (2026-11-30: 2 / 6 / 7).
    public static func baseline(_ m: Mode) -> KickDetectorConfiguration {
        var c = KickDetectorConfiguration()
        c.mode = m
        switch m {
        case .amplitude: c.thresholdFloor = 2
        case .derivative: c.thresholdFloor = 6
        case .flux: c.thresholdFloor = 7; c.weightFlux = 1
        case .combined: break
        }
        return c
    }
}

/// One detected kick. POD; `sequence` increments per kick.
public struct KickEvent: Sendable, Equatable {
    public var sequence: UInt32 = 0
    /// Estimated attack start and the end of the hop in which the kick was decided (sample indices).
    public var onsetSample: Int64 = 0
    public var reportSample: Int64 = 0
    /// Report − onset (s): what the detector adds on top of the capture path.
    public var latencySeconds: Double = 0
    /// 0–1: how far the onset function cleared the threshold (0.5 ≈ 2× the threshold).
    public var confidence: Float = 0
    /// 0–1: band level vs its peak-hold reference (1 = as loud as the loudest recent kick).
    public var intensity: Float = 0
    /// Feature values at the decision (dB units).
    public var energyDB: Float = -120
    public var derivativeDB: Float = 0
    public var fluxDB: Float = 0
    public var fluxLowDB: Float = 0
    public var fluxHighDB: Float = 0
    public var clickDB: Float = 0
    public var amplitudeDB: Float = 0
    public var onset: Float = 0
    public var threshold: Float = 0
    public init() {}
}

/// Per-hop trace (debugging / visualisation): every intermediate value of the last hop.
public struct KickDetectorTrace: Sendable, Equatable {
    public var hopEnd: Int64 = 0
    /// Flux of the filterbank bands starting below / at or above `fluxSplitHz` (dB): a kick's attack sweeps from
    /// ~150–220 Hz down, so it rises in the upper bands; a bass note's fundamental stays in the lower ones.
    public var fluxLowDB: Float = 0
    public var fluxHighDB: Float = 0
    public var energyDB: Float = -120
    public var derivativeDB: Float = 0
    public var fluxDB: Float = 0
    public var clickDB: Float = 0
    public var amplitudeDB: Float = 0
    public var onset: Float = 0
    public var threshold: Float = 0
    public var reference: Float = -120
    public var armed = true
    public var kick = false
    public init() {}
}

public final class KickTransientDetector {
    public let configuration: KickDetectorConfiguration
    public let hop: Int
    public let sampleRate: Double

    /// Last detected kick and the per-hop trace.
    public private(set) var lastEvent = KickEvent()
    public private(set) var trace = KickDetectorTrace()
    public private(set) var kickCount: UInt32 = 0
    /// Continuous kick-band intensity 0–1 (band level vs reference) and the event pulse (1 on a kick, τ 90 ms).
    public private(set) var intensity: Float = 0
    public private(set) var pulse: Float = 0

    private let mainFilter: BiquadFilter
    private let clickFilter: BiquadFilter
    private let bandFilters: [BiquadFilter]          // fixed at init (array never mutated → no allocation)
    private let filtHop: UnsafeMutablePointer<Float>
    private let hist: UnsafeMutablePointer<Float>    // last 4 hops of the main band (onset refinement)
    private let histLen: Int
    private let block: Int
    private let lagMax = 8
    // Energy rings (dB), index = hop % lagMax.
    private let mainRing: UnsafeMutablePointer<Float>
    private let clickRing: UnsafeMutablePointer<Float>
    private let bandRing: UnsafeMutablePointer<Float> // nBands × lagMax
    private let nBands: Int
    private let nHigh: Int
    private let firstHigh: Int
    private let smoothRing: UnsafeMutablePointer<Float>   // linear powers for envelope smoothing
    private let bandPow: UnsafeMutablePointer<Float>      // nBands × lagMax linear powers (filterbank smoothing)
    private let bandRef: UnsafeMutablePointer<Float>      // per filterbank band peak-hold reference (dB)
    private var clickRef: Float = -120
    // Threshold window rings (onset values and energies) + sort scratch.
    private let winN: Int
    private let onsetWin: UnsafeMutablePointer<Float>
    private let energyWin: UnsafeMutablePointer<Float>
    private let scratch: UnsafeMutablePointer<Float>
    private var winFill = 0, winPos = 0
    private var hopIndex: Int64 = 0
    private var samples: Int64 = 0
    private var reference: Float = -120
    private var armed = true
    /// Candidate waiting for the level gate: hops left (0 = none) and its feature values.
    private var pendingLeft = 0
    private var pending = KickEvent()
    private var lastOnset: Int64 = -1_000_000_000
    private let pulseDecay: Float

    public init(configuration c: KickDetectorConfiguration, sampleRate sr: Double, hop: Int) {
        configuration = c
        self.hop = hop
        sampleRate = sr
        let nyq = sr * 0.45
        func bp(_ lo: Double, _ hi: Double, order: Int) -> BiquadFilter {
            let l = max(10, min(lo, nyq * 0.9)), h = max(l * 1.05, min(hi, nyq))
            if order <= 2 {
                return BiquadFilter(coefficients: BiquadFilter.highpassSection(cutoff: l, q: 0.70710678, sampleRate: sr)
                                    + BiquadFilter.lowpassSection(cutoff: h, q: 0.70710678, sampleRate: sr))
            }
            return .butterworthBandpass(low: l, high: h, sampleRate: sr)
        }
        mainFilter = bp(c.lowHz, c.highHz, order: c.filterOrder)
        clickFilter = bp(c.clickLowHz, c.clickHighHz, order: 2)
        let edges = c.fluxBandEdges.count >= 2 ? c.fluxBandEdges : [35, 200]
        var bfs: [BiquadFilter] = []
        for i in 0..<(edges.count - 1) { bfs.append(bp(edges[i], edges[i + 1], order: 2)) }
        bandFilters = bfs
        nBands = bfs.count
        var hi = 0
        for i in 0..<(edges.count - 1) where edges[i] >= c.fluxSplitHz { hi += 1 }
        nHigh = hi
        firstHigh = edges.count - 1 - hi
        filtHop = .allocate(capacity: hop); filtHop.initialize(repeating: 0, count: hop)
        histLen = 4 * hop
        hist = .allocate(capacity: histLen); hist.initialize(repeating: 0, count: histLen)
        block = max(8, Int((32 * sr / 44_100).rounded()))
        mainRing = .allocate(capacity: lagMax); mainRing.initialize(repeating: -120, count: lagMax)
        clickRing = .allocate(capacity: lagMax); clickRing.initialize(repeating: -120, count: lagMax)
        bandRing = .allocate(capacity: max(1, bfs.count) * lagMax)
        bandRing.initialize(repeating: -120, count: max(1, bfs.count) * lagMax)
        smoothRing = .allocate(capacity: lagMax); smoothRing.initialize(repeating: 0, count: lagMax)
        bandRef = .allocate(capacity: max(1, bfs.count)); bandRef.initialize(repeating: -120, count: max(1, bfs.count))
        bandPow = .allocate(capacity: max(1, bfs.count) * lagMax); bandPow.initialize(repeating: 0, count: max(1, bfs.count) * lagMax)
        winN = max(16, Int((c.thresholdWindowSeconds * sr / Double(hop)).rounded()))
        onsetWin = .allocate(capacity: winN); onsetWin.initialize(repeating: 0, count: winN)
        energyWin = .allocate(capacity: winN); energyWin.initialize(repeating: -120, count: winN)
        scratch = .allocate(capacity: winN); scratch.initialize(repeating: 0, count: winN)
        pulseDecay = expf(-Float(Double(hop) / sr) / 0.09)
    }

    deinit {
        filtHop.deallocate(); hist.deallocate(); mainRing.deallocate(); clickRing.deallocate(); bandRing.deallocate()
        smoothRing.deallocate(); bandRef.deallocate(); bandPow.deallocate(); onsetWin.deallocate(); energyWin.deallocate(); scratch.deallocate()
    }

    public func reset() {
        mainFilter.reset(); clickFilter.reset(); for f in bandFilters { f.reset() }
        hist.update(repeating: 0, count: histLen)
        mainRing.update(repeating: -120, count: lagMax); clickRing.update(repeating: -120, count: lagMax)
        bandRing.update(repeating: -120, count: max(1, nBands) * lagMax); smoothRing.update(repeating: 0, count: lagMax)
        bandRef.update(repeating: -120, count: max(1, nBands)); clickRef = -120
        bandPow.update(repeating: 0, count: max(1, nBands) * lagMax)
        onsetWin.update(repeating: 0, count: winN); energyWin.update(repeating: -120, count: winN)
        winFill = 0; winPos = 0; reference = -120; armed = true; pendingLeft = 0; lastOnset = samples - 1_000_000_000
        intensity = 0; pulse = 0
    }

    /// Mean-square power of the hop through `f`.
    private func power(_ f: BiquadFilter, _ x: UnsafePointer<Float>) -> Float {
        f.process(x, filtHop, count: hop)
        var ms: Float = 0
        vDSP_measqv(filtHop, 1, &ms, vDSP_Length(hop))
        return ms.isFinite ? ms : 0
    }

    /// Minimum of `ring` (stride 1, `lagMax` slots starting at `base`) over the `lag` hops before `slot`.
    @inline(__always) private func minBefore(_ ring: UnsafeMutablePointer<Float>, base: Int, slot: Int, lag: Int) -> Float {
        var m = Float.greatestFiniteMagnitude
        for k in 1...lag { m = min(m, ring[base + (slot - k + lagMax) % lagMax]) }
        return m
    }

    /// Median of `n` values copied from `src` (ring order irrelevant) — sorts the scratch copy.
    private func median(_ src: UnsafePointer<Float>, _ n: Int) -> Float {
        scratch.update(from: src, count: n)
        vDSP_vsort(scratch, vDSP_Length(n), 1)
        return n % 2 == 1 ? scratch[n / 2] : 0.5 * (scratch[n / 2 - 1] + scratch[n / 2])
    }

    /// Median absolute deviation around `m` of `n` values from `src`.
    private func mad(_ src: UnsafePointer<Float>, _ n: Int, around m: Float) -> Float {
        for i in 0..<n { scratch[i] = abs(src[i] - m) }
        vDSP_vsort(scratch, vDSP_Length(n), 1)
        return n % 2 == 1 ? scratch[n / 2] : 0.5 * (scratch[n / 2 - 1] + scratch[n / 2])
    }

    /// Processes one hop of `hop` raw mono samples. `hopEnd` = sample index just after the hop. Returns true if a
    /// kick was detected in this hop (then `lastEvent` holds it).
    @discardableResult
    public func process(_ x: UnsafePointer<Float>, hopEnd: Int64) -> Bool {
        let c = configuration
        samples = hopEnd
        // Main band (kept in the 4-hop history for onset refinement).
        mainFilter.process(x, filtHop, count: hop)
        hist.update(from: hist + hop, count: histLen - hop)
        (hist + histLen - hop).update(from: filtHop, count: hop)
        var ms: Float = 0
        vDSP_measqv(filtHop, 1, &ms, vDSP_Length(hop))
        if !ms.isFinite { ms = 0 }
        let slot = Int(hopIndex % Int64(lagMax))
        smoothRing[slot] = ms
        let sm = max(1, min(c.envelopeSmoothingHops, lagMax))
        var acc: Float = 0
        for k in 0..<sm { acc += smoothRing[(slot - k + lagMax) % lagMax] }
        let e = dB(acc / Float(sm))
        let lag = max(1, min(c.derivativeLagHops, lagMax - 1))
        let dt = Float(Double(hop) / sampleRate)
        let decay = c.referenceDecayDBPerSecond * dt
        let rf = c.riseFloorDB
        /// Level-aware rise: from max(previous, ref − floor), capped at the floor.
        @inline(__always) func rise(_ now: Float, _ prev: Float, _ ref: Float) -> Float {
            min(rf, max(0, now - max(prev, ref - rf)))
        }
        reference = max(e, reference - decay)
        let d = rise(e, minBefore(mainRing, base: 0, slot: slot, lag: lag), reference)
        mainRing[slot] = e
        // Filterbank flux.
        var flux: Float = 0, fluxLo: Float = 0, fluxHi: Float = 0
        for b in 0..<nBands {
            let base = b * lagMax
            bandPow[base + slot] = power(bandFilters[b], x)
            var pacc: Float = 0
            for k in 0..<sm { pacc += bandPow[base + (slot - k + lagMax) % lagMax] }
            let eb = dB(pacc / Float(sm))
            bandRef[b] = max(eb, bandRef[b] - decay)
            let r = rise(eb, minBefore(bandRing, base: base, slot: slot, lag: lag), bandRef[b])
            flux += r
            if b >= firstHigh { fluxHi += r } else { fluxLo += r }
            bandRing[base + slot] = eb
        }
        flux /= Float(max(1, nBands))
        fluxHi /= Float(max(1, nHigh))
        fluxLo /= Float(max(1, nBands - nHigh))
        // Click.
        let ec = dB(power(clickFilter, x))   // unsmoothed: the click is a few ms long
        clickRef = max(ec, clickRef - decay)
        let cl = rise(ec, minBefore(clickRing, base: 0, slot: slot, lag: lag), clickRef)
        clickRing[slot] = ec
        // Window statistics (previous hops only: the current hop must not raise its own threshold).
        let n = winFill
        let needAmp = c.mode == .amplitude || (c.mode == .combined && c.weightAmplitude != 0)
        let eMed: Float = needAmp && n > 0 ? median(energyWin, n) : e
        let amp = max(0, e - eMed)
        let o: Float
        switch c.mode {
        case .amplitude: o = amp
        case .derivative: o = d
        case .flux: o = flux   // mean flux over all filterbank bands
        case .combined:
            o = max(0, c.weightDerivative * d + c.weightFlux * flux + c.weightFluxHigh * fluxHi + c.weightFluxLow * fluxLo
                    + c.weightClick * cl + c.weightAmplitude * amp)
        }
        var thr = c.thresholdFloor
        if n >= 8 {
            let m = median(onsetWin, n)
            let k = c.thresholdK * max(0.1, 1.5 - min(max(c.sensitivity, 0), 1))
            thr = max(c.thresholdFloor, m + k * mad(onsetWin, n, around: m))
        }
        // Level gate.
        let levelOK = e >= reference - c.levelWindowDB && e > c.minLevelDBFS
        intensity = levelOK ? clamp01((e - (reference - 24)) / 24) : 0
        pulse *= pulseDecay
        // Decision.
        if !armed && o < c.rearmFraction * thr { armed = true }
        var fired = false
        let lowRise = c.mode != .combined || d >= c.minDerivativeDB || fluxHi >= c.minFluxHighDB
        if armed && lowRise && o >= thr {
            // New candidate (or a stronger one while waiting): keep its features.
            if pendingLeft == 0 || o > pending.onset {
                pending.derivativeDB = d; pending.fluxDB = flux; pending.fluxLowDB = fluxLo; pending.fluxHighDB = fluxHi
                pending.clickDB = cl; pending.amplitudeDB = amp; pending.onset = o; pending.threshold = thr
            }
            if pendingLeft == 0 { pendingLeft = max(0, c.levelPendingHops) + 1 }
        }
        if pendingLeft > 0 && levelOK {
            let onsetS = estimateOnset(hopEnd: hopEnd)
            if Double(onsetS - lastOnset) > c.refractorySeconds * sampleRate {
                lastOnset = onsetS
                armed = false
                fired = true
                kickCount &+= 1
                var ev = pending
                ev.sequence = kickCount
                ev.onsetSample = onsetS
                ev.reportSample = hopEnd
                ev.latencySeconds = Double(hopEnd - onsetS) / sampleRate
                ev.confidence = clamp01(1 - ev.threshold / max(ev.onset, 1e-3))
                ev.intensity = clamp01((e - (reference - 24)) / 24)
                ev.energyDB = e
                lastEvent = ev
                pulse = 1
            }
            pendingLeft = 0
        } else if pendingLeft > 0 {
            pendingLeft -= 1   // the wait never extends: at most `levelPendingHops` hops after the first candidate hop
        }
        // Window update (after the decision).
        onsetWin[winPos] = o
        energyWin[winPos] = e
        winPos = (winPos + 1) % winN
        winFill = min(winFill + 1, winN)
        hopIndex &+= 1
        trace.hopEnd = hopEnd; trace.fluxLowDB = fluxLo; trace.fluxHighDB = fluxHi; trace.energyDB = e; trace.derivativeDB = d; trace.fluxDB = flux; trace.clickDB = cl
        trace.amplitudeDB = amp; trace.onset = o; trace.threshold = thr; trace.reference = reference; trace.armed = armed
        trace.kick = fired
        return fired
    }

    /// Attack start from the main band's envelope over the last 4 hops (same method as BandOnsetDetector): the first
    /// block of the run of blocks ≥ 25 % of the peak block that ends at the peak.
    private func estimateOnset(hopEnd: Int64) -> Int64 {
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
        return min(hopEnd, hopEnd - Int64(histLen) + Int64(first * block))
    }
}
