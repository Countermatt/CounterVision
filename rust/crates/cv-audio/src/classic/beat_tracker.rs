//! Port of `Sources/VisAudio/BeatTracker.swift` (audio-only tempo + beat-phase tracker; the MAIN clock in the
//! rekordbox profile). Line-for-line with the Swift file: same names (snake_case), constants and branches, so the
//! two can be diffed side by side; the Swift file carries the full design notes and tuning history.
//! Deterministic (time = the frame index it is fed). All storage allocated in `new`; nothing allocates per hop.

/// Swift `BeatTrackerConfiguration` (defaults verbatim).
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct BeatTrackerConfiguration {
    pub min_bpm: f64,
    pub max_bpm: f64,
    /// Half/double prior (user decision 2026-11-28: 120–220 in the tracker).
    pub preferred_range: (f64, f64),
    pub out_of_range_weight: f64,
    pub history_seconds: f64,
    pub update_interval: f64,
    pub warmup_seconds: f64,
    pub gate_fraction: f64,
    pub phase_gain: f64,
    pub period_gain: f64,
    pub ramp_frequency_gain: f64,
    pub ramp_fit_kicks: usize,
    pub strong_kick_window_db: f32,
    pub kick_ref_decay_db_per_second: f32,
    pub monitor_seconds: f64,
    pub presence_rate: f32,
    pub shape_starved_share: f32,
    pub shape_share_rate: f32,
    pub tempo_memory_seconds: f64,
    pub seed_presence: f32,
    pub lost_presence: f32,
}

impl Default for BeatTrackerConfiguration {
    fn default() -> Self {
        Self {
            min_bpm: 60.0,
            max_bpm: 260.0,
            preferred_range: (120.0, 220.0),
            out_of_range_weight: 0.8,
            history_seconds: 6.0,
            update_interval: 0.25,
            warmup_seconds: 2.0,
            gate_fraction: 0.15,
            phase_gain: 0.5,
            period_gain: 0.05,
            ramp_frequency_gain: 0.8,
            ramp_fit_kicks: 5,
            strong_kick_window_db: 6.0,
            kick_ref_decay_db_per_second: 0.25,
            monitor_seconds: 3.0,
            presence_rate: 0.35,
            shape_starved_share: 0.25,
            shape_share_rate: 0.1,
            tempo_memory_seconds: 30.0,
            seed_presence: 0.55,
            lost_presence: 0.3,
        }
    }
}

impl BeatTrackerConfiguration {
    /// The pre-2026-11-28 genre prior (150–260 BPM): 130 reads 260.
    pub fn hardcore() -> Self {
        Self { preferred_range: (150.0, 260.0), ..Self::default() }
    }
    #[inline]
    fn preferred(&self, b: f64) -> bool {
        b >= self.preferred_range.0 && b <= self.preferred_range.1
    }
}

/// Kind of onset fed to the tracker.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BeatOnsetKind {
    Kick,
    Snare,
    Hat,
    Other,
}

const FAR: f64 = -1e12;
const FIT_CAPACITY: usize = 8;
const SHARE_DECAY_HITS: i64 = 64;
const UNBACKED_MONITOR_UPDATES: i32 = 8;
const STALE_BACKING_SECONDS: f64 = 4.0;
const STALE_MONITOR_UPDATES: i32 = 16;
const UNBACKED_SCORE_MARGIN: f64 = 0.15;
const CLOSE_DELAY_FRAMES: f64 = 4.0;
const GRID_STEP: f64 = 0.1;

#[inline]
fn push4(a: &mut [f64; 4], x: f64) {
    a.copy_within(1.., 0);
    a[3] = x;
}

pub struct BeatTracker {
    pub frame_rate: f64,
    pub configuration: BeatTrackerConfiguration,
    // Outputs
    pub bpm: f64,
    pub confidence: f32,
    pub last_beat_frame: Option<f64>,
    pub last_candidate_bpm: f64,
    pub coasting: bool,
    pub presence: f32,
    pub seed_count: i64,
    pub confirmed_kicks_on_grid: i64,
    pub frame_index: i64,

    ring_size: i64,
    ring_mask: i64,
    ring: Vec<f32>,
    history_frames: i64,
    linear: Vec<f32>,
    acf: Vec<f32>,
    max_lag: i64,
    grid_count: usize,
    scores: Vec<f64>,
    update_frames: i64,
    smooth_half_width: i64,
    frames_since_update: i64,
    pending_bpm: f64,
    pending_count: i32,
    phase_counter: i32,
    est_bpm: f64,
    est_beat_frame: Option<f64>,
    signal_frames: i64,
    history_start: i64,

    grid_active: bool,
    period: f64,
    open_beat: f64,
    open_hit: f32,
    open_corrected: bool,
    missed_beats: i64,
    off_streak: i32,
    off_first_frame: f64,
    off_offsets: [f64; 3],
    off_frames: [f64; 3],
    recent_kicks: [f64; 4],
    recent_off_kicks: [f64; 2],
    recent_hits: [f64; 4],
    recent_off_hits: [f64; 2],
    on_grid_hits: f32,
    shaped_share: f32,
    grid_kick_backed: bool,
    kick_band_on_grid_since_seed: i64,
    clicked_unshaped_since_seed: i64,
    shaped_on_grid_since_seed: i64,
    strong_on_grid_since_seed: i64,
    off_strong: [bool; 3],
    was_coasting: bool,
    share_after_coast_reset: bool,
    clicked_on_grid_since_seed: i64,
    last_clicked_on_grid: f64,
    off_shaped: [bool; 3],
    quiet_off_hits: [f64; 3],
    last_closed_beat: f64,
    last_closed_hit: f32,
    octave_ref_period: f64,
    octave_ref_until: f64,
    last_cand_target: f64,
    kick_ref_db: f32,
    on_grid_kicks: f32,
    monitor_count: i32,
    slow_monitor_count: i32,
    slow_monitor_bpm: f64,
    unbacked_monitor_count: i32,
    prev_grid_bpm: f64,
    prev_grid_lost_frame: f64,
    unbacked_monitor_bpm: f64,
    pub last_cand_score: f64,
    pub last_grid_score: f64,
    err_bias: f64,
    same_sign_run: i32,
    last_err_sign: i32,
    last_confirmed_on_grid: f64,
    last_corrected_beat: f64,
    beat_index: i64,
    fit_index: [f64; FIT_CAPACITY],
    fit_frame: [f64; FIT_CAPACITY],
    fit_count: usize,
    fit_head: usize,
}

