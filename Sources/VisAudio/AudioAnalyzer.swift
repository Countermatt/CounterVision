// Feature extraction. Runs on the analysis thread (never the IO thread). Deterministic and offline-capable:
// the only inputs are mono Float blocks and the host time of each block's first sample.
// All buffers are preallocated in `init`; `process` does not allocate.
//
// Signal flow per hop (hop = 256 samples at 44.1/48 kHz ≈ 5.3–5.8 ms):
//   raw hop ─┬─ level meter (pre-AGC dBFS) ─ AGC gain (slow, with slow-release limiter)
//            ├─ LP 180 Hz (4th order)        ─ kick  gate ─┐
//            ├─ BP 1.5–6 kHz                 ─ snare gate ─┼─ coincidence rules ─ kick / snare / hat
//            ├─ HP 7 kHz                     ─ hat   gate ─┘          │
//            ├─ short FFT (512, Hann): mid-band flux (distorted-kick support), broadband flux (tempo ODF)
//            └─ long FFT (2048, Hann): bands sub…air, acid (resonant peak + sweep)
//                                     beat tracker ◀── onset impulses + broadband flux
//                                                  ◀── kick confirmations (50 ms later: pitch drop in the kick
//                                                      band, unlike 303/bass notes) — evidence for lost lock / cuts
//
// Attack/release times (contract for consumers):
//   bands       attack 10 ms,  release 150 ms
//   rms         attack 10 ms,  release 100 ms;  peak instant / release τ 150 ms
//   kick env    instant, exponential decay τ = 90 ms;  snare τ = 120 ms;  hat τ = 50 ms
//   acid        attack 80 ms,  release 400 ms;  acidSweepRate smoothed τ ≈ 150 ms (+60 ms position smoothing)
//   AGC         loudness τ = 3 s (0.3 s during the first second of signal), gain up ≤ 6 dB/s (60 dB/s while
//               acquiring), down ≤ 20 dB/s; limiter instant (post-gain peak ≤ 1) with the 6 dB/s release;
//               frozen while silent
//   meter       instant attack, 20 dB/s release
//   tempo conf  per expected beat: conf += 0.35·(hit − conf); < 0.3 after 3 missed beats (0.7–1.2 s at
//               150–260 BPM, longer when stray on-grid onsets remain, e.g. a 303 line: measured 1.4–1.7 s)
import Accelerate
import VisCore

public struct AnalyzerConfiguration: Sendable, Equatable {
    public var sampleRate: Double
    /// Analysis hop in samples (≤ 512 at 48 kHz). Default 256 up to 48 kHz, 512 at 88.2/96 kHz, 1024 at 176.4/192 kHz
    /// (≈ 5.3–5.8 ms at every rate: `defaultHopSize`).
    public var hopSize: Int
    public var beat: BeatTrackerConfiguration
    /// Kick-transient detector settings (KickTransientDetector, KICK_DETECTION.md).
    public var kickDetector = KickDetectorConfiguration()
    /// Which detector drives `kickHitCount` (visual triggers only; the clock always uses its own detector).
    public var kickHitSource: KickHitSource = .classic
    /// AGC target RMS after gain (linear, 0.25 ≈ −12 dBFS).
    public var agcTargetRMS: Float = 0.25
    /// Maximum AGC gain (dB). The rekordbox master tap sits at ≈ −30…−19 dBFS RMS.
    public var agcMaxGainDB: Float = 50
    /// Below this (pre-AGC, dBFS, held 250 ms) the input counts as silent.
    public var silenceThresholdDBFS: Float = -65

    public static func defaultHopSize(sampleRate: Double) -> Int {
        sampleRate > 100_000 ? 1024 : (sampleRate > 50_000 ? 512 : 256)
    }

    public init(sampleRate: Double, beat: BeatTrackerConfiguration = .init()) {
        self.sampleRate = sampleRate
        self.hopSize = Self.defaultHopSize(sampleRate: sampleRate)
        self.beat = beat
    }
}

public final class AudioAnalyzer {
    /// Delay from an onset to the hop in which it is *reported* (timestamps are compensated; these are
    /// for the latency report).
    public enum Timing {
        /// Kick: onset → hop end of the hop in which it is published. Measured on synthetic distorted
        /// kicks at 44.1 kHz (LatencyMeasurementTests): p50 7.4 ms, max 11.3 ms (≤ 2 hops).
        public static let kickReportDelaySeconds = 0.0113
        /// Snare/hat: gate + a 2-hop hold for the kick-coincidence check. Measured p50 14 ms, max 16.7 ms.
        public static let percReportDelaySeconds = 0.0167
    }

    public let configuration: AnalyzerConfiguration
    public let sampleRate: Double
    public let hop: Int
    public private(set) var features = AudioFeatures()
    public private(set) var hopCount = 0
    /// Diagnostics (tests/UI): onset host times of the latest snare and hat (compensated like kicks).
    public private(set) var lastSnareHostTime: UInt64 = 0
    public private(set) var lastHatHostTime: UInt64 = 0
    /// Acid diagnostics: prominence (dB) of the best resonant peak and its frequency.
    public private(set) var acidProminenceDB: Float = 0
    public private(set) var acidPeakHz: Float = 0
    public let beatTracker: BeatTracker
    /// Offset so `audioGridEpoch` keeps increasing across analyzer rebuilds (sample-rate change).
    private var epochBase: UInt32 = 0

    private let longN: Int
    private let shortN: Int
    private let dt: Double
    private let ticksPerSecond: Double

    private let history: UnsafeMutablePointer<Float>   // last longN raw samples
    private let hopBuf: UnsafeMutablePointer<Float>
    private var hopFill = 0
    private let longFFT: SpectrumAnalyzer
    private let shortFFT: SpectrumAnalyzer
    private let prevLogMag: UnsafeMutablePointer<Float>
    private let logMag: UnsafeMutablePointer<Float>
    private let acidEnv: UnsafeMutablePointer<Float>

    private var samplesIn: Int64 = 0
    private var blockStartSample: Int64 = 0
    private var blockStartHost: Double = 0

    // Level / AGC
    private var slowMS: Float = 0
    private var gainDB: Float = 0
    private var signalSeconds: Double = 0
    private var silentSeconds: Double = 10
    private var meterDB: Float = -120
    private var rmsSm: Float = 0
    private var peakSm: Float = 0
    private var bandSm: (Float, Float, Float, Float, Float) = (0, 0, 0, 0, 0)

    private let bandLo: (Int, Int, Int, Int, Int)
    private let bandHi: (Int, Int, Int, Int, Int)
    private let bandOct: (Float, Float, Float, Float, Float)

