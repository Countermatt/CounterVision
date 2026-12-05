//! Clock arbiter: a line-for-line port of the Swift `ClockArbiter` (`Sources/VisSync/ClockArbiter.swift`) for the
//! rekordbox / Listening chain **audio beat tracker → tap tempo → internal (coasting)**. The Link and rkbx_link
//! branches are not ported (with neither attached, the Swift arbiter takes exactly the paths kept here).
//!
//! - The visual `beat` is never set from a source: each frame it advances at the source tempo plus a phase
//!   correction clamped to ±`max_rate_deviation` (exponential, τ = `slew_time_constant_beats`), so it is monotonic
//!   and every source change, nudge or tap is slewed.
//! - Audio drives only with a stable, kick-backed grid (entry gates, health hysteresis); its tempo goes through a
//!   filter (EMA for small changes, held steps, octave flips folded back unless they persist, the preferred range).
//! - A grid the kick gate rejects can still set the tempo (tempo only, slewed ≤ 8 %/s), never the phase.
//!
//! Times are raw host ticks (`u64`, 0 = never) on a `Timebase`, as in Swift: the golden test
//! (`tests/arbiter_golden.rs`) replays the Swift run's exact inputs and compares every frame.
//!
//! Threading: owned by the render loop. Commands (`tap`, `nudge`, `set_settings`, …) are plain method calls on the
//! same thread. No allocation, no locks, no panics.

// Swift-shaped guards (`guard x > 0` is false for NaN, as written): kept literally.
#![allow(clippy::neg_cmp_op_on_partial_ord)]

use crate::clock::{sclamp, smax, smin, ClockSettings, ClockSource, ClockState, TapTempo, Timebase};

/// One audio analysis snapshot, as the arbiter reads it (Swift `AudioFeatures`, clock fields).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct ArbiterAudio {
    /// Host time of the analysed hop, 0 = no features yet.
    pub host_time: u64,
    /// Tracker tempo, 0 = unknown.
    pub bpm: f64,
    /// Host time of the most recent estimated beat, 0 = none.
    pub beat_host_time: u64,
    pub confidence: f32,
    pub beat_locked: bool,
    pub coasting: bool,
    pub grid_epoch: u32,
    pub kick_confirmed: bool,
    pub kick_shaped_since_seed: bool,
    pub kick_count: u32,
    pub silent: bool,
}

/// Swift `AudioTempoPending` (same raw values).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum TempoPending {
    None = 0,
    Step = 1,
    Octave = 2,
}

/// Why audio isn't driving (Swift `AudioEntryBlock`, same raw values).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum EntryBlock {
    None = 0,
    Stale = 1,
    Coasting = 2,
    NotLocked = 3,
    Step = 4,
    Octave = 5,
    Grid = 6,
    Kick = 7,
}

/// Swift `ClockDiagnostics`, audio / tap part.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ClockDiagnostics {
    pub phase_error_beats: f64,
    /// Whole beats skipped forward this frame by the bar alignment (free-run, modulus = quantum): consumers counting
    /// beats via `floor(beat)` should treat such a frame as one beat event.
    pub skipped_beats: f64,
    pub skipped_beats_total: f64,
    pub audio_healthy: bool,
    pub audio_kick_evidence: bool,
    pub audio_grid_stable_seconds: f64,
    pub audio_grid_epoch: u32,
    pub audio_kick_confirmed: bool,
    pub audio_kick_shaped: bool,
    pub audio_entry_blocked: EntryBlock,
    pub audio_entry_blocked_seconds: f64,
    pub audio_tracker_double: bool,
    pub audio_tempo_only: bool,
    pub audio_reseed_drops: u32,
    pub tap_active: bool,
    pub raw_audio_bpm: f64,
    pub smoothed_audio_bpm: f64,
    pub audio_tempo_pending: TempoPending,
    pub pending_audio_bpm: f64,
    pub user_offset_ms: f64,
    pub tap_bpm: Option<f64>,
    pub non_finite_recoveries: u32,
}

impl Default for ClockDiagnostics {
    fn default() -> Self {
        Self {
            phase_error_beats: 0.0,
            skipped_beats: 0.0,
            skipped_beats_total: 0.0,
            audio_healthy: false,
            audio_kick_evidence: false,
            audio_grid_stable_seconds: 0.0,
            audio_grid_epoch: 0,
            audio_kick_confirmed: false,
            audio_kick_shaped: false,
            audio_entry_blocked: EntryBlock::None,
            audio_entry_blocked_seconds: 0.0,
            audio_tracker_double: false,
            audio_tempo_only: false,
            audio_reseed_drops: 0,
            tap_active: false,
            raw_audio_bpm: 0.0,
            smoothed_audio_bpm: 0.0,
            audio_tempo_pending: TempoPending::None,
            pending_audio_bpm: 0.0,
            user_offset_ms: 0.0,
            tap_bpm: None,
            non_finite_recoveries: 0,
        }
    }
}

/// Picks 0.5, 1 or 2: the octave multiple closest to `ratio` (Swift `foldMultiple`).
#[inline]
pub fn fold_multiple(ratio: f64) -> f64 {
    if !(ratio > 0.0 && ratio.is_finite()) {
        return 1.0;
    }
    let l = ratio.log2();
    if l > 0.5 {
        2.0
    } else if l < -0.5 {
        0.5
    } else {
        1.0
    }
}

/// x wrapped into [−m/2, m/2] (Swift `wrap`: `.rounded()` = round half away from zero).
#[inline]
fn wrap(x: f64, m: f64) -> f64 {
    x - m * (x / m).round()
}

/// x wrapped into [0, m) (Swift `wrapPositive`, `truncatingRemainder`).
#[inline]
fn wrap_positive(x: f64, m: f64) -> f64 {
    let r = x % m;
    if r < 0.0 { r + m } else { r }
}