impl BeatTracker {
    pub fn new(frame_rate: f64, configuration: BeatTrackerConfiguration) -> Self {
        let history_frames = (configuration.history_seconds * frame_rate).round() as i64;
        let mut rs: i64 = 1;
        while rs < history_frames + 64 {
            rs <<= 1;
        }
        let max_lag = (3.2 * frame_rate).round() as i64 + 2;
        let grid_count = ((configuration.max_bpm - configuration.min_bpm) / 0.1).round() as usize + 1;
        Self {
            frame_rate,
            configuration,
            bpm: 0.0,
            confidence: 0.0,
            last_beat_frame: None,
            last_candidate_bpm: 0.0,
            coasting: false,
            presence: 0.0,
            seed_count: 0,
            confirmed_kicks_on_grid: 0,
            frame_index: 0,
            ring_size: rs,
            ring_mask: rs - 1,
            ring: vec![0.0; rs as usize],
            history_frames,
            linear: vec![0.0; history_frames.max(0) as usize],
            acf: vec![0.0; (max_lag + 2) as usize],
            max_lag,
            grid_count,
            scores: vec![0.0; grid_count],
            update_frames: 1.max((configuration.update_interval * frame_rate).round() as i64),
            smooth_half_width: 1.max(8.min((frame_rate / 172.27).round() as i64)),
            frames_since_update: 0,
            pending_bpm: 0.0,
            pending_count: 0,
            phase_counter: 0,
            est_bpm: 0.0,
            est_beat_frame: None,
            signal_frames: 0,
            history_start: i64::MIN / 2,
            grid_active: false,
            period: 0.0,
            open_beat: 0.0,
            open_hit: 0.0,
            open_corrected: false,
            missed_beats: 0,
            off_streak: 0,
            off_first_frame: 0.0,
            off_offsets: [0.0; 3],
            off_frames: [0.0; 3],
            recent_kicks: [FAR; 4],
            recent_off_kicks: [FAR; 2],
            recent_hits: [FAR; 4],
            recent_off_hits: [FAR; 2],
            on_grid_hits: 1.0,
            shaped_share: 1.0,
            grid_kick_backed: false,
            kick_band_on_grid_since_seed: 0,
            clicked_unshaped_since_seed: 0,
            shaped_on_grid_since_seed: 0,
            strong_on_grid_since_seed: 0,
            off_strong: [false; 3],
            was_coasting: false,
            share_after_coast_reset: false,
            clicked_on_grid_since_seed: 0,
            last_clicked_on_grid: FAR,
            off_shaped: [false; 3],
            quiet_off_hits: [FAR; 3],
            last_closed_beat: FAR,
            last_closed_hit: 0.0,
            octave_ref_period: 0.0,
            octave_ref_until: FAR,
            last_cand_target: 0.0,
            kick_ref_db: -200.0,
            on_grid_kicks: 1.0,
            monitor_count: 0,
            slow_monitor_count: 0,
            slow_monitor_bpm: 0.0,
            unbacked_monitor_count: 0,
            prev_grid_bpm: 0.0,
            prev_grid_lost_frame: FAR,
            unbacked_monitor_bpm: 0.0,
            last_cand_score: 0.0,
            last_grid_score: 0.0,
            err_bias: 0.0,
            same_sign_run: 0,
            last_err_sign: 0,
            last_confirmed_on_grid: FAR,
            last_corrected_beat: FAR,
            beat_index: 0,
            fit_index: [0.0; FIT_CAPACITY],
            fit_frame: [0.0; FIT_CAPACITY],
            fit_count: 0,
            fit_head: 0,
        }
    }

    /// The beat grid is seeded and following the music.
    pub fn is_locked(&self) -> bool {
        self.grid_active && !self.coasting
    }

    pub fn kick_shaped_since_seed(&self) -> bool {
        self.grid_kick_backed && self.shaped_majority() && (self.grid_active || self.coasting)
    }

    fn shaped_majority(&self) -> bool {
        let n = self.strong_on_grid_since_seed;
        let all = self.kick_band_on_grid_since_seed;
        if self.share_after_coast_reset && n < 3 && all > n {
            return false;
        }
        n >= 2 && (if n >= 4 { 3 * n >= all } else { 2 * n >= all })
    }

    pub fn kick_confirmed(&self) -> bool {
        self.confirmed_kicks_on_grid >= 2 && self.shaped_majority() && self.is_locked()
    }

    fn click_dominated(&self) -> bool {
        self.clicked_on_grid_since_seed >= 2 && self.clicked_unshaped_since_seed >= 2 * self.shaped_on_grid_since_seed
    }

    #[inline]
    fn ri(&self, i: i64) -> usize {
        (i & self.ring_mask) as usize
    }

    /// Forgets tempo, phase and ODF history (the frame axis keeps running).
    pub fn reset(&mut self) {
        self.ring.fill(0.0);
        self.bpm = 0.0;
        self.confidence = 0.0;
        self.last_beat_frame = None;
        self.last_candidate_bpm = 0.0;
        self.frames_since_update = 0;
        self.pending_bpm = 0.0;
        self.pending_count = 0;
        self.signal_frames = 0;
        self.history_start = i64::MIN / 2;
        self.est_bpm = 0.0;
        self.est_beat_frame = None;
        self.drop_grid();
    }

    fn drop_grid(&mut self) {
        self.grid_active = false;
        self.coasting = false;
        self.presence = 0.0;
        self.period = 0.0;
        self.open_beat = 0.0;
        self.open_hit = 0.0;
        self.open_corrected = false;
        self.missed_beats = 0;
        self.off_streak = 0;
        self.recent_kicks = [FAR; 4];
        self.recent_off_kicks = [FAR; 2];
        self.recent_hits = [FAR; 4];
        self.recent_off_hits = [FAR; 2];
        self.on_grid_hits = 1.0;
        self.shaped_share = 1.0;
        self.grid_kick_backed = false;
        self.octave_ref_period = 0.0;
        self.octave_ref_until = FAR;
        self.clear_since_seed();
        self.last_clicked_on_grid = FAR;
        self.quiet_off_hits = [FAR; 3];
        self.last_closed_beat = FAR;
        self.last_closed_hit = 0.0;
        self.kick_ref_db = -200.0;
        self.on_grid_kicks = 1.0;
        self.monitor_count = 0;
        self.err_bias = 0.0;
        self.same_sign_run = 0;
        self.last_err_sign = 0;
        self.unbacked_monitor_count = 0;
        self.unbacked_monitor_bpm = 0.0;
        self.prev_grid_bpm = 0.0;
        self.last_confirmed_on_grid = FAR;
        self.confirmed_kicks_on_grid = 0;
        self.last_corrected_beat = FAR;
        self.fit_count = 0;
    }

