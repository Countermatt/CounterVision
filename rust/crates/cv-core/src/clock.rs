//! Clock types shared by the arbiter and the renderer: host-time base, sources, the per-frame clock reading, the
//! arbiter's settings (Swift `ClockSettings`) and tap tempo (Swift `TapTempo`). Ported line for line; the Swift
//! comments that explain the values live in `Sources/VisSync/ClockSettings.swift`.

/// Host-time ticks → seconds (Swift `HostTime`, `mach_timebase_info`). The arbiter works on raw `u64` ticks with
/// 0 meaning "never", exactly like Swift, so every gate compares the same numbers. The Rust app uses nanoseconds
/// (`Timebase::NANOS`); the golden test uses the Swift run's timebase.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Timebase {
    pub numer: u32,
    pub denom: u32,
}

impl Timebase {
    pub const NANOS: Timebase = Timebase { numer: 1, denom: 1 };

    /// Same operation order as Swift: `Double(host) * numer / denom / 1e9`.
    #[inline]
    pub fn seconds(&self, h: u64) -> f64 {
        h as f64 * f64::from(self.numer) / f64::from(self.denom) / 1e9
    }

    /// Signed `a − b` in seconds (Swift `HostTime.delta`).
    #[inline]
    pub fn delta(&self, a: u64, b: u64) -> f64 {
        if a >= b { self.seconds(a - b) } else { -self.seconds(b - a) }
    }

    /// Seconds → ticks, saturating (Swift `HostTime.host(seconds:)`).
    #[inline]
    pub fn host(&self, seconds: f64) -> u64 {
        let t = seconds.max(0.0) * 1e9 * f64::from(self.denom) / f64::from(self.numer);
        if t.is_nan() {
            0
        } else if t < 18_446_744_073_709_551_616.0 {
            t as u64
        } else {
            u64::MAX
        }
    }
}

/// Where the clock comes from (Swift `ClockSource`, same raw values).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum ClockSource {
    /// Ableton Link (not ported: never selected in the Rust build).
    Link = 0,
    /// The audio beat tracker (tempo and phase).
    Audio = 1,
    Tap = 2,
    /// Internal clock at the last known tempo (`coasting` when that tempo came from a source).
    FreeRun = 3,
    /// rkbx_link (not ported: never selected in the Rust build).
    Rkbx = 4,
}

/// Clock reading for one frame (Swift `ClockState`, without the Link fields).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ClockState {
    pub source: ClockSource,
    pub bpm: f64,
    /// Monotonic visual beat.
    pub beat: f64,
    pub quantum: f64,
    pub confidence: f32,
    /// Driven by a real source with the remaining phase error < `locked_phase_error_ms`.
    pub locked: bool,
    /// Free-running at a tempo a real source gave earlier (breakdown, lost audio).
    pub coasting: bool,
    pub coasting_seconds: f64,
}

impl Default for ClockState {
    fn default() -> Self {
        Self {
            source: ClockSource::FreeRun,
            bpm: 120.0,
            beat: 0.0,
            quantum: 4.0,
            confidence: 0.0,
            locked: false,
            coasting: false,
            coasting_seconds: 0.0,
        }
    }
}

impl ClockState {
    /// Phase within the bar, in beats (0..quantum).
    pub fn phase(&self) -> f64 {
        crate::fx_mod(self.beat, self.quantum.max(1.0))
    }
}

/// Swift `Swift.max(x, y)` (`y >= x ? y : x`): the same answer as Swift when an operand is NaN.
#[inline]
pub(crate) fn smax(x: f64, y: f64) -> f64 {
    if y >= x { y } else { x }
}
/// Swift `Swift.min(x, y)` (`y < x ? y : x`).
#[inline]
pub(crate) fn smin(x: f64, y: f64) -> f64 {
    if y < x { y } else { x }
}
/// Swift `clamp` in VisSync: `min(hi, max(lo, x))`.
#[inline]
pub(crate) fn sclamp(x: f64, lo: f64, hi: f64) -> f64 {
    smin(hi, smax(lo, x))
}

