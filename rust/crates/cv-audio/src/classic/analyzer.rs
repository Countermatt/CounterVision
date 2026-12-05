//! Port of `Sources/VisAudio/AudioAnalyzer.swift` (feature extraction + the classic kick / snare / hat detectors that
//! feed the beat tracker). Same names, constants and order of operations as the Swift file, which holds the design
//! notes. Not ported: `KickTransientDetector` (visual kick hits only; the clock never uses it), so the visual kick
//! hits are always the "classic" source. Times are sample indices on the analyser's own axis (`samples_in`); the
//! caller maps them to its clock. All storage is allocated in `new`; `process` does not allocate.

use super::beat_tracker::{BeatOnsetKind, BeatTracker, BeatTrackerConfiguration};
use super::dsp::{BiquadFilter, SpectrumAnalyzer, clamp01, db, max_mag, mean_square, one_pole, smoothstep};
use super::onset::{BandOnsetDetector, Params};

/// Kick-shape thresholds (Swift `KickShapeThresholds`, user decision 2026-11-22: 2.5 / 4.0 dB).
pub const SHAPED_DROP_DB: f32 = 2.5;
pub const STRONG_DROP_DB: f32 = 4.0;

const UPPER_KICK_AFTER_SECONDS: f64 = 2.0;
const KICK_HIT_GAP_SECONDS: f64 = 0.07;
const KICK_HIT_RISE_DB: f32 = 5.0;
const KICK_HIT_WINDOW_DB: f32 = 18.0;
const KICK_HIT_QUIET_SECONDS: f64 = 1.5;
const UPPER_KICK_SUB_WINDOW_DB: f32 = 10.0;
const UPPER_KICK_HIGH_FLUX: f32 = 2.0;
const KICK_CLICK_RATIO: f32 = 3.0;
const KICK_CLICK_FLUX: f32 = 0.02;
const KICK_CLICK_MID_AIR: (f32, f32) = (0.4, 4.0);
const DROP_STATS_SIZE: usize = 32;
const FAR_I64: i64 = i64::MIN / 2;

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct AnalyzerConfiguration {
    pub sample_rate: f64,
    pub hop_size: usize,
    pub beat: BeatTrackerConfiguration,
    pub agc_target_rms: f32,
    pub agc_max_gain_db: f32,
    pub silence_threshold_dbfs: f32,
}

impl AnalyzerConfiguration {
    pub fn default_hop_size(sample_rate: f64) -> usize {
        if sample_rate > 100_000.0 {
            1024
        } else if sample_rate > 50_000.0 {
            512
        } else {
            256
        }
    }

    pub fn new(sample_rate: f64) -> Self {
        Self {
            sample_rate,
            hop_size: Self::default_hop_size(sample_rate),
            beat: BeatTrackerConfiguration::default(),
            agc_target_rms: 0.25,
            agc_max_gain_db: 50.0,
            silence_threshold_dbfs: -65.0,
        }
    }
}

/// Verdict of one kick check (Swift `KickCheckReport`, subset).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct KickCheckReport {
    pub kick_count: u32,
    pub level_db: f32,
    pub pitch_drop_db: f32,
    pub click_ratio: f32,
    pub click_flux: f32,
    pub air_flux: f32,
    pub mid_norm: f32,
    pub hat_near: bool,
    pub snare_near: bool,
    pub evidence: bool,
    pub not_gated_note: bool,
    pub rejected_as_note: bool,
    pub kick_shaped: bool,
    pub has_click: bool,
    pub sequence: u32,
}

/// Per-hop output (Swift `AudioFeatures`, with sample positions instead of host times).
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Features {
    /// Sample index just after the hop.
    pub hop_end: i64,
    pub sub: f32,
    pub low: f32,
    pub mid: f32,
    pub high: f32,
    pub air: f32,
    pub rms: f32,
    pub peak: f32,
    pub input_level_dbfs: f32,
    pub agc_gain: f32,
    pub silent: bool,
    pub kick: f32,
    pub snare: f32,
    pub hat: f32,
    pub kick_count: u32,
    pub snare_count: u32,
    pub hat_count: u32,
    /// Sample index of the last kick onset (0 before any).
    pub last_kick_sample: i64,
    pub kick_hit_count: u32,
    pub last_kick_hit_sample: i64,
    pub kick_pulse: f32,
    pub acid: f32,
    pub acid_sweep_rate: f32,
    pub audio_bpm: f64,
    /// Sample position of the most recent estimated beat (None before the first estimate).
    pub audio_beat_sample: Option<f64>,
    pub audio_tempo_confidence: f32,
    pub audio_beat_locked: bool,
    pub audio_coasting: bool,
    pub audio_grid_epoch: u32,
    pub audio_grid_kick_confirmed: bool,
    pub audio_grid_kick_shaped_since_seed: bool,
    pub kick_drop_median_db: f32,
    pub kick_drop_p10_db: f32,
    pub kick_drop_shaped_share: f32,
    pub kick_drop_samples: u8,
    pub last_kick_check: KickCheckReport,
}

#[derive(Clone, Copy)]
struct Pending {
    onset: i64,
    level: f32,
    reference: f32,
    active: bool,
}

#[derive(Clone, Copy)]
struct KickCheck {
    onset: i64,
    peak: f32,
    active: bool,
    count: u32,
}

pub struct AudioAnalyzer {
    pub configuration: AnalyzerConfiguration,
    pub sample_rate: f64,
    pub hop: usize,
    pub features: Features,
    pub hop_count: u64,
    pub beat_tracker: BeatTracker,
    pub acid_prominence_db: f32,
    pub acid_peak_hz: f32,
    pub last_kick_pitch_drop_db: f32,
    pub last_kick_rejected_as_note: bool,
    pub last_snare_sample: i64,
    pub last_hat_sample: i64,

    long_n: usize,
    short_n: usize,
    dt: f64,
    history: Vec<f32>,
    hop_buf: Vec<f32>,
    hop_fill: usize,
    long_fft: SpectrumAnalyzer,
    short_fft: SpectrumAnalyzer,
    prev_log_mag: Vec<f32>,
    log_mag: Vec<f32>,
    acid_env: Vec<f32>,
    samples_in: i64,