    fn clear_since_seed(&mut self) {
        self.clicked_on_grid_since_seed = 0;
        self.clicked_unshaped_since_seed = 0;
        self.shaped_on_grid_since_seed = 0;
        self.kick_band_on_grid_since_seed = 0;
        self.strong_on_grid_since_seed = 0;
        self.share_after_coast_reset = false;
    }

    /// Adds an onset impulse at a fractional frame position (≤ the current frame, within the history).
    pub fn add_impulse(&mut self, position: f64, weight: f32, kind: BeatOnsetKind) {
        if !position.is_finite() || !weight.is_finite() {
            return;
        }
        let p = position.min(self.frame_index as f64);
        if p <= (self.frame_index - self.history_frames) as f64 {
            return;
        }
        let i0 = p.floor() as i64;
        if i0 <= self.frame_index - self.history_frames {
            return;
        }
        let frac = (p - i0 as f64) as f32;
        let a = self.ri(i0);
        self.ring[a] += weight * (1.0 - frac);
        if i0 + 1 <= self.frame_index {
            let b = self.ri(i0 + 1);
            self.ring[b] += weight * frac;
        }
        if self.grid_active {
            self.grid_onset(p, kind);
        }
    }

    /// Second stage for kicks, ≈ 95 ms after the onset (see the Swift doc comment).
    pub fn confirm_kick(&mut self, position: f64, level_db: f32, confirmed: bool, kick_shaped: bool, click: bool, strong_shaped: bool) {
        let strong = strong_shaped;
        if !position.is_finite() || !level_db.is_finite() || !confirmed {
            return;
        }
        let x = position.min(self.frame_index as f64);
        if x <= (self.frame_index - self.history_frames) as f64 {
            return;
        }
        let cfg = self.configuration;
        if !(self.kick_ref_db <= -199.0 || level_db >= self.kick_ref_db - cfg.strong_kick_window_db) {
            if (kick_shaped || click) && self.grid_active && self.period > 0.0 && self.open_beat.is_finite() {
                let kq = ((x - self.open_beat) / self.period).round();
                if kq.is_finite() && (x - (self.open_beat + kq * self.period)).abs() > cfg.gate_fraction * self.period {
                    self.quiet_off_hits = [self.quiet_off_hits[1], self.quiet_off_hits[2], x];
                }
            }
            return;
        }
        if kick_shaped {
            push4(&mut self.recent_kicks, x);
        }
        if kick_shaped || click {
            self.shaped_share += cfg.shape_share_rate * ((if kick_shaped { 1.0 } else { 0.0 }) - self.shaped_share);
            if !self.shaped_share.is_finite() {
                self.shaped_share = 1.0;
            }
        }
        if click {
            push4(&mut self.recent_hits, x);
        }
        if !(self.grid_active && self.period > 0.0 && self.open_beat.is_finite()) {
            return;
        }
        let p = self.period;
        let k = ((x - self.open_beat) / p).round();
        if !(k.is_finite() && k.abs() < 1e6) {
            return;
        }
        let err = x - (self.open_beat + k * p);
        let gate = cfg.gate_fraction * p;
        if err.abs() <= gate {
            let beat = self.open_beat + k * p;
            self.kick_band_on_grid_since_seed = (self.kick_band_on_grid_since_seed + 1).min(1_000_000);
            if self.kick_band_on_grid_since_seed > SHARE_DECAY_HITS {
                self.kick_band_on_grid_since_seed /= 2;
                self.strong_on_grid_since_seed /= 2;
            }
            if kick_shaped || !self.grid_kick_backed || x - self.last_confirmed_on_grid <= 2.5 * p {
                let index = self.beat_index.wrapping_add(k as i64);
                self.pll_update(beat, err, x, index, kick_shaped);
            }
            if click {
                self.on_grid_hits += 0.25 * (1.0 - self.on_grid_hits);
            }
            if kick_shaped || click {
                self.upgrade_presence(beat, if kick_shaped { 1.0 } else { 0.8 });
            }
            if kick_shaped {
                self.shaped_on_grid_since_seed = (self.shaped_on_grid_since_seed + 1).min(1_000_000);
            } else if click {
                self.clicked_unshaped_since_seed = (self.clicked_unshaped_since_seed + 1).min(1_000_000);
            }
            if kick_shaped && strong {
                self.strong_on_grid_since_seed = (self.strong_on_grid_since_seed + 1).min(1_000_000);
            }
            if click {
                self.clicked_on_grid_since_seed = (self.clicked_on_grid_since_seed + 1).min(1_000_000);
                self.last_clicked_on_grid = x;
                if !kick_shaped && self.click_dominated() && !self.coasting && self.kick_ref_db > -199.0 {
                    self.kick_ref_db += 0.2 * (level_db - self.kick_ref_db);
                }
            }
            if !kick_shaped {
                return;
            }
            self.grid_kick_backed = true;
            self.off_streak = 0;
            self.on_grid_kicks += 0.25 * (1.0 - self.on_grid_kicks);
            self.last_confirmed_on_grid = x;
            self.confirmed_kicks_on_grid = (self.confirmed_kicks_on_grid + 1).min(1_000_000);
            if !self.coasting {
                self.kick_ref_db = if self.kick_ref_db <= -199.0 { level_db } else { self.kick_ref_db + 0.2 * (level_db - self.kick_ref_db) };
            }
            return;
        }
        if click {
            self.on_grid_hits += 0.25 * (0.0 - self.on_grid_hits);
            self.recent_off_hits = [self.recent_off_hits[1], x];
        }
        if kick_shaped {
            self.recent_off_kicks = [self.recent_off_kicks[1], x];
        }
        if !(kick_shaped || (!self.coasting && !self.grid_kick_backed)) {
            return;
        }
        self.on_grid_kicks += 0.25 * (0.0 - self.on_grid_kicks);
        if self.off_streak > 0 && x - self.off_frames[2] > 4.0 * p {
            self.off_streak = 0;
        }
        if self.off_streak == 0 {
            self.off_first_frame = x;
        }
        self.off_streak += 1;
        self.off_offsets = [self.off_offsets[1], self.off_offsets[2], err];
        self.off_frames = [self.off_frames[1], self.off_frames[2], x];
        self.off_shaped = [self.off_shaped[1], self.off_shaped[2], kick_shaped];
        self.off_strong = [self.off_strong[1], self.off_strong[2], kick_shaped && strong];
        if self.off_streak >= 3 {
            let cd = |u: f64, v: f64| -> f64 {
                let mut d = (u - v) % p;
                if d < 0.0 {
                    d += p;
                }
                d.min(p - d)
            };
            let [o0, o1, o2] = self.off_offsets;
            let aligned = cd(o0, o1) <= gate && cd(o1, o2) <= gate && cd(o0, o2) <= gate && x - self.off_frames[0] <= 8.0 * p;
            if aligned
                && self.grid_kick_backed
                && self.frame_index as f64 - self.last_confirmed_on_grid > cfg.tempo_memory_seconds * self.frame_rate
            {
                self.lose_grid(self.off_first_frame);
                self.octave_ref_period = 0.0;
                return;
            }
            if aligned {
                self.open_beat = x;
                let mut steps = 0;
                while self.open_beat + cfg.gate_fraction * p + CLOSE_DELAY_FRAMES < self.frame_index as f64 && steps < 64 {
                    self.open_beat += p;
                    steps += 1;
                }
                if self.open_beat > x + 0.5 {
                    self.open_hit = 0.0;
                    self.open_corrected = false;
                } else {
                    self.open_hit = 1.0;
                    self.open_corrected = true;
                }
                self.presence = self.presence.max(cfg.seed_presence);
                self.missed_beats = 0;
                self.off_streak = 0;
                self.coasting = false;
                self.was_coasting = false;
                self.err_bias = 0.0;
                self.same_sign_run = 0;
                self.recent_off_kicks = [FAR; 2];
                self.recent_off_hits = [FAR; 2];
                self.last_closed_beat = FAR;
                self.last_closed_hit = 0.0;
                self.grid_kick_backed = self.off_shaped[0] && self.off_shaped[1] && self.off_shaped[2];
                self.clear_since_seed();
                if self.grid_kick_backed && self.off_strong[0] && self.off_strong[1] && self.off_strong[2] {
                    self.shaped_on_grid_since_seed = 3;
                    self.strong_on_grid_since_seed = 3;
                    self.kick_band_on_grid_since_seed = 3;
                }
                self.fit_count = 0;
                let kx = ((x - self.open_beat) / p).round();
                let ix = self.beat_index.wrapping_add(if kx.is_finite() && kx.abs() < 1e6 { kx as i64 } else { 0 });
                let [f0, f1, f2] = self.off_frames;
                let beats_back = |f: f64| -> i64 {
                    let b = ((x - f) / p).round();
                    if b.is_finite() && b.abs() < 1e6 { b as i64 } else { 0 }
                };
                self.fit_push(ix.wrapping_sub(beats_back(f0)), f0);
                self.fit_push(ix.wrapping_sub(beats_back(f1)), f1);
                self.fit_push(ix.wrapping_sub(beats_back(f2)), f2);
                self.seed_count += 1;
                self.last_confirmed_on_grid = x;
                self.last_corrected_beat = x;
                self.confirmed_kicks_on_grid = 0;
            }
        }
    }

