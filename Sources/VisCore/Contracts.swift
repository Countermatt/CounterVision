// Shared contracts between modules. Plain value types (POD), safe to copy across threads.
// Changing a field here is a cross-module change: update producers (VisAudio, VisSync) and consumers together.

/// Audio analysis result, published once per analysis hop by `VisAudio` (analysis thread).
/// Producer: `audio-dsp`. Consumers: `VisSync` (audio clock), `VisEngine` (visuals).
///
/// Assumptions made by `VisSync.ClockArbiter` (the main clock in the rekordbox profile, the fallback in Ableton):
/// - `hostTime` and `silent` are refreshed on **every** hop (features older than ~0.5 s = audio dead).
/// - `kickCount` only ever increases (wrapping is fine); a change means "new kick at `lastKickHostTime`".
///   (Optional clock gate `ClockSettings.audioKickEvidenceBeats`, off by default.)
/// - `lastKickHostTime` and `audioBeatHostTime` are latency-compensated like `hostTime` (time the sound left
///   rekordbox), so they can be compared directly with Link beat times. 0 = none yet (ignored).
/// - `audioBeatHostTime` lies on the tracker's beat grid at tempo `audioBPM` (the clock extrapolates
///   `audioBeatHostTime + k · 60/audioBPM`).
/// - `audioBPM` is 0 when unknown, otherwise in 40–300; `audioTempoConfidence` is 0–1.
/// Beat-tracker behaviour (audio-dsp, 2026-11-17):
/// - `audioBPM` / `audioBeatHostTime` come from a kick-driven beat-grid PLL and are refreshed every hop
///   (≈ 5.8 ms); the tempo estimator underneath runs every 0.25 s and only (re)seeds the grid.
/// - Beatless input (breakdown): the grid COASTS — `audioBPM` stays at the last tempo and
///   `audioBeatHostTime` keeps advancing on that grid — while `audioTempoConfidence` falls (below 0.3 after
///   ≈ 3 missed beats, ≈ 0.8–1.7 s at 150–260 BPM). `audioCoasting` is true then.
/// - `audioTempoConfidence` = smoothed fraction of expected beats with an onset on the grid.
public struct AudioFeatures: Sendable, Equatable, BitwiseCopyable {
    /// Host time at which the *last* sample of the analysed hop left rekordbox
    /// (capture timestamp minus known device/tap latency when available).
    public var hostTime: UInt64 = 0

    // Band energies, each normalised 0–1 after AGC and smoothing.
    public var sub: Float = 0       // ~20–60 Hz
    public var low: Float = 0       // ~60–250 Hz
    public var mid: Float = 0       // ~250 Hz–2 kHz
    public var high: Float = 0      // ~2–8 kHz
    public var air: Float = 0       // ~8–16 kHz

    public var rms: Float = 0       // post-AGC 0–1
    public var peak: Float = 0      // post-AGC 0–1
    public var inputLevelDBFS: Float = -120  // pre-AGC level, for the UI meter
    public var agcGain: Float = 1
    public var silent: Bool = true  // true when input is below the silence threshold

    // Percussion envelopes (0–1, jump to the onset strength then decay) and onset counters.
    // Counters only ever increase, so a consumer that misses a snapshot still sees the onset.
    public var kick: Float = 0
    public var snare: Float = 0
    public var hat: Float = 0
    public var kickCount: UInt32 = 0
    public var snareCount: UInt32 = 0
    public var hatCount: UInt32 = 0
    /// Host time of the most recent kick onset (latency-compensated like `hostTime`).
    public var lastKickHostTime: UInt64 = 0
    /// Kick-like HITS for visuals (2026-11-28, "Aztecorum"): every `kickCount` onset plus quieter kick-band hits with a
    /// click (kick rolls / stutters in build-ups, 10–18 dB under the main kicks) that the clock's strict detector rejects.
    /// Visual triggers only (Face / Invert on Kick, Code Rain); never the clock. Only ever increases.
    public var kickHitCount: UInt32 = 0
    /// Host time of the latest kick hit's attack (latency-compensated like `lastKickHostTime`).
    public var lastKickHitHostTime: UInt64 = 0
    /// Continuous kick pulse 0–1: 1 on each kick hit (`kickHitCount`), decaying τ 90 ms.
    public var kickPulse: Float = 0