    slow_ms: f32,
    gain_db: f32,
    signal_seconds: f64,
    silent_seconds: f64,
    meter_db: f32,
    rms_sm: f32,
    peak_sm: f32,
    band_sm: [f32; 5],
    band_lo: [usize; 5],
    band_hi: [usize; 5],
    band_oct: [f32; 5],

    /// Grid epoch of the analyser this one replaced + 1 (Swift `epochBase`): epochs never go backwards across a
    /// rebuild (sample-rate change).
    epoch_base: u32,
    kick_det: BandOnsetDetector,
    kick_hi_det: BandOnsetDetector,
    full_band_kicks: [i64; 3],
    last_kick_hit: i64,
    strict_kicks: [i64; 2],
    kick_pulse_decay: f32,
    sub_avg_db: f32,
    snare_det: BandOnsetDetector,
    hat_det: BandOnsetDetector,
    mid_range: (usize, usize),
    high_range: (usize, usize),
    air_range: (usize, usize),
    high_mean: f32,
    hat_cands: [i64; 4],
    snare_cands: [i64; 4],
    click_warmup: f64,
    mid_mean: f32,
    broad_mean: f32,
    kick_spill_snare: f32,
    kick_spill_hat: f32,
    pending_snare: Pending,
    pending_hat: Pending,
    last_snare_candidate: i64,
    coincide: i64,
    snare_bw_db: f32,
    hat_bw_db: f32,

    kick_check: KickCheck,
    kick_pow: [f32; 3],
    kick_body_db: f32,
    kick_ring_size: usize,
    kick_attack_hops: usize,
    cont_scale: f32,
    ring_low: Vec<f32>,
    ring_end: Vec<i64>,
    ring_sub: Vec<f32>,
    ring_high: Vec<f32>,
    ring_high_abs: Vec<f32>,
    ring_air_abs: Vec<f32>,
    ring_mid_norm: Vec<f32>,
    sub_filter: BiquadFilter,
    sub_buf: Vec<f32>,
    drop_ring: [f32; DROP_STATS_SIZE],
    drop_sorted: [f32; DROP_STATS_SIZE],
    drop_count: usize,
    drop_pos: usize,
    ring_pos: usize,

    acid_lo_bin: usize,
    acid_hi_bin: usize,
    acid_env_lo: usize,
    acid_env_hi: usize,
    acid_w: usize,
    acid_sm: f32,
    acid_pos_sm: f32,
    acid_pos_prev: f32,
    acid_pos_valid: bool,
    acid_rate_sm: f32,
}

#[inline]
fn sanitize(x: f32) -> f32 {
    if x.is_finite() { x.clamp(-4.0, 4.0) } else { 0.0 }
}

