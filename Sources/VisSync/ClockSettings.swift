/// The user's rig for a set: one host at a time (CLAUDE.md §2 "Rig profiles").
public enum RigProfile: UInt8, Sendable, Equatable, BitwiseCopyable, CaseIterable {
    /// Ableton Live 12: Link → MIDI clock → audio beat tracker → internal.
    case ableton
    /// rekordbox 7.2 + DDJ-FLX4: rkbx_link OSC (optional) → master-channel audio beat tracker → internal (coasting).
    /// No Link, no MIDI clock
    /// (user decision 2026-11-17: the Link tempo comes from rekordbox's Link sub-screen, not from the decks).
    case rekordbox
    /// Listening (user request 2026-11-29): music from a browser (Spotify Web, YouTube…) or the Spotify app, captured
    /// from the Mac's output. The rekordbox audio clock without rkbx_link, with a general-music tempo range.
    case listening

    /// Clock tunables for this rig. Switching profile = `ClockCommand.setSettings(profile.clockSettings)` on the
    /// one long-lived `ClockArbiter` (phase-continuous: the visual beat carries over and the new source is slewed).
    public var clockSettings: ClockSettings {
        switch self {
        case .ableton: .ableton
        case .rekordbox: .rekordbox
        case .listening: .listening
        }
    }

    /// Whether the app should run (enable) its `LinkSession` in this profile. Off in rekordbox: Link never joins the
    /// network, so the Local Network permission isn't needed for this rig.
    public var usesLink: Bool { clockSettings.linkDrivesClock }

    /// Whether the app should run its `RkbxReceiver` (UDP 127.0.0.1 only, no Local Network prompt) in this profile.
    public var usesRkbx: Bool { clockSettings.rkbxEnabled }
}

/// Tunables for `ClockArbiter`. Plain value type: sent to the render thread via `ClockCommand.setSettings`
/// and stored in recordings.
///
/// Use `.rekordbox` or `.ableton` (`RigProfile.clockSettings`). `init()` gives the rekordbox values.
/// Rationale for each threshold is next to it; the rekordbox values are tuned for 150–260 BPM.
public struct ClockSettings: Sendable, Equatable, BitwiseCopyable {
    // MARK: Chain
    /// true = Link drives the clock when it has peers (Ableton). false = Link is never captured or used
    /// (rekordbox: audio → internal).
    public var linkDrivesClock: Bool = false

    /// Beats per bar. Link bar phase is aligned modulo this.
    public var quantum: Double = 4
    /// Tempo the internal clock starts with before any source is known.
    public var initialBPM: Double = 175

    // MARK: Phase slew
    /// Max deviation of the visual beat rate from the active source's tempo while correcting phase.
    /// ±8 %: below what reads as "the visuals sped up" at these tempi, and it keeps the per-frame
    /// increment well inside ±10 %. Convergence time follows from it: |error| / 0.08 beats
    /// (e.g. a 0.5-beat error takes ~6.25 beats). It is also the largest tempo error of the audio estimate the
    /// phase loop can absorb without falling behind (see `audioTempoSmoothingSeconds`).
    public var maxRateDeviation: Double = 0.08
    /// Exponential time constant of the phase loop (in beats) once inside the linear region
    /// (|error| < maxRateDeviation × tau = 0.04 beat ≈ 14 ms @ 175). 0.5 beat settles 14 ms → < 5 ms in ~0.5 beat.
    public var slewTimeConstantBeats: Double = 0.5
    /// After a render gap longer than this (display sleep, stall) nobody saw the old phase: re-lock directly
    /// (still forwards only).
    public var relockAfterGapSeconds: Double = 1.0
    /// `ClockState.locked` needs the remaining phase error below this. 10 ms ≈ 0.04 beat @ 260 BPM: well under
    /// what reads as "off the kick", and above the jitter of the beat anchors.
    public var lockedPhaseErrorMs: Double = 10