    // Percussion
    private let kickDet: BandOnsetDetector
    /// Upper kick band (60–180 Hz), above the sub: a kick whose sub (30–60 Hz) is a loud, continuous, side-chained
    /// bass ducking exactly at the kick ("Lobotomie", Neurotribe, 2026-11-28) shows no rise in the full < 180 Hz band
    /// (the sub's dip cancels the kick's rise), but a clear ~20 dB one here. Either band can start a kick.
    private let kickHiDet: BandOnsetDetector
    /// Kick-transient detector (2026-11-30, prompt.md / KICK_DETECTION.md): runs every hop (diagnostics:
    /// `kickTransientTrace`, `kickTransientCount`); drives `kickHitCount` when `kickHitSource` is `.transient` / `.both`.
    private let kickTransient: KickTransientDetector
    private let kickHitSource: KickHitSource
    public var kickTransientTrace: KickDetectorTrace { kickTransient.trace }
    public var kickTransientCount: UInt32 { kickTransient.kickCount }
    /// Last 3 onsets found by the full-band kick detector (sample indices, oldest first): the upper band only stands
    /// in while the full band is (nearly) blind — at most 1 kick in the last `upperKickAfterSeconds` (half-time / dnb
    /// patterns give ≥ 2 per 2 s, so it never adds hits there; one stray full-band hit doesn't switch it off).
    /// Starts "recent" (not blind): after a start / reset the upper band waits ≥ 2 s of real full-band blindness, so it
    /// never fires on a track's first snares / bass notes before the full band has had a chance (dnb lock time).
    private var fullBandKicks: (Int64, Int64, Int64) = (0, 0, 0)
    static let upperKickAfterSeconds = 2.0
    /// Visual kick hits (`kickHitCount`): last hit (sample index), minimum gap, rise and loudness window.
    private var lastKickHit: Int64 = -1_000_000_000
    static let kickHitGapSeconds = 0.07
    static let kickHitRiseDB: Float = 5
    static let kickHitWindowDB: Float = 18
    static let kickHitQuietSeconds = 1.5
    /// Last 2 strict kick onsets (oldest first) for the "strict detector quiet" gate of the loose hits.
    private var strictKicks: (Int64, Int64) = (-1_000_000_000, -1_000_000_000)
    /// `kickPulse` decay per hop (τ 90 ms).
    private let kickPulseDecay: Float
    /// Slow average of the sub band (LP 90 Hz, pre-AGC dB, τ ≈ 0.75 s): the upper band only stands in under a loud,
    /// continuous sub — the masking case — not in every kickless breakdown (rt-review 2026-11-28 S2).
    private var subAvgDB: Float = -120
    static let upperKickSubWindowDB: Float = 10
    private let snareDet: BandOnsetDetector
    private let hatDet: BandOnsetDetector
    private let midRange: Range<Int>
    private let highRange: Range<Int>      // short-FFT bins 1.5–6 kHz: a kick's beater click / distortion burst
    private let airRange: Range<Int>       // short-FFT bins ≥ 7 kHz: hats (air)
    private var highMean: Float = 0
    /// Recent hat / snare(clap) detector candidates (sample positions), for the click-coincidence rule.
    private var hatCands: (Int64, Int64, Int64, Int64) = (Int64.min / 2, Int64.min / 2, Int64.min / 2, Int64.min / 2)
    private var snareCands: (Int64, Int64, Int64, Int64) = (Int64.min / 2, Int64.min / 2, Int64.min / 2, Int64.min / 2)
    /// Non-silent signal (s) since init / `resetShortState`: the click's flux mean needs ~1.5 s to mean anything.
    private var clickWarmup: Double = 0
    private var midMean: Float = 0
    private var broadMean: Float = 0
    /// Snare-/hat-band level (pre-AGC dB) measured at kick onsets: what a kick alone puts into those bands.
    private var kickSpillSnare: Float = -120
    private var kickSpillHat: Float = -120

    private struct Pending { var onset: Int64; var level: Float; var ref: Float; var active: Bool }
    private var pendingSnare = Pending(onset: 0, level: 0, ref: 0, active: false)
    private var pendingHat = Pending(onset: 0, level: 0, ref: 0, active: false)
    private var lastSnareCandidate: Int64 = -1_000_000
    private let coincide: Int64
    private let snareHatBalanceDB: Float = 8
    private let snareNoiseSpanDB: Float = 20
    private let snareBWdB: Float
    private let hatBWdB: Float

    // Kick confirmation for the beat tracker: is the kick band still up 30–95 ms after the onset?
    // Kick confirmation = NOT A GATED NOTE. Over the 95 ms after a kick-band onset, a kick's body only decays
    // (fast or slow, possibly with other sound filling in). A gated 303/bass note in the kick band dips at its
    // gate end and comes back with the next note: dip ≥ 6 dB below the peak, then a return to within 6 dB of the
    // peak (and ≥ 6 dB above the dip) ⇒ rejected. Quieter sounds after the kick (a rolling bass or a 303 line
    // > 6 dB down) don't reject it. Uses the per-hop kick-band power ring (2-hop means), so a following kick-band onset
    // never aborts the check. Limits: a tied/legato 303 note (no gap) in the kick band, or a bass note within
    // 6 dB of the kick on the next 16th, are judged wrongly (the first confirms, the second rejects the kick).
    // Second test, KICK SHAPE (pitch drop): share of the kick band below 90 Hz (LP 90 ring), averaged over the
    // hops ending 40–95 ms after the onset minus over hops 2–3 (≈ 6–17 ms). A kick's body sweeps down
    // (≈ 150 → 55 Hz): +5…+14 dB. A sustained/legato bass note keeps its pitch: ≈ 0…+3.5 dB. Only kick-shaped hits
    // may move the grid's identity (see `BeatTracker.confirmKick`). Limit: a tied note sliding down an octave
    // inside the window, or a kick with almost no pitch envelope, is judged wrongly.
    private struct KickCheck { var onset: Int64; var peak: Float; var active: Bool; var count: UInt32 = 0 }
    private var kickCheck = KickCheck(onset: 0, peak: -120, active: false)
    private var kickPow: (Float, Float, Float) = (0, 0, 0)
    private var kickBodyDB: Float = -120
    /// Hops in the kick-check ring: ≥ 110 ms (the 95 ms check + the hop before the onset + reporting slack) at any
    /// sample rate / hop size (24 = the 44.1/48 kHz value with 256-sample hops; ≈ 24 at 192 kHz / 1024 too — the
    /// formula would need 44 at 192 kHz / 512). Set at init.
    private let kickRingSize: Int
    /// Hops ending ≤ ~17 ms after the onset (the attack; hops 2… of it are the "early" pitch window).
    private let kickAttackHops: Int
    private let contScale: Float
    private let ringLow: UnsafeMutablePointer<Float>    // per hop: kick-band (LP 180) mean power, pre-AGC
    private let ringEnd: UnsafeMutablePointer<Int64>    // per hop: sample index after the hop
    private let ringSub: UnsafeMutablePointer<Float>    // per hop: sub band (LP 90) mean power, pre-AGC
    private let ringHigh: UnsafeMutablePointer<Float>   // per hop: 1.5–6 kHz log flux / its 1.5 s mean (click detector)
    private let ringHighAbs: UnsafeMutablePointer<Float> // per hop: 1.5–6 kHz log flux (absolute, post-AGC)
    private let ringAirAbs: UnsafeMutablePointer<Float>  // per hop: ≥ 7 kHz log flux (absolute, post-AGC)
    private let ringMidNorm: UnsafeMutablePointer<Float> // per hop: 150 Hz–2 kHz flux / its mean
    private let subFilter: BiquadFilter                 // LP 90 Hz (4th order) for the pitch-drop test
    private let subBuf: UnsafeMutablePointer<Float>     // hop scratch for the sub filter
    /// Diagnostics: pitch drop (dB) of the last checked kick-band onset (sub/kick-band ratio, late − early).
    public private(set) var lastKickPitchDropDB: Float = 0
    /// Verdict of the last finished kick check (POD, `sequence` increments per check). Read it from the `onHop`
    /// callback (same thread) and copy it into an off-thread log to collect real-track pitch-drop data.
    public private(set) var lastKickCheck = KickCheckReport()
    /// Rolling pitch-drop diagnostics: the last `dropStatsSize` measured kick-band hits (not gated notes, with pitch
    /// evidence). Fixed ring + fixed sort scratch, allocated in `init` (no per-hop allocation).
    private static let dropStatsSize = 32
    private let dropRing: UnsafeMutablePointer<Float>
    private let dropSorted: UnsafeMutablePointer<Float>
    private var dropCount = 0
    private var dropPos = 0
    /// Minimum pitch drop for a "kick-shaped" hit. Measured on the synthetic material (TrackerEval kick styles):
    /// kicks ≥ 4.7 dB (median ≈ 10), sustained bass notes 40–90 Hz ≤ 3.5 dB, ungated 303 notes ≤ 5.2 dB (rare).
    /// 2026-11-22: lowered to 2.5 dB at the user's request (real kicks failed 4.0 dB on the rig), so sustained bass
    /// notes (≤ 3.5 dB) and some 303 notes now pass too — see KickShapeThresholds.swift and FEATURES.md A7.
    static var kickPitchDropDB: Float { KickShapeThresholds.shapedDropDB }   // tuned in KickShapeThresholds.swift
    /// Strong shape (user decision 2026-11-22): only kick-shaped hits with at least this pitch drop count for the kick
    /// flags (`audioGridKickShapedSinceSeed`, `audioGridKickConfirmed`). Measured (PitchDropDistributionTests): real kicks
    /// over all synthetic styles p5 7.0 / p10 7.6 / median 10.1 dB (≥ 6.5 on 97 % of hits); off-beat bass + hat hits
    /// ≥ 6.5 dB on 8 % (≥ 4 dB on 28 %).
    /// 2026-11-22 (later): lowered to 4.0 dB at the user's request, so ~28 % of off-beat bass + hat hits now count as
    /// strong (masked-kick off-beat lock re-opened; documented in FEATURES.md A7).
    static var kickStrongDropDB: Float { KickShapeThresholds.strongDropDB }  // tuned in KickShapeThresholds.swift
    /// Minimum 1.5–6 kHz flux ratio (vs its 1.5 s mean) in the click window — the hop containing a kick-band onset and
    /// one hop either side (≈ ±6–12 ms, plus the 11.6 ms short-FFT window's smear) — for a "click" (beater /
    /// distortion transient). Measured on the synthetic set (pass 12 band): loud kicks ≥ 4.7, clean min 1.9 (median
    /// 4.5), flat-sweep kicks median 3.3–4.6 (≈ 60 % pass); bass notes with hats / 16th hats ≤ 2.2.
    static let kickClickRatio: Float = 3
    /// …and an absolute floor on that flux (post-AGC log-magnitude change per bin): with nothing in the band (a bass
    /// over a sine pad, unmastered) the ratio's denominator is ~0 and a note's 4 ms attack reads ratio 4–12 at an
    /// absolute flux of only 0.001–0.002. Kicks: ≥ 0.03, loud kicks ≥ 0.14; bass + hats ≤ 0.03.
    static let kickClickFlux: Float = 0.02
    /// Click band balance: 1.5–6 kHz flux / ≥ 7 kHz flux of the click window must lie here (see `finishKickCheck`).
    static let kickClickMidAir: ClosedRange<Float> = 0.4...4
    private var ringPos = 0                             // next slot = oldest entry
    /// Diagnostics: true if the last checked kick-band onset was rejected as a gated note.
    public private(set) var lastKickRejectedAsNote = false