    fn upgrade_presence(&mut self, beat: f64, w: f32) {
        let p = self.period;
        if p <= 0.0 {
            return;
        }
        if (beat - self.open_beat).abs() < 0.5 * p {
            self.open_hit = self.open_hit.max(w);
        } else if (beat - self.last_closed_beat).abs() < 0.5 * p && self.last_closed_hit < w {
            self.presence = 1.0f32.min(self.presence + self.configuration.presence_rate * (w - self.last_closed_hit));
            self.last_closed_hit = w;
        }
    }

    fn count_since(&self, a: &[f64], seconds: f64) -> i32 {
        let since = self.frame_index as f64 - seconds * self.frame_rate;
        a.iter().filter(|&&v| v > since).count() as i32
    }

    fn strong_hits(&self, seconds: f64) -> i32 {
        self.count_since(&self.recent_hits, seconds)
    }

    fn strong_kicks(&self, seconds: f64) -> i32 {
        self.count_since(&self.recent_kicks, seconds)
    }

    fn shape_starved(&self) -> bool {
        self.shaped_share < self.configuration.shape_starved_share && self.strong_hits(2.0) >= 3
    }

    fn candidate_unrelated(&self) -> bool {
        if !(self.bpm > 0.0 && self.last_candidate_bpm > 0.0) {
            return false;
        }
        let r = self.last_candidate_bpm / self.bpm;
        !((r - 1.0).abs() < 0.03 || (r - 2.0).abs() < 0.06 || (r - 0.5).abs() < 0.015) && self.last_cand_target > 0.1
    }

    // MARK: Beat-grid PLL

    fn grid_onset(&mut self, x: f64, kind: BeatOnsetKind) {
        let p = self.period;
        if p <= 0.0 {
            return;
        }
        let k = ((x - self.open_beat) / p).round();
        let beat = self.open_beat + k * p;
        let err = x - beat;
        let gate = self.configuration.gate_fraction * p;
        if err.abs() <= gate && k >= 0.0 {
            let w: f32 = match kind {
                BeatOnsetKind::Kick => 0.5,
                BeatOnsetKind::Snare => 0.8,
                BeatOnsetKind::Hat => 0.6,
                BeatOnsetKind::Other => 0.5,
            };
            self.open_hit = self.open_hit.max(w);
        }
    }

    fn pll_update(&mut self, beat: f64, err: f64, kick: f64, index: i64, kick_shaped: bool) {
        let p = self.period;
        if !(p > 0.0 && (beat - self.last_corrected_beat).abs() > 0.5 * p) {
            return;
        }
        self.last_corrected_beat = beat + self.configuration.phase_gain * err;
        self.open_beat += self.configuration.phase_gain * err;
        self.period_update(err, kick, index, kick_shaped);
    }

    fn fit_push(&mut self, index: i64, frame: f64) {
        let cap = FIT_CAPACITY;
        if !(frame.is_finite() && (self.fit_count == 0 || index as f64 > self.fit_index[(self.fit_head + cap - 1) % cap])) {
            return;
        }
        self.fit_index[self.fit_head] = index as f64;
        self.fit_frame[self.fit_head] = frame;
        self.fit_head = (self.fit_head + 1) % cap;
        self.fit_count = (self.fit_count + 1).min(cap);
    }

