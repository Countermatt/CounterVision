// Audio-only tempo + beat-phase tracker. The MAIN clock in the rekordbox profile (master channel of the
// FLX4 tap), the fallback in the Ableton profile. Runs on the analysis thread.
// Deterministic: time comes only from the frame index it is fed. All storage preallocated at init;
// nothing allocates after `init` (no per-hop allocation, no locks, no logging).
//
// Two layers
// 1. Tempo ESTIMATOR (acquisition): ODF autocorrelation + comb phase, described below. It proposes a
//    tempo and phase when the tracker has none (start, after a lost lock).
// 2. Beat-grid PLL (tracking): once seeded, the grid (period P, next expected beat) is corrected by every
//    CONFIRMED kick (≈ 95 ms after its onset, see `confirmKick`) within ±`gateFraction`·P of an expected beat (alpha-beta loop: phase gain α,
//    period gain β). This follows tempo-fader ramps and jog nudges within a few beats, keeps the reading
//    steady (no ACF jitter) and holds the octave: the estimator cannot move a locked grid.
//    - Presence: per expected beat, hit = strongest on-grid onset (kick 1, snare 0.8, hat 0.6), smoothed
//      per beat (rate `presenceRate`). confidence = presence. No onsets on the grid (breakdown) ⇒ confidence
//      falls within ~3–5 beats while tempo and phase COAST unchanged (no new tempo without kicks).
//    - Phase jump: 3 consecutive off-grid kicks with the same offset (± gate) ⇒ the grid is shifted onto
//      them (same-tempo hard cut, beat back after a breakdown at another phase).
//    - Lost: presence < `lostPresence` while kicks are still arriving ⇒ the estimator re-acquires using
//      only the ODF since the first off-grid kick (the old track is excluded), then re-seeds the grid.
//
// Estimator method
// - Onset-strength signal (ODF) at the analysis hop rate (~172 frames/s at 44.1 kHz, hop 256).
//   Detected onsets are added as *fractional-position impulses* at their sample-accurate onset time
//   (kick 1.0, snare 0.4, hat 0.2), plus a small continuous spectral-flux term.
// - Every `updateInterval` s: autocorrelation of the last `historySeconds` of ODF (vDSP), then a
//   fractional-lag comb score over a 0.1-BPM grid in [minBPM, maxBPM]:
//       score(b) = mean_{k=1..K} ACF(k · T(b)),   T(b) = 60 · frameRate / b,  k·T ≤ 3 s, K ≤ 8
//   Several period multiples give sub-frame period precision (±1 BPM at 260 BPM ≈ ±0.15 frame).
// - Half/double resolution: a tempo T and its half 2T score about the same on four-on-the-floor music,
//   so a prior picks between them: candidates inside `preferredRange` get weight 1, outside it
//   `outOfRangeWeight` (0.8). A genuinely slower track (no energy at T/2) scores ≈ 0.5 at the double
//   tempo, which the prior cannot overturn, so true 100-BPM music still reads 100. Then an explicit
//   double-tempo check: if ACF at odd multiples of T/2 is ≥ 50 % of the even multiples and 2× is in the
//   preferred range, take 2× (bar-level accents such as a snare every 2 beats otherwise favour T·2).
// - Hysteresis: small differences are smoothed; a jump (> 1.5 BPM) needs ~1 s of agreeing estimates.
// - Phase: comb over the last 4 s of ODF at the current period (0.5-frame steps + parabolic refinement).
import Accelerate

public struct BeatTrackerConfiguration: Sendable, Equatable {
    public var minBPM: Double = 60
    public var maxBPM: Double = 260
    /// When the period is ambiguous (half/double), tempos in this range win. User decision 2026-11-28 (~110–220, was
    /// 150–260): 130 BPM house/techno reads 130, not 260; hardcore above ~220 may read at half tempo. The tracker's
    /// lower bound is 120, not 110: at 110 a dnb pattern's 2/3 tempo (~116) competed and slowed re-locks by ~2 s.
    public var preferredRange: ClosedRange<Double> = 120...220
    public var outOfRangeWeight: Double = 0.8
    public var historySeconds: Double = 6
    public var updateInterval: Double = 0.25
    /// Seconds of ODF needed before the first estimate.
    public var warmupSeconds: Double = 2.0
    /// PLL: on-grid window (fraction of the period either side of an expected beat).
    public var gateFraction: Double = 0.15
    /// PLL phase gain α and period gain β (per matched kick, on the phase error): the steady-state loop.
    public var phaseGain: Double = 0.5
    public var periodGain: Double = 0.05
    /// Ramp mode (errors keep the same sign: a tempo-fader ramp is under way): the period is pulled towards the
    /// MEASURED kick period — least-squares slope of the last `rampFitKicks` matched kicks against their grid-beat
    /// index — with gain `rampFrequencyGain`, instead of integrating the phase error. The fit only sees kick
    /// times, so the phase lag a ramp leaves behind cannot push the period past the new tempo (a boosted β on the
    /// phase error did: ~2 % overshoot, then ringing for seconds).
    public var rampFrequencyGain: Double = 0.8
    public var rampFitKicks: Int = 5
    /// A confirmed kick counts as evidence (lost lock / phase jump / re-acquire) when its pre-AGC low-band
    /// level is within this many dB of the level of the kicks the grid was locked to.
    public var strongKickWindowDB: Float = 6
    /// While coasting, the locked-kick reference level decays at this rate (a quieter new track is
    /// eventually accepted).
    public var kickRefDecayDBPerSecond: Float = 0.25
    /// While locked, the estimator monitors only the most recent `monitorSeconds` of ODF (fast detection of a
    /// hard cut to another tempo).
    public var monitorSeconds: Double = 3
    /// Per-beat smoothing of the on-grid presence (confidence).
    public var presenceRate: Float = 0.35
    /// Fallback (rt-review pass 10 M2): when confirmed (not-gated) kick-band hits keep arriving but (almost) none is
    /// kick-shaped, confirmed hits count again as lost-lock / hard-cut-monitor evidence — but only for a tempo
    /// UNRELATED to the grid (not ×1, ×2, ×½), so a same-tempo off-beat bassline still cannot move the grid.
    /// "Starved" = the per-hit EMA (rate `shapeShareRate`) of "kick-shaped" falls below `shapeStarvedShare`. A share,
    /// not a timer: kicks with a weak pitch envelope pass the 4 dB test now and then (1 in ~10 measured), which kept
    /// resetting a "no shaped hit for N s" timer. From 1.0 it takes 13 unshaped hits ≈ 12 beats (≈ 4 s at 180 BPM):
    /// longer than any miss run on kicked material (quiet kicks pass ≈ 50 %, ≥ 0.4 share), short enough that a hard
    /// cut into kicks with no pitch envelope re-locks within ~8 s.
    public var shapeStarvedShare: Float = 0.25
    public var shapeShareRate: Float = 0.1
    /// Tempo memory: within this long of the grid's last kick-backed beat, a re-acquired tempo at half the old one is
    /// read at the old octave (half-time section), and an off-grid run of kicks phase-jumps the old grid. After it
    /// (a long breakdown, a new track), the tracker re-acquires from scratch instead. 30 s: longer than a 16-bar
    /// breakdown at ≥ 130 BPM (the DJ's drop usually returns on the same grid), shorter than a 32-bar gap at 200.
    public var tempoMemorySeconds: Double = 30
    /// Presence at which a fresh lock starts (≥ the arbiter's enter threshold 0.5).
    public var seedPresence: Float = 0.55
    /// Below this presence, with kicks still arriving, the lock is declared lost (re-acquire).
    public var lostPresence: Float = 0.3
    public init() {}

    /// The pre-2026-11-28 genre prior (mentalcore / acidcore at 150–260 BPM): 130 reads 260.
    public static let hardcore: BeatTrackerConfiguration = {
        var c = BeatTrackerConfiguration()
        c.preferredRange = 150...260
        return c
    }()
}

/// Kind of onset fed to the tracker (kicks drive the PLL; all kinds count as beat presence).
public enum BeatOnsetKind: Sendable { case kick, snare, hat, other }

public final class BeatTracker {
    public let frameRate: Double
    public let configuration: BeatTrackerConfiguration

    // Outputs
    public private(set) var bpm: Double = 0                // 0 = unknown
    public private(set) var confidence: Float = 0
    /// Frame position (fractional, same axis as `frameIndex`) of the most recent estimated beat.
    public private(set) var lastBeatFrame: Double? = nil
    /// Raw best candidate of the last tempo update (diagnostics).
    public private(set) var lastCandidateBPM: Double = 0
    /// The beat grid is seeded and following the music (kicks on the grid recently).
    public var isLocked: Bool { gridActive && !coasting }
    /// A grid exists but no onsets have landed on it for ≥ 2 expected beats (breakdown, intro, gap):
    /// tempo and phase run on unchanged.
    public private(set) var coasting = false
    /// 0–1 smoothed fraction of expected beats that had an onset on the grid.
    public private(set) var presence: Float = 0
    /// Number of times the grid was (re)seeded or phase-jumped (diagnostics).
    public private(set) var seedCount = 0
    /// Confirmed (sustained, kick-level) kicks that landed on the current grid since it was (re)seeded.
    /// ≥ 2 ⇒ the grid is backed by real kicks (not only by 303/pad/hat onsets).
    public private(set) var confirmedKicksOnGrid = 0