    // Acid
    private let acidLoBin: Int, acidHiBin: Int, acidEnvLo: Int, acidEnvHi: Int, acidW: Int
    private var acidSm: Float = 0
    private var acidPosSm: Float = 0
    private var acidPosPrev: Float = 0
    private var acidPosValid = false
    private var acidRateSm: Float = 0

    public init(configuration: AnalyzerConfiguration) {
        self.configuration = configuration
        // Clamp before any Int() below (a NaN / 0 / absurd rate must not trap; 8–768 kHz covers every CoreAudio rate).
        let srIn = configuration.sampleRate
        let sr = srIn.isFinite ? min(768_000, max(8_000, srIn)) : 48_000
        sampleRate = sr
        hop = max(32, min(configuration.hopSize, 1024))
        let srScale = sr > 100_000 ? 4 : (sr > 50_000 ? 2 : 1)   // FFT windows keep their length in ms
        longN = 2048 * srScale
        shortN = 512 * srScale
        dt = Double(hop) / sr
        ticksPerSecond = Double(HostTime.host(seconds: 1000)) / 1000

        history = .allocate(capacity: longN); history.initialize(repeating: 0, count: longN)
        hopBuf = .allocate(capacity: hop); hopBuf.initialize(repeating: 0, count: hop)
        longFFT = SpectrumAnalyzer(size: longN)
        shortFFT = SpectrumAnalyzer(size: shortN)
        prevLogMag = .allocate(capacity: shortN / 2); prevLogMag.initialize(repeating: 0, count: shortN / 2)
        logMag = .allocate(capacity: shortN / 2); logMag.initialize(repeating: 0, count: shortN / 2)
        acidEnv = .allocate(capacity: longN / 2); acidEnv.initialize(repeating: 0, count: longN / 2)

        let lN = longN
        let longBinHz = sr / Double(lN)
        func lo(_ hz: Double) -> Int { max(1, Int((hz / longBinHz).rounded(.up))) }
        func hi(_ hz: Double) -> Int { min(lN / 2, Int((hz / longBinHz).rounded(.up))) }   // exclusive
        bandLo = (lo(20), lo(60), lo(250), lo(2000), lo(8000))
        bandHi = (hi(60), hi(250), hi(2000), hi(8000), hi(16000))
        bandOct = (Float(log2(3.0)), Float(log2(250.0 / 60)), 3, 2, 1)

        let sN = shortN
        let shortBinHz = sr / Double(sN)
        midRange = max(1, Int((150 / shortBinHz).rounded()))..<min(sN / 2, Int((2000 / shortBinHz).rounded()))
        highRange = min(sN / 2 - 1, Int((1500 / shortBinHz).rounded()))..<min(sN / 2, Int((6000 / shortBinHz).rounded()))
        airRange = min(sN / 2 - 1, Int((7000 / shortBinHz).rounded()))..<sN / 2

        var kp = BandOnsetDetector.Params()
        // Slow reference decay keeps bass/acid notes gated through a breakdown of several seconds.
        kp.riseDB = 6; kp.aboveRecentDB = 2; kp.refWindowDB = 6; kp.refractorySeconds = 0.060; kp.refDecayDBPerSecond = 1.5
        kp.biasSeconds = 0.0024   // LP 180 Hz group delay ≈ 2.4 ms (calibrated on synthetic kicks)
        kickDet = BandOnsetDetector(filter: .butterworthLowpass4(cutoff: 180, sampleRate: sr),
                                    hop: hop, sampleRate: sr, params: kp)
        var khp = kp
        khp.biasSeconds = 0.0045   // BP 60–180 Hz group delay (estimate; refined onset within a few ms)
        // In this band such kicks climb ~7 dB over ~50 ms in two bumps (not a 6 dB jump within 3 hops): see
        // `upperKick` for the slower rise test; the window admits the first bump (~8 dB below the peak).
        khp.refWindowDB = 10
        kickHiDet = BandOnsetDetector(filter: .butterworthBandpass(low: 60, high: 180, sampleRate: sr),
                                      hop: hop, sampleRate: sr, params: khp)
        kickTransient = KickTransientDetector(configuration: configuration.kickDetector, sampleRate: sr, hop: hop)
        kickHitSource = configuration.kickHitSource
        kickPulseDecay = expf(-Float(Double(hop) / sr) / 0.09)
        var sp = BandOnsetDetector.Params()
        sp.riseDB = 6; sp.aboveRecentDB = 2; sp.refWindowDB = 12; sp.refractorySeconds = 0.050
        sp.minLevelDB = -60; sp.biasSeconds = 0.0005
        snareDet = BandOnsetDetector(filter: .butterworthBandpass(low: 1500, high: 6000, sampleRate: sr),
                                     hop: hop, sampleRate: sr, params: sp)
        var hp = BandOnsetDetector.Params()
        hp.riseDB = 6; hp.aboveRecentDB = 2; hp.refWindowDB = 15; hp.refractorySeconds = 0.030
        hp.minLevelDB = -65; hp.biasSeconds = 0.0003
        hatDet = BandOnsetDetector(filter: .butterworthHighpass4(cutoff: min(7000, sr * 0.4), sampleRate: sr),
                                   hop: hop, sampleRate: sr, params: hp)
        coincide = Int64(0.015 * sr)
        snareBWdB = Float(10 * log10(4500.0))
        hatBWdB = Float(10 * log10(max(1000, sr / 2 - min(7000, sr * 0.4))))

        acidEnvLo = max(1, Int((100 / longBinHz).rounded()))
        acidEnvHi = min(longN / 2 - 2, Int((5000 / longBinHz).rounded()))
        acidLoBin = max(acidEnvLo + 1, Int((200 / longBinHz).rounded(.up)))
        acidHiBin = min(acidEnvHi - 1, Int((4000 / longBinHz).rounded()))
        acidW = max(2, Int((90 / longBinHz).rounded()))

        beatTracker = BeatTracker(frameRate: sr / Double(hop), configuration: configuration.beat)
        let n = max(24, Int((0.11 * sr / Double(hop)).rounded(.up)) + 2)
        kickRingSize = n
        contScale = Float(min(1, 172.27 / (sr / Double(hop))))
        kickAttackHops = max(3, Int((0.0174 * sr / Double(hop)).rounded()))
        ringLow = .allocate(capacity: n); ringLow.initialize(repeating: 0, count: n)
        ringEnd = .allocate(capacity: n); ringEnd.initialize(repeating: Int64.min / 2, count: n)
        ringSub = .allocate(capacity: n); ringSub.initialize(repeating: 0, count: n)
        ringHigh = .allocate(capacity: n); ringHigh.initialize(repeating: 0, count: n)
        ringHighAbs = .allocate(capacity: n); ringHighAbs.initialize(repeating: 0, count: n)
        ringAirAbs = .allocate(capacity: n); ringAirAbs.initialize(repeating: 0, count: n)
        ringMidNorm = .allocate(capacity: n); ringMidNorm.initialize(repeating: 0, count: n)
        subFilter = .butterworthLowpass4(cutoff: 90, sampleRate: sr)
        subBuf = .allocate(capacity: hop); subBuf.initialize(repeating: 0, count: hop)
        dropRing = .allocate(capacity: Self.dropStatsSize); dropRing.initialize(repeating: 0, count: Self.dropStatsSize)
        dropSorted = .allocate(capacity: Self.dropStatsSize); dropSorted.initialize(repeating: 0, count: Self.dropStatsSize)
    }