    fn fitted_period(&self, latest: i64) -> Option<f64> {
        let cap = FIT_CAPACITY;
        let want = 4.max(cap.min(self.configuration.ramp_fit_kicks));
        let (mut sn, mut sx) = (0.0, 0.0);
        let mut used = 0;
        while used < self.fit_count && used < want {
            let slot = (self.fit_head + 2 * cap - 1 - used) % cap;
            if latest as f64 - self.fit_index[slot] > 8.0 {
                break;
            }
            sn += self.fit_index[slot];
            sx += self.fit_frame[slot];
            used += 1;
        }
        if used < 4 {
            return None;
        }
        let (mn, mx) = (sn / used as f64, sx / used as f64);
        let (mut num, mut den) = (0.0, 0.0);
        for q in 0..used {
            let slot = (self.fit_head + 2 * cap - 1 - q) % cap;
            let dn = self.fit_index[slot] - mn;
            num += dn * (self.fit_frame[slot] - mx);
            den += dn * dn;
        }
        if den <= 0.0 {
            return None;
        }
        let p = num / den;
        if p.is_finite() && p > 0.0 { Some(p) } else { None }
    }

    fn period_update(&mut self, err: f64, kick: f64, index: i64, kick_shaped: bool) {
        let p = self.period;
        if !(p > 0.0 && err.is_finite() && kick.is_finite()) {
            return;
        }
        if !(kick_shaped || !self.grid_kick_backed) {
            return;
        }
        if kick_shaped {
            self.fit_push(index, kick);
        }
        let fitted = self.fitted_period(index);
        let cfg = self.configuration;
        if self.presence < 0.25 {
            return;
        }
        let e = (-0.05 * p).max((0.05 * p).min(err));
        self.err_bias += 0.35 * (e - self.err_bias);
        let sgn = if e.abs() < 0.01 * p { 0 } else if e > 0.0 { 1 } else { -1 };
        if sgn != 0 {
            self.same_sign_run = if sgn == self.last_err_sign { self.same_sign_run + 1 } else { 1 };
            self.last_err_sign = sgn;
        }
        let ramp = if self.same_sign_run >= 3 && fitted.is_some() { 1.0f64.min(self.err_bias.abs() / (0.025 * p)) } else { 0.0 };
        let to_fit = fitted.map(|f| (-0.03 * p).max((0.03 * p).min(f - p))).unwrap_or(0.0);
        let step = (1.0 - ramp) * cfg.period_gain * e + ramp * cfg.ramp_frequency_gain * to_fit;
        self.period = self.clamp_period(p + step, p);
    }

    fn clamp_period(&self, p: f64, old: f64) -> f64 {
        let lo = 60.0 * self.frame_rate / self.configuration.max_bpm;
        let hi = 60.0 * self.frame_rate / self.configuration.min_bpm;
        hi.min(lo.max((old * 1.03).min((old * 0.97).max(p))))
    }

    fn close_beats(&mut self) {
        if !self.grid_active {
            return;
        }
        if !(self.period.is_finite() && self.period > 0.0 && self.open_beat.is_finite()) {
            self.drop_grid();
            self.est_bpm = 0.0;
            self.est_beat_frame = None;
            self.pending_count = 0;
            return;
        }
        let p = self.period;
        let cfg = self.configuration;
        let tail = cfg.gate_fraction * p + CLOSE_DELAY_FRAMES;
        let fi = self.frame_index as f64;
        let mut guard_count = 0;
        while self.open_beat + tail < fi && guard_count < 64 {
            guard_count += 1;
            self.presence += cfg.presence_rate * (self.open_hit - self.presence);
            if self.open_hit > 0.0 {
                self.missed_beats = 0;
            } else {
                self.missed_beats += 1;
            }
            self.last_closed_beat = self.open_beat;
            self.last_closed_hit = self.open_hit;
            self.open_beat += p;
            self.beat_index = self.beat_index.wrapping_add(1);
            self.open_hit = 0.0;
            self.open_corrected = false;
        }
        if self.open_beat + tail < fi {
            let n = ((fi - tail - self.open_beat) / p).ceil();
            self.open_beat += n * p;
            self.beat_index = self.beat_index.wrapping_add(n.min(1_000_000.0) as i64);
            self.presence *= (1.0 - cfg.presence_rate).powf(n.min(1000.0) as f32);
            self.missed_beats += n.min(1000.0) as i64;
        }
        if !self.presence.is_finite() {
            self.presence = 0.0;
        }
        self.coasting = self.missed_beats >= 2;
        if self.was_coasting && !self.coasting {
            self.strong_on_grid_since_seed = 0;
            self.kick_band_on_grid_since_seed = 0;
            self.share_after_coast_reset = true;
        }
        self.was_coasting = self.coasting;
        if self.coasting {
            self.fit_count = 0;
            self.same_sign_run = 0;
            self.last_err_sign = 0;
            self.err_bias = 0.0;
            self.confirmed_kicks_on_grid = 0;
        }
        if self.confirmed_kicks_on_grid > 0 && fi - self.last_confirmed_on_grid > 4.5 * p + tail {
            self.confirmed_kicks_on_grid = 0;
        }
        if self.kick_ref_db > -199.0 {
            let since2 = fi - 2.0 * self.frame_rate;
            let quiet_kicks = self.quiet_off_hits.iter().all(|&q| q > since2);
            let click_dom = self.click_dominated();
            let backed = self.grid_kick_backed || click_dom;
            let last_backing = if click_dom { self.last_confirmed_on_grid.max(self.last_clicked_on_grid) } else { self.last_confirmed_on_grid };
            let stale = fi - last_backing > (if click_dom { 8.0 } else { 4.5 }) * p + tail;
            let mut rate: f32 = 0.0;
            if quiet_kicks {
                rate = 4.0;
            } else if !backed || (stale && !self.coasting) {
                rate = 1.0f32.max(cfg.kick_ref_decay_db_per_second);
            } else if self.coasting {
                rate = cfg.kick_ref_decay_db_per_second;
            }
            self.kick_ref_db -= rate / self.frame_rate as f32;
        }
        let since = fi - 2.0 * self.frame_rate;
        let shaped_lost = self.strong_kicks(2.0) >= 3 && self.recent_off_kicks[0] > since && self.recent_off_kicks[1] > since;
        let fallback_lost =
            self.shape_starved() && self.candidate_unrelated() && self.recent_off_hits[0] > since && self.recent_off_hits[1] > since;
        if self.presence < cfg.lost_presence && (shaped_lost || fallback_lost) {
            let from = if self.off_streak > 0 { self.off_first_frame } else { since };
            self.lose_grid(from);
        }
    }