    // MARK: Source health
    /// Link stays usable this long after the last peer left (its timeline keeps running), avoids flapping on
    /// a peer that blinks. After that: fall back.
    public var linkPeerGraceSeconds: Double = 1.0
    /// Audio features older than this (relative to the frame) = audio thread / capture dead.
    public var audioStaleSeconds: Double = 0.5
    /// Audio becomes a usable source at this tempo confidence and stops being one below `audioExitConfidence`.
    /// The tracker's tempo estimate also only feeds the clock while confidence ≥ the exit value, so breakdown
    /// noise never pollutes the tempo the clock coasts on and re-locks with.
    /// Entering needs confidence ≥ the exit value and either the enter value reached within the last
    /// `audioConfidenceWindowSeconds` (peak hold) or `audioBeatLocked` held for `audioEnterGridBeats`. Needed for
    /// half-time-only sections, where the tracker's per-beat presence alternates ≈ 0.39 / 0.61 and is ≥ 0.5 for
    /// only one beat in two (shorter than the hold), so a plain "≥ 0.5 held 0.5 s" never enters.
    public var audioEnterConfidence: Float = 0.5
    public var audioExitConfidence: Float = 0.3
    /// Peak-hold window for the enter confidence (max over the last 1–2 × this). 1 s ≥ 2 beats down to 120 BPM.
    public var audioConfidenceWindowSeconds: Double = 1.0
    /// Entering (either path) also needs the tracker's grid to have stood this many beats without a re-seed
    /// (an `audioGridEpoch` change or an `audioBPM` jump > `audioReseedRatio`), and the `audioBeatLocked` path needs the flag continuously for
    /// as long. Every re-seed starts locked at confidence 0.55 (a wrong first seed passes a plain flag check for
    /// ≥ 2 beats), and in breakdowns the flag flickers on 10–35 % of hops (audio-dsp). 2 beats = 0.46–0.8 s at
    /// 260–150, on top of `audioHoldSeconds`. 0 = off (then the lock path is the plain flag).
    public var audioEnterGridBeats: Double = 2
    /// `audioBPM` change between two consecutive features that counts as a re-seed. 3 % (audio-dsp): the PLL's
    /// per-kick corrections are far smaller.
    public var audioReseedRatio: Double = 0.03
    /// Entering audio also needs `AudioFeatures.audioGridKickConfirmed` (≥ 2 confirmed kicks on the current grid
    /// since its seed). Guards against a grid seeded by a 303 / pad / hats in a beatless intro. Half-time is fine:
    /// kicks every other beat confirm it. Off for Ableton (fallback only).
    public var audioRequireKickConfirmed: Bool = true
    /// Entering through the kick path needs `audioGridKickConfirmed` held this many beats, and then (health hold,
    /// 0.5 s) still up: 1 beat + 0.5 s = 2.2–3.2 beats continuous at 260–150 BPM, so a ~2-beat confirmation blip
    /// on an off-beat grid can't latch audio (pass 16 MJ-A). Measured cost vs no hold: +0.2–0.6 s on hard-cut
    /// re-entries, +0.35 s on cold start, +0.7–1.2 s on re-entry after a breakdown; 2 beats cost up to +6 s there
    /// (the tracker's confirmation flickers after a coast).
    public var audioEnterConfirmBeats: Double = 1
    /// Follow tempo only (user decision 2026-11-20): while the tracker is locked on a grid the kick gate won't let
    /// the clock follow, the internal clock adopts the tracker's filtered tempo (not its phase). Off for Ableton.
    public var audioTempoOnly: Bool = true
    /// Max relative tempo change per second while following tempo only. 0.08/s: a −8.6 % cut (175 → 160) is
    /// taken in ~1.1 s, and no frame's rate moves by more than a fraction of a per cent (well inside ±8 %).
    public var audioTempoOnlySlewPerSecond: Double = 0.08
    /// Safety valve for the kick confirmation: a grid that stayed continuously locked, without re-seed / epoch
    /// change / tempo jump, with the enter confidence reached, for this many beats is entered unconfirmed. Kicks
    /// the tracker's confirmation rejects (earlier trackers: tight clean kicks, rolling bass ≥ 158 BPM) would
    /// otherwise make the visuals coast through a whole track. 8 beats = 1.8–3.2 s. The valve also requires
    /// `AudioFeatures.audioGridKickShapedSinceSeed` (a kick-shaped hit, i.e. with a kick's pitch drop, has landed on
    /// this grid since its seed / jump): lock time alone is not enough, because a grid seeded on an off-beat
    /// bassline in a bass-only intro or breakdown can stay continuously locked and confident (rt-review pass 11 M3)
    /// and would put the visuals on the off-beat. Residual: kicks that fail both the confirmation and the shape
    /// check never open the valve; the clock then coasts (tap tempo is the operator's fallback). Measured with the
    /// 2026-11-18 analyzer: tight clean kicks with a normal pitch sweep (τ 0.05–0.06 s, 150→50 Hz) and four-on-the-
    /// floor with a rolling 49 Hz bass at 160/200 are confirmed (≥ 96 %) and don't need the valve; synthetic
    /// pitch-flat kicks (sweep ≤ 20 Hz above 50 Hz) are neither confirmed nor shaped and now never enter (the old
    /// valve took them after 5–6 s). 0 = no valve.
    public var audioEnterUnconfirmedBeats: Double = 8
    /// Entry gate when the tracker's tempo is a doubled below-range report (half-time or a wrong 2/3-tempo seed
    /// doubled to 4/3): the grid must stand this many beats instead of `audioEnterGridBeats` (the tracker's monitor
    /// re-seeds a wrong seed within ~1 s; 8 beats = 1.8–3.2 s).
    public var audioEnterFoldedBeats: Double = 8
    /// Audio health must hold a new state this long before it flips (both directions). Exception: the tracker
    /// reporting `audioCoasting` (≥ 2 missed beats, its own hysteresis) drops audio at once, so coasting and
    /// `coastingSeconds` start when the tracker's do.
    public var audioHoldSeconds: Double = 0.5
    /// Beat evidence (optional): audio stays a usable clock only while a kick was detected within this many beats
    /// (with a floor of `audioKickEvidenceMinSeconds`), to coast at a breakdown even if the tracker kept a high
    /// confidence. 0 = off (default in both profiles): if the onset detector undercounts heavily distorted kicks,
    /// the gate would coast through whole tracks. Re-enable (e.g. 8 beats = 2 bars) only once audio-dsp has
    /// confirmed the kick detection rate on this genre; the tracker's confidence decay already gets into coasting
    /// ~1.6 s after the last kick.
    public var audioKickEvidenceBeats: Double = 0
    public var audioKickEvidenceMinSeconds: Double = 2