/// Arbiter tunables (Swift `ClockSettings`, audio / tap / internal part; the Link and rkbx_link fields are not
/// ported). `Default` = the rekordbox profile.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ClockSettings {
    pub quantum: f64,
    pub initial_bpm: f64,
    pub max_rate_deviation: f64,
    pub slew_time_constant_beats: f64,
    pub relock_after_gap_seconds: f64,
    pub locked_phase_error_ms: f64,
    pub audio_stale_seconds: f64,
    pub audio_enter_confidence: f32,
    pub audio_exit_confidence: f32,
    pub audio_confidence_window_seconds: f64,
    pub audio_enter_grid_beats: f64,
    pub audio_reseed_ratio: f64,
    pub audio_require_kick_confirmed: bool,
    pub audio_enter_confirm_beats: f64,
    pub audio_tempo_only: bool,
    pub audio_tempo_only_slew_per_second: f64,
    pub audio_enter_unconfirmed_beats: f64,
    pub audio_enter_folded_beats: f64,
    pub audio_hold_seconds: f64,
    pub audio_kick_evidence_beats: f64,
    pub audio_kick_evidence_min_seconds: f64,
    pub audio_tempo_smoothing_seconds: f64,
    pub audio_tempo_step_ratio: f64,
    pub audio_tempo_step_hold_seconds: f64,
    pub audio_step_give_up_seconds: f64,
    pub audio_folded_step_hold_seconds: f64,
    pub audio_octave_give_up_seconds: f64,
    pub audio_octave_tolerance: f64,
    pub audio_octave_hold_seconds: f64,
    pub audio_preferred_min_bpm: f64,
    pub audio_preferred_max_bpm: f64,
    pub audio_out_of_range_hold_seconds: f64,
    pub coast_tempo_averaging_seconds: f64,
    pub max_nudge_ms: f64,
}

impl Default for ClockSettings {
    fn default() -> Self {
        Self::rekordbox()
    }
}

impl ClockSettings {
    /// rekordbox profile (Swift `ClockSettings.rekordbox`).
    pub fn rekordbox() -> Self {
        Self {
            quantum: 4.0,
            initial_bpm: 175.0,
            max_rate_deviation: 0.08,
            slew_time_constant_beats: 0.5,
            relock_after_gap_seconds: 1.0,
            locked_phase_error_ms: 10.0,
            audio_stale_seconds: 0.5,
            audio_enter_confidence: 0.5,
            audio_exit_confidence: 0.3,
            audio_confidence_window_seconds: 1.0,
            audio_enter_grid_beats: 2.0,
            audio_reseed_ratio: 0.03,
            audio_require_kick_confirmed: true,
            audio_enter_confirm_beats: 1.0,
            audio_tempo_only: true,
            audio_tempo_only_slew_per_second: 0.08,
            audio_enter_unconfirmed_beats: 8.0,
            audio_enter_folded_beats: 8.0,
            audio_hold_seconds: 0.5,
            audio_kick_evidence_beats: 0.0,
            audio_kick_evidence_min_seconds: 2.0,
            audio_tempo_smoothing_seconds: 0.5,
            audio_tempo_step_ratio: 0.04,
            audio_tempo_step_hold_seconds: 0.6,
            audio_step_give_up_seconds: 3.0,
            audio_folded_step_hold_seconds: 2.0,
            audio_octave_give_up_seconds: 8.0,
            audio_octave_tolerance: 0.06,
            audio_octave_hold_seconds: 4.0,
            audio_preferred_min_bpm: 110.0,
            audio_preferred_max_bpm: 220.0,
            audio_out_of_range_hold_seconds: 32.0,
            coast_tempo_averaging_seconds: 4.0,
            max_nudge_ms: 500.0,
        }
    }

    /// The old 150–260 prior (Swift `rekordboxHardcore`).
    pub fn rekordbox_hardcore() -> Self {
        Self { audio_preferred_min_bpm: 150.0, audio_preferred_max_bpm: 260.0, ..Self::rekordbox() }
    }

    /// Listening rig (Swift `listening`).
    pub fn listening() -> Self {
        Self { audio_preferred_min_bpm: 90.0, audio_preferred_max_bpm: 180.0, initial_bpm: 120.0, ..Self::rekordbox() }
    }

