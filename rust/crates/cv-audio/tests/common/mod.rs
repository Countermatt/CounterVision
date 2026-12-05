//! Shared by the golden tests: the per-hop record (same order as the Swift `TrackerGoldenTests.record`) and readers.
#![allow(dead_code, clippy::panic, clippy::unwrap_used, clippy::expect_used)]

use cv_audio::classic::AudioAnalyzer;
use std::path::Path;

pub const F: usize = 31;
pub const NAMES: [&str; F] = [
    "frame", "bpm", "beatFrame", "conf", "locked", "coasting", "seeds", "kickConfirmed", "shapedSinceSeed", "kicks",
    "snares", "hats", "kickHits", "rms", "sub", "low", "mid", "high", "air", "acid", "agcGain", "inputDB", "silent",
    "checkSeq", "pitchDrop", "peak", "kickEnv", "acidSweep", "dropMedian", "lastKickS", "kickPulse",
];

pub fn record(a: &AudioAnalyzer) -> [f64; F] {
    let t = &a.beat_tracker;
    let f = &a.features;
    let sr = a.sample_rate;
    [
        t.frame_index as f64,
        t.bpm,
        t.last_beat_frame.unwrap_or(-1.0),
        t.confidence as f64,
        t.is_locked() as u8 as f64,
        t.coasting as u8 as f64,
        t.seed_count as f64,
        t.kick_confirmed() as u8 as f64,
        t.kick_shaped_since_seed() as u8 as f64,
        f.kick_count as f64,
        f.snare_count as f64,
        f.hat_count as f64,
        f.kick_hit_count as f64,
        f.rms as f64,
        f.sub as f64,
        f.low as f64,
        f.mid as f64,
        f.high as f64,
        f.air as f64,
        f.acid as f64,
        f.agc_gain as f64,
        f.input_level_dbfs as f64,
        f.silent as u8 as f64,
        f.last_kick_check.sequence as f64,
        f.last_kick_check.pitch_drop_db as f64,
        f.peak as f64,
        f.kick as f64,
        f.acid_sweep_rate as f64,
        f.kick_drop_median_db as f64,
        if f.kick_count == 0 { -1.0 } else { f.last_kick_sample as f64 / sr },
        f.kick_pulse as f64,
    ]
}

pub fn read_f64(p: &Path) -> Vec<f64> {
    std::fs::read(p).unwrap().chunks_exact(8).map(|c| f64::from_le_bytes(c.try_into().unwrap())).collect()
}

pub fn read_f32(p: &Path) -> Vec<f32> {
    std::fs::read(p).unwrap().chunks_exact(4).map(|c| f32::from_le_bytes(c.try_into().unwrap())).collect()
}

/// Kick onset times (s): `lastKickS` whenever the kick count changes.
pub fn kick_times(rows: &[[f64; F]]) -> Vec<f64> {
    let mut out = vec![];
    let mut last = 0.0;
    for r in rows {
        if r[9] != last {
            last = r[9];
            out.push(r[29]);
        }
    }
    out
}