    fn lose_grid(&mut self, start: f64) {
        self.same_sign_run = 0;
        self.last_err_sign = 0;
        self.err_bias = 0.0;
        if (self.grid_active || self.coasting) && self.period > 0.0 && self.period.is_finite() {
            let b = 60.0 * self.frame_rate / self.period;
            self.prev_grid_bpm = if b.is_finite() { b } else { 0.0 };
            self.prev_grid_lost_frame = self.frame_index as f64;
        }
        if self.grid_kick_backed && self.period > 0.0 && self.period.is_finite() {
            self.octave_ref_period = self.period;
            self.octave_ref_until = self.last_confirmed_on_grid + self.configuration.tempo_memory_seconds * self.frame_rate;
        } else {
            self.octave_ref_period = 0.0;
        }
        self.grid_kick_backed = false;
        self.clear_since_seed();
        self.recent_off_hits = [FAR; 2];
        self.fit_count = 0;
        self.grid_active = false;
        self.coasting = true;
        let s = if start.is_finite() { start.floor().clamp(-9.0e15, 9.0e15) as i64 } else { i64::MIN / 2 + 2 };
        self.history_start = self.history_start.max(s - 2);
        self.pending_count = 0;
        self.monitor_count = 0;
        self.unbacked_monitor_count = 0;
        self.unbacked_monitor_bpm = 0.0;
        self.est_bpm = 0.0;
        self.est_beat_frame = None;
    }

    fn seed_grid(&mut self, b: f64, beat_frame: f64) {
        if !(b.is_finite() && b > 0.0 && beat_frame.is_finite()) {
            return;
        }
        let p = 60.0 * self.frame_rate / b;
        if !(p.is_finite() && p > 0.0) {
            self.period = 0.0;
            return;
        }
        self.period = self.clamp_period(p, p);
        let cfg = self.configuration;
        let lead = cfg.gate_fraction * self.period;
        let n = ((self.frame_index as f64 - CLOSE_DELAY_FRAMES + lead - beat_frame) / self.period).ceil();
        if !(n.is_finite() && n.abs() < 1e9) {
            self.period = 0.0;
            return;
        }
        self.open_beat = beat_frame + n * self.period;
        self.open_hit = 0.0;
        self.open_corrected = false;
        self.missed_beats = 0;
        self.off_streak = 0;
        self.last_closed_beat = FAR;
        self.last_closed_hit = 0.0;
        self.presence = cfg.seed_presence;
        self.grid_active = true;
        self.coasting = false;
        self.was_coasting = false;
        self.on_grid_kicks = 1.0;
        self.monitor_count = 0;
        self.unbacked_monitor_count = 0;
        self.unbacked_monitor_bpm = 0.0;
        self.err_bias = 0.0;
        self.same_sign_run = 0;
        self.fit_count = 0;
        self.recent_off_kicks = [FAR; 2];
        self.recent_off_hits = [FAR; 2];
        self.grid_kick_backed = false;
        self.clear_since_seed();
        self.octave_ref_period = 0.0;
        self.on_grid_hits = 1.0;
        self.confirmed_kicks_on_grid = 0;
        self.seed_count += 1;
    }

    /// Advances the frame axis over `frames` empty frames (skipped audio). Keeps the tempo.
    pub fn advance_empty(&mut self, frames: i64) {
        if frames <= 0 {
            return;
        }
        for _ in 0..frames.min(self.ring_size) {
            self.frame_index += 1;
            let i = self.ri(self.frame_index);
            self.ring[i] = 0.0;
        }
        if frames > self.ring_size {
            self.frame_index += frames - self.ring_size;
        }
        self.close_beats();
        self.publish_grid();
    }

    fn publish_grid(&mut self) {
        if !(self.grid_active || (self.coasting && self.period > 0.0)) {
            return;
        }
        let p = self.period;
        if !(p.is_finite() && p > 0.0 && self.open_beat.is_finite()) {
            return;
        }
        self.bpm = 60.0 * self.frame_rate / p;
        let newest = (self.frame_index - 1) as f64;
        let n = ((newest - self.open_beat) / p).floor();
        self.last_beat_frame = Some(self.open_beat + n * p);
        self.confidence = if self.grid_active { self.presence } else { self.presence.min(self.confidence) * 0.999 };
        if !self.confidence.is_finite() {
            self.confidence = 0.0;
        }
    }

    /// Closes the current frame (adds the continuous ODF value) and runs the periodic updates. `silent` = a
    /// sustained silence (seconds), not a gap between kicks: it resets the warm-up.
    pub fn advance(&mut self, value: f32, silent: bool) {
        let i = self.ri(self.frame_index);
        self.ring[i] += if value.is_finite() { value } else { 0.0 };
        self.frame_index += 1;
        let j = self.ri(self.frame_index);
        self.ring[j] = 0.0;
        if silent {
            self.signal_frames = 0;
        } else {
            self.signal_frames += 1;
        }
        self.close_beats();
        self.frames_since_update += 1;
        if self.frames_since_update >= self.update_frames {
            self.frames_since_update = 0;
            if silent {
                self.confidence *= 0.8;
                self.presence *= 0.8;
            } else if self.signal_frames as f64 >= self.configuration.warmup_seconds * self.frame_rate {
                self.update_tempo();
            }
        }
        if !self.grid_active {
            self.phase_counter += 1;
            if self.est_bpm > 0.0 && self.phase_counter >= 2 {
                self.phase_counter = 0;
                self.update_phase();
            }
        }
        self.publish_grid();
    }

    // MARK: Tempo

    #[inline]
    fn interp(buf: &[f32], x: f64, count: usize) -> f32 {
        let i = x as i64;
        if i < 0 || i + 1 >= count as i64 {
            return 0.0;
        }
        let f = (x - i as f64) as f32;
        buf[i as usize] * (1.0 - f) + buf[i as usize + 1] * f
    }