    /// Index of the frame currently being accumulated (`advance` closes it).
    public private(set) var frameIndex: Int = 0

    private let ringSize: Int
    private let ringMask: Int
    private let ring: UnsafeMutablePointer<Float>
    private let historyFrames: Int
    private let linear: UnsafeMutablePointer<Float>
    private let acf: UnsafeMutablePointer<Float>
    private let maxLag: Int
    private let gridCount: Int
    private let gridStep = 0.1
    private let scores: UnsafeMutablePointer<Double>
    private let updateFrames: Int
    private let smoothHalfWidth: Int
    private var framesSinceUpdate = 0
    private var pendingBPM: Double = 0
    private var pendingCount = 0
    private var phaseCounter = 0
    /// Estimator tempo (acquisition only; the published `bpm` comes from the grid once seeded).
    private var estBPM: Double = 0
    private var estBeatFrame: Double? = nil
    private var signalFrames = 0   // frames with non-trivial ODF energy since the last silence
    /// ODF before this frame is ignored by the estimator (set at a lost lock: excludes the old track).
    private var historyStart = Int.min / 2

    // Beat-grid PLL (frames on the `frameIndex` axis).
    private var gridActive = false
    private var period: Double = 0          // frames per beat
    private var openBeat: Double = 0        // next expected beat not yet closed
    private var openHit: Float = 0          // strongest on-grid onset weight for `openBeat`
    private var openCorrected = false       // a kick already corrected `openBeat`
    private var missedBeats = 0             // consecutive closed beats without a hit
    private let closeDelayFrames: Double = 4   // onsets are reported ≤ ~3 hops after their time
    private var offStreak = 0               // consecutive off-grid kicks
    private var offFirstFrame: Double = 0   // frame of the first kick of the off-grid run
    private var offOffsets: (Double, Double, Double) = (0, 0, 0)   // signed offsets of the last 3 off-grid kicks
    private var offFrames: (Double, Double, Double) = (0, 0, 0)    // frames of the last 3 off-grid kicks
    private var recentKicks: (Double, Double, Double, Double) = (-1e12, -1e12, -1e12, -1e12)  // strong kicks
    private var recentOffKicks: (Double, Double) = (-1e12, -1e12)   // the last 2 strong kicks that missed the grid
    // Every confirmed (not-gated) hit at the kick level, kick-shaped or not: the M2 fallback evidence.
    private var recentHits: (Double, Double, Double, Double) = (-1e12, -1e12, -1e12, -1e12)
    private var recentOffHits: (Double, Double) = (-1e12, -1e12)
    private var onGridHits: Float = 1
    private var shapedShare: Float = 1               // per-confirmed-hit EMA of "kick-shaped"
    /// Sticky per grid: a kick-shaped hit has landed on this grid. Cleared only by seed / phase jump / lost lock /
    /// drop — never by coasting (rt-review pass 10 M1b).
    private var gridKickBacked = false
    /// Published as `AudioFeatures.audioGridKickShapedSinceSeed`: a kick-SHAPED hit (pitch drop) landed on this grid
    /// since its seed/jump. The beater click alone never sets it (user decision 2026-11-17, rt-review pass 12 MJ1):
    /// in the summed master an off-beat bass note + a hat/clap on the same 16th is indistinguishable from a clicked
    /// kick, so a click-only grid could enter the arbiter on the off-beat. Cost, accepted: kicks with almost no pitch
    /// sweep do not open the arbiter's gate — the clock stays on the internal clock and the UI asks for tap-to-sync.
    /// The click is still used as supporting evidence (presence, M2 fallback, hard-cut monitor).
    public var kickShapedSinceSeed: Bool { gridKickBacked && shapedMajority && (gridActive || coasting) }
    /// At least half of the kick-band hits (non-gated-note, at the kick level) that landed on this grid since its seed /
    /// jump were kick-SHAPED. A grid seeded on an off-beat bassline gets a "shaped" bass + hat hit now and then
    /// (≈ 5 dB pitch drop on 1 hit in 4–5): that alone must not mark it kick-backed (ClockE2E
    /// `hardCutIntoQuietSweptKicksUnderBassAndHats`: the real, quieter kicks under the louder bass are not detected at
    /// all, and the arbiter's valve entered ½ beat off). Since 2026-11-21 `kickConfirmed` needs it too (an off-beat grid
    /// collected pairs of shaped bass hits within 4.5 beats over a long track). Share counts: STRONG hits only (≥ 6.5 dB,
    /// option 3 of 2026-11-22) over all kick-band hits; both halved every 64 kick-band hits (slow decay, route 2); reset
    /// when the grid comes out of a coast, after which the first hits must all be strong until 3 strong (route 1).
    /// Needs 2 shaped hits, not 1: a fresh off-beat grid whose first hit happened to pass the shape test would
    /// otherwise read 1/1 (measured: flag on the off-beat grid for 129 hops ≈ 0.75 s). Share threshold ½ while
    /// there are < 4 shaped hits, ⅓ from 4 on (rt-review pass 14 MAJOR-2: lets half-time with many shape-failing kicks
    /// keep the flag). Tried and rejected: a plain ⅓ from the 2nd shaped hit (off-beat grid flagged 64 hops); leaving
    /// snare-coincident hits out of the count (the hats on the off-beat bass count as snare onsets: 4323 hops). Margin: an off-beat bass + hat grid
    /// measured ≈ 1 shaped hit in 4–5 (20–25 %).
    private var shapedMajority: Bool {
        let n = strongOnGridSinceSeed, all = kickBandOnGridSinceSeed
        // After a coast-exit reset a small sample must not pass (2 strong of ≤ 4: rt-review pass 16 MJ-A route 1): until
        // there are 3 strong hits, EVERY hit since the reset must be strong (2 of 2). Off-beat bass + hat (≈ 8 % strong):
        // P(first 2 both strong) ≈ 0.6 %; returning real kicks (≈ 97 % strong) pass on the 2nd kick as before. Tried:
        // "≥ 3 strong of ≥ 6 hits" and "≥ 3 strong" delayed the valve re-entry after a breakdown to 2.0–7 s (limit 2 s).
        if shareAfterCoastReset && n < 3 && all > n { return false }
        return n >= 2 && (n >= 4 ? 3 * n >= all : 2 * n >= all)
    }
    /// All kick-band hits (non-gated-note, at the kick level) that landed on this grid since its seed / jump.
    private var kickBandOnGridSinceSeed = 0
    /// Kick confirmation (published `audioGridKickConfirmed`): ≥ 2 kick-shaped kicks on the grid recently (reset on
    /// coasting and after 4.5 beats without a shaped kick) AND the shaped-share rule of the sticky flag
    /// (`shapedMajority`, strong hits only; the "≥ 2 recent" part uses the 4 dB test): over a long stretch an off-beat bass + hat grid collects pairs of "shaped" bass hits within
    /// 4.5 beats (ClockE2E masked-kick cut, 200 beats: confirmed for ≈ 29 s, 0.486 beat off) — the share since the seed
    /// stays ≈ 20–25 % there. Clicked-but-unshaped hits never confirm (see above).
    public var kickConfirmed: Bool { confirmedKicksOnGrid >= 2 && shapedMajority && isLocked }
    private var clickedUnshapedSinceSeed = 0
    /// The grid's kick evidence is mostly clicked-but-unshaped hits (kicks without a pitch sweep).
    private var clickDominated: Bool { clickedOnGridSinceSeed >= 2 && clickedUnshapedSinceSeed >= 2 * shapedOnGridSinceSeed }
    private var shapedOnGridSinceSeed = 0
    /// STRONGLY shaped hits on the grid since the seed / jump / coast exit (pitch drop ≥ `AudioAnalyzer.kickStrongDropDB`,
    /// 6.5 dB; user decision 2026-11-22, option 3). Only these count for the shaped SHARE (`shapedMajority`, used by
    /// both kick flags); the "≥ 2 recent shaped kicks" part of `kickConfirmed` keeps the 4 dB test. Reason: an off-beat bass + hat hit passes the 4 dB shape test ≈ 28 % of the time but the 6.5 dB one
    /// only ≈ 8 % (measured, PitchDropDistributionTests), while real kicks are ≥ 6.5 dB on ≈ 97 % of hits. Accepted
    /// cost: kick styles that consistently measure ≈ 4.7–6 dB never open the gate (tempo-only + tap-to-sync).
    private var strongOnGridSinceSeed = 0
    private var offStrong: (Bool, Bool, Bool) = (false, false, false)   // strong shape of the last 3 off-grid streak hits
    private var wasCoasting = false
    /// Set by the coast-exit reset: until 3 strong hits, every hit since the reset must be strong.
    private var shareAfterCoastReset = false
    private static let shareDecayHits = 64
    /// Unbacked-grid re-seed (see `updateTempo`): consecutive agreeing updates (0.25 s each) and the comb-score margin
    /// of the candidate over the grid tempo (scores are normalised ACF means, 0…1).
    static let unbackedMonitorUpdates = 8
    /// Stale-backed variant ("Rock With Me", 2026-11-28): a grid kicks once backed but no confirmed kick has landed on
    /// for `staleBackingSeconds` is treated like an unbacked one, with a longer hold (4 s of the same candidate).
    static let staleBackingSeconds = 4.0
    static let staleMonitorUpdates = 16
    static let unbackedScoreMargin = 0.15
    private var clickedOnGridSinceSeed = 0
    private var lastClickedOnGrid: Double = -1e12
    private var offShaped: (Bool, Bool, Bool) = (false, false, false)   // shape of the last 3 off-grid streak hits
    // Level-gated (too quiet for `kickRefDB`) kick-like hits arriving off the grid: "the kicks are still there,
    // only quieter" (M2, quiet-kick mix). ≥ 3 in 2 s ⇒ the reference comes down fast.
    private var quietOffHits: (Double, Double, Double) = (-1e12, -1e12, -1e12)
    // Presence: weight given to the last closed beat (an unshaped kick counts 0.5 at close; upgraded to 1 when its
    // kick-shaped confirmation arrives ≈ 95 ms later, after the beat closed).
    private var lastClosedBeat: Double = -1e12
    private var lastClosedHit: Float = 0
    // Octave memory for the first seed after a lost lock (see `tempoMemorySeconds`).
    private var octaveRefPeriod: Double = 0
    private var octaveRefUntil: Double = -1e12
    private var lastCandTarget: Double = 0
    private var kickRefDB: Float = -200        // pre-AGC level of the kicks on the grid (EMA); -200 = unknown
    private var onGridKicks: Float = 1         // EMA (per strong kick) of "kick on the grid"
    private var monitorCount = 0               // consecutive estimator updates contradicting the grid
    private var slowMonitorCount = 0           // … on the slow (click-hit, low-presence) path
    private var slowMonitorBPM: Double = 0
    private var unbackedMonitorCount = 0       // … on the unbacked-grid path (see `updateTempo`)
    /// Tempo of the grid before the current one (set when a grid is lost; 0 = none). The stale-backed re-seed may only
    /// return to it: a breakdown's dotted / syncopated pattern must never replace an established grid.
    private var prevGridBPM: Double = 0
    private var prevGridLostFrame: Double = -1e12   // when it was recorded: it expires after `tempoMemorySeconds`
    private var unbackedMonitorBPM: Double = 0
    /// Diagnostics (last tempo update while a grid runs): comb score of the estimator's candidate and of the grid tempo.
    private(set) var lastCandScore: Double = 0
    private(set) var lastGridScore: Double = 0
    private var errBias: Double = 0            // EMA of signed PLL errors (frames): ≠ 0 during a ramp
    private var sameSignRun = 0                // consecutive matched kicks with errors of the same sign
    private var lastErrSign = 0
    private var lastConfirmedOnGrid: Double = -1e12   // frame of the last confirmed kick on the grid
    private var lastCorrectedBeat: Double = -1e12     // grid beat last corrected by the PLL (once per beat)
    /// Grid beats closed since the grid was (re)seeded (+ the matched beat's offset ⇒ the kick's beat index).
    private var beatIndex = 0
    // Recent matched kicks for the ramp-mode period fit: (beat index, kick frame), ring of `fitCapacity`.
    // Cleared whenever the beat-index ↔ kick relation breaks (seed, phase jump, coast, lost lock, drop).
    private static let fitCapacity = 8
    private let fitIndex: UnsafeMutablePointer<Double>
    private let fitFrame: UnsafeMutablePointer<Double>
    private var fitCount = 0
    private var fitHead = 0