impl AudioAnalyzer {
    pub fn new(configuration: AnalyzerConfiguration) -> Self {
        let sr_in = configuration.sample_rate;
        let sr = if sr_in.is_finite() { sr_in.clamp(8_000.0, 768_000.0) } else { 48_000.0 };
        let hop = configuration.hop_size.clamp(32, 1024);
        let sr_scale = if sr > 100_000.0 { 4 } else if sr > 50_000.0 { 2 } else { 1 };
        let long_n = 2048 * sr_scale;
        let short_n = 512 * sr_scale;
        let dt = hop as f64 / sr;

        let long_bin_hz = sr / long_n as f64;
        let lo = |hz: f64| 1.max((hz / long_bin_hz).ceil() as usize);
        let hi = |hz: f64| (long_n / 2).min((hz / long_bin_hz).ceil() as usize);
        let short_bin_hz = sr / short_n as f64;
        let rs = |hz: f64| (hz / short_bin_hz).round() as usize;

        let kp = Params {
            rise_db: 6.0,
            above_recent_db: 2.0,
            ref_window_db: 6.0,
            refractory_seconds: 0.060,
            ref_decay_db_per_second: 1.5,
            bias_seconds: 0.0024,
            ..Params::default()
        };
        let khp = Params { bias_seconds: 0.0045, ref_window_db: 10.0, ..kp };
        let sp = Params {
            rise_db: 6.0,
            above_recent_db: 2.0,
            ref_window_db: 12.0,
            refractory_seconds: 0.050,
            min_level_db: -60.0,
            bias_seconds: 0.0005,
            ..Params::default()
        };
        let hp = Params {
            rise_db: 6.0,
            above_recent_db: 2.0,
            ref_window_db: 15.0,
            refractory_seconds: 0.030,
            min_level_db: -65.0,
            bias_seconds: 0.0003,
            ..Params::default()
        };
        let hat_cut = 7000.0f64.min(sr * 0.4);

        let acid_env_lo = 1.max((100.0 / long_bin_hz).round() as usize);
        let acid_env_hi = (long_n / 2 - 2).min((5000.0 / long_bin_hz).round() as usize);
        let n = 24.max((0.11 * sr / hop as f64).ceil() as usize + 2);
        Self {
            configuration,
            sample_rate: sr,
            hop,
            features: Features { silent: true, agc_gain: 1.0, input_level_dbfs: -120.0, ..Features::default() },
            hop_count: 0,
            beat_tracker: BeatTracker::new(sr / hop as f64, configuration.beat),
            acid_prominence_db: 0.0,
            acid_peak_hz: 0.0,
            last_kick_pitch_drop_db: 0.0,
            last_kick_rejected_as_note: false,
            last_snare_sample: 0,
            last_hat_sample: 0,
            long_n,
            short_n,
            dt,
            history: vec![0.0; long_n],
            hop_buf: vec![0.0; hop],
            hop_fill: 0,
            long_fft: SpectrumAnalyzer::new(long_n),
            short_fft: SpectrumAnalyzer::new(short_n),
            prev_log_mag: vec![0.0; short_n / 2],
            log_mag: vec![0.0; short_n / 2],
            acid_env: vec![0.0; long_n / 2],
            samples_in: 0,
            slow_ms: 0.0,
            gain_db: 0.0,
            signal_seconds: 0.0,
            silent_seconds: 10.0,
            meter_db: -120.0,
            rms_sm: 0.0,
            peak_sm: 0.0,
            band_sm: [0.0; 5],
            band_lo: [lo(20.0), lo(60.0), lo(250.0), lo(2000.0), lo(8000.0)],
            band_hi: [hi(60.0), hi(250.0), hi(2000.0), hi(8000.0), hi(16000.0)],
            band_oct: [3.0f64.log2() as f32, (250.0f64 / 60.0).log2() as f32, 3.0, 2.0, 1.0],
            epoch_base: 0,
            kick_det: BandOnsetDetector::new(BiquadFilter::butterworth_lowpass4(180.0, sr), hop, sr, kp),
            kick_hi_det: BandOnsetDetector::new(BiquadFilter::butterworth_bandpass(60.0, 180.0, sr), hop, sr, khp),
            full_band_kicks: [0; 3],
            last_kick_hit: -1_000_000_000,
            strict_kicks: [-1_000_000_000; 2],
            kick_pulse_decay: (-((hop as f64 / sr) as f32) / 0.09).exp(),
            sub_avg_db: -120.0,
            snare_det: BandOnsetDetector::new(BiquadFilter::butterworth_bandpass(1500.0, 6000.0, sr), hop, sr, sp),
            hat_det: BandOnsetDetector::new(BiquadFilter::butterworth_highpass4(hat_cut, sr), hop, sr, hp),
            mid_range: (1.max(rs(150.0)), (short_n / 2).min(rs(2000.0))),
            high_range: ((short_n / 2 - 1).min(rs(1500.0)), (short_n / 2).min(rs(6000.0))),
            air_range: ((short_n / 2 - 1).min(rs(7000.0)), short_n / 2),
            high_mean: 0.0,
            hat_cands: [FAR_I64; 4],
            snare_cands: [FAR_I64; 4],
            click_warmup: 0.0,
            mid_mean: 0.0,
            broad_mean: 0.0,
            kick_spill_snare: -120.0,
            kick_spill_hat: -120.0,
            pending_snare: Pending { onset: 0, level: 0.0, reference: 0.0, active: false },
            pending_hat: Pending { onset: 0, level: 0.0, reference: 0.0, active: false },
            last_snare_candidate: -1_000_000,
            coincide: (0.015 * sr) as i64,
            snare_bw_db: (10.0 * 4500.0f64.log10()) as f32,
            hat_bw_db: (10.0 * 1000.0f64.max(sr / 2.0 - hat_cut).log10()) as f32,
            kick_check: KickCheck { onset: 0, peak: -120.0, active: false, count: 0 },
            kick_pow: [0.0; 3],
            kick_body_db: -120.0,
            kick_ring_size: n,
            kick_attack_hops: 3.max((0.0174 * sr / hop as f64).round() as usize),
            cont_scale: 1.0f64.min(172.27 / (sr / hop as f64)) as f32,
            ring_low: vec![0.0; n],
            ring_end: vec![FAR_I64; n],
            ring_sub: vec![0.0; n],
            ring_high: vec![0.0; n],
            ring_high_abs: vec![0.0; n],
            ring_air_abs: vec![0.0; n],
            ring_mid_norm: vec![0.0; n],
            sub_filter: BiquadFilter::butterworth_lowpass4(90.0, sr),
            sub_buf: vec![0.0; hop],
            drop_ring: [0.0; DROP_STATS_SIZE],
            drop_sorted: [0.0; DROP_STATS_SIZE],
            drop_count: 0,
            drop_pos: 0,
            ring_pos: 0,
            acid_lo_bin: (acid_env_lo + 1).max((200.0 / long_bin_hz).ceil() as usize),
            acid_hi_bin: (acid_env_hi - 1).min((4000.0 / long_bin_hz).round() as usize),
            acid_env_lo,
            acid_env_hi,
            acid_w: 2.max((90.0 / long_bin_hz).round() as usize),
            acid_sm: 0.0,
            acid_pos_sm: 0.0,
            acid_pos_prev: 0.0,
            acid_pos_valid: false,
            acid_rate_sm: 0.0,
        }
    }

    /// The analyser's sample axis: index of the next sample `process` will receive.
    pub fn samples_in(&self) -> i64 {
        self.samples_in
    }

    /// Feeds mono samples; calls `on_hop` once per completed hop with the new features.
    pub fn process(&mut self, samples: &[f32], mut on_hop: impl FnMut(&Self)) {
        let mut i = 0;
        while i < samples.len() {
            let n = (self.hop - self.hop_fill).min(samples.len() - i);
            for j in 0..n {
                self.hop_buf[self.hop_fill + j] = sanitize(samples[i + j]);
            }
            self.hop_fill += n;
            i += n;
            self.samples_in += n as i64;
            if self.hop_fill == self.hop {
                self.hop_fill = 0;
                self.analyze_hop();
                on_hop(self);
            }
        }
    }

    /// After a gap in the audio: resets the beat tracker and all short-memory state (AGC and counters kept).
    pub fn reset_for_discontinuity(&mut self) {
        self.beat_tracker.reset();
        self.reset_short_state();
        let f = &mut self.features;
        f.audio_bpm = 0.0;
        f.audio_tempo_confidence = 0.0;
        f.audio_beat_sample = None;
        f.audio_beat_locked = false;
        f.audio_coasting = false;
        f.audio_grid_epoch = self.epoch_base.wrapping_add(self.beat_tracker.seed_count as u32);
        f.audio_grid_kick_confirmed = false;
        f.audio_grid_kick_shaped_since_seed = false;
    }

    /// A new analyser replacing `previous` (sample-rate change; Swift `carryOver`): the monotonic counters
    /// continue, and the grid epoch moves on by one (the rebuild counts as a re-seed). Sample positions are not
    /// carried: the new analyser has its own sample axis.
    pub fn carry_over(&mut self, previous: &Features) {
        let f = &mut self.features;
        f.kick_count = previous.kick_count;
        f.snare_count = previous.snare_count;
        f.hat_count = previous.hat_count;
        f.kick_hit_count = previous.kick_hit_count;
        self.epoch_base = previous.audio_grid_epoch.wrapping_add(1);
        f.audio_grid_epoch = self.epoch_base;
    }