    fn update_tempo(&mut self) {
        let fr = self.frame_rate;
        let mut n = self.history_frames.min(self.frame_index.min(self.signal_frames.min(self.frame_index - self.history_start)));
        if self.grid_active {
            n = n.min((self.configuration.monitor_seconds * fr) as i64);
        }
        if n <= (2.0 * fr) as i64 {
            return;
        }
        let start = self.frame_index - n;
        let h = self.smooth_half_width;
        let nu = n as usize;
        if h <= 1 {
            let mut prev = self.ring[self.ri(start)];
            for i in 0..n {
                let cur = self.ring[self.ri(start + i)];
                let next = if i + 1 < n { self.ring[self.ri(start + i + 1)] } else { cur };
                self.linear[i as usize] = 0.25 * prev + 0.5 * cur + 0.25 * next;
                prev = cur;
            }
        } else {
            let norm = 1.0 / ((h + 1) * (h + 1)) as f32;
            for i in 0..n {
                let mut acc: f32 = 0.0;
                for d in -h..=h {
                    let j = (n - 1).min(0.max(i + d));
                    acc += (h + 1 - d.abs()) as f32 * self.ring[self.ri(start + j)];
                }
                self.linear[i as usize] = acc * norm;
            }
        }
        let mean = self.linear[..nu].iter().sum::<f32>() / n as f32;
        for v in &mut self.linear[..nu] {
            *v += -mean;
        }

        let lags = self.max_lag.min(n - fr as i64);
        if lags <= 8 {
            return;
        }
        for l in 0..=lags as usize {
            let d: f32 = self.linear[..nu - l].iter().zip(&self.linear[l..nu]).map(|(a, b)| a * b).sum();
            self.acf[l] = d / (nu - l) as f32;
        }
        let a0 = self.acf[0];
        if a0 <= 1e-9 {
            self.confidence *= 0.8;
            return;
        }
        let inv = 1.0 / a0;
        for v in &mut self.acf[..=lags as usize] {
            *v *= inv;
        }

        let cfg = self.configuration;
        let lu = lags as usize + 1;
        let max_mult_lag = ((lags - 1) as f64).min(3.0 * fr);
        let (mut best, mut best_idx, mut sum, mut valid) = (f64::NEG_INFINITY, -1i64, 0.0, 0);
        for g in 0..self.grid_count {
            let b = cfg.min_bpm + g as f64 * GRID_STEP;
            let t = 60.0 * fr / b;
            let mut s: f32 = 0.0;
            let mut c = 0;
            let mut l = t;
            while c < 8 && l <= max_mult_lag {
                s += Self::interp(&self.acf, l, lu);
                c += 1;
                l += t;
            }
            if c < 2 {
                self.scores[g] = f64::NEG_INFINITY;
                continue;
            }
            let mut sc = s as f64 / c as f64;
            sc *= if cfg.preferred(b) { 1.0 } else { cfg.out_of_range_weight };
            self.scores[g] = sc;
            sum += sc;
            valid += 1;
            if sc > best {
                best = sc;
                best_idx = g as i64;
            }
        }
        if !(best_idx >= 0 && valid > 0) {
            return;
        }
        let mut best_idx = best_idx as usize;
        // Double-tempo check.
        loop {
            let b = cfg.min_bpm + best_idx as f64 * GRID_STEP;
            let d = 2.0 * b;
            if !(d <= cfg.max_bpm && (cfg.preferred(d) || !cfg.preferred(b))) {
                break;
            }
            let td = 60.0 * fr / d;
            let (mut odd, mut even, mut nn) = (0.0f32, 0.0f32, 0);
            for j in 1..=3 {
                if (2 * j) as f64 * td <= (lags - 1) as f64 {
                    odd += Self::interp(&self.acf, (2 * j - 1) as f64 * td, lu);
                    even += Self::interp(&self.acf, (2 * j) as f64 * td, lu);
                    nn += 1;
                }
            }
            if !(nn > 0 && even > 0.0 && odd >= 0.5 * even) {
                break;
            }
            let lo = 0.max((((d * 0.98) - cfg.min_bpm) / GRID_STEP) as i64);
            let hi = (self.grid_count as i64 - 1).min((((d * 1.02) - cfg.min_bpm) / GRID_STEP) as i64);
            if lo > hi {
                break;
            }
            let mut bi = lo as usize;
            for g in lo as usize..=hi as usize {
                if self.scores[g] > self.scores[bi] {
                    bi = g;
                }
            }
            if !(self.scores[bi].is_finite() && bi != best_idx) {
                break;
            }
            best_idx = bi;
            best = self.scores[bi];
        }
        let mut cand = cfg.min_bpm + best_idx as f64 * GRID_STEP;
        if best_idx > 0
            && best_idx < self.grid_count - 1
            && self.scores[best_idx - 1].is_finite()
            && self.scores[best_idx + 1].is_finite()
        {
            let (y0, y1, y2) = (self.scores[best_idx - 1], self.scores[best_idx], self.scores[best_idx + 1]);
            let den = y0 - 2.0 * y1 + y2;
            if den < 0.0 {
                cand += GRID_STEP * (-0.5f64).max(0.5f64.min(0.5 * (y0 - y2) / den));
            }
        }
        if !self.grid_active
            && self.octave_ref_period > 0.0
            && self.octave_ref_period.is_finite()
            && self.frame_index as f64 <= self.octave_ref_until
        {
            let prev = 60.0 * fr / self.octave_ref_period;
            if (2.0 * cand / prev - 1.0).abs() < 0.08 && 2.0 * cand <= cfg.max_bpm && cfg.preferred(2.0 * cand) {
                cand *= 2.0;
            }
        }
        self.last_candidate_bpm = cand;
        let mean_score = sum / valid as f64;
        self.last_cand_target = 1.0f32.min(((best - mean_score).max(0.0) / 0.5) as f32) as f64;
        let peakiness = ((best - mean_score).max(0.0) / 0.5) as f32;
        let target = 1.0f32.min(peakiness);

        if self.grid_active {
            let r = cand / self.bpm;
            let related = (r - 1.0).abs() < 0.03 || (r - 2.0).abs() < 0.06 || (r - 0.5).abs() < 0.015;
            let kick_evidence = self.on_grid_kicks < 0.5 && self.strong_kicks(2.0) >= 3;
            let hit_evidence = self.shape_starved() && self.on_grid_hits < 0.5 && self.strong_hits(2.0) >= 3;
            if !related && target > 0.1 && (kick_evidence || hit_evidence) {
                self.monitor_count += 1;
            } else {
                self.monitor_count = 0;
            }
            let stable_cand = self.slow_monitor_bpm > 0.0 && (cand / self.slow_monitor_bpm - 1.0).abs() < 0.015;
            let since2 = self.frame_index as f64 - 2.0 * fr;
            let off_hits = self.recent_off_hits[0] > since2 && self.recent_off_hits[1] > since2;
            if !related
                && target > 0.1
                && self.presence < 0.5
                && self.strong_hits(2.0) >= 3
                && self.shape_starved()
                && off_hits
                && (stable_cand || self.slow_monitor_count == 0)
            {
                if self.slow_monitor_count == 0 {
                    self.slow_monitor_bpm = cand;
                }
                self.slow_monitor_count += 1;
            } else {
                self.slow_monitor_count = 0;
                self.slow_monitor_bpm = 0.0;
            }
            let g_idx = (self.bpm - cfg.min_bpm) / GRID_STEP;
            if g_idx >= 0.0 && g_idx <= (self.grid_count - 1) as f64 && g_idx.is_finite() {
                let i0 = g_idx as usize;
                let i1 = (self.grid_count - 1).min(i0 + 1);
                let f = g_idx - i0 as f64;
                let (s0, s1) = (self.scores[i0], self.scores[i1]);
                self.last_grid_score = if s0.is_finite() && s1.is_finite() { s0 * (1.0 - f) + s1 * f } else { -1.0 };
            } else {
                self.last_grid_score = -1.0;
            }
            self.last_cand_score = best;
            let stable_unbacked = self.unbacked_monitor_bpm > 0.0 && (cand / self.unbacked_monitor_bpm - 1.0).abs() < 0.015;
            let stale_backed = self.grid_kick_backed
                && self.frame_index as f64 - self.last_confirmed_on_grid > STALE_BACKING_SECONDS * fr
                && ((self.prev_grid_bpm > 0.0
                    && (cand / self.prev_grid_bpm - 1.0).abs() < 0.015
                    && self.frame_index as f64 - self.prev_grid_lost_frame <= cfg.tempo_memory_seconds * fr)
                    || (!cfg.preferred(self.bpm)
                        && cfg.preferred(cand)
                        && (self.bpm >= cfg.max_bpm * 0.97 || self.bpm <= cfg.min_bpm * 1.03)));
            if (!self.grid_kick_backed || stale_backed)
                && !self.click_dominated()
                && !related
                && target > 0.1
                && best > 0.0
                && self.last_grid_score > -1.0
                && best - self.last_grid_score >= UNBACKED_SCORE_MARGIN
                && (stable_unbacked || self.unbacked_monitor_count == 0)
            {
                if self.unbacked_monitor_count == 0 {
                    self.unbacked_monitor_bpm = cand;
                }
                self.unbacked_monitor_count += 1;
            } else {
                self.unbacked_monitor_count = 0;
                self.unbacked_monitor_bpm = 0.0;
            }
            let unbacked_needed = if self.grid_kick_backed { STALE_MONITOR_UPDATES } else { UNBACKED_MONITOR_UPDATES };
            if self.monitor_count >= 4 || self.slow_monitor_count >= 8 || self.unbacked_monitor_count >= unbacked_needed {
                let via_unbacked = self.unbacked_monitor_count >= unbacked_needed;
                self.monitor_count = 0;
                self.slow_monitor_count = 0;
                self.slow_monitor_bpm = 0.0;
                self.unbacked_monitor_count = 0;
                self.unbacked_monitor_bpm = 0.0;
                self.lose_grid(self.frame_index as f64 - cfg.monitor_seconds * fr);
                if via_unbacked {
                    self.prev_grid_bpm = 0.0;
                }
                self.est_bpm = cand;
                self.update_phase();
                if let Some(bf) = self.est_beat_frame {
                    self.seed_grid(cand, bf);
                }
            }
            return;
        }
        if self.est_bpm == 0.0 || (cand - self.est_bpm).abs() > 1.5 {
            if (cand - self.pending_bpm).abs() <= 1.5 {
                self.pending_count += 1;
            } else {
                self.pending_bpm = cand;
                self.pending_count = 1;
            }
            if self.pending_count >= 2 {
                self.est_bpm = cand;
                self.pending_count = 0;
                self.est_beat_frame = None;
                self.phase_counter = 0;
            }
        } else {
            self.est_bpm += 0.3 * (cand - self.est_bpm);
            self.pending_count = 0;
        }
        if self.est_bpm > 0.0 && self.pending_count == 0 {
            self.update_phase();
            if let Some(bf) = self.est_beat_frame
                && target > 0.05
            {
                self.seed_grid(self.est_bpm, bf);
                if self.bpm == 0.0 {
                    self.confidence = self.presence;
                }
            }
        }
    }