    public init(frameRate: Double, configuration: BeatTrackerConfiguration = .init()) {
        self.frameRate = frameRate
        self.configuration = configuration
        historyFrames = Int((configuration.historySeconds * frameRate).rounded())
        var rs = 1
        while rs < historyFrames + 64 { rs <<= 1 }
        ringSize = rs
        ringMask = rs - 1
        ring = .allocate(capacity: rs); ring.initialize(repeating: 0, count: rs)
        linear = .allocate(capacity: historyFrames); linear.initialize(repeating: 0, count: historyFrames)
        maxLag = Int((3.2 * frameRate).rounded()) + 2
        acf = .allocate(capacity: maxLag + 2); acf.initialize(repeating: 0, count: maxLag + 2)
        gridCount = Int(((configuration.maxBPM - configuration.minBPM) / 0.1).rounded()) + 1
        scores = .allocate(capacity: gridCount); scores.initialize(repeating: 0, count: gridCount)
        updateFrames = max(1, Int((configuration.updateInterval * frameRate).rounded()))
        smoothHalfWidth = max(1, min(8, Int((frameRate / 172.27).rounded())))
        fitIndex = .allocate(capacity: Self.fitCapacity); fitIndex.initialize(repeating: 0, count: Self.fitCapacity)
        fitFrame = .allocate(capacity: Self.fitCapacity); fitFrame.initialize(repeating: 0, count: Self.fitCapacity)
    }

    deinit {
        ring.deallocate(); linear.deallocate(); acf.deallocate(); scores.deallocate()
        fitIndex.deallocate(); fitFrame.deallocate()
    }

    /// Forgets tempo, phase and ODF history. The frame axis (`frameIndex`) keeps running so callers'
    /// frame positions stay valid; the warm-up starts again.
    public func reset() {
        ring.update(repeating: 0, count: ringSize)
        bpm = 0; confidence = 0; lastBeatFrame = nil; lastCandidateBPM = 0
        framesSinceUpdate = 0; pendingBPM = 0; pendingCount = 0; signalFrames = 0
        historyStart = Int.min / 2
        estBPM = 0; estBeatFrame = nil
        dropGrid()
    }

    private func dropGrid() {
        gridActive = false; coasting = false; presence = 0; period = 0; openBeat = 0; openHit = 0
        openCorrected = false; missedBeats = 0; offStreak = 0
        recentKicks = (-1e12, -1e12, -1e12, -1e12); recentOffKicks = (-1e12, -1e12)
        recentHits = (-1e12, -1e12, -1e12, -1e12); recentOffHits = (-1e12, -1e12); onGridHits = 1; shapedShare = 1
        gridKickBacked = false; octaveRefPeriod = 0; octaveRefUntil = -1e12
        clickedOnGridSinceSeed = 0; clickedUnshapedSinceSeed = 0; shapedOnGridSinceSeed = 0; kickBandOnGridSinceSeed = 0; strongOnGridSinceSeed = 0; shareAfterCoastReset = false; lastClickedOnGrid = -1e12
        quietOffHits = (-1e12, -1e12, -1e12); lastClosedBeat = -1e12; lastClosedHit = 0
        kickRefDB = -200; onGridKicks = 1; monitorCount = 0; errBias = 0; sameSignRun = 0; lastErrSign = 0
        unbackedMonitorCount = 0; unbackedMonitorBPM = 0; prevGridBPM = 0
        lastConfirmedOnGrid = -1e12; confirmedKicksOnGrid = 0; lastCorrectedBeat = -1e12
        fitCount = 0
    }

    /// Adds an onset impulse at a fractional frame position (must be ≤ the current frame and
    /// within the history). Split linearly between the two neighbouring frames.
    /// Onsets build the ODF and, once a grid exists, count as beat presence; on-grid kicks steer the PLL.
    /// `levelDB` (kicks): pre-AGC kick-band body level at detection (diagnostics; not used for gating).
    public func addImpulse(atFrame position: Double, weight: Float, kind: BeatOnsetKind = .other, levelDB: Float = -200) {
        guard position.isFinite, weight.isFinite else { return }
        let p = min(position, Double(frameIndex))
        // Window check on the Double, before any Int conversion (a huge negative position must not trap).
        guard p > Double(frameIndex - historyFrames) else { return }
        let i0 = Int(p.rounded(.down))
        guard i0 > frameIndex - historyFrames else { return }
        let frac = Float(p - Double(i0))
        ring[i0 & ringMask] += weight * (1 - frac)
        if i0 + 1 <= frameIndex { ring[(i0 + 1) & ringMask] += weight * frac }
        if gridActive { gridOnset(at: p, kind: kind, levelDB: levelDB) }
    }