    // 303 acid line.
    public var acid: Float = 0           // 0–1 presence/intensity of a resonant sweep
    public var acidSweepRate: Float = 0  // signed, normalised: + opening, − closing

    // Tempo / beat estimated from audio only (rekordbox: main clock; Ableton: fallback).
    public var audioBPM: Double = 0              // 0 = unknown; range 60–260
    public var audioBeatHostTime: UInt64 = 0     // host time of the most recent estimated beat
    public var audioTempoConfidence: Float = 0   // 0–1
    /// Added 2026-11-17 (optional for consumers). The tracker's beat grid is seeded and onsets land on it.
    public var audioBeatLocked: Bool = false
    /// Added 2026-11-17. A grid exists but no onset landed on it for ≥ 2 expected beats (breakdown, intro,
    /// lost lock while re-acquiring): tempo and phase are extrapolated unchanged. For the UI "coasting" state.
    public var audioCoasting: Bool = false
    /// Added 2026-11-17. Beat-grid epoch: increments (wrapping) every time the tracker seeds or re-seeds its grid
    /// — first lock, phase jump, monitor re-seed after a hard cut, re-acquire after a lost lock. A change means
    /// tempo and/or phase may have jumped discontinuously; consumers restart their entry/hold gates on it.
    public var audioGridEpoch: UInt32 = 0
    /// Added 2026-11-17. true while the current grid is locked and ≥ 2 KICK-SHAPED hits (kick-band onsets at the
    /// locked kick level that are not gated notes AND show a kick's pitch drop, see `KickCheckReport.kickShaped`)
    /// have landed on it recently (cleared by coasting and after 4.5 beats without one). The beater click alone never
    /// counts (user decision 2026-11-17: an off-beat bass note + a hat/clap on it looks like a clicked kick). false
    /// right after every seed, and for grids seeded from non-kick material (303 / bass in a beatless intro).
    /// Since 2026-11-22 (option 3): only STRONGLY shaped hits (pitch drop ≥ 6.5 dB) count for the shaped SHARE; the
    /// "≥ 2 recent shaped kicks" part keeps the 4 dB shape test. The share counts decay (halved every 64 kick-band hits)
    /// and restart when the grid comes out of a coast (then every hit must be strong until 3 strong hits).
    /// Since 2026-11-21 it also needs the shaped-share rule of `audioGridKickShapedSinceSeed` (≥ ½ of the grid's
    /// kick-band hits shaped while < 4 shaped hits, ≥ ⅓ from 4 on): an off-beat bass + hat grid collects pairs of
    /// "shaped" bass hits within 4.5 beats over a long track and was kick-confirmed ½ beat off.
    /// "Not a gated note" (`KickCheckReport.notGatedNote`) = dip-and-return rule over the 95 ms after the onset (2-hop
    /// mean kick-band power): rejected if the level dips ≥ 6 dB below the attack peak and then comes back to within
    /// 6 dB of that peak (and ≥ 6 dB above the dip) — a gated 303/bass note followed by the next note. A kick that
    /// only decays (however fast) passes; a following kick-band onset never aborts the check. Documented limits
    /// (synthetic tuning): a tied/legato 303 note in the kick band (no gap) passes this rule (the pitch-drop test then
    /// has to reject it); a bass note within 6 dB of the kick on the next 16th makes the kick fail it.
    public var audioGridKickConfirmed: Bool = false
    /// Added 2026-11-18 (rt-review pass 11 M3). "This grid is backed by real kicks": true while ≥ 2 STRONGLY kick-shaped hits
    /// (kick-shaped with a pitch drop ≥ 6.5 dB, user decision 2026-11-22; see above) have landed within the PLL gate of the current grid since its last seed or phase jump AND they are a
    /// large enough share of all kick-band hits (non-gated-note, at the kick level) that landed on it: ≥ ½ while there
    /// are < 4 shaped hits, ≥ ⅓ from 4 on (2026-11-20/21: an off-beat bass + hat grid gets a "shaped" hit ≈ 1 in 4–5
    /// and must not count as kick-backed). The beater click alone never counts (user decision 2026-11-17, rt-review
    /// pass 12 MJ1); accepted cost: kicks with almost no pitch sweep never set it, so the arbiter stays on the internal
    /// clock and asks for tap-to-sync.
    /// The share counts restart when the grid comes out of a coast (a re-lock in the same epoch may be another track).
    /// Accepted cost (2026-11-22): kick styles whose hits mostly measure ≈ 4.7–6.5 dB never set it (tempo-only +
    /// tap-to-sync, like flat kicks).
    /// It is NOT a one-way latch any more: within one `audioGridEpoch` it can rise later than the first kick (needs the
    /// 2nd shaped hit: ≈ 1–1.5 s after lock on half-time with 30 % shape-failing kicks) and it FALLS again if the
    /// shaped share drops below the threshold (unshaped kick-band hits accumulating on the grid). It is not cleared by
    /// coasting or by a sparse stretch on its own (unlike `audioGridKickConfirmed`). Consumers must not rely on a
    /// single rising edge per epoch. false for grids seeded on an off-beat bassline, a 303 or hats (cold start in a
    /// bass-only intro/breakdown). Used by the arbiter's unconfirmed-grid valve and to re-gate audio on an epoch change
    /// while on audio. Resets to false on `audioGridEpoch` changes (seed / jump), except a phase jump made of 3
    /// kick-shaped hits, which keeps it true.
    public var audioGridKickShapedSinceSeed: Bool = false
    /// Added 2026-11-18 (rt-review pass 11 m2). The most recent finished kick check (one per kick-band onset,
    /// ≈ 95 ms after it). Diagnostics only — e.g. log `pitchDropDB` / `clickRatio` of real tracks to calibrate
    /// the thresholds. `sequence` increments per check, so a consumer sampling snapshots can detect new ones (it
    /// may miss some at high kick rates). Producer: analysis thread only; consumers copy it like the rest.
    public var lastKickCheck = KickCheckReport()
    /// Added 2026-11-22 (UI diagnostics, user request). Rolling stats of the kick-shape test over the last ≤ 32
    /// measured kick-band hits (not gated notes, with pitch evidence — kicks AND other kick-band hits such as bass
    /// notes): median and 10th percentile of the pitch drop (dB), the share of them at/above the kick-shaped threshold
    /// (`KickShapeThresholds.shapedDropDB`, currently 2.5 dB; strong 4.0 dB), and how many values the stats cover.
    /// Producer: analysis thread (fixed ring, no allocation). Values keep their last state between checks; 0 / 0 samples
    /// until the first measured hit.
    public var kickDropMedianDB: Float = 0
    public var kickDropP10DB: Float = 0
    public var kickDropShapedShare: Float = 0
    public var kickDropSamples: UInt8 = 0
    // Stale feed (no audio delivered for `staleAfterSeconds`, published by `AudioEngine`): `audioBeatLocked` is
    // false and `audioCoasting` is true iff `audioBPM` > 0 (the last grid is still being extrapolated);
    // `audioTempoConfidence` is 0.