    // MARK: Phase

    fn update_phase(&mut self) {
        if self.est_bpm <= 0.0 {
            return;
        }
        let t = 60.0 * self.frame_rate / self.est_bpm;
        let newest = (self.frame_index - 1) as f64;
        let avail = self.history_frames.min(self.signal_frames.min(self.frame_index - self.history_start));
        let window = (avail as f64 - 2.0).min(4.0 * self.frame_rate);
        if window <= 2.0 * t {
            return;
        }
        let oldest = newest - window;
        let ring = &self.ring;
        let mask = self.ring_mask;
        let odf_at = |x: f64| -> f32 {
            if x < oldest || x > newest {
                return 0.0;
            }
            let i = x.floor() as i64;
            let f = (x - i as f64) as f32;
            ring[(i & mask) as usize] * (1.0 - f) + ring[((i + 1) & mask) as usize] * f
        };
        let comb_score = |phi: f64| -> f32 {
            let mut s: f32 = 0.0;
            let mut x = newest - phi;
            while x >= oldest {
                s += odf_at(x - 0.5) * 0.5 + odf_at(x) + odf_at(x + 0.5) * 0.5;
                x -= t;
            }
            s
        };
        let step = 0.5;
        let steps = (t / step) as i64;
        if steps < 3 {
            return;
        }
        let predicted_phi = self.est_beat_frame.map(|lb| {
            let mut phi = (newest - lb) % t;
            if phi < 0.0 {
                phi += t;
            }
            phi
        });
        let (mut best, mut best_i) = (f32::NEG_INFINITY, 0i64);
        for i in 0..steps {
            let phi = i as f64 * step;
            let mut v = comb_score(phi);
            if let Some(p) = predicted_phi {
                let mut d = (phi - p).abs();
                d = d.min(t - d);
                let r = (d / (0.5 * t)) as f32;
                v *= 1.0 - 0.2 * r * r;
            }
            if v > best {
                best = v;
                best_i = i;
            }
        }
        let im = (best_i - 1 + steps) % steps;
        let ip = (best_i + 1) % steps;
        let y0 = comb_score(im as f64 * step);
        let y2 = comb_score(ip as f64 * step);
        let mut phi = best_i as f64 * step;
        let den = (y0 - 2.0 * best + y2) as f64;
        if den < 0.0 {
            phi += step * (-0.5f64).max(0.5f64.min(0.5 * (y0 - y2) as f64 / den));
        }
        if phi < 0.0 {
            phi += t;
        }
        if best <= 0.0 {
            return;
        }
        self.est_beat_frame = Some(newest - phi);
    }
}