    /// Second stage for kicks, ≈ 95 ms after the onset (see `AudioAnalyzer.KickCheck`), at the locked kick level:
    /// - `confirmed` = the kick-band onset was NOT a gated note (no dip-and-return of the kick band within 95 ms).
    ///   Enough to steer the PLL (phase + period) when it lands on the grid.
    /// - `kickShaped` = in addition, the body showed a kick's pitch drop (its share below 90 Hz rose ≥ 4 dB from
    ///   the attack to 40–95 ms). Only kick-shaped hits count as evidence that can change the grid's identity or
    ///   claim kick confirmation: lost-lock evidence (`recentKicks`), the off-grid streak of a phase jump,
    ///   `confirmedKicksOnGrid`, the on-grid share used by the hard-cut monitor and the kick reference level.
    ///   A sustained/legato bass note (no pitch drop) on the off-beat therefore cannot move the grid.
    /// `strongShaped`: kickShaped with a pitch drop ≥ 6.5 dB — the only hits that count for the kick flags.
    public func confirmKick(atFrame position: Double, levelDB: Float, confirmed: Bool, kickShaped: Bool, click: Bool = true,
                            strongShaped: Bool? = nil) {
        let strong = strongShaped ?? kickShaped
        guard position.isFinite, levelDB.isFinite, confirmed else { return }
        let x = min(position, Double(frameIndex))
        // Same window as the ODF history, checked on the Double before any Int conversion below.
        guard x > Double(frameIndex - historyFrames) else { return }
        guard kickRefDB <= -199 || levelDB >= kickRefDB - configuration.strongKickWindowDB else {
            // Too quiet for the locked kick level. A kick-like hit (kick-shaped or with a click) off the grid is
            // evidence of a quieter kick track (see `closeBeats`).
            if (kickShaped || click) && gridActive && period > 0 && openBeat.isFinite {
                let kq = ((x - openBeat) / period).rounded()
                if kq.isFinite && abs(x - (openBeat + kq * period)) > configuration.gateFraction * period {
                    quietOffHits = (quietOffHits.1, quietOffHits.2, x)
                }
            }
            return
        }
        if kickShaped { recentKicks = (recentKicks.1, recentKicks.2, recentKicks.3, x) }
        // M2 fallback evidence counts only hits with a broadband co-onset (beater click): a sub-bass line (dotted 8ths,
        // 3 against 4, off-beat) has none, so it can neither starve the shape share nor feed the fallback.
        if kickShaped || click {
            shapedShare += configuration.shapeShareRate * ((kickShaped ? 1 : 0) - shapedShare)
            if !shapedShare.isFinite { shapedShare = 1 }
        }
        if click { recentHits = (recentHits.1, recentHits.2, recentHits.3, x) }
        guard gridActive, period > 0, openBeat.isFinite else { return }
        let P = period
        let k = ((x - openBeat) / P).rounded()
        guard k.isFinite, abs(k) < 1e6 else { return }
        let err = x - (openBeat + k * P)
        let gate = configuration.gateFraction * P
        if abs(err) <= gate {
            let beat = openBeat + k * P   // the matched grid beat (before the PLL moves `openBeat`)
            kickBandOnGridSinceSeed = min(kickBandOnGridSinceSeed + 1, 1_000_000)
            // Slow decay (rt-review pass 16 MJ-A route 2): halve both share counts every `shareDecayHits` kick-band hits,
            // so a long previous track on the same grid stops dominating the share. The strong-hit rate of an off-beat
            // bass + hat grid (≈ 8 %) stays far below ⅓ at this window size.
            if kickBandOnGridSinceSeed > Self.shareDecayHits {
                kickBandOnGridSinceSeed /= 2; strongOnGridSinceSeed /= 2
            }
            // Steering: kick-shaped hits always; other confirmed hits only on a grid no kick has backed yet (seeded on
            // hats/303/quiet kicks), or — phase only, see `periodUpdate` — within 2 beats of the last kick-shaped kick
            // on the grid (a real kick that missed the shape test). In a breakdown, on-beat 303 accents / snares /
            // bass must not drag the coasting tempo and phase (they did: +0.5 BPM and −90 ms over 16 bars, so the
            // returning kick missed the gate).
            if kickShaped || !gridKickBacked || x - lastConfirmedOnGrid <= 2.5 * P {
                pllUpdate(beat: beat, err: err, kick: x, index: beatIndex &+ Int(k), kickShaped: kickShaped)
            }
            if click { onGridHits += 0.25 * (1 - onGridHits) }
            // Presence: detection gave the kick-band onset 0.5; now that the check is done, a kick-shaped hit counts 1
            // and a clicked (beater transient) one 0.8 like a snare — a click-less sub-bass stays at 0.5.
            if kickShaped || click { upgradePresence(beat: beat, to: kickShaped ? 1 : 0.8) }
            if kickShaped { shapedOnGridSinceSeed = min(shapedOnGridSinceSeed + 1, 1_000_000) }
            else if click { clickedUnshapedSinceSeed = min(clickedUnshapedSinceSeed + 1, 1_000_000) }
            if kickShaped && strong { strongOnGridSinceSeed = min(strongOnGridSinceSeed + 1, 1_000_000) }
            if click {
                clickedOnGridSinceSeed = min(clickedOnGridSinceSeed + 1, 1_000_000)
                lastClickedOnGrid = x
                // Kicks without a pitch sweep: on a grid built on them, clicked hits keep the kick reference level —
                // refresh only, never initialise it (rt-review pass 13 m3: a bass + clap grid must not set it).
                if !kickShaped && clickDominated && !coasting && kickRefDB > -199 {
                    kickRefDB += 0.2 * (levelDB - kickRefDB)
                }
            }
            guard kickShaped else { return }
            gridKickBacked = true
            offStreak = 0
            onGridKicks += 0.25 * (1 - onGridKicks)
            lastConfirmedOnGrid = x
            // Option 3 (user decision 2026-11-22): the "2 recent shaped kicks" part uses the 4 dB test; only the
            // share (`shapedMajority`) needs strong (≥ 6.5 dB) hits.
            confirmedKicksOnGrid = min(confirmedKicksOnGrid + 1, 1_000_000)
            if !coasting { kickRefDB = kickRefDB <= -199 ? levelDB : kickRefDB + 0.2 * (levelDB - kickRefDB) }
            return
        }
        // Off-grid hits without a kick's pitch drop are ignored (neither start nor break a phase-jump streak) —
        // except on a running grid that kicks never confirmed (seeded on hats/303): there, kick-band hits that pass
        // the gated-note test may still pull it onto themselves (quiet kicks with a weak pitch drop). A coasting
        // grid (breakdown) or a kick-confirmed one only moves for kick-shaped hits.
        if click {
            onGridHits += 0.25 * (0 - onGridHits)
            recentOffHits = (recentOffHits.1, x)
        }
        if kickShaped { recentOffKicks = (recentOffKicks.1, x) }
        guard kickShaped || (!coasting && !gridKickBacked) else { return }
        onGridKicks += 0.25 * (0 - onGridKicks)
        // Off-grid kick: remember its offset; 3 in a row with the same offset ⇒ phase jump.
        // The streak must be consecutive kicks: a gap of > 4 beats since the previous off-grid kick restarts it.
        if offStreak > 0 && x - offFrames.2 > 4 * P { offStreak = 0 }
        if offStreak == 0 { offFirstFrame = x }
        offStreak += 1
        offOffsets = (offOffsets.1, offOffsets.2, err)
        offFrames = (offFrames.1, offFrames.2, x)
        offShaped = (offShaped.1, offShaped.2, kickShaped)
        offStrong = (offStrong.1, offStrong.2, kickShaped && strong)
        if offStreak >= 3 {
            @inline(__always) func cd(_ u: Double, _ v: Double) -> Double {
                var d = (u - v).truncatingRemainder(dividingBy: P); if d < 0 { d += P }
                return min(d, P - d)
            }
            let (o0, o1, o2) = offOffsets
            if cd(o0, o1) <= gate && cd(o1, o2) <= gate && cd(o0, o2) <= gate && x - offFrames.0 <= 8 * P
                && gridKickBacked && Double(frameIndex) - lastConfirmedOnGrid > configuration.tempoMemorySeconds * frameRate {
                // The grid has had no kick for longer than the tempo memory (long breakdown): the new kicks are a new
                // track (or a new section) — re-acquire tempo and phase from them instead of keeping the old period.
                loseGrid(historyFrom: offFirstFrame)
                octaveRefPeriod = 0
                return
            }
            if cd(o0, o1) <= gate && cd(o1, o2) <= gate && cd(o0, o2) <= gate && x - offFrames.0 <= 8 * P {
                // Re-anchor the grid on the latest kick; keep the period.
                openBeat = x
                var steps = 0
                while openBeat + configuration.gateFraction * P + closeDelayFrames < Double(frameIndex) && steps < 64 {
                    openBeat += P; steps += 1
                }
                if openBeat > x + 0.5 { openHit = 0; openCorrected = false } else { openHit = 1; openCorrected = true }
                presence = max(presence, configuration.seedPresence)
                missedBeats = 0
                offStreak = 0
                coasting = false
                wasCoasting = false   // the next closeBeats must not read this as a coast exit (it would wipe the share)
                errBias = 0
                sameSignRun = 0
                recentOffKicks = (-1e12, -1e12); recentOffHits = (-1e12, -1e12)
                lastClosedBeat = -1e12; lastClosedHit = 0
                // A jump made of 3 kick-shaped hits lands on real kicks: the new grid is kick-backed.
                gridKickBacked = offShaped.0 && offShaped.1 && offShaped.2
                clickedOnGridSinceSeed = 0; clickedUnshapedSinceSeed = 0; shapedOnGridSinceSeed = 0; kickBandOnGridSinceSeed = 0; strongOnGridSinceSeed = 0; shareAfterCoastReset = false
                // …and its 3 shaped hits count for the shaped majority (the flag stays true across such a jump).
                // Only when all 3 were STRONGLY shaped (rt-review pass 15 MAJOR-2: 3 bass + hat hits at +½ beat that pass the
                // 4 dB shape test can make a jump; they must not hand the new grid a full share).
                if gridKickBacked && offStrong.0 && offStrong.1 && offStrong.2 {
                    shapedOnGridSinceSeed = 3; strongOnGridSinceSeed = 3; kickBandOnGridSinceSeed = 3
                }
                // The 3 kicks of the jump are consecutive real kicks on the new grid: they seed the period fit, so a
                // ramp that pulled the kicks off the grid is followed from the next matched kick on.
                fitCount = 0
                let kx = ((x - openBeat) / P).rounded()
                let ix = beatIndex &+ (kx.isFinite && abs(kx) < 1e6 ? Int(kx) : 0)
                let (f0, f1, f2) = offFrames
                @inline(__always) func beatsBack(_ f: Double) -> Int {
                    let b = ((x - f) / P).rounded()
                    return b.isFinite && abs(b) < 1e6 ? Int(b) : 0
                }
                fitPush(index: ix &- beatsBack(f0), frame: f0)
                fitPush(index: ix &- beatsBack(f1), frame: f1)
                fitPush(index: ix &- beatsBack(f2), frame: f2)
                seedCount += 1
                lastConfirmedOnGrid = x
                lastCorrectedBeat = x
                // Not kick-confirmed yet: the 3 off-grid hits only moved the grid. Two confirmed kicks ON the new grid
                // are needed (a sustained off-beat bassline must not confirm a half-beat jump by itself).
                confirmedKicksOnGrid = 0
            }
        }
    }