    public init() {}
}

/// One finished kick check of `VisAudio.AudioAnalyzer` (diagnostics / threshold calibration on real tracks). POD.
/// Ownership: written on the analysis thread only; read as part of an `AudioFeatures` copy.
public struct KickCheckReport: Sendable, Equatable, BitwiseCopyable {
    /// `AudioFeatures.kickCount` of the kick-band onset this check belongs to (its time was published as
    /// `lastKickHostTime` while `kickCount` had this value). A counter, not a host time, so it is bit-identical
    /// whatever the delivery block size.
    public var kickCount: UInt32 = 0
    /// Pre-AGC kick-band (LP 180 Hz) body level, dB.
    public var levelDB: Float = -120
    /// Pitch drop, dB: share of the added kick-band power below 90 Hz at 40–95 ms minus at 6–17 ms. 0 when
    /// `evidence` is false. Kick-shaped threshold: 4 dB.
    public var pitchDropDB: Float = 0
    /// Peak 1.5–6 kHz spectral-flux ratio (vs its 1.5 s mean) in the hop containing the onset and one hop either
    /// side (+ the short FFT's ≈ 12 ms window). Click threshold: 3.
    public var clickRatio: Float = 0
    /// Peak absolute 1.5–6 kHz flux (mean positive log10-magnitude change per bin, post-AGC) in the same window.
    public var clickFlux: Float = 0
    /// Peak absolute ≥ 7 kHz flux (hats / air) in the same window.
    public var airFlux: Float = 0
    /// Peak 150 Hz–2 kHz flux ratio (vs its mean) in the same window.
    public var midNorm: Float = 0
    /// A hat / snare(clap) detector candidate fired within ±15 ms of the onset. Diagnostics only: not used by `hasClick`.
    public var hatNear: Bool = false
    public var snareNear: Bool = false
    /// The onset added enough kick-band power over the hop before it for `pitchDropDB` to mean anything.
    public var evidence: Bool = false
    /// Not a gated note (no dip-and-return of the kick band within 95 ms): may steer the PLL.
    public var notGatedNote: Bool = false
    /// Rejected as a gated 303/bass note.
    public var rejectedAsNote: Bool = false
    /// notGatedNote && evidence && pitchDropDB ≥ 4: may change the grid's identity, counts as kick confirmation.
    public var kickShaped: Bool = false
    /// clickRatio ≥ 3, clickFlux ≥ 0.02 and clickFlux / airFlux in 0.4…4, after ≥ 1.5 s of signal: a broadband
    /// transient (beater click / distortion burst) came with the onset. A sub-bass note has none; a hat on it is
    /// air-dominated (ratio < 0.4), a clap band-limited mid (> 4).
    public var hasClick: Bool = false
    /// Increments (wrapping) per finished check.
    public var sequence: UInt32 = 0
    public init() {}
}