    // MARK: Audio tempo filter
    /// EMA time constant for small audio tempo changes (pitch-bend / tracker jitter, tempo-fader moves).
    /// The phase loop only keeps up while the estimate is within `maxRateDeviation` of the music; during a ramp
    /// the estimate lags by ≈ slope × (tracker lag + τ). rekordbox 0.5 s: a ±8 % fader ramp over 2 s (4 %/s)
    /// adds only 2 % of lag on top of the tracker's own. Large transient deviations (nudges) don't reach the EMA:
    /// they are held by `audioTempoStepHoldSeconds`.
    public var audioTempoSmoothingSeconds: Double = 0.5
    /// A tracker tempo further than this from the clock tempo (and not an octave) is a step (hard cut, tempo
    /// change): it is accepted only after `audioTempoStepHoldSeconds`, then taken directly (no EMA lag).
    /// 4 %: above the EMA lag of a fast fader ramp (see above), below the smallest cut worth snapping to.
    public var audioTempoStepRatio: Double = 0.04
    /// The tracker refreshes `audioBPM` once per matched kick (every 0.23–0.40 s on four-on-the-floor, every 2–4
    /// beats on half-time). A step is accepted when it held this long **and** at least 2 tracker updates agreed
    /// (so one bad update, however long it stands on a half-time section, never passes), or after 4 × this
    /// with no contradicting update. 0.6 s = 1.5–2.6 beats at 150–260 (≥ 2 kicks on four-on-the-floor): rides
    /// out jog nudges, takes a hard cut within a couple of kicks of the tracker reporting it.
    public var audioTempoStepHoldSeconds: Double = 0.6
    /// A step that keeps moving (never confirmed) is taken at its newest value after this long, so the clock
    /// can't stay on frozen anchors indefinitely.
    public var audioStepGiveUpSeconds: Double = 3
    /// Step hold when the new tempo only exists as a doubled below-range report (2/3-tempo seed → 4/3 of the
    /// music): longer than the tracker's ~1 s monitor re-seed.
    public var audioFoldedStepHoldSeconds: Double = 2
    /// A ×2 octave flip pending (uninterrupted) this long stops blocking: the tracker is taken as running at ×2
    /// (tempo folded, its anchors followed modulo ½ beat, keeping the nearest of beat / half-beat: no jump).
    public var audioOctaveGiveUpSeconds: Double = 8
    /// A tracker tempo within this of ×2 or ×½ the clock tempo is an octave flip (same music, tracker unsure).
    public var audioOctaveTolerance: Double = 0.06
    /// Octave flips are folded back into the current octave; only a flip that holds this long (and ≥ 3 tracker
    /// updates) is accepted. 4 s ≈ 10–17 kicks on four-on-the-floor: a flickering tracker never halves or
    /// doubles the visuals. While a ×2 flip is pending its anchors are ignored (they can be off-beats) and audio
    /// can't become the source; a ×½ flip's anchors are true beats and are still followed.
    public var audioOctaveHoldSeconds: Double = 4
    /// Genre range (user decision 2026-11-28: 110–220, was 150–260, so 130 BPM tracks aren't doubled). A tracker tempo below the range whose double is inside
    /// it is read as a half-time report of the in-range tempo (its anchors are every other beat: true beats), and
    /// an octave flip to a tempo outside the range needs `audioOutOfRangeHoldSeconds` instead of the octave hold.
    /// min 0 = off (Ableton).
    public var audioPreferredMinBPM: Double = 110
    public var audioPreferredMaxBPM: Double = 220
    /// How long the tracker must stay below the range (continuously: any gap, silence or tracker coasting
    /// restarts it) before its tempo is taken as is (then still through the octave hold). A half-time report of
    /// the accepted in-range tempo (×2 ≈ it) never counts. 32 s: longer than a 16-bar half-time section at
    /// 150–175 BPM (22–26 s) plus margin.
    public var audioOutOfRangeHoldSeconds: Double = 32
    /// Coasting tempo: a slow average of the accepted audio tempo over this time constant is used when the clock
    /// starts coasting, if the tempo was steady (within 0.5 % of it). Over a 32-bar breakdown (~45 s at 175) a
    /// 0.1 % tempo error is 45 ms of drift; the 4 s average cuts the tracker's update jitter by ~3× vs the 0.5 s
    /// EMA. After a ramp (not steady) the current tempo is used instead. 0 = off.
    public var coastTempoAveragingSeconds: Double = 4