    /// Raises the presence weight of grid beat `beat` (still open, or the beat closed just before) to `w`.
    private func upgradePresence(beat: Double, to w: Float) {
        let P = period
        guard P > 0 else { return }
        if abs(beat - openBeat) < 0.5 * P { openHit = max(openHit, w) }
        else if abs(beat - lastClosedBeat) < 0.5 * P && lastClosedHit < w {
            presence = min(1, presence + configuration.presenceRate * (w - lastClosedHit))
            lastClosedHit = w
        }
    }

    /// Confirmed hits (kick-shaped or not) in the last `seconds`.
    private func strongHits(within seconds: Double) -> Int {
        let since = Double(frameIndex) - seconds * frameRate
        return (recentHits.0 > since ? 1 : 0) + (recentHits.1 > since ? 1 : 0)
            + (recentHits.2 > since ? 1 : 0) + (recentHits.3 > since ? 1 : 0)
    }

    /// M2 fallback active: confirmed hits keep arriving, (almost) none kick-shaped.
    private var shapeStarved: Bool {
        shapedShare < configuration.shapeStarvedShare && strongHits(within: 2) >= 3
    }

    /// The estimator's latest candidate is a confident tempo unrelated to the grid's (not ×1, ×2, ×½).
    private var candidateUnrelated: Bool {
        guard bpm > 0, lastCandidateBPM > 0 else { return false }
        let r = lastCandidateBPM / bpm
        return !(abs(r - 1) < 0.03 || abs(r - 2) < 0.06 || abs(r - 0.5) < 0.015) && lastCandTarget > 0.1
    }

    /// Strong kicks in the last `seconds`.
    private func strongKicks(within seconds: Double) -> Int {
        let since = Double(frameIndex) - seconds * frameRate
        return (recentKicks.0 > since ? 1 : 0) + (recentKicks.1 > since ? 1 : 0)
            + (recentKicks.2 > since ? 1 : 0) + (recentKicks.3 > since ? 1 : 0)
    }

    // MARK: - Beat-grid PLL

    /// An onset at frame `x` against the grid: presence hit only (PLL corrections come from confirmed kicks).
    private func gridOnset(at x: Double, kind: BeatOnsetKind, levelDB: Float) {
        let P = period
        guard P > 0 else { return }
        let k = ((x - openBeat) / P).rounded()
        let beat = openBeat + k * P
        let err = x - beat
        let gate = configuration.gateFraction * P
        let onGrid = abs(err) <= gate
        if onGrid && k >= 0 {
            // Matches the open beat (k == 0; k > 0 cannot happen with the close delay < the gate distance).
            let w: Float
            // A kick-band onset counts 0.5 until its kick-shaped confirmation upgrades it (`confirmKick`): an
            // off-beat bassline alone cannot hold presence ≥ 0.5 (rt-review pass 11 M3).
            switch kind { case .kick: w = 0.5; case .snare: w = 0.8; case .hat: w = 0.6; case .other: w = 0.5 }
            openHit = max(openHit, w)
        }
        // No grid correction here: the PLL runs on CONFIRMED kicks only (`confirmKick`, ≈ 95 ms later; still
        // before the next beat at ≤ 260 BPM). Correcting at detection let rolling-bass / 303 notes that drift
        // into the gate drag the grid off the real kicks.
    }

    /// PLL update (phase + period) from a confirmed kick `err` frames off grid beat `beat`, once per beat.
    private func pllUpdate(beat: Double, err: Double, kick: Double, index: Int, kickShaped: Bool) {
        let P = period
        guard P > 0, abs(beat - lastCorrectedBeat) > 0.5 * P else { return }
        lastCorrectedBeat = beat + configuration.phaseGain * err
        openBeat += configuration.phaseGain * err
        periodUpdate(err: err, kick: kick, index: index, kickShaped: kickShaped)
    }

    /// Appends a matched kick to the period-fit ring (beat index strictly increasing, else ignored).
    private func fitPush(index: Int, frame: Double) {
        let cap = Self.fitCapacity
        guard frame.isFinite, fitCount == 0 || Double(index) > fitIndex[(fitHead - 1 + cap) % cap] else { return }
        fitIndex[fitHead] = Double(index); fitFrame[fitHead] = frame
        fitHead = (fitHead + 1) % cap
        fitCount = min(fitCount + 1, cap)
    }

    /// Least-squares kick period (frames per beat) over the most recent matched kicks (at most `rampFitKicks`,
    /// none older than 8 beats before `index`); nil with fewer than 4 points.
    private func fittedPeriod(latest index: Int) -> Double? {
        let cap = Self.fitCapacity
        let want = max(4, min(cap, configuration.rampFitKicks))
        var sn = 0.0, sx = 0.0
        var used = 0
        while used < fitCount && used < want {
            let slot = (fitHead - 1 - used + 2 * cap) % cap
            guard Double(index) - fitIndex[slot] <= 8 else { break }
            sn += fitIndex[slot]; sx += fitFrame[slot]; used += 1
        }
        guard used >= 4 else { return nil }
        let mn = sn / Double(used), mx = sx / Double(used)
        var num = 0.0, den = 0.0
        for q in 0..<used {
            let slot = (fitHead - 1 - q + 2 * cap) % cap
            let dn = fitIndex[slot] - mn
            num += dn * (fitFrame[slot] - mx); den += dn * dn
        }
        guard den > 0 else { return nil }
        let p = num / den
        return p.isFinite && p > 0 ? p : nil
    }

    private func periodUpdate(err: Double, kick: Double, index: Int, kickShaped: Bool) {
        let P = period
        guard P > 0, err.isFinite, kick.isFinite else { return }
        // A kick-backed grid takes its tempo from kick-shaped hits only.
        guard kickShaped || !gridKickBacked else { return }
        // Only kick-shaped hits feed the ramp-mode period fit (a fast tempo change needs real kick evidence; 303 or
        // bass notes that pass the gated-note test but sit near the grid made the fitted period wander).
        if kickShaped { fitPush(index: index, frame: kick) }
        let fitted = fittedPeriod(latest: index)
        let cfg = configuration
        // Period: steady state = small β on the clipped phase error (one badly timed onset cannot swing the
        // tempo; onset timing noise of ±2–3 ms barely moves the reading). Once the errors keep one sign (a fader
        // ramp), the period is pulled to the least-squares kick period instead (see `rampFrequencyGain`).
        // Presence only gates it below 0.25 (with a kick on every other beat it sits at ≈ 0.4; a higher gate
        // froze the period in half-time sections).
        guard presence >= 0.25 else { return }
        let e = max(-0.05 * P, min(0.05 * P, err))
        errBias += 0.35 * (e - errBias)
        // A ramp shows as errors of one sign beat after beat; random ±10–20 ms errors (two kick streams in a
        // blend, onset noise) flip sign and must not boost the gain.
        let sgn = abs(e) < 0.01 * P ? 0 : (e > 0 ? 1 : -1)
        // A near-zero error (|e| < 1 % of P) is no evidence either way: it keeps the run (the end of a ramp, while
        // the fitted period is still catching up, must not drop back to the slow steady-state gain).
        if sgn != 0 {
            sameSignRun = sgn == lastErrSign ? sameSignRun + 1 : 1
            lastErrSign = sgn
        }
        let ramp = sameSignRun >= 3 && fitted != nil ? min(1, abs(errBias) / (0.025 * P)) : 0
        // Steady: β on the phase error. Ramp: towards the fitted kick period (the residual phase lag is removed
        // by the phase gain alone and cannot push the period past the new tempo).
        let toFit = fitted.map { max(-0.03 * P, min(0.03 * P, $0 - P)) } ?? 0
        let step = (1 - ramp) * cfg.periodGain * e + ramp * cfg.rampFrequencyGain * toFit
        period = clampPeriod(P + step, around: P)
    }