    /// The caller dropped `count` samples: advances both axes by the gap, resets short state, keeps the tempo.
    pub fn skip(&mut self, count: usize) {
        if count == 0 {
            return;
        }
        let total = self.hop_fill + count;
        self.samples_in += count as i64;
        self.reset_short_state();
        self.hop_fill = total % self.hop;
        self.beat_tracker.advance_empty((total / self.hop) as i64);
    }

    fn reset_short_state(&mut self) {
        self.kick_det.reset();
        self.kick_hi_det.reset();
        self.snare_det.reset();
        self.hat_det.reset();
        self.kick_det.last_onset = self.samples_in - 1_000_000;
        self.snare_det.last_onset = self.kick_det.last_onset;
        self.hat_det.last_onset = self.kick_det.last_onset;
        self.full_band_kicks = [self.samples_in; 3];
        self.sub_avg_db = -120.0;
        self.last_kick_hit = self.kick_det.last_onset;
        self.strict_kicks = [-1_000_000_000; 2];
        self.pending_snare.active = false;
        self.pending_hat.active = false;
        self.kick_check.active = false;
        self.kick_pow = [0.0; 3];
        self.kick_body_db = -120.0;
        self.ring_end.fill(FAR_I64);
        self.ring_low.fill(0.0);
        self.ring_sub.fill(0.0);
        self.ring_high.fill(0.0);
        self.ring_high_abs.fill(0.0);
        self.ring_air_abs.fill(0.0);
        self.ring_mid_norm.fill(0.0);
        self.click_warmup = 0.0;
        self.hat_cands = [FAR_I64; 4];
        self.snare_cands = [FAR_I64; 4];
        self.sub_filter.reset();
        self.history.fill(0.0);
        self.prev_log_mag.fill(0.0);
        self.hop_buf.fill(0.0);
        self.mid_mean = 0.0;
        self.broad_mean = 0.0;
        self.high_mean = 0.0;
        self.meter_db = -120.0;
        self.acid_pos_valid = false;
        self.acid_rate_sm = 0.0;
    }

    #[inline]
    fn ring_back(&self, k: usize) -> usize {
        (self.ring_pos + self.kick_ring_size - k) % self.kick_ring_size
    }