pub struct ClockArbiter {
    tb: Timebase,
    settings: ClockSettings,
    diagnostics: ClockDiagnostics,

    // Visual clock
    started: bool,
    pending_handover: bool,
    last_t: u64,
    visual_beat: f64,
    last_state: ClockState,
    source: ClockSource,
    last_frac_err: f64,

    // Free-run timeline
    free_anchor_t: u64,
    free_anchor_beat: f64,
    free_bpm: f64,

    // Coasting
    ever_tracked: bool,
    last_real_source_t: u64,
    coast_start_t: u64,

    // Manual
    user_offset_ms: f64,
    tap: TapTempo,

    // Audio health
    audio_healthy: bool,
    audio_pending_since: u64,
    last_audio_beat_t: u64,
    last_raw_beat_t: u64,
    last_kick_count: u32,
    last_kick_evidence_t: u64,

    // Audio tempo filter
    audio_smoothed_bpm: f64,
    audio_coast_bpm: f64,
    tempo_pending: TempoPending,
    tempo_pending_bpm: f64,
    tempo_pending_since: u64,
    tempo_pending_multiple: f64,
    tempo_pending_updates: u32,
    step_pending_first_since: u64,
    last_tempo_update_t: u64,
    last_raw_bpm: f64,
    below_range_since: u64,

    // Grid stability
    last_feat_bpm: f64,
    grid_stable_since: u64,
    beat_locked_since: u64,
    last_grid_epoch: u32,
    last_raw_folded: bool,
    tracker_double: bool,
    octave_pending_first_since: u64,
    entry_blocked_locked_since: u64,
    valve_armed: bool,
    last_kick_shaped: bool,
    coasted_since_epoch: bool,
    kick_confirmed_since: u64,

    // Enter-confidence peak hold
    conf_bucket_cur: f32,
    conf_bucket_prev: f32,
    conf_bucket_start: u64,
}

impl ClockArbiter {
    pub fn new(settings: ClockSettings, tb: Timebase) -> Self {
        let s = settings.sanitized(&ClockSettings::rekordbox());
        Self {
            tb,
            settings: s,
            diagnostics: ClockDiagnostics::default(),
            started: false,
            pending_handover: false,
            last_t: 0,
            visual_beat: 0.0,
            last_state: ClockState::default(),
            source: ClockSource::FreeRun,
            last_frac_err: 0.0,
            free_anchor_t: 0,
            free_anchor_beat: 0.0,
            free_bpm: s.initial_bpm,
            ever_tracked: false,
            last_real_source_t: 0,
            coast_start_t: 0,
            user_offset_ms: 0.0,
            tap: TapTempo::default(),
            audio_healthy: false,
            audio_pending_since: 0,
            last_audio_beat_t: 0,
            last_raw_beat_t: 0,
            last_kick_count: 0,
            last_kick_evidence_t: 0,
            audio_smoothed_bpm: 0.0,
            audio_coast_bpm: 0.0,
            tempo_pending: TempoPending::None,
            tempo_pending_bpm: 0.0,
            tempo_pending_since: 0,
            tempo_pending_multiple: 1.0,
            tempo_pending_updates: 0,
            step_pending_first_since: 0,
            last_tempo_update_t: 0,
            last_raw_bpm: 0.0,
            below_range_since: 0,
            last_feat_bpm: 0.0,
            grid_stable_since: 0,
            beat_locked_since: 0,
            last_grid_epoch: 0,
            last_raw_folded: false,
            tracker_double: false,
            octave_pending_first_since: 0,
            entry_blocked_locked_since: 0,
            valve_armed: false,
            last_kick_shaped: false,
            coasted_since_epoch: false,
            kick_confirmed_since: 0,
            conf_bucket_cur: 0.0,
            conf_bucket_prev: 0.0,
            conf_bucket_start: 0,
        }
    }

    pub fn settings(&self) -> &ClockSettings {
        &self.settings
    }
    pub fn diagnostics(&self) -> &ClockDiagnostics {
        &self.diagnostics
    }
    pub fn timebase(&self) -> Timebase {
        self.tb
    }

    // MARK: Commands (Swift `ClockCommand`)

    /// Tap at host time `h` (the event's own time, not "now"). 0 is ignored.
    pub fn tap(&mut self, h: u64) {
        if h != 0 {
            self.tap.tap(h, &self.tb);
        }
    }
    pub fn reset_tap(&mut self) {
        self.tap = TapTempo::default();
    }
    /// Positive = visuals earlier, in ms. Accumulates, clamped to ±`max_nudge_ms`; slewed like any phase change.
    pub fn nudge(&mut self, ms: f64) {
        if ms.is_finite() {
            self.user_offset_ms =
                sclamp(self.user_offset_ms + ms, -self.settings.max_nudge_ms, self.settings.max_nudge_ms);
        }
    }
    pub fn reset_nudge(&mut self) {
        self.user_offset_ms = 0.0;
    }
    pub fn set_quantum(&mut self, q: f64) {
        let s = ClockSettings { quantum: q, ..self.settings };
        self.settings = s.sanitized(&self.settings);
    }
    /// Profile switch (phase-continuous: the visual beat carries over and the new source is slewed).
    pub fn set_settings(&mut self, s: ClockSettings) {
        self.settings = s.sanitized(&self.settings);
        self.user_offset_ms = sclamp(self.user_offset_ms, -self.settings.max_nudge_ms, self.settings.max_nudge_ms);
    }