    private func clampPeriod(_ p: Double, around old: Double) -> Double {
        let lo = 60 * frameRate / configuration.maxBPM, hi = 60 * frameRate / configuration.minBPM
        return min(hi, max(lo, min(old * 1.03, max(old * 0.97, p))))
    }

    /// Closes every expected beat whose gate (+ reporting delay) has passed.
    private func closeBeats() {
        guard gridActive else { return }
        // A corrupted grid (NaN/inf period or beat) is dropped: acquisition starts again from the estimator.
        guard period.isFinite, period > 0, openBeat.isFinite else {
            dropGrid()
            estBPM = 0; estBeatFrame = nil; pendingCount = 0
            return
        }
        let P = period
        let tail = configuration.gateFraction * P + closeDelayFrames
        var guardCount = 0
        while openBeat + tail < Double(frameIndex) && guardCount < 64 {
            guardCount += 1
            let r = configuration.presenceRate
            presence += r * (openHit - presence)
            if openHit > 0 { missedBeats = 0 } else { missedBeats += 1 }
            lastClosedBeat = openBeat; lastClosedHit = openHit
            openBeat += P
            beatIndex &+= 1
            openHit = 0
            openCorrected = false
        }
        if openBeat + tail < Double(frameIndex) {
            // Long gap (skipped audio): jump the grid forward, presence decays as for missed beats.
            let n = ((Double(frameIndex) - tail - openBeat) / P).rounded(.up)
            openBeat += n * P
            beatIndex &+= Int(min(n, 1_000_000))
            presence *= powf(1 - configuration.presenceRate, Float(min(n, 1000)))
            missedBeats += Int(min(n, 1000))
        }
        if !presence.isFinite { presence = 0 }
        coasting = missedBeats >= 2
        // Out of a coast: what lands on the grid now may be another track (a re-lock on its off-beats in the same
        // epoch), so the share starts again (rt-review pass 15 MAJOR-1).
        if wasCoasting && !coasting { strongOnGridSinceSeed = 0; kickBandOnGridSinceSeed = 0; shareAfterCoastReset = true }
        wasCoasting = coasting
        // Coasting: the ramp state and the period fit are stale, and the grid is no longer backed by kicks. Kick
        // confirmation must be earned again (2 confirmed kicks on the grid), so one stray on-grid onset in a
        // breakdown cannot bring back a "kick-confirmed" lock.
        if coasting { fitCount = 0; sameSignRun = 0; lastErrSign = 0; errBias = 0; confirmedKicksOnGrid = 0 }
        // No kick-shaped kick on the grid for > 4.5 beats (on-beat hats / 303 keep it from coasting): not
        // kick-confirmed any more. 4.5: dnb and sparse half-time patterns have a kick on the grid only every 4 beats.
        if confirmedKicksOnGrid > 0 && Double(frameIndex) - lastConfirmedOnGrid > 4.5 * P + tail { confirmedKicksOnGrid = 0 }
        // Lost: presence gone while kicks keep arriving (≥ 3 in the last 2 s) ⇒ re-acquire.
        // Kick reference level: comes down while coasting (slowly), on a grid no kick has backed, or when no kick-shaped
        // kick has landed on the grid for > 4.5 beats even though the grid is not coasting (hats / old-track hits keep
        // it "alive" after a mix into a quieter kick: rt-review pass 11 M2) — 1 dB/s; fast (4 dB/s) while level-gated
        // kick-like hits keep arriving off the grid (the kicks are there, only quieter).
        if kickRefDB > -199 {
            let since2 = Double(frameIndex) - 2 * frameRate
            let quietKicks = quietOffHits.0 > since2 && quietOffHits.1 > since2 && quietOffHits.2 > since2
            let backed = gridKickBacked || clickDominated
            let lastBacking = clickDominated ? max(lastConfirmedOnGrid, lastClickedOnGrid) : lastConfirmedOnGrid
            let stale = Double(frameIndex) - lastBacking > (clickDominated ? 8 : 4.5) * P + tail
            var rate: Float = 0
            if quietKicks { rate = 4 }
            else if !backed || (stale && !coasting) { rate = max(1, configuration.kickRefDecayDBPerSecond) }
            else if coasting { rate = configuration.kickRefDecayDBPerSecond }
            kickRefDB -= rate / Float(frameRate)
        }
        // The kicks must be arriving OFF the grid (≥ 2 of them): the last on-grid kicks before a breakdown are
        // still in the 2 s window when presence falls, and are no evidence of a lost lock (re-acquiring there seeded
        // the grid on whatever pulse the breakdown has, e.g. an off-beat bassline).
        let since = Double(frameIndex) - 2 * frameRate
        let shapedLost = strongKicks(within: 2) >= 3 && recentOffKicks.0 > since && recentOffKicks.1 > since
        let fallbackLost = shapeStarved && candidateUnrelated && recentOffHits.0 > since && recentOffHits.1 > since
        if presence < configuration.lostPresence && (shapedLost || fallbackLost) {
            // Estimator: ignore ODF before the first off-grid kick (the previous track).
            loseGrid(historyFrom: offStreak > 0 ? offFirstFrame : since)
        }
    }

    private func loseGrid(historyFrom start: Double) {
        sameSignRun = 0; lastErrSign = 0; errBias = 0
        if gridActive || coasting, period > 0, period.isFinite {
            let b = 60 * frameRate / period
            prevGridBPM = b.isFinite ? b : 0
            prevGridLostFrame = Double(frameIndex)
        }
        // Octave memory for the next seed only, and only while the last kick-backed beat is recent.
        if gridKickBacked && period > 0 && period.isFinite {
            octaveRefPeriod = period
            octaveRefUntil = lastConfirmedOnGrid + configuration.tempoMemorySeconds * frameRate
        } else {
            octaveRefPeriod = 0
        }
        gridKickBacked = false
        clickedOnGridSinceSeed = 0; clickedUnshapedSinceSeed = 0; shapedOnGridSinceSeed = 0; kickBandOnGridSinceSeed = 0; strongOnGridSinceSeed = 0; shareAfterCoastReset = false
        recentOffHits = (-1e12, -1e12)
        fitCount = 0
        gridActive = false
        coasting = true
        historyStart = max(historyStart, Int(start.rounded(.down)) - 2)
        pendingCount = 0
        monitorCount = 0
        unbackedMonitorCount = 0; unbackedMonitorBPM = 0
        estBPM = 0; estBeatFrame = nil
    }

    /// Seeds the grid from the estimator's tempo and phase.
    private func seedGrid(bpm b: Double, beatFrame: Double) {
        // Defence in depth: a non-finite grid would never close a beat (presence frozen, no lost lock).
        guard b.isFinite, b > 0, beatFrame.isFinite else { return }
        let p = 60 * frameRate / b
        guard p.isFinite, p > 0 else { period = 0; return }
        period = clampPeriod(p, around: p)
        // First beat to judge: one whose onsets can all still be reported after now (a beat whose onset
        // was already reported before the grid existed would count as a miss). Computed, not looped: the
        // smallest beatFrame + n·P with beat − lead ≥ now − closeDelay.
        let lead = configuration.gateFraction * period
        let n = ((Double(frameIndex) - closeDelayFrames + lead - beatFrame) / period).rounded(.up)
        guard n.isFinite, abs(n) < 1e9 else { period = 0; return }
        openBeat = beatFrame + n * period
        openHit = 0; openCorrected = false; missedBeats = 0; offStreak = 0
        lastClosedBeat = -1e12; lastClosedHit = 0
        presence = configuration.seedPresence
        gridActive = true
        coasting = false
        wasCoasting = false
        onGridKicks = 1
        monitorCount = 0
        unbackedMonitorCount = 0; unbackedMonitorBPM = 0
        errBias = 0
        sameSignRun = 0
        fitCount = 0
        recentOffKicks = (-1e12, -1e12); recentOffHits = (-1e12, -1e12)
        gridKickBacked = false
        clickedOnGridSinceSeed = 0; clickedUnshapedSinceSeed = 0; shapedOnGridSinceSeed = 0; kickBandOnGridSinceSeed = 0; strongOnGridSinceSeed = 0; shareAfterCoastReset = false
        octaveRefPeriod = 0   // the octave memory serves one seed only
        onGridHits = 1
        confirmedKicksOnGrid = 0
        seedCount += 1
    }

    /// Test hooks (fault injection): seed through the guarded path, or overwrite the grid directly.
    func testHookSeed(bpm: Double, beatFrame: Double) { seedGrid(bpm: bpm, beatFrame: beatFrame) }
    func testHookCorruptGrid(period p: Double, openBeat b: Double) { period = p; openBeat = b }