    fn analyze_hop(&mut self) {
        self.hop_count += 1;
        let hop_end = self.samples_in;
        let hop = self.hop;
        let dt = self.dt;
        let sr = self.sample_rate;
        let cfg = self.configuration;

        self.history.copy_within(hop.., 0);
        let ln = self.long_n;
        self.history[ln - hop..].copy_from_slice(&self.hop_buf);

        // ---- Level + AGC ----
        let hop_ms = mean_square(&self.hop_buf);
        let hop_peak = max_mag(&self.hop_buf);
        let hop_db = db(hop_ms);
        self.meter_db = hop_db.max(self.meter_db - (20.0 * dt) as f32);
        if !self.meter_db.is_finite() {
            self.meter_db = -120.0;
        }
        let loud = hop_db > cfg.silence_threshold_dbfs;
        if loud {
            self.silent_seconds = 0.0;
        } else {
            self.silent_seconds += dt;
        }
        let silent = self.silent_seconds >= 0.25;
        if loud {
            let acquiring = self.signal_seconds < 1.0;
            self.signal_seconds += dt;
            if self.slow_ms <= 0.0 {
                self.slow_ms = hop_ms;
            }
            self.slow_ms += one_pole(if acquiring { 0.3 } else { 3.0 }, dt) * (hop_ms - self.slow_ms);
            if !self.slow_ms.is_finite() || self.slow_ms < 0.0 {
                self.slow_ms = if hop_ms.is_finite() { hop_ms } else { 0.0 };
            }
            let desired_db = cfg.agc_max_gain_db.min((-6.0f32).max(20.0 * cfg.agc_target_rms.log10() - db(self.slow_ms)));
            let up = ((if acquiring { 60.0 } else { 6.0 }) * dt) as f32;
            let down = (20.0 * dt) as f32;
            if self.gain_db < desired_db {
                self.gain_db = desired_db.min(self.gain_db + up);
            } else {
                self.gain_db = desired_db.max(self.gain_db - down);
            }
            if hop_peak > 0.0 && hop_peak * 10f32.powf(self.gain_db / 20.0) > 1.0 {
                self.gain_db = -20.0 * hop_peak.log10();
            }
            self.gain_db = if self.gain_db.is_finite() { cfg.agc_max_gain_db.min((-20.0f32).max(self.gain_db)) } else { 0.0 };
        } else if silent {
            self.signal_seconds = 0.0;
        }
        let g = 10f32.powf(self.gain_db / 20.0);
        let g2 = g * g;

        // ---- Short FFT: mid + broadband log flux ----
        let sn = self.short_n;
        self.short_fft.analyze(&self.history[ln - sn..]);
        let s_bins = sn / 2;
        let gamma = 100.0 * g;
        for (o, m) in self.log_mag.iter_mut().zip(&self.short_fft.magnitude) {
            *o = (m * gamma + 1.0).log10();
        }
        let (mut mid_f, mut broad_f, mut high_f, mut air_f) = (0.0f32, 0.0f32, 0.0f32, 0.0f32);
        let (mr, hr, ar) = (self.mid_range, self.high_range, self.air_range);
        for k in 1..s_bins {
            let d = self.log_mag[k] - self.prev_log_mag[k];
            if d > 0.0 {
                broad_f += d;
                if k >= mr.0 && k < mr.1 {
                    mid_f += d;
                }
                if k >= hr.0 && k < hr.1 {
                    high_f += d;
                }
                if k >= ar.0 && k < ar.1 {
                    air_f += d;
                }
            }
        }
        mid_f /= mr.1.saturating_sub(mr.0) as f32;
        broad_f /= (s_bins - 1) as f32;
        high_f /= 1.max(hr.1.saturating_sub(hr.0)) as f32;
        air_f /= 1.max(ar.1.saturating_sub(ar.0)) as f32;
        self.prev_log_mag.copy_from_slice(&self.log_mag);
        if !silent {
            let a = one_pole(1.5, dt);
            self.mid_mean += a * (mid_f - self.mid_mean);
            self.broad_mean += a * (broad_f - self.broad_mean);
            self.high_mean += a * (high_f - self.high_mean);
            self.click_warmup += dt;
            if !self.high_mean.is_finite() {
                self.high_mean = 0.0;
            }
            if !self.mid_mean.is_finite() {
                self.mid_mean = 0.0;
            }
            if !self.broad_mean.is_finite() {
                self.broad_mean = 0.0;
            }
        }
        let mid_norm = mid_f / (self.mid_mean + 1e-4);
        let high_norm = high_f / (self.high_mean + 1e-4);

        // ---- Kick ----
        self.kick_det.step(&self.hop_buf, g2);
        self.kick_hi_det.step(&self.hop_buf, g2);
        let rl = self.kick_det.raw_level;
        self.kick_pow = [self.kick_pow[1], self.kick_pow[2], if rl > -119.0 { 10f32.powf(rl / 10.0) } else { 0.0 }];
        self.kick_body_db = db((self.kick_pow[0] + self.kick_pow[1] + self.kick_pow[2]) / 3.0);
        let rp = self.ring_pos;
        self.ring_low[rp] = self.kick_pow[2];
        self.sub_filter.process(&self.hop_buf, &mut self.sub_buf);
        let sub_ms = mean_square(&self.sub_buf);
        self.ring_sub[rp] = if sub_ms.is_finite() { sub_ms } else { 0.0 };
        if sub_ms.is_finite() {
            let sd = db(sub_ms);
            self.sub_avg_db = if self.sub_avg_db < -119.0 { sd } else { self.sub_avg_db + one_pole(0.75, dt) * (sd - self.sub_avg_db) };
        }
        self.ring_high[rp] = if high_norm.is_finite() { high_norm } else { 0.0 };
        self.ring_high_abs[rp] = if high_f.is_finite() { high_f } else { 0.0 };
        self.ring_air_abs[rp] = if air_f.is_finite() { air_f } else { 0.0 };
        self.ring_mid_norm[rp] = if mid_norm.is_finite() { mid_norm } else { 0.0 };
        self.ring_end[rp] = hop_end;
        self.ring_pos = (rp + 1) % self.kick_ring_size;
        let kr = self.kick_det.raw_level;
        self.kick_det.update_ref(kr, dt);
        let khr = self.kick_hi_det.raw_level;
        self.kick_hi_det.update_ref(khr, dt);
        self.features.kick_pulse *= self.kick_pulse_decay;
        if !silent {
            let kd = &self.kick_det;
            let strong = kd.is_candidate(None);
            let distorted = !strong
                && kd.rise >= 3.0
                && kd.above_recent >= 2.0
                && kd.raw_level >= kd.reference - 4.0
                && kd.level > kd.params.min_level_db
                && mid_norm >= 2.0;
            let full_band_blind = (hop_end - self.full_band_kicks[1]) as f64 > UPPER_KICK_AFTER_SECONDS * sr;
            let masking = self.sub_avg_db >= kd.reference - UPPER_KICK_SUB_WINDOW_DB;
            let upper = !strong && !distorted && full_band_blind && masking && self.upper_kick_candidate();
            if strong || distorted || upper {
                let onset =
                    if upper { self.kick_hi_det.estimate_onset(hop_end) } else { self.kick_det.estimate_onset(hop_end) };
                if self.kick_det.outside_refractory(onset) {
                    self.kick_det.last_onset = onset;
                    self.count_kick_hit(onset);
                    self.last_kick_hit = self.last_kick_hit.max(onset);
                    self.strict_kicks = [self.strict_kicks[1], onset];
                    if !upper {
                        self.full_band_kicks = [self.full_band_kicks[1], self.full_band_kicks[2], onset];
                    }
                    self.features.kick_count = self.features.kick_count.wrapping_add(1);
                    self.features.last_kick_sample = onset;
                    let sd = if upper { &self.kick_hi_det } else { &self.kick_det };
                    let s = 0.2f32.max(1.0f32.min((sd.raw_level - (sd.reference - 18.0)) / 18.0));
                    self.features.kick = self.features.kick.max(s);
                    let body = self.kick_body_db;
                    self.beat_tracker.add_impulse(onset as f64 / hop as f64, 1.0, BeatOnsetKind::Kick);
                    if self.kick_check.active {
                        self.finish_kick_check(onset);
                    }
                    self.kick_check = KickCheck { onset, peak: body, active: true, count: self.features.kick_count };
                }
            }
        }

        // Looser kick-like hits for visuals (`kick_hit_count`), only while the strict detector is quiet.
        let strict_quiet = (hop_end - self.strict_kicks[0]) as f64 > KICK_HIT_QUIET_SECONDS * sr;
        let kd = &self.kick_det;
        if !silent
            && strict_quiet
            && self.click_warmup >= 1.5
            && (hop_end - self.last_kick_hit) as f64 > KICK_HIT_GAP_SECONDS * sr
            && kd.rise >= KICK_HIT_RISE_DB
            && kd.above_recent >= 1.5
            && kd.raw_level >= kd.reference - KICK_HIT_WINDOW_DB
            && kd.level > kd.params.min_level_db
        {
            let hi = (1..=3).map(|k| self.ring_high[self.ring_back(k)]).fold(0.0f32, f32::max);
            if hi >= UPPER_KICK_HIGH_FLUX {
                self.count_kick_hit(hop_end);
            }
        }
        self.update_kick_check(hop_end);

        // ---- Snare / hat ----
        self.snare_det.step(&self.hop_buf, g2);
        self.hat_det.step(&self.hop_buf, g2);
        if !silent {
            let snare_density = self.snare_det.level - self.snare_bw_db;
            let hat_density = self.hat_det.level - self.hat_bw_db;
            if self.snare_det.is_candidate(None) {
                let so = self.snare_det.estimate_onset(hop_end);
                if so != self.snare_cands[3] {
                    self.snare_cands = [self.snare_cands[1], self.snare_cands[2], self.snare_cands[3], so];
                }
            }
            if self.snare_det.is_candidate(None) && snare_density >= hat_density - 8.0 && hat_density >= snare_density - 20.0 {
                let onset = self.snare_det.estimate_onset(hop_end);
                if self.snare_det.outside_refractory(onset)
                    && (!self.pending_snare.active || onset - self.pending_snare.onset > self.coincide)
                {
                    self.last_snare_candidate = onset;
                    if !self.pending_snare.active {
                        self.pending_snare =
                            Pending { onset, level: self.snare_det.raw_level, reference: self.snare_det.reference, active: true };
                    }
                }
            }
            if self.hat_det.is_candidate(None) {
                let onset = self.hat_det.estimate_onset(hop_end);
                self.hat_cands = [self.hat_cands[1], self.hat_cands[2], self.hat_cands[3], onset];
                if self.hat_det.outside_refractory(onset) && !self.pending_hat.active {
                    self.pending_hat = Pending { onset, level: self.hat_det.raw_level, reference: self.hat_det.reference, active: true };
                }
            }
        }
        let ref_hop_start = hop_end - (3 * hop) as i64;
        let near_kick = (ref_hop_start + (hop / 2) as i64 - self.kick_det.last_onset).abs() < hop as i64 + self.coincide;
        if !near_kick {
            let (s2, h2) = (self.snare_det.raw_level_ago(2), self.hat_det.raw_level_ago(2));
            self.snare_det.update_ref(s2, dt);
            self.hat_det.update_ref(h2, dt);
        } else {
            self.snare_det.update_ref(-120.0, dt);
            self.hat_det.update_ref(-120.0, dt);
        }
        self.finalize_percussion(hop_end);

        // ---- Long FFT: bands + acid ----
        self.long_fft.analyze(&self.history);
        let b_a = one_pole(0.010, dt);
        let b_r = one_pole(0.150, dt);
        for i in 0..5 {
            let (lo, hi) = (self.band_lo[i], self.band_hi[i]);
            let e: f32 = if hi > lo { self.long_fft.power[lo..hi].iter().sum() } else { 0.0 };
            let v = clamp01((db(e * g2 / self.band_oct[i]) + 50.0) / 36.0);
            let s = &mut self.band_sm[i];
            *s += (if v > *s { b_a } else { b_r }) * (v - *s);
        }
        self.update_acid(silent);

        // ---- Tempo ODF ----
        let cont = self.cont_scale * 0.1 * 3.0f32.min(0.0f32.max(broad_f / (self.broad_mean + 1e-4) - 1.0));
        self.beat_tracker.advance(if silent { 0.0 } else { cont }, self.silent_seconds >= 2.0);

        // ---- Envelopes + publish ----
        let f = &mut self.features;
        f.kick *= (-dt / 0.090).exp() as f32;
        f.snare *= (-dt / 0.120).exp() as f32;
        f.hat *= (-dt / 0.050).exp() as f32;
        if silent {
            f.kick = 0.0;
            f.snare = 0.0;
            f.hat = 0.0;
        }
        let rms_n = clamp01(hop_ms.sqrt() * g / (2.0 * cfg.agc_target_rms));
        self.rms_sm += (if rms_n > self.rms_sm { one_pole(0.010, dt) } else { one_pole(0.100, dt) }) * (rms_n - self.rms_sm);
        self.peak_sm = clamp01(hop_peak * g).max(self.peak_sm * (-dt / 0.150).exp() as f32);

        let t = &self.beat_tracker;
        f.hop_end = hop_end;
        [f.sub, f.low, f.mid, f.high, f.air] = self.band_sm;
        f.rms = if silent { 0.0 } else { self.rms_sm };
        f.peak = if silent { 0.0 } else { self.peak_sm };
        f.input_level_dbfs = (-120.0f32).max(self.meter_db);
        f.agc_gain = g;
        f.silent = silent;
        f.acid = self.acid_sm;
        f.acid_sweep_rate = (-1.0f32).max(1.0f32.min(self.acid_rate_sm / 2.0)) * 1.0f32.min(self.acid_sm * 2.0);
        f.audio_bpm = t.bpm;
        f.audio_tempo_confidence = t.confidence;
        f.audio_beat_locked = t.is_locked();
        f.audio_coasting = t.coasting;
        f.audio_grid_epoch = self.epoch_base.wrapping_add(t.seed_count as u32);
        f.audio_grid_kick_confirmed = t.kick_confirmed();
        f.audio_grid_kick_shaped_since_seed = t.kick_shaped_since_seed();
        if let Some(bf) = t.last_beat_frame
            && t.bpm > 0.0
            && bf.is_finite()
        {
            f.audio_beat_sample = Some(bf * hop as f64);
        }
        Self::sanitize_features(f);
    }