    deinit {
        history.deallocate(); hopBuf.deallocate()
        prevLogMag.deallocate(); logMag.deallocate(); acidEnv.deallocate()
        ringLow.deallocate(); ringEnd.deallocate(); ringSub.deallocate(); ringHigh.deallocate(); ringHighAbs.deallocate(); ringAirAbs.deallocate(); ringMidNorm.deallocate(); subBuf.deallocate()
        dropRing.deallocate(); dropSorted.deallocate()
    }

    /// Feeds a block of mono samples. `firstSampleHostTime` = host time of `samples[0]` (already
    /// latency-compensated by the caller). Calls `onHop` once per completed hop with the new features.
    public func process(_ samples: UnsafePointer<Float>, count: Int, firstSampleHostTime: UInt64,
                        onHop: (AudioFeatures) -> Void) {
        blockStartSample = samplesIn
        blockStartHost = Double(firstSampleHostTime)
        var i = 0
        while i < count {
            let n = min(hop - hopFill, count - i)
            // Sanitise (non-finite → 0, clamp ±4): one bad sample must not poison the analysis.
            for j in 0..<n { hopBuf[hopFill + j] = ChannelRouter.sanitize(samples[i + j]) }
            hopFill += n
            i += n
            samplesIn += Int64(n)
            if hopFill == hop {
                hopFill = 0
                analyzeHop()
                onHop(features)
            }
        }
    }

    /// Call after a gap in the audio (new source, or a session with a real-time gap): resets the beat
    /// tracker (BPM reads 0 until it re-locks, ~3 s), all filters, onset histories, flux means and the
    /// meter. AGC gain and the onset counters (monotonic) are kept.
    public func resetForDiscontinuity() {
        beatTracker.reset()
        resetShortState()
        features.audioBPM = 0; features.audioTempoConfidence = 0; features.audioBeatHostTime = 0
        features.audioBeatLocked = false; features.audioCoasting = false
        features.audioGridEpoch = epochBase &+ UInt32(truncatingIfNeeded: beatTracker.seedCount)
        features.audioGridKickConfirmed = false
        features.audioGridKickShapedSinceSeed = false
    }

    /// Filters, onset histories, flux means, meter: everything with a memory of a few hops. Keeps tempo.
    private func resetShortState() {
        kickDet.reset(); kickHiDet.reset(); snareDet.reset(); hatDet.reset()
        kickDet.lastOnset = samplesIn - 1_000_000; snareDet.lastOnset = kickDet.lastOnset; hatDet.lastOnset = kickDet.lastOnset
        fullBandKicks = (samplesIn, samplesIn, samplesIn); subAvgDB = -120; lastKickHit = kickDet.lastOnset; strictKicks = (-1_000_000_000, -1_000_000_000)
        kickTransient.reset()
        pendingSnare.active = false; pendingHat.active = false
        kickCheck.active = false; kickPow = (0, 0, 0); kickBodyDB = -120
        ringEnd.update(repeating: Int64.min / 2, count: kickRingSize)
        ringLow.update(repeating: 0, count: kickRingSize)
        ringSub.update(repeating: 0, count: kickRingSize)
        ringHigh.update(repeating: 0, count: kickRingSize)
        ringHighAbs.update(repeating: 0, count: kickRingSize)
        ringAirAbs.update(repeating: 0, count: kickRingSize)
        ringMidNorm.update(repeating: 0, count: kickRingSize)
        clickWarmup = 0
        hatCands = (Int64.min / 2, Int64.min / 2, Int64.min / 2, Int64.min / 2); snareCands = hatCands
        subFilter.reset()
        history.update(repeating: 0, count: longN)
        prevLogMag.update(repeating: 0, count: shortN / 2)
        // Keep `hopFill` (review A1): the partial hop's samples are already counted in `samplesIn`, so dropping
        // them would shift every later onset (`sample / hop`) against the tracker's `frameIndex`. Zero them
        // instead: the hop completes at the right sample, its old-source / pre-gap part reads as silence.
        hopBuf.update(repeating: 0, count: hop)
        midMean = 0; broadMean = 0; highMean = 0
        meterDB = -120
        acidPosValid = false; acidRateSm = 0
    }

    /// The caller dropped `count` samples (analysis stalled; ring backlog skipped). Advances the sample
    /// axis and the beat tracker's frame axis by the gap, resets short-memory state, keeps the tempo.
    /// Keeps `samplesIn == beatTracker.frameIndex * hop + hopFill` (review A1): the gap's whole hops become
    /// empty tracker frames, the remainder stays in `hopBuf` as zeros (real samples follow it in `process`).
    public func skip(samples count: Int) {
        guard count > 0 else { return }
        let total = hopFill + count
        samplesIn += Int64(count)
        resetShortState()               // zeroes hopBuf, keeps hopFill
        hopFill = total % hop
        beatTracker.advanceEmpty(frames: total / hop)
    }

    /// Host time of the next sample `process` will receive, extrapolated from the last block's stamp
    /// (continuous session handover: the old session's unread tail is stamped from this). 0 before any block.
    public var nextSampleHostTime: UInt64 {
        guard blockStartHost > 0 else { return 0 }
        return host(atSample: Double(samplesIn))
    }

    /// Tests: the analyzer's sample axis. Invariant: `samplesIn == beatTracker.frameIndex * hop + hopFill`
    /// (onsets are handed to the tracker as `sample / hop`, so the two axes must never drift apart).
    var debugAxis: (samplesIn: Int64, hopFill: Int) { (samplesIn, hopFill) }

    /// Continue the monotonic onset counters and last kick time from a previous analyzer (sample-rate
    /// change rebuilds the analyzer; consumers rely on counters only ever increasing).
    public func carryOver(from previous: AudioFeatures) {
        features.kickCount = previous.kickCount
        features.snareCount = previous.snareCount
        features.hatCount = previous.hatCount
        features.lastKickHostTime = previous.lastKickHostTime
        features.kickHitCount = previous.kickHitCount
        features.lastKickHitHostTime = previous.lastKickHitHostTime
        // New analyzer = new tracker: continue the epoch and count the rebuild as a re-seed.
        epochBase = previous.audioGridEpoch &+ 1
        features.audioGridEpoch = epochBase
    }