    /// Internal state for tests and diagnostics.
    var debugState: (gridActive: Bool, coasting: Bool, presence: Float, kickRefDB: Float, onGridKicks: Float,
                     strongKicks2s: Int, estBPM: Double, seeds: Int, monitor: Int) {
        (gridActive, coasting, presence, kickRefDB, onGridKicks, strongKicks(within: 2), estBPM, seedCount, monitorCount)
    }

    /// Advances the frame axis over a gap of `frames` empty frames (skipped audio). Keeps the tempo.
    public func advanceEmpty(frames: Int) {
        guard frames > 0 else { return }
        for _ in 0..<min(frames, ringSize) {
            frameIndex += 1
            ring[frameIndex & ringMask] = 0
        }
        if frames > ringSize { frameIndex += frames - ringSize }
        // The history now has a hole of zeros; the comb and ACF tolerate it at a steady tempo.
        closeBeats()
        publishGrid()
    }

    /// Published outputs from the grid (when seeded).
    private func publishGrid() {
        guard gridActive || (coasting && period > 0) else { return }
        let P = period
        guard P.isFinite, P > 0, openBeat.isFinite else { return }
        bpm = 60 * frameRate / P
        let newest = Double(frameIndex - 1)
        // Most recent grid beat ≤ newest.
        let n = ((newest - openBeat) / P).rounded(.down)
        lastBeatFrame = openBeat + n * P
        confidence = gridActive ? presence : min(presence, confidence) * 0.999
        if !confidence.isFinite { confidence = 0 }
    }

    /// Closes the current frame, adding the continuous ODF value, and runs the periodic updates.
    /// `silent` should mean a *sustained* silence (seconds, e.g. a stopped deck), not a gap between kicks:
    /// it resets the warm-up.
    public func advance(continuous value: Float, silent: Bool) {
        ring[frameIndex & ringMask] += value.isFinite ? value : 0
        frameIndex += 1
        ring[frameIndex & ringMask] = 0
        if silent { signalFrames = 0 } else { signalFrames += 1 }

        closeBeats()
        framesSinceUpdate += 1
        if framesSinceUpdate >= updateFrames {
            framesSinceUpdate = 0
            if silent {
                confidence *= 0.8
                presence *= 0.8
            } else if Double(signalFrames) >= configuration.warmupSeconds * frameRate {
                updateTempo()
            }
        }
        if !gridActive {
            phaseCounter += 1
            if estBPM > 0 && phaseCounter >= 2 {
                phaseCounter = 0
                updatePhase()
            }
        }
        publishGrid()
    }

    // MARK: - Tempo

    @inline(__always) private func interp(_ buf: UnsafeMutablePointer<Float>, _ x: Double, _ count: Int) -> Float {
        let i = Int(x)
        if i < 0 || i + 1 >= count { return 0 }
        let f = Float(x - Double(i))
        return buf[i] * (1 - f) + buf[i + 1] * f
    }