    /// Continue from another clock's last state (`h` = its presentation time, 0 = from the next frame).
    pub fn handover(&mut self, last: &ClockState, h: u64) {
        if !last.beat.is_finite() {
            return;
        }
        self.visual_beat = last.beat;
        if last.bpm.is_finite() && last.bpm >= 20.0 && last.bpm <= 400.0 {
            self.free_bpm = last.bpm;
        }
        let s = ClockSettings { quantum: last.quantum, ..self.settings };
        self.settings = s.sanitized(&self.settings);
        self.source = ClockSource::FreeRun;
        self.free_anchor_beat = self.visual_beat - self.offset_beats(self.free_bpm);
        self.last_frac_err = 0.0;
        self.last_state = *last;
        self.last_state.source = ClockSource::FreeRun;
        self.started = true;
        self.ever_tracked = self.ever_tracked
            || matches!(last.source, ClockSource::Link | ClockSource::Audio | ClockSource::Rkbx)
            || last.coasting;
        self.valve_armed = false;
        self.coasted_since_epoch = false;
        self.kick_confirmed_since = 0;
        self.last_kick_shaped = false;
        self.last_grid_epoch = 0;
        self.audio_healthy = false;
        self.audio_pending_since = 0;
        if h != 0 {
            self.last_t = h;
            self.free_anchor_t = h;
            self.coast_start_t = h;
            self.pending_handover = false;
        } else {
            self.pending_handover = true;
        }
    }

    #[inline]
    fn d(&self, a: u64, b: u64) -> f64 {
        self.tb.delta(a, b)
    }

    #[inline]
    fn offset_beats(&self, bpm: f64) -> f64 {
        self.user_offset_ms * bpm / 60_000.0
    }

    #[inline]
    fn in_preferred_range(&self, bpm: f64) -> bool {
        self.settings.audio_preferred_min_bpm <= 0.0
            || (bpm >= self.settings.audio_preferred_min_bpm && bpm <= self.settings.audio_preferred_max_bpm)
    }

    fn clear_tempo_pending(&mut self) {
        self.tempo_pending = TempoPending::None;
        self.tempo_pending_bpm = 0.0;
        self.tempo_pending_since = 0;
        self.tempo_pending_multiple = 1.0;
        self.tempo_pending_updates = 0;
        self.step_pending_first_since = 0;
        self.octave_pending_first_since = 0;
    }