    // MARK: rkbx_link (optional clock source, rekordbox profile; user decision 2026-11-26)
    /// Use rkbx_link's OSC timeline when an `RkbxSource` is attached and it is healthy and agrees with the audio
    /// beat tracker. true for rekordbox, false for Ableton. Without an attached source this changes nothing.
    public var rkbxEnabled: Bool = true
    /// Trust rkbx_link over the audio (user decision 2026-11-28: "use rekordbox BPM instead of audio"). true: rkbx
    /// drives as soon as it is healthy (after `rkbxHealthHoldSeconds`), with no wait for audio agreement, and a
    /// disagreement with the audio beat never rejects it (it is only reported). Its BPM is used exactly as
    /// rekordbox shows it (never doubled or halved). The audio clock takes over only
    /// when rkbx is unhealthy (packets stop / stale, bad data, unstable). Exception (review S2, user decision
    /// 2026-12-04): until rkbx_link has sent a reported BPM (`/master/bpm/current`, only sent on change, so the
    /// slope cross-check `bpmMismatch` can't run yet), `rkbxDisagreeBeats` anchors in a row disagreeing with a
    /// kick-confirmed audio grid (a clean ×2 / ×½ grid excepted) count as bad data and hand the clock back to audio
    /// (sticky until a master / track change or renewed agreement). false: the 2026-11-26 behaviour (rkbx must
    /// agree with a kick-confirmed audio grid, and is rejected when it disagrees).
    public var rkbxTrusted: Bool = true
    /// Beat packets older than this = rkbx gone (stopped, paused, rekordbox closed). rkbx_link sends ~60 packets/s
    /// while a deck plays, so 0.25 s is ≥ 10 missed packets; with the frame time on top the clock is off rkbx within
    /// ~0.27 s.
    public var rkbxStaleSeconds: Double = 0.25
    /// rkbx must be healthy this long before it can drive the clock (not when it already does).
    public var rkbxHealthHoldSeconds: Double = 0.3
    /// Re-entry hold after rkbx was dropped while driving because it became unhealthy (hot cue / beat jump settling,
    /// packet stall): avoids flapping rkbx → audio → rkbx.
    public var rkbxReentryHoldSeconds: Double = 1.0
    /// rkbx drives alone (unverified) only after the audio reference has been absent this long and nothing on the
    /// current grid has disagreed (rt-review M1: a one-frame reference blip must not let a disagreeing rkbx in).
    public var rkbxUnverifiedAfterSeconds: Double = 2.0
    /// Agreement with a kick-confirmed audio grid: tempo within this (relative, after ×2 / ×½ folding)…
    public var rkbxTempoTolerance: Double = 0.015
    /// …and rkbx's beat within this of each audio beat anchor (modulo 1 beat).
    public var rkbxPhaseToleranceMs: Double = 40
    /// Consecutive agreeing audio beat anchors before rkbx may take over from a confirmed audio grid. A rejected
    /// rkbx needs twice as many to be trusted again (or a master / track change).
    public var rkbxAgreeBeats: Double = 4
    /// Consecutive disagreeing audio beat anchors that drop rkbx to audio (with `rkbxBlock` = disagree*). Sticky
    /// until a master / track change or renewed agreement.
    public var rkbxDisagreeBeats: Double = 4
    /// A tempo-only disagreement (phase still within tolerance) counts only after it has lasted this long: the
    /// tracker's tempo lags fader moves and master switches by ~1 s, its beat anchors don't.
    public var rkbxTempoDisagreeSeconds: Double = 3
    /// Tempo smoothing of rkbx's BPM (pitch-bend jitter): EMA time constant…
    public var rkbxTempoSmoothingSeconds: Double = 0.5
    /// …and max relative tempo change per second (master-deck switch with a tempo step: slewed, never a jump).
    /// 0.1/s follows a ±8 % tempo-fader move over 2 s (4 %/s) without extra lag.
    public var rkbxTempoSlewPerSecond: Double = 0.1
    /// Align the visual bar to rekordbox's grid downbeat (rkbx sends the bar phase with `subdiv 4`). Whole beats are
    /// applied as forward-only skips at a beat boundary, like Link. false = modulo 1 beat only.
    public var rkbxAlignBars: Bool = true
    /// rkbx timeline delay in ms (positive = rkbx is ahead of the audio heard), applied on top of the learned offset.
    public var rkbxOffsetMs: Double = 0
    /// Learn the rkbx-vs-audio offset (rekordbox's playhead runs ahead of the FLX4 output by its buffer latency)
    /// from agreeing anchors, slowly (5 % per anchor), clamped to ±`rkbxMaxLearnedOffsetMs`. Kept when audio goes.
    public var rkbxLearnOffset: Bool = true
    public var rkbxMaxLearnedOffsetMs: Double = 25