public enum ClockSource: UInt8, Sendable, BitwiseCopyable {
    case link       // Ableton Link session (Ableton profile only)
    case audio      // beat tracker on the captured master (the rekordbox profile's clock)
    case tap        // manual tap tempo
    case freeRun    // internal clock, last known tempo (`ClockState.coasting` when that tempo came from a source)
    case rkbx       // rkbx_link OSC (rekordbox's grid read from its memory; optional, rekordbox profile only)
}

public enum ClockWarning: UInt8, Sendable, BitwiseCopyable {
    case none
    case noLinkPeers          // Link drives the clock (Ableton profile) but nobody is in the session
    /// No longer produced (the Link-vs-audio guard was removed 2026-11-17: rekordbox clocks from audio only).
    /// Kept so existing UI code compiles; remove together with its consumers.
    case linkAudioMismatch
    case audioSilent          // no signal on the master
}

/// Musical time for one frame, computed by `VisSync.ClockArbiter` for the frame's *presentation* time.
/// Producer: `live-sync`. Consumer: `VisEngine` (render thread) and UI.
public struct ClockState: Sendable, Equatable, BitwiseCopyable {
    public var source: ClockSource = .freeRun
    /// Tempo of the active source (the target tempo), stable for display. While a phase slew is running the
    /// visual beat advances up to ±`maxRateDeviation` faster/slower than this.
    public var bpm: Double = 120
    /// Continuous beat count at the presentation time. Never jumps backwards; source switches are slewed.
    public var beat: Double = 0
    public var quantum: Double = 4
    /// Position in the bar, 0 ..< quantum.
    public var phase: Double { let p = beat.truncatingRemainder(dividingBy: quantum); return p < 0 ? p + quantum : p }
    public var linkPeers: Int = 0
    /// No longer produced (always nil since the Link-vs-audio guard was removed). Kept for existing UI code.
    public var linkAudioOffsetMs: Double? = nil
    public var warning: ClockWarning = .none
    /// 0–1 confidence of the active source.
    public var confidence: Float = 0
    /// Following a live reference (Link, or the audio beat with an accepted tempo) with the remaining phase
    /// error under `ClockSettings.lockedPhaseErrorMs`. false while slewing onto it, during a pending tempo change,
    /// and while coasting.
    public var locked: Bool = false
    /// Internal clock carrying on with the last tempo and phase of a real source (breakdown, beatless passage,
    /// audio lost). false for the internal clock before any source was ever seen.
    public var coasting: Bool = false
    /// Seconds since coasting started (presentation time), 0 when not coasting.
    public var coastingSeconds: Double = 0

    public init() {}
}