    /// Swift `sanitized(fallback:)`: every out-of-range or non-finite value falls back to `f`'s.
    pub fn sanitized(&self, f: &ClockSettings) -> ClockSettings {
        fn pick(v: f64, old: f64, ok: impl Fn(f64) -> bool) -> f64 {
            if v.is_finite() && ok(v) { v } else { old }
        }
        fn pick_f(v: f32, old: f32) -> f32 {
            if v.is_finite() && (0.0..=1.0).contains(&v) { v } else { old }
        }
        let positive = |x: f64| x > 0.0;
        let non_negative = |x: f64| x >= 0.0;
        let up_to_60 = |x: f64| (0.0..=60.0).contains(&x);
        let up_to_16 = |x: f64| (0.0..=16.0).contains(&x);
        let mut o = *self;
        o.quantum = pick(self.quantum, f.quantum, |x| (1.0..=64.0).contains(&x));
        o.initial_bpm = pick(self.initial_bpm, f.initial_bpm, |x| (20.0..=400.0).contains(&x));
        o.max_rate_deviation = pick(self.max_rate_deviation, f.max_rate_deviation, |x| (0.0..=0.5).contains(&x));
        o.slew_time_constant_beats = pick(self.slew_time_constant_beats, f.slew_time_constant_beats, positive);
        o.relock_after_gap_seconds = pick(self.relock_after_gap_seconds, f.relock_after_gap_seconds, positive);
        o.locked_phase_error_ms = pick(self.locked_phase_error_ms, f.locked_phase_error_ms, positive);
        o.audio_stale_seconds = pick(self.audio_stale_seconds, f.audio_stale_seconds, positive);
        o.audio_enter_confidence = pick_f(self.audio_enter_confidence, f.audio_enter_confidence);
        o.audio_exit_confidence = pick_f(self.audio_exit_confidence, f.audio_exit_confidence);
        if o.audio_enter_confidence < o.audio_exit_confidence {
            o.audio_enter_confidence = f.audio_enter_confidence;
            o.audio_exit_confidence = f.audio_exit_confidence;
        }
        o.audio_hold_seconds = pick(self.audio_hold_seconds, f.audio_hold_seconds, up_to_60);
        o.audio_kick_evidence_beats = pick(self.audio_kick_evidence_beats, f.audio_kick_evidence_beats, non_negative);
        o.audio_kick_evidence_min_seconds =
            pick(self.audio_kick_evidence_min_seconds, f.audio_kick_evidence_min_seconds, non_negative);
        o.audio_tempo_smoothing_seconds =
            pick(self.audio_tempo_smoothing_seconds, f.audio_tempo_smoothing_seconds, positive);
        o.audio_tempo_step_ratio = pick(self.audio_tempo_step_ratio, f.audio_tempo_step_ratio, |x| x > 0.0 && x < 0.25);
        o.audio_tempo_step_hold_seconds =
            pick(self.audio_tempo_step_hold_seconds, f.audio_tempo_step_hold_seconds, up_to_60);
        o.audio_octave_tolerance = pick(self.audio_octave_tolerance, f.audio_octave_tolerance, |x| x > 0.0 && x < 0.2);
        o.audio_octave_hold_seconds = pick(self.audio_octave_hold_seconds, f.audio_octave_hold_seconds, up_to_60);
        o.audio_confidence_window_seconds =
            pick(self.audio_confidence_window_seconds, f.audio_confidence_window_seconds, positive);
        o.audio_enter_grid_beats = pick(self.audio_enter_grid_beats, f.audio_enter_grid_beats, up_to_16);
        o.audio_enter_confirm_beats = pick(self.audio_enter_confirm_beats, f.audio_enter_confirm_beats, up_to_16);
        o.audio_enter_unconfirmed_beats =
            pick(self.audio_enter_unconfirmed_beats, f.audio_enter_unconfirmed_beats, up_to_16);
        o.audio_enter_folded_beats = pick(self.audio_enter_folded_beats, f.audio_enter_folded_beats, up_to_16);
        o.audio_reseed_ratio = pick(self.audio_reseed_ratio, f.audio_reseed_ratio, |x| x > 0.0 && x < 1.0);
        o.audio_step_give_up_seconds =
            pick(self.audio_step_give_up_seconds, f.audio_step_give_up_seconds, |x| x > 0.0 && x <= 60.0);
        o.audio_folded_step_hold_seconds =
            pick(self.audio_folded_step_hold_seconds, f.audio_folded_step_hold_seconds, up_to_60);
        o.audio_octave_give_up_seconds =
            pick(self.audio_octave_give_up_seconds, f.audio_octave_give_up_seconds, |x| x > 0.0 && x <= 60.0);
        o.audio_tempo_only_slew_per_second = pick(
            self.audio_tempo_only_slew_per_second,
            f.audio_tempo_only_slew_per_second,
            |x| x > 0.0 && x <= 0.5,
        );
        o.audio_preferred_min_bpm =
            pick(self.audio_preferred_min_bpm, f.audio_preferred_min_bpm, |x| (0.0..=400.0).contains(&x));
        o.audio_preferred_max_bpm =
            pick(self.audio_preferred_max_bpm, f.audio_preferred_max_bpm, |x| x > 0.0 && x <= 400.0);
        if o.audio_preferred_max_bpm < o.audio_preferred_min_bpm {
            o.audio_preferred_min_bpm = f.audio_preferred_min_bpm;
            o.audio_preferred_max_bpm = f.audio_preferred_max_bpm;
        }
        o.audio_out_of_range_hold_seconds =
            pick(self.audio_out_of_range_hold_seconds, f.audio_out_of_range_hold_seconds, up_to_60);
        o.coast_tempo_averaging_seconds =
            pick(self.coast_tempo_averaging_seconds, f.coast_tempo_averaging_seconds, non_negative);
        o.max_nudge_ms = pick(self.max_nudge_ms, f.max_nudge_ms, non_negative);
        o
    }
}