    /// Convenience for Swift arrays (tests / offline).
    public func process(_ samples: [Float], firstSampleHostTime: UInt64, onHop: (AudioFeatures) -> Void) {
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            process(base, count: buf.count, firstSampleHostTime: firstSampleHostTime, onHop: onHop)
        }
    }

    @inline(__always) private func host(atSample s: Double) -> UInt64 {
        let h = blockStartHost + (s - Double(blockStartSample)) / sampleRate * ticksPerSecond
        return h.isFinite && h > 0 ? UInt64(min(h, 1.8e19)) : 0
    }

    // MARK: - Per hop

    private func analyzeHop() {
        hopCount += 1
        let hopEnd = samplesIn
        let nHop = vDSP_Length(hop)

        history.update(from: history + hop, count: longN - hop)
        (history + longN - hop).update(from: hopBuf, count: hop)

        // ---- Level + AGC ----
        var hopMS: Float = 0, hopPeak: Float = 0
        vDSP_measqv(hopBuf, 1, &hopMS, nHop)
        vDSP_maxmgv(hopBuf, 1, &hopPeak, nHop)
        let hopDB = dB(hopMS)
        meterDB = max(hopDB, meterDB - Float(20 * dt))
        if !meterDB.isFinite { meterDB = -120 }
        let loud = hopDB > configuration.silenceThresholdDBFS
        if loud { silentSeconds = 0 } else { silentSeconds += dt }
        let silent = silentSeconds >= 0.25
        if loud {
            let acquiring = signalSeconds < 1
            signalSeconds += dt
            if slowMS <= 0 { slowMS = hopMS }
            slowMS += onePole(acquiring ? 0.3 : 3.0, dt) * (hopMS - slowMS)
            if !slowMS.isFinite || slowMS < 0 { slowMS = hopMS.isFinite ? hopMS : 0 }
            let desiredDB = min(configuration.agcMaxGainDB,
                                max(-6, 20 * log10f(configuration.agcTargetRMS) - dB(slowMS)))
            let up = Float((acquiring ? 60 : 6) * dt), down = Float(20 * dt)
            if gainDB < desiredDB { gainDB = min(desiredDB, gainDB + up) } else { gainDB = max(desiredDB, gainDB - down) }
            if hopPeak > 0, hopPeak * powf(10, gainDB / 20) > 1 { gainDB = -20 * log10f(hopPeak) }
            gainDB = gainDB.isFinite ? min(configuration.agcMaxGainDB, max(-20, gainDB)) : 0
        } else if silent {
            signalSeconds = 0
        }
        let g = powf(10, gainDB / 20)
        let g2 = g * g

        // ---- Short FFT: mid + broadband log flux ----
        shortFFT.analyze(history + longN - shortN)
        let sBins = shortN / 2
        var gamma = 100 * g
        vDSP_vsmul(shortFFT.magnitude, 1, &gamma, logMag, 1, vDSP_Length(sBins))
        var one: Float = 1
        vDSP_vsadd(logMag, 1, &one, logMag, 1, vDSP_Length(sBins))
        var nb = Int32(sBins)
        vvlog10f(logMag, logMag, &nb)
        var midF: Float = 0, broadF: Float = 0, highF: Float = 0, airF: Float = 0
        for k in 1..<sBins {
            let d = logMag[k] - prevLogMag[k]
            if d > 0 {
                broadF += d
                if midRange.contains(k) { midF += d }
                if highRange.contains(k) { highF += d }
                if airRange.contains(k) { airF += d }
            }
        }
        midF /= Float(midRange.count); broadF /= Float(sBins - 1); highF /= Float(max(1, highRange.count)); airF /= Float(max(1, airRange.count))
        prevLogMag.update(from: logMag, count: sBins)
        if !silent {
            let a = onePole(1.5, dt)
            midMean += a * (midF - midMean)
            broadMean += a * (broadF - broadMean)
            highMean += a * (highF - highMean)
            clickWarmup += dt
            if !highMean.isFinite { highMean = 0 }
            if !midMean.isFinite { midMean = 0 }
            if !broadMean.isFinite { broadMean = 0 }
        }
        let midNorm = midF / (midMean + 1e-4)
        let highNorm = highF / (highMean + 1e-4)

        // ---- Kick ----
        kickDet.step(hopBuf, gain2: g2)
        kickHiDet.step(hopBuf, gain2: g2)
        // Kick-band body level: 3-hop mean power (≈ one 55 Hz period, so the sine phase doesn't modulate it).
        kickPow = (kickPow.1, kickPow.2, kickDet.rawLevel > -119 ? powf(10, kickDet.rawLevel / 10) : 0)
        kickBodyDB = dB((kickPow.0 + kickPow.1 + kickPow.2) / 3)
        ringLow[ringPos] = kickPow.2
        subFilter.process(hopBuf, subBuf, count: hop)
        var subMS: Float = 0
        vDSP_measqv(subBuf, 1, &subMS, vDSP_Length(hop))
        ringSub[ringPos] = subMS.isFinite ? subMS : 0
        if subMS.isFinite {
            let sd = dB(subMS)
            subAvgDB = subAvgDB < -119 ? sd : subAvgDB + Float(onePole(0.75, dt)) * (sd - subAvgDB)
        }
        ringHigh[ringPos] = highNorm.isFinite ? highNorm : 0
        ringHighAbs[ringPos] = highF.isFinite ? highF : 0
        ringAirAbs[ringPos] = airF.isFinite ? airF : 0
        ringMidNorm[ringPos] = midNorm.isFinite ? midNorm : 0
        ringEnd[ringPos] = hopEnd
        ringPos = (ringPos + 1) % kickRingSize
        kickDet.updateRef(with: kickDet.rawLevel, dt: dt)
        kickHiDet.updateRef(with: kickHiDet.rawLevel, dt: dt)
        // Kick-transient detector (visual hits when selected, see `kickHitSource`; counted after the classic hits).
        let transientKick = kickTransient.process(hopBuf, hopEnd: hopEnd)
        let classicHits = kickHitSource != .transient
        features.kickPulse *= kickPulseDecay
        if !silent {
            let strong = kickDet.isCandidate()
            // Heavily distorted kicks: weaker low-band rise but a simultaneous broadband (mid) burst.
            let distorted = !strong && kickDet.rise >= 3 && kickDet.aboveRecent >= 2
                && kickDet.rawLevel >= kickDet.ref - 4 && kickDet.level > kickDet.params.minLevelDB && midNorm >= 2
            // Upper band only while the full band has been blind for a while (masking sub), and with a slower rise
            // test: ≥ 6 dB over the last 8 hops (~43 ms) instead of 3 (measured on "Lobotomie": 22–24 of 31 kicks
            // instead of 11 with the 3-hop test; the rest are real gaps in the music).
            let fullBandBlind = Double(hopEnd - fullBandKicks.1) > Self.upperKickAfterSeconds * sampleRate
            let masking = subAvgDB >= kickDet.ref - Self.upperKickSubWindowDB
            let upper = !strong && !distorted && fullBandBlind && masking && upperKickCandidate()
            if strong || distorted || upper {
                // Upper-band onsets from kickHiDet's envelope refinement: measured mean −1.5 ms / max 8.8 ms on the
                // side-chained-sub test, and tight on the beat on "Lobotomie" (a "start of the 8-hop climb" estimate,
                // rt-review S1, measured −7.9 / 13 ms and smeared ±1/12 beat on the real file, so it is not used).
                let onset = upper ? kickHiDet.estimateOnset(hopEnd: hopEnd) : kickDet.estimateOnset(hopEnd: hopEnd)
                if kickDet.outsideRefractory(onset) {
                    kickDet.lastOnset = onset
                    // (a loose hit a hop earlier on the same slow attack already counted this kick)
                    if classicHits {
                        countKickHit(onset)
                        lastKickHit = max(lastKickHit, onset)
                    }
                    strictKicks = (strictKicks.1, onset)
                    if !upper { fullBandKicks = (fullBandKicks.1, fullBandKicks.2, onset) }
                    features.kickCount &+= 1
                    features.lastKickHostTime = host(atSample: Double(onset))
                    let sd = upper ? kickHiDet : kickDet   // kick strength from the band that found it
                    let s = max(0.2, min(1, (sd.rawLevel - (sd.ref - 18)) / 18))
                    features.kick = max(features.kick, s)
                    beatTracker.addImpulse(atFrame: Double(onset) / Double(hop), weight: 1, kind: .kick, levelDB: kickBodyDB)
                    // The check runs 95 ms, the refractory only 60 ms: from ~158 BPM a 16th-note bass (or a fast kick
                    // roll) starts a new kick-band onset before the previous check is done. The previous check is then
                    // finished early, judged only on the hops before this onset (its late window is shorter, and the
                    // new note never counts as the old onset's "return" or tail).
                    if kickCheck.active { finishKickCheck(cutoff: onset) }
                    kickCheck = KickCheck(onset: onset, peak: kickBodyDB, active: true, count: features.kickCount)
                }
            }
        }

        // Looser kick-like hits for visuals (`kickHitCount`): kick rolls / stutters 10–18 dB under the main kicks
        // ("Aztecorum" build-ups) that the strict detector's 6 dB window rejects. Same rise / above-recent tests, an
        // 18 dB window, a high-band click (≥ 2× mean flux within 3 hops: a bass note has none), 70 ms apart.
        // (a strict kick sets lastKickHit to its onset, so the gap test also keeps it from counting twice)
        // Only while the strict detector is quiet (rt-review S1 + advisor, 2026-11-29): fewer than 2 strict kicks in the
        // last `kickHitQuietSeconds`. In a groove the strict detector fires every beat, so off-beat bass + hat can never
        // leak in, at any tempo; in build-up rolls / stutters the main kicks have stopped and the loose hits stand in.
        // Not in the first 1.5 s after a start / reset (the high-band flux mean is still settling).
        let strictQuiet = Double(hopEnd - strictKicks.0) > Self.kickHitQuietSeconds * sampleRate
        if classicHits, !silent, strictQuiet, clickWarmup >= 1.5, Double(hopEnd - lastKickHit) > Self.kickHitGapSeconds * sampleRate,
           kickDet.rise >= Self.kickHitRiseDB, kickDet.aboveRecent >= 1.5,
           kickDet.rawLevel >= kickDet.ref - Self.kickHitWindowDB, kickDet.level > kickDet.params.minLevelDB {
            var hi: Float = 0
            for k in 1...3 { hi = max(hi, ringHigh[(ringPos - k + kickRingSize) % kickRingSize]) }
            if hi >= Self.upperKickHighFlux {
                countKickHit(hopEnd)
            }
        }
        // (not in the first 1.5 s of signal after a start / reset: the detector's reference starts from nothing, so the
        // first sound of any kind would read as a full rise — rt-review 2026-11-30 m1; same warm-up as the loose hits)
        if kickHitSource != .classic, transientKick, !silent, clickWarmup >= 1.5 { countKickHit(kickTransient.lastEvent.onsetSample) }
        updateKickCheck(hopEnd: hopEnd)

        // ---- Snare / hat ----
        snareDet.step(hopBuf, gain2: g2)
        hatDet.step(hopBuf, gain2: g2)
        if !silent {
            // Spectral balance (energy per Hz): a snare's noise is roughly as dense in 1.5–6 kHz as above
            // 7 kHz. A hat's leakage below 6 kHz is ≥ 15 dB less dense than its own band; a tonal synth
            // note (303) in 1.5–6 kHz has next to nothing above 7 kHz (≥ 30 dB less dense).
            let snareDensity = snareDet.level - snareBWdB, hatDensity = hatDet.level - hatBWdB
            // Any snare-band (1.5–6 kHz) onset, before the balance / refractory rules. Recorded for the KickCheckReport
            // `snareNear` / `hatNear` DIAGNOSTICS only — not used by `hasClick` (rt-review pass 13 m1). Clap rejection in
            // `hasClick` rests on the mid/air balance; since 2026-11-17 the click never sets the kick flags anyway.
            if snareDet.isCandidate() {
                let so = snareDet.estimateOnset(hopEnd: hopEnd)
                if so != snareCands.3 { snareCands = (snareCands.1, snareCands.2, snareCands.3, so) }
            }
            if snareDet.isCandidate() && snareDensity >= hatDensity - snareHatBalanceDB
                && hatDensity >= snareDensity - snareNoiseSpanDB {
                let onset = snareDet.estimateOnset(hopEnd: hopEnd)
                if snareDet.outsideRefractory(onset) && (!pendingSnare.active || onset - pendingSnare.onset > coincide) {
                    lastSnareCandidate = onset
                    if !pendingSnare.active {
                        pendingSnare = Pending(onset: onset, level: snareDet.rawLevel, ref: snareDet.ref, active: true)
                    }
                }
            }
            if hatDet.isCandidate() {
                let onset = hatDet.estimateOnset(hopEnd: hopEnd)
                hatCands = (hatCands.1, hatCands.2, hatCands.3, onset)
                if hatDet.outsideRefractory(onset) && !pendingHat.active {
                    pendingHat = Pending(onset: onset, level: hatDet.rawLevel, ref: hatDet.ref, active: true)
                }
            }
        }
        // References follow the band level 2 hops ago, skipping hops near a kick (kick spill would raise
        // them above the real snare/hat level).
        let refHopStart = hopEnd - Int64(3 * hop)
        let nearKick = abs(refHopStart + Int64(hop / 2) - kickDet.lastOnset) < Int64(hop) + coincide
        if !nearKick {
            snareDet.updateRef(with: snareDet.rawLevelAgo(2), dt: dt)
            hatDet.updateRef(with: hatDet.rawLevelAgo(2), dt: dt)
        } else {
            snareDet.updateRef(with: -120, dt: dt)
            hatDet.updateRef(with: -120, dt: dt)
        }
        finalizePercussion(hopEnd: hopEnd)

        // ---- Long FFT: bands + acid ----
        longFFT.analyze(history)
        let pw = longFFT.power
        @inline(__always) func band(_ lo: Int, _ hi: Int, _ oct: Float) -> Float {
            var e: Float = 0
            if hi > lo { vDSP_sve(pw + lo, 1, &e, vDSP_Length(hi - lo)) }
            // dB per octave, post-AGC. Pink noise at the AGC target reads ≈ −22 dB/oct → ≈ 0.78.
            return clamp01((dB(e * g2 / oct) + 50) / 36)
        }
        let bA = onePole(0.010, dt), bR = onePole(0.150, dt)
        @inline(__always) func sm(_ s: inout Float, _ v: Float) { s += (v > s ? bA : bR) * (v - s) }
        sm(&bandSm.0, band(bandLo.0, bandHi.0, bandOct.0))
        sm(&bandSm.1, band(bandLo.1, bandHi.1, bandOct.1))
        sm(&bandSm.2, band(bandLo.2, bandHi.2, bandOct.2))
        sm(&bandSm.3, band(bandLo.3, bandHi.3, bandOct.3))
        sm(&bandSm.4, band(bandLo.4, bandHi.4, bandOct.4))
        updateAcid(silent: silent)

        // ---- Tempo ODF ----
        // Continuous flux term of the tempo ODF, scaled per second (not per frame): at 375 fps (192 kHz, hop 512) the
        // unscaled term carried 2.2× the weight it has at 172 fps against the per-onset impulses.
        let cont = contScale * 0.1 * min(3, max(0, broadF / (broadMean + 1e-4) - 1))
        // Tempo warm-up resets only after a sustained silence (stopped deck), not between sparse kicks.
        beatTracker.advance(continuous: silent ? 0 : cont, silent: silentSeconds >= 2)

        // ---- Envelopes + publish ----
        features.kick *= expf(Float(-dt / 0.090))
        features.snare *= expf(Float(-dt / 0.120))
        features.hat *= expf(Float(-dt / 0.050))
        if silent { features.kick = 0; features.snare = 0; features.hat = 0 }

        let rmsN = clamp01(sqrtf(hopMS) * g / (2 * configuration.agcTargetRMS))
        rmsSm += (rmsN > rmsSm ? onePole(0.010, dt) : onePole(0.100, dt)) * (rmsN - rmsSm)
        peakSm = max(clamp01(hopPeak * g), peakSm * expf(Float(-dt / 0.150)))

        features.hostTime = host(atSample: Double(hopEnd))
        features.sub = bandSm.0; features.low = bandSm.1; features.mid = bandSm.2
        features.high = bandSm.3; features.air = bandSm.4
        features.rms = silent ? 0 : rmsSm
        features.peak = silent ? 0 : peakSm
        features.inputLevelDBFS = max(-120, meterDB)
        features.agcGain = g
        features.silent = silent
        features.acid = acidSm
        features.acidSweepRate = max(-1, min(1, acidRateSm / 2)) * min(1, acidSm * 2)
        features.audioBPM = beatTracker.bpm
        features.audioTempoConfidence = beatTracker.confidence
        features.audioBeatLocked = beatTracker.isLocked
        features.audioCoasting = beatTracker.coasting
        features.audioGridEpoch = epochBase &+ UInt32(truncatingIfNeeded: beatTracker.seedCount)
        features.audioGridKickConfirmed = beatTracker.kickConfirmed
        features.audioGridKickShapedSinceSeed = beatTracker.kickShapedSinceSeed
        if let bf = beatTracker.lastBeatFrame, beatTracker.bpm > 0, bf.isFinite {
            features.audioBeatHostTime = host(atSample: bf * Double(hop))
        }
        Self.sanitize(&features)
    }

    /// Published features are always finite (last line of defence).
    static func sanitize(_ f: inout AudioFeatures) {
        @inline(__always) func fin(_ x: inout Float, _ d: Float) { if !x.isFinite { x = d } }
        fin(&f.sub, 0); fin(&f.low, 0); fin(&f.mid, 0); fin(&f.high, 0); fin(&f.air, 0)
        fin(&f.rms, 0); fin(&f.peak, 0); fin(&f.inputLevelDBFS, -120); fin(&f.agcGain, 1)
        fin(&f.kick, 0); fin(&f.snare, 0); fin(&f.hat, 0)
        fin(&f.acid, 0); fin(&f.acidSweepRate, 0); fin(&f.audioTempoConfidence, 0)
        fin(&f.kickDropMedianDB, 0); fin(&f.kickDropP10DB, 0); fin(&f.kickDropShapedShare, 0)
        if !f.audioBPM.isFinite { f.audioBPM = 0 }
    }

    /// One visual kick hit at `onset` (sample index), unless another hit was counted within `kickHitGapSeconds`.
    /// Sets `lastKickHit`, the hit's host time and the `kickPulse` (1, decaying τ 90 ms).
    @discardableResult
    private func countKickHit(_ onset: Int64) -> Bool {
        guard Double(onset - lastKickHit) > Self.kickHitGapSeconds * sampleRate else { return false }
        lastKickHit = onset
        features.kickHitCount &+= 1
        features.lastKickHitHostTime = host(atSample: Double(onset))
        features.kickPulse = 1
        return true
    }

    private func updateKickCheck(hopEnd: Int64) {
        guard kickCheck.active else { return }
        kickCheck.peak = max(kickCheck.peak, kickBodyDB)
        if Double(hopEnd - kickCheck.onset) / sampleRate >= 0.095 { finishKickCheck(cutoff: Int64.max) }
    }

    /// Gated-note test over the hop ring (see `KickCheck`), then hands the verdict to the beat tracker.
    /// `cutoff`: sample of a newer kick-band onset; hops ending after it are left out.
    /// Upper-band (60–180 Hz) kick test: rise ≥ riseDB over the last 8 hops (not 3), louder than the recent past,
    /// within the window of the band's peak-hold, above the absolute floor. Allocation-free (analysis thread).
    private func upperKickCandidate() -> Bool {
        let d = kickHiDet
        var lo: Float = d.levelAgo(1)
        for n in 2...8 { lo = min(lo, d.levelAgo(n)) }
        let rise8 = d.level - lo
        guard rise8 >= d.params.riseDB && d.aboveRecent >= d.params.aboveRecentDB
            && d.rawLevel >= d.ref - d.params.refWindowDB && d.level > d.params.minLevelDB else { return false }
        // A kick's attack also bursts in 1.5–6 kHz (distorted click: 5–10 dB on "Lobotomie"); a bass / acid note in
        // this band (filtered saw, cutoff ≤ ~700 Hz) doesn't: high-band flux ≥ 2× its mean within the last 3 hops.
        var hi: Float = 0
        for k in 1...3 { hi = max(hi, ringHigh[(ringPos - k + kickRingSize) % kickRingSize]) }
        return hi >= Self.upperKickHighFlux
    }
    static let upperKickHighFlux: Float = 2

    private func finishKickCheck(cutoff: Int64) {
        kickCheck.active = false
        let o = kickCheck.onset
        let end = min(o + Int64(0.095 * sampleRate), cutoff == Int64.max ? Int64.max : cutoff - Int64(hop))
        var prev: Float = -1, peak: Float = -200, minAfter: Float = 200, dipped = false, recovered = false, k = 0
        var earlySub: Float = 0, earlyLow: Float = 0, lateSub: Float = 0, lateLow: Float = 0
        var nEarly: Float = 0, nLate: Float = 0, preSub: Float = 0, preLow: Float = 0
        let lateFrom = o + Int64(0.040 * sampleRate)
        // Click window: the hop containing the onset and one hop either side (the short FFT smears ≈ ±6 ms more).
        let clickFrom = o - Int64(hop), clickTo = o + 2 * Int64(hop)
        var click: Float = 0, clickAbs: Float = 0, airAbs: Float = 0, midN: Float = 0
        for j in 0..<kickRingSize {
            let i = (ringPos + j) % kickRingSize   // oldest → newest
            let e = ringEnd[i]
            if e > clickFrom && e <= clickTo && e <= cutoff {
                click = max(click, ringHigh[i]); clickAbs = max(clickAbs, ringHighAbs[i])
                airAbs = max(airAbs, ringAirAbs[i]); midN = max(midN, ringMidNorm[i])
            }
            guard e > o, e <= end + Int64(hop) else {
                prev = ringLow[i]
                if e <= o { preSub = ringSub[i]; preLow = ringLow[i] }   // the hop just before the onset
                continue
            }
            let m = dB(prev >= 0 ? 0.5 * (prev + ringLow[i]) : ringLow[i])   // 2-hop mean
            prev = ringLow[i]
            k += 1
            if k >= 2 && k <= kickAttackHops { earlySub += ringSub[i]; earlyLow += ringLow[i]; nEarly += 1 }
            if e >= lateFrom { lateSub += ringSub[i]; lateLow += ringLow[i]; nLate += 1 }
            if k <= kickAttackHops { peak = max(peak, m); continue }   // attack: the first ~17 ms
            if m <= peak - 6 { dipped = true }
            if dipped { minAfter = min(minAfter, m) }
            if dipped && m >= peak - 6 && m >= minAfter + 6 { recovered = true }
        }
        lastKickRejectedAsNote = recovered
        // Pitch drop: share of the kick band below 90 Hz, late (40–95 ms) minus early (6–17 ms), of the power ADDED
        // since the hop before the onset (a 303/bass line already sounding in the kick band would otherwise
        // dilute a quiet kick's drop). A kick's body sweeps down (≈ 150 → 55 Hz): its sub share rises; a bass note
        // keeps its pitch (≈ 0 dB).
        // Evidence first (rt-review pass 10 M1a): the onset must ADD kick-band power, early and late, against the hop
        // before it — ≥ +3 dB early and ≥ +1.8 dB late over that level, and ≥ 30 % / 15 % of each window's total.
        // Otherwise (an onset over a long bass tail: the "added" power is ~0 and one band floors, which made the
        // ratio −120 dB and the drop +118 dB) it is NOT kick-shaped. Each band share is clamped to −30 dB.
        let addEL = earlyLow - nEarly * preLow, addLL = lateLow - nLate * preLow
        let evidence = nEarly > 0 && nLate > 0
            && addEL >= max(nEarly * preLow, 0.3 * earlyLow) && addLL >= max(0.5 * nLate * preLow, 0.15 * lateLow)
            && addEL > 0 && addLL > 0
        var drop: Float = 0
        if evidence {
            let eS = max(0, earlySub - nEarly * preSub), lS = max(0, lateSub - nLate * preSub)
            let early = max(-30, min(0, dB(eS / addEL))), late = max(-30, min(0, dB(lS / addLL)))
            drop = late - early
        }
        if !drop.isFinite { drop = 0 }
        lastKickPitchDropDB = drop
        let confirmed = k >= 4 && !recovered
        let shaped = confirmed && evidence && drop >= Self.kickPitchDropDB
        @inline(__always) func near(_ c: (Int64, Int64, Int64, Int64)) -> Bool {
            abs(c.0 - o) <= coincide || abs(c.1 - o) <= coincide || abs(c.2 - o) <= coincide || abs(c.3 - o) <= coincide
        }
        let hatNear = near(hatCands), snareNear = near(snareCands)
        // Beater click / distortion burst = broadband: its 1.5–6 kHz flux is comparable to the ≥ 7 kHz flux. A hat on the
        // note is air-dominated (mid/air ≤ 0.32 measured), a clap band-limited mid (≥ 3.4, p10 5.2); kicks 0.6–3.9.
        let midAir = clickAbs / max(1e-4, airAbs)
        let hasClick = clickWarmup >= 1.5 && click >= Self.kickClickRatio && clickAbs >= Self.kickClickFlux
            && midAir >= Self.kickClickMidAir.lowerBound && midAir <= Self.kickClickMidAir.upperBound
        var rep = KickCheckReport()
        rep.kickCount = kickCheck.count; rep.levelDB = kickCheck.peak.isFinite ? kickCheck.peak : -120
        rep.pitchDropDB = drop; rep.clickRatio = click.isFinite ? click : 0; rep.clickFlux = clickAbs.isFinite ? clickAbs : 0;
        rep.airFlux = airAbs.isFinite ? airAbs : 0; rep.midNorm = midN.isFinite ? midN : 0
        rep.hatNear = hatNear; rep.snareNear = snareNear; rep.evidence = evidence
        rep.notGatedNote = confirmed; rep.rejectedAsNote = recovered; rep.kickShaped = shaped; rep.hasClick = hasClick
        rep.sequence = lastKickCheck.sequence &+ 1
        lastKickCheck = rep
        features.lastKickCheck = rep
        if confirmed && evidence { pushDropStat(drop) }
        beatTracker.confirmKick(atFrame: Double(o) / Double(hop), levelDB: kickCheck.peak, confirmed: confirmed, kickShaped: shaped,
                                click: hasClick, strongShaped: shaped && drop >= Self.kickStrongDropDB)
    }

    /// Adds a measured pitch drop to the rolling stats and republishes median / p10 / shaped share (≤ 32 values, sorted
    /// in a preallocated scratch with vDSP; runs once per kick check, a few times per second).
    private func pushDropStat(_ d: Float) {
        guard d.isFinite else { return }
        dropRing[dropPos] = d
        dropPos = (dropPos + 1) % Self.dropStatsSize
        dropCount = min(dropCount + 1, Self.dropStatsSize)
        let n = dropCount
        dropSorted.update(from: dropRing, count: n)
        vDSP_vsort(dropSorted, vDSP_Length(n), 1)
        var shaped = 0
        for i in 0..<n where dropSorted[i] >= Self.kickPitchDropDB { shaped += 1 }
        features.kickDropMedianDB = dropSorted[(n - 1) / 2]
        features.kickDropP10DB = dropSorted[Int(Double(n - 1) * 0.1)]
        features.kickDropShapedShare = Float(shaped) / Float(n)
        features.kickDropSamples = UInt8(n)
    }

    /// Snare/hat candidates are finalised once any kick within ±15 ms has had time to be detected.
    private func finalizePercussion(hopEnd: Int64) {
        let delay = Int64(2 * hop)   // kicks are decided ≤ ~2 hops after their onset (measured max 11.3 ms)
        if pendingSnare.active && hopEnd - pendingSnare.onset >= delay {
            let p = pendingSnare
            pendingSnare.active = false
            // A snare on top of a kick only counts if it is clearly louder than the kick's own spill.
            let onKick = abs(p.onset - kickDet.lastOnset) <= coincide
            var accept = !onKick
            if onKick {
                // Learn what a kick alone puts into the snare band; unknown spill ⇒ treat as kick.
                accept = kickSpillSnare > -100 && p.level > kickSpillSnare + 6
                kickSpillSnare = kickSpillSnare < -100 ? p.level : kickSpillSnare + 0.2 * (p.level - kickSpillSnare)
            }
            if accept {
                snareDet.lastOnset = p.onset
                features.snareCount &+= 1
                lastSnareHostTime = host(atSample: Double(p.onset))
                features.snare = max(features.snare, max(0.3, min(1, (p.level - (p.ref - 18)) / 18)))
                beatTracker.addImpulse(atFrame: Double(p.onset) / Double(hop), weight: 0.4, kind: .snare)
            }
        }
        if pendingHat.active && hopEnd - pendingHat.onset >= delay {
            let p = pendingHat
            pendingHat.active = false
            let onSnare = abs(p.onset - lastSnareCandidate) <= coincide
            let onKick = abs(p.onset - kickDet.lastOnset) <= coincide
            var accept = !onSnare && !onKick
            if onKick {
                accept = !onSnare && kickSpillHat > -100 && p.level > kickSpillHat + 6
                kickSpillHat = kickSpillHat < -100 ? p.level : kickSpillHat + 0.2 * (p.level - kickSpillHat)
            }
            if accept {
                hatDet.lastOnset = p.onset
                features.hatCount &+= 1
                lastHatHostTime = host(atSample: Double(p.onset))
                features.hat = max(features.hat, max(0.3, min(1, (p.level - (p.ref - 18)) / 18)))
                beatTracker.addImpulse(atFrame: Double(p.onset) / Double(hop), weight: 0.2, kind: .hat)
            }
        }
    }

    /// 303 detector: a narrow resonant peak (200 Hz–4 kHz) standing above the *harmonic envelope* half an
    /// octave below it (a plain saw falls 3 dB per half octave, a resonant low-pass adds a bump of
    /// +6…+20 dB at the cutoff), with enough of the energy in that range. Sweep = slope of the
    /// smoothed log2-frequency of that peak, octaves/s.
    private func updateAcid(silent: Bool) {
        let pw = longFFT.power
        for k in acidEnvLo...acidEnvHi {
            var m: Float = 0
            let a = max(1, k - acidW), b = min(longN / 2 - 1, k + acidW)
            vDSP_maxv(pw + a, 1, &m, vDSP_Length(b - a + 1))
            acidEnv[k] = m
        }
        var bestProm: Float = -100, bestK = 0
        var bandE: Float = 0, totalE: Float = 0
        vDSP_sve(pw + acidLoBin, 1, &bandE, vDSP_Length(acidHiBin - acidLoBin + 1))
        vDSP_sve(pw + 1, 1, &totalE, vDSP_Length(longN / 2 - 1))
        for k in acidLoBin...acidHiBin where pw[k] >= acidEnv[k] && pw[k] > 0 {
            let kl = max(acidEnvLo, Int((Double(k) / 2.0.squareRoot()).rounded()))
            let prom = dB(acidEnv[k]) - dB(acidEnv[kl])
            if prom > bestProm { bestProm = prom; bestK = k }
        }
        let presence = smoothstep(bandE / max(totalE, 1e-12), 0.03, 0.2)
        let raw = silent || bestK == 0 ? 0 : smoothstep(bestProm, 2.5, 8) * presence
        acidProminenceDB = bestProm
        acidSm += (raw > acidSm ? onePole(0.080, dt) : onePole(0.400, dt)) * (raw - acidSm)
        if !acidSm.isFinite { acidSm = 0 }

        if raw > 0.2 && bestK > 0 {
            var kf = Double(bestK)
            let y0 = dB(pw[bestK - 1]), y1 = dB(pw[bestK]), y2 = dB(pw[bestK + 1])
            let den = y0 - 2 * y1 + y2
            if den < 0 { kf += Double(max(-0.5, min(0.5, 0.5 * (y0 - y2) / den))) }
            let hz = Float(kf * sampleRate / Double(longN))
            acidPeakHz = hz
            let pos = log2f(max(hz, 1))
            if !acidPosValid { acidPosSm = pos; acidPosPrev = pos; acidPosValid = true }
            acidPosSm += onePole(0.060, dt) * (pos - acidPosSm)
            let rate = (acidPosSm - acidPosPrev) / Float(dt)
            acidPosPrev = acidPosSm
            acidRateSm += onePole(0.150, dt) * (rate - acidRateSm)
        } else {
            acidRateSm *= expf(Float(-dt / 0.2))
            if raw < 0.05 { acidPosValid = false }
        }
    }
}