    /// The clock for the frame presented at host time `t` (Swift `step` with no Link and no rkbx_link).
    pub fn step(&mut self, t: u64, audio: &ArbiterAudio) -> ClockState {
        let s = self.settings;
        let q = s.quantum;
        if self.pending_handover {
            self.pending_handover = false;
            self.last_t = t;
            self.free_anchor_t = t;
            self.coast_start_t = t;
        } else if self.started && t <= self.last_t {
            return self.last_state; // same or earlier presentation time: never go back
        }
        let dt = if self.started { self.d(t, self.last_t) } else { 0.0 };

        // --- Audio inputs
        let audio_fresh = audio.host_time != 0 && self.d(t, audio.host_time).abs() < s.audio_stale_seconds;
        let bpm_ok = audio.bpm >= 40.0 && audio.bpm <= 300.0;
        let confident = audio.confidence >= s.audio_exit_confidence;
        let usable_update = audio_fresh && bpm_ok && !audio.silent && confident;
        let conf: f32 = if audio.confidence.is_finite() { audio.confidence } else { 0.0 };
        if audio.beat_host_time != 0 {
            self.last_raw_beat_t = audio.beat_host_time;
        }
        if audio_fresh && bpm_ok {
            if self.last_feat_bpm <= 0.0 || (audio.bpm / self.last_feat_bpm - 1.0).abs() > s.audio_reseed_ratio {
                self.grid_stable_since = t;
                self.beat_locked_since = 0;
            }
            self.last_feat_bpm = audio.bpm;
        } else {
            self.last_feat_bpm = 0.0;
            self.grid_stable_since = 0;
        }
        let epoch_changed = audio.grid_epoch != self.last_grid_epoch;
        if epoch_changed {
            self.last_grid_epoch = audio.grid_epoch;
            if bpm_ok && audio_fresh {
                self.grid_stable_since = t;
            }
            self.beat_locked_since = 0;
        }
        // Valve arming (see the Swift comments: per epoch, disarmed by coasting, re-armed by kick evidence).
        if audio.coasting {
            self.coasted_since_epoch = true;
        }
        if audio.kick_confirmed && audio_fresh {
            if self.kick_confirmed_since == 0 {
                self.kick_confirmed_since = t;
            }
        } else {
            self.kick_confirmed_since = 0;
        }
        let arm_beat_sec = if bpm_ok { 60.0 / audio.bpm } else { 0.3 };
        let confirmed_for =
            if self.kick_confirmed_since == 0 { -1.0 } else { self.d(t, self.kick_confirmed_since) };
        let confirmation_held = confirmed_for >= arm_beat_sec;
        let confirmation_held_for_entry =
            confirmed_for >= smax(arm_beat_sec, s.audio_enter_confirm_beats * arm_beat_sec);
        if epoch_changed {
            self.valve_armed = audio.kick_confirmed;
            self.coasted_since_epoch = audio.coasting;
        }
        if audio.coasting {
            self.valve_armed = false;
        } else if confirmation_held
            || (audio.kick_shaped_since_seed && !self.last_kick_shaped && !self.coasted_since_epoch)
        {
            self.valve_armed = true;
        }
        self.last_kick_shaped = audio.kick_shaped_since_seed;
        if audio.beat_locked && audio_fresh {
            if self.beat_locked_since == 0 {
                self.beat_locked_since = t;
            }
        } else {
            self.beat_locked_since = 0;
        }
        if audio.kick_count != self.last_kick_count {
            self.last_kick_count = audio.kick_count;
            self.last_kick_evidence_t = t;
        }

        // --- Audio tempo filter
        if audio.coasting || !audio_fresh || audio.silent {
            self.below_range_since = 0;
        }
        if usable_update {
            let new_update = audio.bpm != self.last_raw_bpm;
            self.last_raw_bpm = audio.bpm;
            self.filter_audio_tempo(audio.bpm, new_update, t, dt);
        }
        let anchors_valid = self.tempo_pending == TempoPending::None
            || (self.tempo_pending == TempoPending::Octave && self.tempo_pending_multiple < 1.0);
        if usable_update && anchors_valid && audio.beat_host_time != 0 {
            self.last_audio_beat_t = audio.beat_host_time;
        }

        // Enter-confidence peak hold.
        if self.conf_bucket_start == 0 || self.d(t, self.conf_bucket_start) >= s.audio_confidence_window_seconds {
            self.conf_bucket_prev = if self.conf_bucket_start == 0 { 0.0 } else { self.conf_bucket_cur };
            self.conf_bucket_cur = conf;
            self.conf_bucket_start = t;
        } else {
            self.conf_bucket_cur = if conf >= self.conf_bucket_cur { conf } else { self.conf_bucket_cur };
        }
        let conf_held = if self.conf_bucket_prev >= self.conf_bucket_cur {
            self.conf_bucket_prev
        } else {
            self.conf_bucket_cur
        };

        // --- Audio health (hysteresis)
        let beat_age = if self.last_raw_beat_t == 0 { f64::INFINITY } else { self.d(t, self.last_raw_beat_t) };
        let beat_fresh = bpm_ok && beat_age < smax(2.0, 4.0 * 60.0 / audio.bpm);
        let kick_evidence = if s.audio_kick_evidence_beats <= 0.0 {
            true
        } else {
            let tempo = if self.audio_smoothed_bpm > 0.0 {
                self.audio_smoothed_bpm
            } else if bpm_ok {
                audio.bpm
            } else {
                self.free_bpm
            };
            let window =
                smax(s.audio_kick_evidence_min_seconds, s.audio_kick_evidence_beats * 60.0 / smax(40.0, tempo));
            self.last_kick_evidence_t != 0 && self.d(t, self.last_kick_evidence_t) < window
        };
        let base_ok = audio_fresh
            && !audio.silent
            && bpm_ok
            && beat_fresh
            && kick_evidence
            && self.last_audio_beat_t != 0
            && conf >= s.audio_exit_confidence
            && !audio.coasting;
        let grid_beats = if s.audio_enter_grid_beats > 0.0 && self.last_raw_folded {
            smax(s.audio_enter_grid_beats, s.audio_enter_folded_beats)
        } else {
            s.audio_enter_grid_beats
        };
        let beat_sec = 60.0 / if self.last_raw_folded { 2.0 * audio.bpm } else { audio.bpm };
        let grid_age = if self.grid_stable_since == 0 { -1.0 } else { self.d(t, self.grid_stable_since) };
        let lock_age = if self.beat_locked_since == 0 { -1.0 } else { self.d(t, self.beat_locked_since) };
        let grid_stable = grid_beats <= 0.0 || grid_age >= grid_beats * beat_sec;
        let lock_held = lock_age >= 0.0 && lock_age >= grid_beats * beat_sec;
        let unconf = s.audio_enter_unconfirmed_beats * beat_sec;
        let valve = s.audio_enter_unconfirmed_beats > 0.0
            && grid_age >= unconf
            && lock_age >= unconf
            && conf_held >= s.audio_enter_confidence
            && audio.kick_shaped_since_seed
            && self.valve_armed;
        let kick_ok = !s.audio_require_kick_confirmed || confirmation_held_for_entry || valve;
        let enter_ok = grid_stable && kick_ok && (lock_held || conf_held >= s.audio_enter_confidence);
        let audio_good_now = base_ok && (self.audio_healthy || enter_ok);
        if !self.started {
            self.audio_healthy = audio_good_now;
        } else if self.audio_healthy && audio.coasting {
            self.audio_healthy = false;
            self.audio_pending_since = 0;
        } else if self.audio_healthy && epoch_changed && s.audio_require_kick_confirmed && !audio.kick_confirmed {
            // A re-seeded grid no kick backs yet: leave audio now (rt-review pass 13 MJ-1 / pass 15 MAJOR-2).
            self.audio_healthy = false;
            self.audio_pending_since = 0;
            self.diagnostics.audio_reseed_drops = self.diagnostics.audio_reseed_drops.wrapping_add(1);
        } else if audio_good_now != self.audio_healthy {
            if self.audio_pending_since == 0 {
                self.audio_pending_since = t;
            }
            if self.d(t, self.audio_pending_since) >= s.audio_hold_seconds {
                self.audio_healthy = audio_good_now;
                self.audio_pending_since = 0;
            }
        } else {
            self.audio_pending_since = 0;
        }

        let audio_bpm_eff = self.audio_smoothed_bpm; // no Link octave fold in this port

        // --- Source selection: audio → tap → internal
        let tap_bpm = self.tap.bpm();
        let entry_blocked = self.tempo_pending == TempoPending::Step
            || (self.tempo_pending == TempoPending::Octave && self.tempo_pending_multiple > 1.0);
        let audio_usable =
            self.audio_healthy && audio_bpm_eff > 0.0 && !(entry_blocked && self.source != ClockSource::Audio);
        let tap_usable = tap_bpm.is_some() && self.tap.anchor_host_time() > self.last_real_source_t;
        let new_source = if audio_usable {
            ClockSource::Audio
        } else if tap_usable {
            ClockSource::Tap
        } else {
            ClockSource::FreeRun
        };

        // --- Why audio isn't driving (UI)
        let mut block = EntryBlock::None;
        if new_source != ClockSource::Audio {
            block = if !audio_fresh || audio.silent {
                EntryBlock::Stale
            } else if audio.coasting {
                EntryBlock::Coasting
            } else if !base_ok || !(audio.beat_locked || conf_held >= s.audio_enter_confidence) {
                EntryBlock::NotLocked
            } else if self.tempo_pending == TempoPending::Step {
                EntryBlock::Step
            } else if self.tempo_pending == TempoPending::Octave && self.tempo_pending_multiple > 1.0 {
                EntryBlock::Octave
            } else if !grid_stable || !(lock_held || conf_held >= s.audio_enter_confidence) {
                EntryBlock::Grid
            } else if !kick_ok {
                EntryBlock::Kick
            } else {
                EntryBlock::None
            };
        }
        if block != EntryBlock::None && audio.beat_locked && audio_fresh {
            if self.entry_blocked_locked_since == 0 {
                self.entry_blocked_locked_since = t;
            }
        } else {
            self.entry_blocked_locked_since = 0;
        }

        if new_source == ClockSource::FreeRun && (self.source != ClockSource::FreeRun || !self.started) {
            // Leaving audio with a steady tempo: coast at the slow average.
            if self.source == ClockSource::Audio
                && s.coast_tempo_averaging_seconds > 0.0
                && self.audio_coast_bpm > 0.0
                && self.audio_smoothed_bpm > 0.0
                && (self.free_bpm / self.audio_smoothed_bpm - 1.0).abs() < 0.002
                && (self.audio_coast_bpm / self.free_bpm - 1.0).abs() < 0.005
            {
                self.free_bpm = self.audio_coast_bpm;
            }
            self.free_anchor_t = if self.started { self.last_t } else { t };
            self.free_anchor_beat = self.visual_beat - self.offset_beats(self.free_bpm);
            self.coast_start_t = if self.started { self.last_t } else { t };
        }
        // --- Follow tempo only (user decision 2026-11-20): adopt the tracker's filtered tempo, never its phase.
        let tempo_only = s.audio_tempo_only
            && self.started
            && new_source == ClockSource::FreeRun
            && audio_fresh
            && !audio.silent
            && bpm_ok
            && audio.beat_locked
            && !audio.coasting
            && conf >= s.audio_exit_confidence
            && grid_age >= 2.0 * beat_sec
            && lock_age >= 2.0 * beat_sec
            && audio_bpm_eff > 0.0;
        if tempo_only {
            let steady = self.audio_coast_bpm.is_finite()
                && self.audio_coast_bpm > 0.0
                && (self.audio_coast_bpm / audio_bpm_eff - 1.0).abs() < 0.005;
            let goal = if steady { self.audio_coast_bpm } else { audio_bpm_eff };
            let max_step = self.free_bpm * s.audio_tempo_only_slew_per_second * smin(smax(0.0, dt), 0.05);
            let new_bpm = self.free_bpm + sclamp(goal - self.free_bpm, -max_step, max_step);
            if new_bpm != self.free_bpm && new_bpm.is_finite() && new_bpm > 0.0 {
                self.free_anchor_beat += self.d(self.last_t, self.free_anchor_t) * self.free_bpm / 60.0;
                self.free_anchor_t = self.last_t;
                self.free_bpm = new_bpm;
            }
            self.coast_start_t = t;
            self.ever_tracked = true;
        }
        self.source = new_source;
        if new_source == ClockSource::Audio {
            self.ever_tracked = true;
            self.last_real_source_t = t;
        }

        // --- Target timeline at t: (target beat, tempo, wrap modulus)
        let (mut target_bpm, mut target_beat, mut modulus) = match new_source {
            ClockSource::Audio => (
                audio_bpm_eff,
                self.d(t, self.last_audio_beat_t) * audio_bpm_eff / 60.0 + self.offset_beats(audio_bpm_eff),
                if self.tracker_double { 0.5 } else { 1.0 },
            ),
            ClockSource::Tap => {
                let b = tap_bpm.unwrap_or(self.free_bpm);
                (b, self.d(t, self.tap.anchor_host_time()) * b / 60.0 + self.offset_beats(b), 1.0)
            }
            _ => (
                self.free_bpm,
                self.free_anchor_beat
                    + self.d(t, self.free_anchor_t) * self.free_bpm / 60.0
                    + self.offset_beats(self.free_bpm),
                q,
            ),
        };
        if !(target_bpm > 0.0) || !target_bpm.is_finite() || !target_beat.is_finite() {
            target_bpm = self.free_bpm;
            target_beat = self.visual_beat;
            modulus = q;
        }
        if new_source != ClockSource::FreeRun {
            self.free_bpm = target_bpm;
        }

        // --- Advance the visual beat
        let prev_beat = self.visual_beat;
        let mut err = 0.0;
        let mut skipped = 0.0;
        if !self.started {
            self.visual_beat =
                if new_source == ClockSource::FreeRun { 0.0 } else { wrap_positive(target_beat, modulus) };
            if new_source == ClockSource::FreeRun {
                self.free_anchor_t = t;
                self.free_anchor_beat = -self.offset_beats(self.free_bpm);
            }
            self.started = true;
        } else {
            let nominal = target_bpm / 60.0 * dt;
            let predicted = self.visual_beat + nominal;
            err = wrap(target_beat - predicted, modulus);
            if dt > s.relock_after_gap_seconds {
                self.visual_beat = predicted + if err < 0.0 { err + modulus } else { err };
                err = 0.0;
            } else {
                let mut skip = 0.0;
                if modulus > 1.0 && modulus == modulus.round() {
                    let mut f = wrap(err, 1.0);
                    if f.abs() > 0.45 && self.last_frac_err != 0.0 && (f > 0.0) != (self.last_frac_err > 0.0) {
                        f += if f > 0.0 { -1.0 } else { 1.0 };
                    }
                    let n = (err - f).round();
                    if n != 0.0 {
                        skip = wrap_positive(n, modulus);
                    }
                    err = f;
                } else if err.abs() > 0.45 * modulus
                    && self.last_frac_err != 0.0
                    && (err > 0.0) != (self.last_frac_err > 0.0)
                {
                    err += if err > 0.0 { -modulus } else { modulus };
                }
                let k = 1.0 - (-nominal / s.slew_time_constant_beats).exp();
                let limit = s.max_rate_deviation * nominal;
                let corr = sclamp(err * k, -limit, limit);
                self.visual_beat = predicted + corr;
                err -= corr;
                if skip > 0.0 && self.visual_beat.floor() > prev_beat.floor() {
                    self.visual_beat += skip; // forward-only bar skip, exactly at a beat boundary
                    skipped = skip;
                }
            }
        }
        self.last_frac_err = err;
        self.last_t = t;

        // --- Last-resort guard: never output a non-finite clock.
        if !self.visual_beat.is_finite() || !target_bpm.is_finite() {
            self.visual_beat = if prev_beat.is_finite() {
                prev_beat
            } else if self.last_state.beat.is_finite() {
                self.last_state.beat
            } else {
                0.0
            };
            if !self.free_bpm.is_finite() || self.free_bpm <= 0.0 {
                self.free_bpm = s.initial_bpm;
            }
            target_bpm = self.free_bpm;
            self.source = ClockSource::FreeRun;
            self.free_anchor_t = t;
            self.free_anchor_beat = self.visual_beat
                - if self.user_offset_ms.is_finite() { self.offset_beats(self.free_bpm) } else { 0.0 };
            self.coast_start_t = t;
            err = 0.0;
            skipped = 0.0;
            self.last_frac_err = 0.0;
            self.diagnostics.non_finite_recoveries = self.diagnostics.non_finite_recoveries.wrapping_add(1);
        }

        // --- Output
        let confidence: f32 = match self.source {
            ClockSource::Audio => {
                if audio.confidence.is_finite() {
                    let c = if audio.confidence >= 0.0 { audio.confidence } else { 0.0 };
                    if c < 1.0 { c } else { 1.0 }
                } else {
                    0.0
                }
            }
            ClockSource::Tap => 0.5,
            ClockSource::Link | ClockSource::Rkbx => 1.0,
            ClockSource::FreeRun => 0.2,
        };
        let err_ms = err.abs() * 60_000.0 / target_bpm;
        let coasting = self.source == ClockSource::FreeRun && self.ever_tracked && !tempo_only;
        let out = ClockState {
            source: self.source,
            bpm: target_bpm,
            beat: self.visual_beat,
            quantum: q,
            confidence,
            locked: self.source == ClockSource::Audio
                && self.tempo_pending == TempoPending::None
                && !audio.coasting
                && err_ms < s.locked_phase_error_ms,
            coasting,
            coasting_seconds: if coasting { smax(0.0, self.d(t, self.coast_start_t)) } else { 0.0 },
        };
        self.last_state = out;

        let dg = &mut self.diagnostics;
        dg.phase_error_beats = err;
        dg.skipped_beats = skipped;
        dg.skipped_beats_total += skipped;
        dg.audio_healthy = self.audio_healthy;
        dg.audio_kick_evidence = kick_evidence;
        dg.audio_grid_stable_seconds =
            if self.grid_stable_since == 0 { 0.0 } else { smax(0.0, self.tb.delta(t, self.grid_stable_since)) };
        dg.audio_grid_epoch = self.last_grid_epoch;
        dg.audio_kick_confirmed = audio.kick_confirmed;
        dg.audio_kick_shaped = audio.kick_shaped_since_seed;
        dg.audio_entry_blocked = block;
        dg.audio_entry_blocked_seconds = if self.entry_blocked_locked_since == 0 {
            0.0
        } else {
            smax(0.0, self.tb.delta(t, self.entry_blocked_locked_since))
        };
        dg.audio_tracker_double = self.tracker_double;
        dg.audio_tempo_only = tempo_only && self.source == ClockSource::FreeRun;
        dg.tap_active = self.source == ClockSource::Tap;
        dg.raw_audio_bpm = if bpm_ok { audio.bpm } else { 0.0 };
        dg.smoothed_audio_bpm = self.audio_smoothed_bpm;
        dg.audio_tempo_pending = self.tempo_pending;
        dg.pending_audio_bpm = if self.tempo_pending == TempoPending::None { 0.0 } else { self.tempo_pending_bpm };
        dg.user_offset_ms = self.user_offset_ms;
        dg.tap_bpm = tap_bpm;
        out
    }