    fn sanitize_features(f: &mut Features) {
        fn fin(x: &mut f32, d: f32) {
            if !x.is_finite() {
                *x = d;
            }
        }
        for x in [&mut f.sub, &mut f.low, &mut f.mid, &mut f.high, &mut f.air, &mut f.rms, &mut f.peak] {
            fin(x, 0.0);
        }
        fin(&mut f.input_level_dbfs, -120.0);
        fin(&mut f.agc_gain, 1.0);
        for x in [&mut f.kick, &mut f.snare, &mut f.hat, &mut f.acid, &mut f.acid_sweep_rate, &mut f.audio_tempo_confidence] {
            fin(x, 0.0);
        }
        for x in [&mut f.kick_drop_median_db, &mut f.kick_drop_p10_db, &mut f.kick_drop_shaped_share] {
            fin(x, 0.0);
        }
        if !f.audio_bpm.is_finite() {
            f.audio_bpm = 0.0;
        }
    }

    fn count_kick_hit(&mut self, onset: i64) -> bool {
        if (onset - self.last_kick_hit) as f64 <= KICK_HIT_GAP_SECONDS * self.sample_rate {
            return false;
        }
        self.last_kick_hit = onset;
        self.features.kick_hit_count = self.features.kick_hit_count.wrapping_add(1);
        self.features.last_kick_hit_sample = onset;
        self.features.kick_pulse = 1.0;
        true
    }

    fn update_kick_check(&mut self, hop_end: i64) {
        if !self.kick_check.active {
            return;
        }
        self.kick_check.peak = self.kick_check.peak.max(self.kick_body_db);
        if (hop_end - self.kick_check.onset) as f64 / self.sample_rate >= 0.095 {
            self.finish_kick_check(i64::MAX);
        }
    }