/// Tap tempo (Swift `TapTempo`): average interval over the current run of taps; a gap > 2 s starts a new run; a
/// tap > 40 % off the running interval restarts the run from the previous tap. Every tap is a beat anchor.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct TapTempo {
    pub reset_after_seconds: f64,
    pub outlier_ratio: f64,
    run_count: u32,
    first: u64,
    last: u64,
    bpm: Option<f64>,
}

impl Default for TapTempo {
    fn default() -> Self {
        Self { reset_after_seconds: 2.0, outlier_ratio: 0.4, run_count: 0, first: 0, last: 0, bpm: None }
    }
}

impl TapTempo {
    /// None until two taps in one run.
    pub fn bpm(&self) -> Option<f64> {
        self.bpm
    }
    /// Host time of the most recent tap, 0 = never.
    pub fn anchor_host_time(&self) -> u64 {
        self.last
    }
    pub fn run_count(&self) -> u32 {
        self.run_count
    }

    pub fn tap(&mut self, host: u64, tb: &Timebase) {
        if !(self.run_count > 0 && host > self.last && tb.delta(host, self.last) <= self.reset_after_seconds) {
            self.first = host;
            self.last = host;
            self.run_count = 1;
            return;
        }
        let interval = tb.delta(host, self.last);
        if self.run_count >= 2 {
            let avg = tb.delta(self.last, self.first) / f64::from(self.run_count - 1);
            if avg > 0.0 && (interval / avg - 1.0).abs() > self.outlier_ratio {
                self.first = self.last;
                self.run_count = 1;
            }
        }
        self.last = host;
        self.run_count += 1;
        let span = tb.delta(self.last, self.first);
        if span > 0.0 {
            self.bpm = Some(smin(300.0, smax(40.0, 60.0 * f64::from(self.run_count - 1) / span)));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn timebase_round_trips_and_saturates() {
        let tb = Timebase { numer: 125, denom: 3 };
        let h = tb.host(1000.0);
        assert!((tb.seconds(h) - 1000.0).abs() < 1e-7);
        assert_eq!(tb.host(f64::NAN), 0);
        assert_eq!(tb.host(-1.0), 0);
        assert_eq!(tb.host(f64::INFINITY), u64::MAX);
        assert!(tb.delta(0, h) < 0.0);
    }

    #[test]
    fn tap_tempo_runs_and_outliers() {
        let tb = Timebase::NANOS;
        let mut t = TapTempo::default();
        let s = |x: f64| tb.host(x);
        t.tap(s(1.0), &tb);
        assert_eq!(t.bpm(), None);
        t.tap(s(1.4), &tb);
        assert!((t.bpm().unwrap_or(0.0) - 150.0).abs() < 1e-6);
        t.tap(s(1.8), &tb);
        t.tap(s(2.4), &tb); // 50 % longer: run restarts from the previous tap
        assert_eq!(t.run_count(), 2);
        assert!((t.bpm().unwrap_or(0.0) - 100.0).abs() < 1e-6);
        t.tap(s(5.0), &tb); // > 2 s gap: new run, tempo kept
        assert_eq!(t.run_count(), 1);
        assert_eq!(t.anchor_host_time(), s(5.0));
    }

    #[test]
    fn sanitized_rejects_bad_values() {
        let good = ClockSettings::rekordbox();
        let bad = ClockSettings {
            quantum: 0.0,
            initial_bpm: f64::NAN,
            audio_enter_confidence: 0.1, // < exit: both fall back
            audio_preferred_min_bpm: 300.0,
            audio_preferred_max_bpm: 200.0,
            ..good
        };
        assert_eq!(bad.sanitized(&good), good);
    }
}