    /// One confident, fresh tracker value (Swift `filterAudioTempo`). Below the preferred range: read as half
    /// time (×2). Small deviations: EMA. ×2 / ×½: folded, accepted only after the octave hold. Other large
    /// deviations: held, then taken directly.
    fn filter_audio_tempo(&mut self, raw_in: f64, new_update: bool, t: u64, dt: f64) {
        let s = self.settings;
        let gap = self.last_tempo_update_t == 0 || self.d(t, self.last_tempo_update_t) > s.audio_stale_seconds;
        self.last_tempo_update_t = t;
        if gap {
            self.tracker_double = false;
            self.octave_pending_first_since = 0;
        }
        let mut raw = raw_in;
        self.last_raw_folded = false;
        if s.audio_preferred_min_bpm > 0.0 && raw < s.audio_preferred_min_bpm && raw * 2.0 <= s.audio_preferred_max_bpm {
            if gap || self.below_range_since == 0 {
                self.below_range_since = t;
            }
            if self.audio_smoothed_bpm > 0.0
                && self.in_preferred_range(self.audio_smoothed_bpm)
                && (raw * 2.0 / self.audio_smoothed_bpm - 1.0).abs() <= s.audio_octave_tolerance
            {
                self.below_range_since = t;
            }
            if self.d(t, self.below_range_since) < s.audio_out_of_range_hold_seconds {
                raw *= 2.0;
                self.last_raw_folded = true;
            }
        } else {
            self.below_range_since = 0;
        }
        self.filter_core(raw, new_update, t, dt, gap);
        // Swift `defer`: the slow average follows the accepted tempo; restarts whenever it was replaced.
        if self.audio_coast_bpm <= 0.0
            || (self.audio_smoothed_bpm / self.audio_coast_bpm - 1.0).abs() > s.audio_tempo_step_ratio
            || s.coast_tempo_averaging_seconds <= 0.0
        {
            self.audio_coast_bpm = self.audio_smoothed_bpm;
        } else {
            self.audio_coast_bpm += (1.0 - (-smax(0.0, dt) / s.coast_tempo_averaging_seconds).exp())
                * (self.audio_smoothed_bpm - self.audio_coast_bpm);
        }
    }