    private func updateTempo() {
        var n = min(historyFrames, min(frameIndex, min(signalFrames, frameIndex - historyStart)))
        if gridActive { n = min(n, Int(configuration.monitorSeconds * frameRate)) }
        guard n > Int(2 * frameRate) else { return }
        // Unroll the ring (oldest first), triangular smoothing of ±`smoothHalfWidth` frames (≈ ±5.8 ms whatever the
        // frame rate: 3 taps at ~172 fps; wider at 375 fps / 192 kHz, where 3 taps left the ACF peaks narrower than the
        // kick timing jitter and the comb read half tempo), remove mean.
        let start = frameIndex - n
        let h = smoothHalfWidth
        if h <= 1 {
            var prev = ring[(start) & ringMask]
            for i in 0..<n {
                let cur = ring[(start + i) & ringMask]
                let next = i + 1 < n ? ring[(start + i + 1) & ringMask] : cur
                linear[i] = 0.25 * prev + 0.5 * cur + 0.25 * next
                prev = cur
            }
        } else {
            let norm = 1 / Float((h + 1) * (h + 1))
            for i in 0..<n {
                var acc: Float = 0
                for d in -h...h {
                    let j = min(n - 1, max(0, i + d))
                    acc += Float(h + 1 - abs(d)) * ring[(start + j) & ringMask]
                }
                linear[i] = acc * norm
            }
        }
        var mean: Float = 0
        vDSP_meanv(linear, 1, &mean, vDSP_Length(n))
        var negMean = -mean
        vDSP_vsadd(linear, 1, &negMean, linear, 1, vDSP_Length(n))

        let lags = min(maxLag, n - Int(frameRate))   // keep ≥ 1 s of overlap
        guard lags > 8 else { return }
        for l in 0...lags {
            var d: Float = 0
            vDSP_dotpr(linear, 1, linear + l, 1, &d, vDSP_Length(n - l))
            acf[l] = d / Float(n - l)
        }
        let a0 = acf[0]
        guard a0 > 1e-9 else { confidence *= 0.8; return }
        var inv = 1 / a0
        vDSP_vsmul(acf, 1, &inv, acf, 1, vDSP_Length(lags + 1))

        let cfg = configuration
        let maxMultLag = min(Double(lags - 1), 3.0 * frameRate)
        var best = -Double.infinity, bestIdx = -1, sum = 0.0, valid = 0
        for g in 0..<gridCount {
            let b = cfg.minBPM + Double(g) * gridStep
            let T = 60 * frameRate / b
            var s: Float = 0
            var c = 0
            var L = T
            while c < 8 && L <= maxMultLag { s += interp(acf, L, lags + 1); c += 1; L += T }
            guard c >= 2 else { scores[g] = -.infinity; continue }
            var sc = Double(s) / Double(c)
            sc *= cfg.preferredRange.contains(b) ? 1 : cfg.outOfRangeWeight
            scores[g] = sc
            sum += sc; valid += 1
            if sc > best { best = sc; bestIdx = g }
        }
        guard bestIdx >= 0, valid > 0 else { return }
        // Double-tempo check: the prior alone can lose against bar-level patterns (e.g. a snare every
        // 2 beats makes 2T the strongest period). If the odd multiples of the faster period carry real
        // energy (≥ 50 % of the even ones), the music really pulses at 2× and we take it when preferred.
        while true {
            let b = cfg.minBPM + Double(bestIdx) * gridStep
            let d = 2 * b
            guard d <= cfg.maxBPM, cfg.preferredRange.contains(d) || !cfg.preferredRange.contains(b) else { break }
            let Td = 60 * frameRate / d
            var odd: Float = 0, even: Float = 0, n = 0
            for j in 1...3 where Double(2 * j) * Td <= Double(lags - 1) {
                odd += interp(acf, Double(2 * j - 1) * Td, lags + 1)
                even += interp(acf, Double(2 * j) * Td, lags + 1)
                n += 1
            }
            guard n > 0, even > 0, odd >= 0.5 * even else { break }
            // Re-centre on the best grid point within ±2 % of 2b.
            let lo = max(0, Int(((d * 0.98) - cfg.minBPM) / gridStep)), hi = min(gridCount - 1, Int(((d * 1.02) - cfg.minBPM) / gridStep))
            guard lo <= hi else { break }
            var bi = lo
            for g in lo...hi where scores[g] > scores[bi] { bi = g }
            guard scores[bi].isFinite, bi != bestIdx else { break }
            bestIdx = bi
            best = scores[bi]
        }
        // Parabolic refinement on the grid.
        var cand = cfg.minBPM + Double(bestIdx) * gridStep
        if bestIdx > 0 && bestIdx < gridCount - 1, scores[bestIdx - 1].isFinite, scores[bestIdx + 1].isFinite {
            let y0 = scores[bestIdx - 1], y1 = scores[bestIdx], y2 = scores[bestIdx + 1]
            let den = y0 - 2 * y1 + y2
            if den < 0 { cand += gridStep * max(-0.5, min(0.5, 0.5 * (y0 - y2) / den)) }
        }
        // Octave hysteresis on re-acquisition: after a lost lock or a breakdown, a candidate at half the last grid
        // tempo (kick on every other beat, e.g. a half-time section) is read at the last tempo's octave.
        if !gridActive, octaveRefPeriod > 0, octaveRefPeriod.isFinite, Double(frameIndex) <= octaveRefUntil {
            let prev = 60 * frameRate / octaveRefPeriod
            if abs(2 * cand / prev - 1) < 0.08 && 2 * cand <= cfg.maxBPM && cfg.preferredRange.contains(2 * cand) { cand *= 2 }
        }
        lastCandidateBPM = cand
        lastCandTarget = Double(min(1, Float(max(0, best - sum / Double(valid)) / 0.5)))
        let meanScore = sum / Double(valid)
        let peakiness = Float(max(0, best - meanScore) / 0.5)

        // Estimator hysteresis (acquisition). While a grid is locked the estimator only reports.
        let target = min(1, peakiness)
        if gridActive {
            // Monitor: a confident estimate unrelated to the grid tempo (not ×1, ×2, ×½) for 1 s, while strong
            // kicks arrive mostly off the grid ⇒ hard cut to another tempo: re-seed from the estimator.
            let r = cand / bpm
            let related = abs(r - 1) < 0.03 || abs(r - 2) < 0.06 || abs(r - 0.5) < 0.015
            let kickEvidence = onGridKicks < 0.5 && strongKicks(within: 2) >= 3
            let hitEvidence = shapeStarved && onGridHits < 0.5 && strongHits(within: 2) >= 3   // M2 fallback
            if !related && target > 0.1 && (kickEvidence || hitEvidence) {
                monitorCount += 1
            } else {
                monitorCount = 0
            }
            // Slow path (rt-review pass 11 M2, quiet / weak-shape kicks after a mix): the grid explains the music
            // badly (presence < 0.5), click-backed kick-band hits keep arriving (a sub-bass line has no click, so a
            // syncopated breakdown bass never counts), and the estimator reads the SAME unrelated tempo (±1.5 %)
            // for 2 s (8 updates).
            let stableCand = slowMonitorBPM > 0 && abs(cand / slowMonitorBPM - 1) < 0.015
            // Also (rt-review pass 12 MJ1-d) like `fallbackLost`: the hits are kick-like but unshaped (starved) and keep
            // arriving OFF the grid (≥ 2 clicked off-grid hits in 2 s).
            let since2 = Double(frameIndex) - 2 * frameRate
            let offHits = recentOffHits.0 > since2 && recentOffHits.1 > since2
            if !related && target > 0.1 && presence < 0.5 && strongHits(within: 2) >= 3 && shapeStarved && offHits
                && (stableCand || slowMonitorCount == 0) {
                if slowMonitorCount == 0 { slowMonitorBPM = cand }
                slowMonitorCount += 1
            } else {
                slowMonitorCount = 0; slowMonitorBPM = 0
            }
            // Unbacked-grid path (Lobotomie, 2026-11-26): a grid no kick-shaped hit has ever backed (seeded on an intro's
            // FX stabs, hats, a 303…) has nothing that could replace it when the kicks never get detected (a sustained
            // distorted sub over the whole section: no kick-band onsets at all) — every other path needs kicks or clicks.
            // The real track seeded 232.5 (3:2 of 155) on 2 s of an intro and kept it for 4 min while the estimator read
            // 155.0. So: on such a grid, the estimator re-seeds when it holds the SAME candidate (±1.5 %), unrelated to the
            // grid (not ×1 ×2 ×½: 3:2 / 2:3 count as unrelated here, on purpose), and that candidate's comb score clearly
            // beats the comb score at the grid tempo, for `unbackedMonitorUpdates` updates (2 s).
            let gIdx = (bpm - cfg.minBPM) / gridStep
            if gIdx >= 0 && gIdx <= Double(gridCount - 1) && gIdx.isFinite {
                let i0 = Int(gIdx), i1 = min(gridCount - 1, i0 + 1), f = gIdx - Double(i0)
                let s0 = scores[i0], s1 = scores[i1]
                lastGridScore = s0.isFinite && s1.isFinite ? s0 * (1 - f) + s1 * f : -1
            } else { lastGridScore = -1 }
            lastCandScore = best
            let stableUnbacked = unbackedMonitorBPM > 0 && abs(cand / unbackedMonitorBPM - 1) < 0.015
            // lastGridScore == -1 means the grid's score couldn't be computed (window still short): don't count that update.
            // Stale backing ("Rock With Me" by Will Clarke, 130 BPM, 2026-11-28): a short dotted-kick section seeded and
            // kick-backed 173 (4:3), then the kicks stopped landing on that grid (the real kicks are too soft for the
            // shape test) while the estimator read 130 for a minute: nothing could replace a once-backed grid.
            // Only back to the tempo that ran before this grid (the dotted section was a detour), never to a new one.
            let staleBacked = gridKickBacked
                && Double(frameIndex) - lastConfirmedOnGrid > Self.staleBackingSeconds * frameRate
                && ((prevGridBPM > 0 && abs(cand / prevGridBPM - 1) < 0.015
                     && Double(frameIndex) - prevGridLostFrame <= configuration.tempoMemorySeconds * frameRate)
                    // …or out of the preferred range into it ("Lobotomie", 2026-11-28: an intro seeded 260 — the top of
                    // the search range — a few intro kicks backed it, then the kicks vanished under a sustained sub
                    // while the estimator read 155 for 4 min; in-range grids, e.g. breakdowns, never take this path).
                    // (only a grid stuck at the edge of the search range, rt-review: a real > 220 track in a breakdown
                    // must not drift to a 2:3 reading)
                    || (!cfg.preferredRange.contains(bpm) && cfg.preferredRange.contains(cand)
                        && (bpm >= cfg.maxBPM * 0.97 || bpm <= cfg.minBPM * 1.03)))
            if (!gridKickBacked || staleBacked) && !clickDominated && !related && target > 0.1 && best > 0 && lastGridScore > -1
                && best - lastGridScore >= Self.unbackedScoreMargin
                && (stableUnbacked || unbackedMonitorCount == 0) {
                if unbackedMonitorCount == 0 { unbackedMonitorBPM = cand }
                unbackedMonitorCount += 1
            } else {
                unbackedMonitorCount = 0; unbackedMonitorBPM = 0
            }
            let unbackedNeeded = gridKickBacked ? Self.staleMonitorUpdates : Self.unbackedMonitorUpdates
            if monitorCount >= 4 || slowMonitorCount >= 8 || unbackedMonitorCount >= unbackedNeeded {
                let viaUnbacked = unbackedMonitorCount >= unbackedNeeded
                monitorCount = 0; slowMonitorCount = 0; slowMonitorBPM = 0; unbackedMonitorCount = 0; unbackedMonitorBPM = 0
                loseGrid(historyFrom: Double(frameIndex) - configuration.monitorSeconds * frameRate)
                // The grid just left was a detour (unbacked, or stale-backed): never a tempo to return to (rt-review
                // 2026-11-28 S1: a repeated dotted section would otherwise ping-pong back to it).
                if viaUnbacked { prevGridBPM = 0 }
                estBPM = cand
                updatePhase()
                if let bf = estBeatFrame { seedGrid(bpm: cand, beatFrame: bf) }
            }
            return
        }
        if estBPM == 0 || abs(cand - estBPM) > 1.5 {
            if abs(cand - pendingBPM) <= 1.5 { pendingCount += 1 } else { pendingBPM = cand; pendingCount = 1 }
            if pendingCount >= 2 { estBPM = cand; pendingCount = 0; estBeatFrame = nil; phaseCounter = 0 }
        } else {
            estBPM += 0.3 * (cand - estBPM)
            pendingCount = 0
        }
        // Seed the grid as soon as the estimator has a confirmed tempo and a phase for it.
        if estBPM > 0 && pendingCount == 0 {
            updatePhase()
            if let bf = estBeatFrame, target > 0.05 {
                seedGrid(bpm: estBPM, beatFrame: bf)
                if bpm == 0 { confidence = presence }
            }
        }
    }

    // MARK: - Phase

    private func updatePhase() {
        guard estBPM > 0 else { return }
        let T = 60 * frameRate / estBPM
        let newest = Double(frameIndex - 1)
        let window = min(Double(min(historyFrames, min(signalFrames, frameIndex - historyStart))) - 2, 4 * frameRate)
        guard window > 2 * T else { return }
        let oldest = newest - window
        @inline(__always) func odfAt(_ x: Double) -> Float {
            if x < oldest || x > newest { return 0 }
            let i = Int(x.rounded(.down))
            let f = Float(x - Double(i))
            return ring[i & ringMask] * (1 - f) + ring[(i + 1) & ringMask] * f
        }
        func combScore(_ phi: Double) -> Float {
            var s: Float = 0
            var x = newest - phi
            while x >= oldest { s += odfAt(x - 0.5) * 0.5 + odfAt(x) + odfAt(x + 0.5) * 0.5; x -= T }
            return s
        }
        let step = 0.5
        let steps = Int(T / step)
        guard steps >= 3 else { return }
        // Continuity: penalise candidates far from the predicted phase once locked.
        var predictedPhi: Double? = nil
        if let lb = estBeatFrame {
            var phi = (newest - lb).truncatingRemainder(dividingBy: T)
            if phi < 0 { phi += T }
            predictedPhi = phi
        }
        var best: Float = -.infinity, bestI = 0
        for i in 0..<steps {
            let phi = Double(i) * step
            var v = combScore(phi)
            if let p = predictedPhi {
                var d = abs(phi - p); d = min(d, T - d)
                let r = Float(d / (0.5 * T))
                v *= 1 - 0.2 * r * r
            }
            if v > best { best = v; bestI = i }
        }
        // Parabolic refinement using neighbouring steps (circular).
        let im = (bestI - 1 + steps) % steps, ip = (bestI + 1) % steps
        let y0 = combScore(Double(im) * step), y2 = combScore(Double(ip) * step)
        var phi = Double(bestI) * step
        let den = Double(y0 - 2 * best + y2)
        if den < 0 { phi += step * max(-0.5, min(0.5, 0.5 * Double(y0 - y2) / den)) }
        if phi < 0 { phi += T }
        guard best > 0 else { return }
        estBeatFrame = newest - phi
    }
}