    fn upper_kick_candidate(&self) -> bool {
        let d = &self.kick_hi_det;
        let lo = (2..=8).fold(d.level_ago(1), |m, n| m.min(d.level_ago(n)));
        let rise8 = d.level - lo;
        if !(rise8 >= d.params.rise_db
            && d.above_recent >= d.params.above_recent_db
            && d.raw_level >= d.reference - d.params.ref_window_db
            && d.level > d.params.min_level_db)
        {
            return false;
        }
        let hi = (1..=3).map(|k| self.ring_high[self.ring_back(k)]).fold(0.0f32, f32::max);
        hi >= UPPER_KICK_HIGH_FLUX
    }

    fn finish_kick_check(&mut self, cutoff: i64) {
        self.kick_check.active = false;
        let sr = self.sample_rate;
        let hop = self.hop as i64;
        let o = self.kick_check.onset;
        let end = (o + (0.095 * sr) as i64).min(if cutoff == i64::MAX { i64::MAX } else { cutoff - hop });
        let (mut prev, mut peak, mut min_after, mut dipped, mut recovered, mut k) = (-1.0f32, -200.0f32, 200.0f32, false, false, 0usize);
        let (mut early_sub, mut early_low, mut late_sub, mut late_low) = (0.0f32, 0.0f32, 0.0f32, 0.0f32);
        let (mut n_early, mut n_late, mut pre_sub, mut pre_low) = (0.0f32, 0.0f32, 0.0f32, 0.0f32);
        let late_from = o + (0.040 * sr) as i64;
        let (click_from, click_to) = (o - hop, o + 2 * hop);
        let (mut click, mut click_abs, mut air_abs, mut mid_n) = (0.0f32, 0.0f32, 0.0f32, 0.0f32);
        for j in 0..self.kick_ring_size {
            let i = (self.ring_pos + j) % self.kick_ring_size;
            let e = self.ring_end[i];
            if e > click_from && e <= click_to && e <= cutoff {
                click = click.max(self.ring_high[i]);
                click_abs = click_abs.max(self.ring_high_abs[i]);
                air_abs = air_abs.max(self.ring_air_abs[i]);
                mid_n = mid_n.max(self.ring_mid_norm[i]);
            }
            if !(e > o && e <= end.saturating_add(hop)) {
                prev = self.ring_low[i];
                if e <= o {
                    pre_sub = self.ring_sub[i];
                    pre_low = self.ring_low[i];
                }
                continue;
            }
            let m = db(if prev >= 0.0 { 0.5 * (prev + self.ring_low[i]) } else { self.ring_low[i] });
            prev = self.ring_low[i];
            k += 1;
            if k >= 2 && k <= self.kick_attack_hops {
                early_sub += self.ring_sub[i];
                early_low += self.ring_low[i];
                n_early += 1.0;
            }
            if e >= late_from {
                late_sub += self.ring_sub[i];
                late_low += self.ring_low[i];
                n_late += 1.0;
            }
            if k <= self.kick_attack_hops {
                peak = peak.max(m);
                continue;
            }
            if m <= peak - 6.0 {
                dipped = true;
            }
            if dipped {
                min_after = min_after.min(m);
            }
            if dipped && m >= peak - 6.0 && m >= min_after + 6.0 {
                recovered = true;
            }
        }
        self.last_kick_rejected_as_note = recovered;
        let add_el = early_low - n_early * pre_low;
        let add_ll = late_low - n_late * pre_low;
        let evidence = n_early > 0.0
            && n_late > 0.0
            && add_el >= (n_early * pre_low).max(0.3 * early_low)
            && add_ll >= (0.5 * n_late * pre_low).max(0.15 * late_low)
            && add_el > 0.0
            && add_ll > 0.0;
        let mut drop = 0.0f32;
        if evidence {
            let e_s = 0.0f32.max(early_sub - n_early * pre_sub);
            let l_s = 0.0f32.max(late_sub - n_late * pre_sub);
            let early = (-30.0f32).max(0.0f32.min(db(e_s / add_el)));
            let late = (-30.0f32).max(0.0f32.min(db(l_s / add_ll)));
            drop = late - early;
        }
        if !drop.is_finite() {
            drop = 0.0;
        }
        self.last_kick_pitch_drop_db = drop;
        let confirmed = k >= 4 && !recovered;
        let shaped = confirmed && evidence && drop >= SHAPED_DROP_DB;
        let c = self.coincide;
        let near = |cands: &[i64; 4]| cands.iter().any(|&x| (x - o).abs() <= c);
        let hat_near = near(&self.hat_cands);
        let snare_near = near(&self.snare_cands);
        let mid_air = click_abs / 1e-4f32.max(air_abs);
        let has_click = self.click_warmup >= 1.5
            && click >= KICK_CLICK_RATIO
            && click_abs >= KICK_CLICK_FLUX
            && mid_air >= KICK_CLICK_MID_AIR.0
            && mid_air <= KICK_CLICK_MID_AIR.1;
        let rep = KickCheckReport {
            kick_count: self.kick_check.count,
            level_db: if self.kick_check.peak.is_finite() { self.kick_check.peak } else { -120.0 },
            pitch_drop_db: drop,
            click_ratio: if click.is_finite() { click } else { 0.0 },
            click_flux: if click_abs.is_finite() { click_abs } else { 0.0 },
            air_flux: if air_abs.is_finite() { air_abs } else { 0.0 },
            mid_norm: if mid_n.is_finite() { mid_n } else { 0.0 },
            hat_near,
            snare_near,
            evidence,
            not_gated_note: confirmed,
            rejected_as_note: recovered,
            kick_shaped: shaped,
            has_click,
            sequence: self.features.last_kick_check.sequence.wrapping_add(1),
        };
        self.features.last_kick_check = rep;
        if confirmed && evidence {
            self.push_drop_stat(drop);
        }
        let peak_db = self.kick_check.peak;
        self.beat_tracker.confirm_kick(
            o as f64 / hop as f64,
            peak_db,
            confirmed,
            shaped,
            has_click,
            shaped && drop >= STRONG_DROP_DB,
        );
    }

