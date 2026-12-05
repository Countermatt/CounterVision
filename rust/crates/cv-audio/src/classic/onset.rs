//! Port of `Sources/VisAudio/OnsetDetector.swift`: time-domain band onset detector (one each for kick, snare,
//! hat). See the Swift file header for the method (rise / above-recent / peak-hold reference, refined onset).

use super::dsp::{BiquadFilter, db, max_mag, mean_square};

#[derive(Clone, Copy, Debug)]
pub struct Params {
    pub rise_db: f32,
    pub above_recent_db: f32,
    pub ref_window_db: f32,
    pub ref_decay_db_per_second: f32,
    pub min_level_db: f32,
    pub refractory_seconds: f64,
    /// Filter group delay + envelope-threshold bias, subtracted from the refined onset.
    pub bias_seconds: f64,
}

impl Default for Params {
    fn default() -> Self {
        Self {
            rise_db: 6.0,
            above_recent_db: 2.0,
            ref_window_db: 6.0,
            ref_decay_db_per_second: 3.0,
            min_level_db: -50.0,
            refractory_seconds: 0.06,
            bias_seconds: 0.0,
        }
    }
}

pub struct BandOnsetDetector {
    pub params: Params,
    filter: BiquadFilter,
    hop: usize,
    hist_len: usize,
    /// Last 4 hops of band-filtered signal.
    hist: Vec<f32>,
    filt_hop: Vec<f32>,
    block: usize,
    sample_rate: f64,
    /// Band level, post-AGC dB.
    pub level: f32,
    /// Band level, pre-AGC dB (reference and reference gate).
    pub raw_level: f32,
    raw_recent: (f32, f32),
    pub rise: f32,
    pub above_recent: f32,
    pub reference: f32,
    prev3: (f32, f32, f32),
    recent: [f32; 8],
    pub last_onset: i64,
}

impl BandOnsetDetector {
    pub fn new(filter: BiquadFilter, hop: usize, sample_rate: f64, params: Params) -> Self {
        let hist_len = 4 * hop;
        Self {
            params,
            filter,
            hop,
            hist_len,
            hist: vec![0.0; hist_len],
            filt_hop: vec![0.0; hop],
            block: 8.max((32.0 * sample_rate / 44_100.0).round() as usize),
            sample_rate,
            level: -120.0,
            raw_level: -120.0,
            raw_recent: (-120.0, -120.0),
            rise: 0.0,
            above_recent: 0.0,
            reference: -120.0,
            prev3: (-120.0, -120.0, -120.0),
            recent: [-120.0; 8],
            last_onset: -1_000_000,
        }
    }

    /// Level `n` hops ago (1 = previous hop, up to 8).
    pub fn level_ago(&self, n: usize) -> f32 {
        self.recent[8 - n.clamp(1, 8)]
    }

    /// Pre-AGC level `n` hops ago (1 or 2).
    pub fn raw_level_ago(&self, n: usize) -> f32 {
        if n <= 1 { self.raw_recent.1 } else { self.raw_recent.0 }
    }

    /// Filters the hop and updates level / rise / above_recent. Does not touch `reference`.
    pub fn step(&mut self, input: &[f32], gain2: f32) {
        self.filter.process(input, &mut self.filt_hop);
        self.hist.copy_within(self.hop.., 0);
        let start = self.hist_len - self.hop;
        self.hist[start..].copy_from_slice(&self.filt_hop);
        let ms = mean_square(&self.filt_hop);
        self.raw_recent = (self.raw_recent.1, self.raw_level);
        self.raw_level = if ms.is_finite() { db(ms) } else { -120.0 };
        self.level = self.raw_level + db(gain2);
        self.rise = self.level - self.prev3.0.min(self.prev3.1.min(self.prev3.2));
        let r = self.recent;
        self.above_recent = self.level - r[1].max(r[2]).max(r[3].max(r[4])).max(r[5].max(r[6]));
        self.prev3 = (self.prev3.1, self.prev3.2, self.level);
        self.recent.copy_within(1.., 0);
        self.recent[7] = self.level;
    }

    /// Peak-hold reference (pre-AGC dB): rises instantly, decays at `ref_decay_db_per_second`.
    pub fn update_ref(&mut self, value: f32, dt: f64) {
        self.reference = value.max(self.reference - self.params.ref_decay_db_per_second * dt as f32);
        if !self.reference.is_finite() {
            self.reference = if value.is_finite() { value } else { -120.0 };
        }
    }

    /// Gate test for the current hop (before refractory).
    pub fn is_candidate(&self, ref_window_db: Option<f32>) -> bool {
        self.rise >= self.params.rise_db
            && self.above_recent >= self.params.above_recent_db
            && self.raw_level >= self.reference - ref_window_db.unwrap_or(self.params.ref_window_db)
            && self.level > self.params.min_level_db
    }

    /// Sample index of the onset. `hop_end` = sample index just after the current hop.
    pub fn estimate_onset(&self, hop_end: i64) -> i64 {
        let n_blocks = self.hist_len / self.block;
        let blk = |b: usize| max_mag(&self.hist[b * self.block..(b + 1) * self.block]);
        let (mut peak_val, mut peak_idx) = (0.0f32, 0usize);
        for b in 0..n_blocks {
            let m = blk(b);
            if m > peak_val {
                peak_val = m;
                peak_idx = b;
            }
        }
        let mut first = peak_idx;
        let thr = 0.25 * peak_val;
        while first > 0 {
            if blk(first - 1) < thr {
                break;
            }
            first -= 1;
        }
        hop_end - self.hist_len as i64 + (first * self.block) as i64 - (self.params.bias_seconds * self.sample_rate).round() as i64
    }

    /// True when `onset` is outside the refractory period after the last accepted onset.
    pub fn outside_refractory(&self, onset: i64) -> bool {
        (onset - self.last_onset) as f64 > self.params.refractory_seconds * self.sample_rate
    }

    pub fn reset(&mut self) {
        self.filter.reset();
        self.hist.fill(0.0);
        self.level = -120.0;
        self.raw_level = -120.0;
        self.raw_recent = (-120.0, -120.0);
        self.rise = 0.0;
        self.above_recent = 0.0;
        self.reference = -120.0;
        self.prev3 = (-120.0, -120.0, -120.0);
        self.recent = [-120.0; 8];
        self.last_onset = -1_000_000;
    }
}