    // MARK: Manual
    /// Clamp for the accumulated manual nudge.
    public var maxNudgeMs: Double = 500

    public init() {}

    /// Returns a copy where every invalid field (NaN, ±inf, out of range) is replaced by the value from
    /// `fallback` (normally the settings currently in use). Never trusts UI / file input on the render thread.
    public func sanitized(fallback f: ClockSettings) -> ClockSettings {
        var o = self
        func pick(_ v: Double, _ old: Double, _ ok: (Double) -> Bool) -> Double { v.isFinite && ok(v) ? v : old }
        func pickF(_ v: Float, _ old: Float) -> Float { v.isFinite && v >= 0 && v <= 1 ? v : old }
        let positive: (Double) -> Bool = { $0 > 0 }
        let nonNegative: (Double) -> Bool = { $0 >= 0 }
        o.quantum = pick(quantum, f.quantum) { $0 >= 1 && $0 <= 64 }
        o.initialBPM = pick(initialBPM, f.initialBPM) { $0 >= 20 && $0 <= 400 }
        o.maxRateDeviation = pick(maxRateDeviation, f.maxRateDeviation) { $0 >= 0 && $0 <= 0.5 }
        o.slewTimeConstantBeats = pick(slewTimeConstantBeats, f.slewTimeConstantBeats, positive)
        o.relockAfterGapSeconds = pick(relockAfterGapSeconds, f.relockAfterGapSeconds, positive)
        o.lockedPhaseErrorMs = pick(lockedPhaseErrorMs, f.lockedPhaseErrorMs, positive)
        o.linkPeerGraceSeconds = pick(linkPeerGraceSeconds, f.linkPeerGraceSeconds, nonNegative)
        o.audioStaleSeconds = pick(audioStaleSeconds, f.audioStaleSeconds, positive)
        o.audioEnterConfidence = pickF(audioEnterConfidence, f.audioEnterConfidence)
        o.audioExitConfidence = pickF(audioExitConfidence, f.audioExitConfidence)
        // Hysteresis must hold (enter >= exit), else entering audio would be easier than staying in it.
        if o.audioEnterConfidence < o.audioExitConfidence {
            o.audioEnterConfidence = f.audioEnterConfidence; o.audioExitConfidence = f.audioExitConfidence
        }
        let upTo60: (Double) -> Bool = { $0 >= 0 && $0 <= 60 }
        let upTo16: (Double) -> Bool = { $0 >= 0 && $0 <= 16 }
        o.audioHoldSeconds = pick(audioHoldSeconds, f.audioHoldSeconds, upTo60)
        o.audioKickEvidenceBeats = pick(audioKickEvidenceBeats, f.audioKickEvidenceBeats, nonNegative)
        o.audioKickEvidenceMinSeconds = pick(audioKickEvidenceMinSeconds, f.audioKickEvidenceMinSeconds, nonNegative)
        o.audioTempoSmoothingSeconds = pick(audioTempoSmoothingSeconds, f.audioTempoSmoothingSeconds, positive)
        o.audioTempoStepRatio = pick(audioTempoStepRatio, f.audioTempoStepRatio) { $0 > 0 && $0 < 0.25 }
        o.audioTempoStepHoldSeconds = pick(audioTempoStepHoldSeconds, f.audioTempoStepHoldSeconds, upTo60)
        o.audioOctaveTolerance = pick(audioOctaveTolerance, f.audioOctaveTolerance) { $0 > 0 && $0 < 0.2 }
        o.audioOctaveHoldSeconds = pick(audioOctaveHoldSeconds, f.audioOctaveHoldSeconds, upTo60)
        o.audioConfidenceWindowSeconds = pick(audioConfidenceWindowSeconds, f.audioConfidenceWindowSeconds, positive)
        o.audioEnterGridBeats = pick(audioEnterGridBeats, f.audioEnterGridBeats, upTo16)
        o.audioEnterConfirmBeats = pick(audioEnterConfirmBeats, f.audioEnterConfirmBeats, upTo16)
        o.audioEnterUnconfirmedBeats = pick(audioEnterUnconfirmedBeats, f.audioEnterUnconfirmedBeats, upTo16)
        o.audioEnterFoldedBeats = pick(audioEnterFoldedBeats, f.audioEnterFoldedBeats, upTo16)
        o.audioReseedRatio = pick(audioReseedRatio, f.audioReseedRatio) { $0 > 0 && $0 < 1 }
        o.audioStepGiveUpSeconds = pick(audioStepGiveUpSeconds, f.audioStepGiveUpSeconds) { $0 > 0 && $0 <= 60 }
        o.audioFoldedStepHoldSeconds = pick(audioFoldedStepHoldSeconds, f.audioFoldedStepHoldSeconds, upTo60)
        o.audioOctaveGiveUpSeconds = pick(audioOctaveGiveUpSeconds, f.audioOctaveGiveUpSeconds) { $0 > 0 && $0 <= 60 }
        o.audioTempoOnlySlewPerSecond = pick(audioTempoOnlySlewPerSecond, f.audioTempoOnlySlewPerSecond) { $0 > 0 && $0 <= 0.5 }
        o.audioPreferredMinBPM = pick(audioPreferredMinBPM, f.audioPreferredMinBPM) { $0 >= 0 && $0 <= 400 }
        o.audioPreferredMaxBPM = pick(audioPreferredMaxBPM, f.audioPreferredMaxBPM) { $0 > 0 && $0 <= 400 }
        if o.audioPreferredMaxBPM < o.audioPreferredMinBPM {
            o.audioPreferredMinBPM = f.audioPreferredMinBPM; o.audioPreferredMaxBPM = f.audioPreferredMaxBPM
        }
        o.audioOutOfRangeHoldSeconds = pick(audioOutOfRangeHoldSeconds, f.audioOutOfRangeHoldSeconds, upTo60)
        o.coastTempoAveragingSeconds = pick(coastTempoAveragingSeconds, f.coastTempoAveragingSeconds, nonNegative)
        o.maxNudgeMs = pick(maxNudgeMs, f.maxNudgeMs, nonNegative)
        o.rkbxStaleSeconds = pick(rkbxStaleSeconds, f.rkbxStaleSeconds) { $0 > 0 && $0 <= 5 }
        o.rkbxHealthHoldSeconds = pick(rkbxHealthHoldSeconds, f.rkbxHealthHoldSeconds) { $0 >= 0 && $0 <= 10 }
        o.rkbxReentryHoldSeconds = pick(rkbxReentryHoldSeconds, f.rkbxReentryHoldSeconds) { $0 >= 0 && $0 <= 10 }
        o.rkbxUnverifiedAfterSeconds = pick(rkbxUnverifiedAfterSeconds, f.rkbxUnverifiedAfterSeconds) { $0 >= 0 && $0 <= 30 }
        o.rkbxTempoTolerance = pick(rkbxTempoTolerance, f.rkbxTempoTolerance) { $0 > 0 && $0 < 0.2 }
        o.rkbxPhaseToleranceMs = pick(rkbxPhaseToleranceMs, f.rkbxPhaseToleranceMs) { $0 > 0 && $0 <= 200 }
        o.rkbxAgreeBeats = pick(rkbxAgreeBeats, f.rkbxAgreeBeats) { $0 >= 1 && $0 <= 64 }
        o.rkbxTempoDisagreeSeconds = pick(rkbxTempoDisagreeSeconds, f.rkbxTempoDisagreeSeconds) { $0 >= 0 && $0 <= 30 }
        o.rkbxDisagreeBeats = pick(rkbxDisagreeBeats, f.rkbxDisagreeBeats) { $0 >= 1 && $0 <= 64 }
        o.rkbxTempoSmoothingSeconds = pick(rkbxTempoSmoothingSeconds, f.rkbxTempoSmoothingSeconds) { $0 > 0 && $0 <= 10 }
        o.rkbxTempoSlewPerSecond = pick(rkbxTempoSlewPerSecond, f.rkbxTempoSlewPerSecond) { $0 > 0 && $0 <= 1 }
        o.rkbxOffsetMs = pick(rkbxOffsetMs, f.rkbxOffsetMs) { abs($0) <= 200 }
        o.rkbxMaxLearnedOffsetMs = pick(rkbxMaxLearnedOffsetMs, f.rkbxMaxLearnedOffsetMs) { $0 >= 0 && $0 <= 100 }
        return o
    }