    fn push_drop_stat(&mut self, d: f32) {
        if !d.is_finite() {
            return;
        }
        self.drop_ring[self.drop_pos] = d;
        self.drop_pos = (self.drop_pos + 1) % DROP_STATS_SIZE;
        self.drop_count = (self.drop_count + 1).min(DROP_STATS_SIZE);
        let n = self.drop_count;
        self.drop_sorted[..n].copy_from_slice(&self.drop_ring[..n]);
        self.drop_sorted[..n].sort_unstable_by(f32::total_cmp);
        let shaped = self.drop_sorted[..n].iter().filter(|&&v| v >= SHAPED_DROP_DB).count();
        let f = &mut self.features;
        f.kick_drop_median_db = self.drop_sorted[(n - 1) / 2];
        f.kick_drop_p10_db = self.drop_sorted[((n - 1) as f64 * 0.1) as usize];
        f.kick_drop_shaped_share = shaped as f32 / n as f32;
        f.kick_drop_samples = n as u8;
    }

    fn finalize_percussion(&mut self, hop_end: i64) {
        let delay = (2 * self.hop) as i64;
        let c = self.coincide;
        if self.pending_snare.active && hop_end - self.pending_snare.onset >= delay {
            let p = self.pending_snare;
            self.pending_snare.active = false;
            let on_kick = (p.onset - self.kick_det.last_onset).abs() <= c;
            let mut accept = !on_kick;
            if on_kick {
                accept = self.kick_spill_snare > -100.0 && p.level > self.kick_spill_snare + 6.0;
                self.kick_spill_snare =
                    if self.kick_spill_snare < -100.0 { p.level } else { self.kick_spill_snare + 0.2 * (p.level - self.kick_spill_snare) };
            }
            if accept {
                self.snare_det.last_onset = p.onset;
                self.features.snare_count = self.features.snare_count.wrapping_add(1);
                self.last_snare_sample = p.onset;
                self.features.snare = self.features.snare.max(0.3f32.max(1.0f32.min((p.level - (p.reference - 18.0)) / 18.0)));
                self.beat_tracker.add_impulse(p.onset as f64 / self.hop as f64, 0.4, BeatOnsetKind::Snare);
            }
        }
        if self.pending_hat.active && hop_end - self.pending_hat.onset >= delay {
            let p = self.pending_hat;
            self.pending_hat.active = false;
            let on_snare = (p.onset - self.last_snare_candidate).abs() <= c;
            let on_kick = (p.onset - self.kick_det.last_onset).abs() <= c;
            let mut accept = !on_snare && !on_kick;
            if on_kick {
                accept = !on_snare && self.kick_spill_hat > -100.0 && p.level > self.kick_spill_hat + 6.0;
                self.kick_spill_hat =
                    if self.kick_spill_hat < -100.0 { p.level } else { self.kick_spill_hat + 0.2 * (p.level - self.kick_spill_hat) };
            }
            if accept {
                self.hat_det.last_onset = p.onset;
                self.features.hat_count = self.features.hat_count.wrapping_add(1);
                self.last_hat_sample = p.onset;
                self.features.hat = self.features.hat.max(0.3f32.max(1.0f32.min((p.level - (p.reference - 18.0)) / 18.0)));
                self.beat_tracker.add_impulse(p.onset as f64 / self.hop as f64, 0.2, BeatOnsetKind::Hat);
            }
        }
    }

    /// 303 detector (see the Swift doc comment).
    fn update_acid(&mut self, silent: bool) {
        let dt = self.dt;
        let ln = self.long_n;
        let pw = &self.long_fft.power;
        for k in self.acid_env_lo..=self.acid_env_hi {
            let a = 1.max(k.saturating_sub(self.acid_w));
            let b = (ln / 2 - 1).min(k + self.acid_w);
            self.acid_env[k] = pw[a..=b].iter().fold(f32::NEG_INFINITY, |m, &v| m.max(v));
        }
        let (mut best_prom, mut best_k) = (-100.0f32, 0usize);
        let band_e: f32 = pw[self.acid_lo_bin..=self.acid_hi_bin].iter().sum();
        let total_e: f32 = pw[1..ln / 2].iter().sum();
        for k in self.acid_lo_bin..=self.acid_hi_bin {
            if !(pw[k] >= self.acid_env[k] && pw[k] > 0.0) {
                continue;
            }
            let kl = self.acid_env_lo.max((k as f64 / 2.0f64.sqrt()).round() as usize);
            let prom = db(self.acid_env[k]) - db(self.acid_env[kl]);
            if prom > best_prom {
                best_prom = prom;
                best_k = k;
            }
        }
        let presence = smoothstep(band_e / total_e.max(1e-12), 0.03, 0.2);
        let raw = if silent || best_k == 0 { 0.0 } else { smoothstep(best_prom, 2.5, 8.0) * presence };
        self.acid_prominence_db = best_prom;
        self.acid_sm += (if raw > self.acid_sm { one_pole(0.080, dt) } else { one_pole(0.400, dt) }) * (raw - self.acid_sm);
        if !self.acid_sm.is_finite() {
            self.acid_sm = 0.0;
        }
        if raw > 0.2 && best_k > 0 {
            let mut kf = best_k as f64;
            let (y0, y1, y2) = (db(pw[best_k - 1]), db(pw[best_k]), db(pw[best_k + 1]));
            let den = y0 - 2.0 * y1 + y2;
            if den < 0.0 {
                kf += (-0.5f32).max(0.5f32.min(0.5 * (y0 - y2) / den)) as f64;
            }
            let hz = (kf * self.sample_rate / ln as f64) as f32;
            self.acid_peak_hz = hz;
            let pos = hz.max(1.0).log2();
            if !self.acid_pos_valid {
                self.acid_pos_sm = pos;
                self.acid_pos_prev = pos;
                self.acid_pos_valid = true;
            }
            self.acid_pos_sm += one_pole(0.060, dt) * (pos - self.acid_pos_sm);
            let rate = (self.acid_pos_sm - self.acid_pos_prev) / dt as f32;
            self.acid_pos_prev = self.acid_pos_sm;
            self.acid_rate_sm += one_pole(0.150, dt) * (rate - self.acid_rate_sm);
        } else {
            self.acid_rate_sm *= (-dt / 0.2).exp() as f32;
            if raw < 0.05 {
                self.acid_pos_valid = false;
            }
        }
    }
}