    fn filter_core(&mut self, raw: f64, new_update: bool, t: u64, dt: f64, gap: bool) {
        let s = self.settings;
        if !(self.audio_smoothed_bpm > 0.0) {
            self.audio_smoothed_bpm = raw; // first acquisition
            self.clear_tempo_pending();
            return;
        }
        let ratio = raw / self.audio_smoothed_bpm;
        let m = fold_multiple(ratio);
        let ema = 1.0 - (-smax(0.0, dt) / s.audio_tempo_smoothing_seconds).exp();
        if m == 2.0 && self.tracker_double && (ratio / 2.0 - 1.0).abs() <= s.audio_octave_tolerance {
            self.clear_tempo_pending(); // known ×2 tracker: same music, follow it folded
            self.audio_smoothed_bpm += ema * (raw / 2.0 - self.audio_smoothed_bpm);
            return;
        }
        self.tracker_double = false;
        if m != 1.0 && (ratio / m - 1.0).abs() <= s.audio_octave_tolerance {
            self.step_pending_first_since = 0;
            if self.tempo_pending != TempoPending::Octave || gap {
                self.octave_pending_first_since = t;
            }
            if m == 2.0
                && self.octave_pending_first_since != 0
                && self.d(t, self.octave_pending_first_since) >= s.audio_octave_give_up_seconds
            {
                self.clear_tempo_pending();
                self.tracker_double = true;
                self.audio_smoothed_bpm += ema * (raw / 2.0 - self.audio_smoothed_bpm);
                return;
            }
            if self.tempo_pending != TempoPending::Octave
                || gap
                || (raw / self.tempo_pending_bpm - 1.0).abs() > s.audio_octave_tolerance
            {
                self.tempo_pending = TempoPending::Octave;
                self.tempo_pending_bpm = raw;
                self.tempo_pending_since = t;
                self.tempo_pending_multiple = m;
                self.tempo_pending_updates = 1;
            } else {
                if new_update {
                    self.tempo_pending_updates = self.tempo_pending_updates.saturating_add(1);
                }
                let served = self.below_range_since != 0
                    && self.d(t, self.below_range_since) >= s.audio_out_of_range_hold_seconds;
                let hold = if self.in_preferred_range(raw) || served {
                    s.audio_octave_hold_seconds
                } else {
                    smax(s.audio_octave_hold_seconds, s.audio_out_of_range_hold_seconds)
                };
                if self.d(t, self.tempo_pending_since) >= hold && self.tempo_pending_updates >= 3 {
                    self.audio_smoothed_bpm = raw;
                    self.clear_tempo_pending();
                    return;
                }
            }
            self.audio_smoothed_bpm += ema * (raw / m - self.audio_smoothed_bpm);
        } else if (ratio - 1.0).abs() <= s.audio_tempo_step_ratio {
            self.clear_tempo_pending();
            self.audio_smoothed_bpm += ema * (raw - self.audio_smoothed_bpm);
        } else {
            if self.tempo_pending != TempoPending::Step || gap {
                self.step_pending_first_since = t;
            }
            if self.tempo_pending != TempoPending::Step
                || gap
                || (raw / self.tempo_pending_bpm - 1.0).abs() > s.audio_tempo_step_ratio
            {
                self.tempo_pending = TempoPending::Step;
                self.tempo_pending_bpm = raw;
                self.tempo_pending_since = t;
                self.tempo_pending_multiple = 1.0;
                self.tempo_pending_updates = 1;
            } else if new_update {
                self.tempo_pending_updates = self.tempo_pending_updates.saturating_add(1);
            }
            let held = self.d(t, self.tempo_pending_since);
            let hold = if self.last_raw_folded {
                smax(s.audio_tempo_step_hold_seconds, s.audio_folded_step_hold_seconds)
            } else {
                s.audio_tempo_step_hold_seconds
            };
            if (held >= hold && self.tempo_pending_updates >= 2)
                || held >= 4.0 * hold
                || self.d(t, self.step_pending_first_since) >= smax(s.audio_step_give_up_seconds, hold)
            {
                self.audio_smoothed_bpm = raw;
                self.clear_tempo_pending();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TB: Timebase = Timebase::NANOS;
    const FPS: f64 = 60.0;

    fn h(s: f64) -> u64 {
        TB.host(s + 1.0)
    }

    /// A perfect tracker at `bpm` (beats at 0, 60/bpm, …), as features published at `t`.
    fn tracker(t: f64, bpm: f64, confirmed: bool) -> ArbiterAudio {
        let period = 60.0 / bpm;
        ArbiterAudio {
            host_time: h(t),
            bpm,
            beat_host_time: h((t / period).floor() * period),
            confidence: 0.9,
            beat_locked: true,
            coasting: false,
            grid_epoch: 1,
            kick_confirmed: confirmed,
            kick_shaped_since_seed: confirmed,
            kick_count: (t / period) as u32,
            silent: false,
        }
    }

    #[test]
    fn locks_to_a_kick_confirmed_grid_without_jumps() {
        let mut a = ClockArbiter::new(ClockSettings::rekordbox(), TB);
        let mut prev: Option<ClockState> = None;
        for i in 0..(12.0 * FPS) as usize {
            let t = i as f64 / FPS;
            let s = a.step(h(t), &tracker(t, 175.0, true));
            if let Some(p) = prev {
                let nominal = p.bpm / 60.0 / FPS;
                let step = s.beat - p.beat;
                assert!(step >= 0.0, "beat went back at {t}");
                // ±8 % around the nominal advance (+ a tempo change between frames).
                assert!((step - nominal).abs() <= 0.081 * nominal + (s.bpm - p.bpm).abs() / 60.0 / FPS, "jump at {t}");
            }
            prev = Some(s);
        }
        let s = prev.unwrap_or_default();
        assert_eq!(s.source, ClockSource::Audio);
        assert!(s.locked);
        assert!((s.bpm - 175.0).abs() < 0.01);
        // On the grid: beat ≈ beats since t = 0 (mod 1).
        let t = (12.0 * FPS - 1.0) / FPS;
        let e = wrap(s.beat - t * 175.0 / 60.0, 1.0);
        assert!(e.abs() < 0.01, "phase error {e}");
    }

    #[test]
    fn unconfirmed_grid_sets_tempo_only_and_lost_audio_coasts() {
        let mut a = ClockArbiter::new(ClockSettings::rekordbox(), TB);
        let mut s = ClockState::default();
        for i in 0..(10.0 * FPS) as usize {
            let t = i as f64 / FPS;
            s = a.step(h(t), &tracker(t, 160.0, false));
            assert_ne!(s.source, ClockSource::Audio, "followed an unconfirmed grid's phase at {t}");
        }
        assert!(a.diagnostics().audio_tempo_only);
        assert!((s.bpm - 160.0).abs() < 0.5, "tempo-only bpm {}", s.bpm);
        // Features stop arriving (stale): the clock coasts at the last tempo.
        let last = tracker(10.0, 160.0, false);
        for i in 0..(3.0 * FPS) as usize {
            s = a.step(h(10.0 + i as f64 / FPS), &last);
        }
        assert_eq!(s.source, ClockSource::FreeRun);
        assert!(s.coasting && s.coasting_seconds > 1.0);
        assert_eq!(a.diagnostics().audio_entry_blocked, EntryBlock::Stale);
    }

    #[test]
    fn tap_drives_without_audio_and_never_jumps() {
        let mut a = ClockArbiter::new(ClockSettings::rekordbox(), TB);
        let none = ArbiterAudio::default();
        let mut prev = a.step(h(0.0), &none);
        assert_eq!(prev.source, ClockSource::FreeRun);
        for (k, tap) in [0.5, 0.9, 1.3, 1.7].iter().enumerate() {
            a.tap(h(*tap));
            if k == 0 {
                assert_eq!(a.diagnostics().tap_bpm, None);
            }
        }
        for i in 1..(8.0 * FPS) as usize {
            let s = a.step(h(1.7 + i as f64 / FPS), &none);
            assert!(s.beat >= prev.beat);
            prev = s;
        }
        assert_eq!(prev.source, ClockSource::Tap);
        assert!((prev.bpm - 150.0).abs() < 1e-6);
    }

    #[test]
    fn garbage_inputs_give_a_finite_monotonic_clock() {
        let mut a = ClockArbiter::new(ClockSettings::rekordbox(), TB);
        let mut prev = f64::NEG_INFINITY;
        for i in 0..600 {
            let t = i as f64 / FPS;
            let g = ArbiterAudio {
                host_time: h(t),
                bpm: [f64::NAN, f64::INFINITY, -5.0, 1e300, 175.0][i % 5],
                beat_host_time: [0, u64::MAX, h(t)][i % 3],
                confidence: [f32::NAN, 2.0, -1.0, 0.9][i % 4],
                beat_locked: i % 2 == 0,
                coasting: i % 7 == 0,
                grid_epoch: (i / 3) as u32,
                kick_confirmed: i % 3 == 0,
                kick_shaped_since_seed: true,
                kick_count: i as u32,
                silent: i % 11 == 0,
            };
            if i == 100 {
                a.nudge(f64::NAN);
                a.set_settings(ClockSettings { quantum: f64::NAN, initial_bpm: -1.0, ..ClockSettings::rekordbox() });
            }
            let s = a.step(h(t), &g);
            assert!(s.beat.is_finite() && s.bpm.is_finite() && s.bpm > 0.0, "frame {i}: {s:?}");
            assert!(s.beat >= prev, "frame {i} went back");
            prev = s.beat;
        }
        // Same or earlier presentation time: the last state, unchanged.
        let again = a.step(h(0.0), &ArbiterAudio::default());
        assert_eq!(again.beat, prev);
    }

    #[test]
    fn fold_and_wrap_helpers() {
        assert_eq!(fold_multiple(2.1), 2.0);
        assert_eq!(fold_multiple(0.45), 0.5);
        assert_eq!(fold_multiple(1.3), 1.0);
        assert_eq!(fold_multiple(f64::NAN), 1.0);
        assert!((wrap(0.75, 1.0) + 0.25).abs() < 1e-12);
        assert!((wrap_positive(-0.25, 4.0) - 3.75).abs() < 1e-12);
    }
}