    /// rekordbox 7.2 + DDJ-FLX4 profile (current default): rkbx_link (optional; trusted whenever healthy,
    /// `rkbxTrusted`) → the master-channel beat tracker → internal (coasting).
    public static let rekordbox = ClockSettings()

    /// The pre-2026-11-28 genre range (150–260 BPM) on the rekordbox profile: pairs with `BeatTrackerConfiguration.hardcore`.
    public static let rekordboxHardcore: ClockSettings = {
        var s = ClockSettings()
        s.audioPreferredMinBPM = 150
        s.audioPreferredMaxBPM = 260
        return s
    }()

    /// Listening profile: audio beat tracker only (no rkbx_link, no Link), half/double prior 90–180 BPM (pop, hip-hop,
    /// house, techno, dnb half-time…), starting tempo 120.
    public static let listening: ClockSettings = {
        var s = ClockSettings()
        s.rkbxEnabled = false
        s.rkbxTrusted = false
        s.audioPreferredMinBPM = 90
        s.audioPreferredMaxBPM = 180
        s.initialBPM = 120
        return s
    }()

    /// Ableton Live 12 profile: Link → audio → tap → internal. Steady tempo from Link; audio is only the fallback,
    /// so its filter keeps the earlier, gentler 1 s EMA.
    public static let ableton: ClockSettings = {
        var s = ClockSettings()
        s.linkDrivesClock = true
        s.audioTempoSmoothingSeconds = 1.0
        s.audioPreferredMinBPM = 0  // any genre in Live sets; audio is only the fallback
        s.audioEnterGridBeats = 0   // fallback only (Ableton work parked): keep the M1 start-up timing
        s.audioRequireKickConfirmed = false
        s.audioTempoOnly = false
        s.rkbxEnabled = false       // rkbx_link is a rekordbox tool
        s.rkbxTrusted = false
        return s
    }()
}
