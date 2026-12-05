//! Port of the Swift `FXMusicTracker` (Sources/VisEngine/Scenes/FXSupport.swift): onset snaps, attack /
//! release envelopes and wrapped musical positions, computed in f64 on the CPU so shaders never see raw
//! seconds or beats (precision over a 4-hour set).

use crate::features::AudioFeatures;
use crate::fx_mod;
use crate::uniforms::FxMusic;

#[derive(Clone, Copy, Debug)]
pub struct MusicInput {
    pub beat: f64,
    pub bpm: f64,
    pub quantum: f64,
    pub dt: f64,
    pub frame_index: u64,
    pub scene_time: f64,
}

#[derive(Clone, Debug, Default)]
pub struct MusicTracker {
    initialized: bool,
    last_kick: u32,
    last_snare: u32,
    last_hat: u32,
    pub kick_snaps: u32,
    pub snare_snaps: u32,
    pub hat_snaps: u32,
    kick_beat: f64,
    snare_beat: f64,
    kick: f32,
    snare: f32,
    hat: f32,
    acid: f32,
    sweep: f32,
    fill: f32,
    energy: f32,
    active: f32,
    acid_phase: f64,
    pub music: FxMusic,
}

fn follow(v: &mut f32, target: f32, attack: f64, release: f64, dt: f64) {
    let tau = if target > *v { attack } else { release };
    let k = (1.0 - (-dt / tau.max(1e-4)).exp()) as f32;
    *v += (target - *v) * k;
}

fn cl(x: f32) -> f32 {
    if x.is_finite() { x.clamp(0.0, 1.0) } else { 0.0 }
}

impl MusicTracker {
    pub fn new() -> Self {
        Self { kick_beat: -1000.0, snare_beat: -1000.0, ..Default::default() }
    }

    pub fn update(&mut self, c: MusicInput, a: &AudioFeatures) -> FxMusic {
        let beat = c.beat;
        let q = c.quantum.max(1.0);
        let dt = c.dt.clamp(0.0, 0.1);
        if !self.initialized {
            self.last_kick = a.kick_count;
            self.last_snare = a.snare_count;
            self.last_hat = a.hat_count;
            self.active = if a.silent { 0.0 } else { 1.0 };
            self.initialized = true;
        }
        if a.kick_count != self.last_kick {
            self.last_kick = a.kick_count;
            self.kick_snaps = self.kick_snaps.wrapping_add(1);
            self.kick_beat = beat;
        }
        if a.snare_count != self.last_snare {
            self.last_snare = a.snare_count;
            self.snare_snaps = self.snare_snaps.wrapping_add(1);
            self.snare_beat = beat;
            self.fill = (self.fill + 0.22).min(1.0);
        }
        if a.hat_count != self.last_hat {
            self.last_hat = a.hat_count;
            self.hat_snaps = self.hat_snaps.wrapping_add(1);
            self.fill = (self.fill + 0.06).min(1.0);
        }
        follow(&mut self.kick, cl(a.kick), 0.004, 0.10, dt);
        follow(&mut self.snare, cl(a.snare), 0.004, 0.12, dt);
        follow(&mut self.hat, cl(a.hat), 0.004, 0.06, dt);
        follow(&mut self.acid, cl(a.acid), 0.06, 0.45, dt);
        let sw = if a.acid_sweep_rate.is_finite() { a.acid_sweep_rate.clamp(-1.0, 1.0) } else { 0.0 };
        follow(&mut self.sweep, sw, 0.08, 0.3, dt);
        follow(&mut self.energy, cl(a.rms), 0.05, 0.6, dt);
        follow(&mut self.active, if a.silent { 0.0 } else { 1.0 }, 0.3, 2.0, dt);
        let beat_sec = 60.0 / c.bpm.max(30.0);
        self.fill *= (-dt / beat_sec).exp() as f32;
        self.acid_phase = fx_mod(
            self.acid_phase + dt * self.acid as f64 * (2.5 + 3.0 * (self.sweep as f64).abs()),
            16.0 * std::f64::consts::PI,
        );

        let beat_frac = beat - beat.floor();
        let bar_pos = beat / q;
        let bar_idx = bar_pos.floor();
        let p8 = bar_pos / 8.0;
        let p16 = bar_pos / 16.0;
        let half = beat / 2.0;
        let m = FxMusic {
            phase: [beat_frac as f32, (bar_pos - bar_idx) as f32, fx_mod(bar_idx, 64.0) as f32, fx_mod(beat, 256.0) as f32],
            phrase: [
                (p8 - p8.floor()) as f32,
                (p16 - p16.floor()) as f32,
                fx_mod(p8.floor(), 64.0) as f32,
                (half - half.floor()) as f32,
            ],
            snap: [
                (self.kick_snaps % 4096) as f32,
                (beat - self.kick_beat).clamp(0.0, 64.0) as f32,
                (self.snare_snaps % 4096) as f32,
                (beat - self.snare_beat).clamp(0.0, 64.0) as f32,
            ],
            env: [self.kick, self.snare, self.hat, self.acid],
            env2: [self.sweep, self.fill, self.energy, self.active],
            extra: [
                fx_mod(c.scene_time, 1024.0) as f32,
                self.acid_phase as f32,
                (self.hat_snaps % 4096) as f32,
                (c.frame_index % 4096) as f32,
            ],
        };
        self.music = m;
        m
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn input(beat: f64, frame: u64) -> MusicInput {
        MusicInput { beat, bpm: 150.0, quantum: 4.0, dt: 1.0 / 60.0, frame_index: frame, scene_time: 0.0 }
    }

    #[test]
    fn first_frame_does_not_burst_snap() {
        let mut t = MusicTracker::new();
        let a = AudioFeatures { kick_count: 57, ..Default::default() };
        t.update(input(0.0, 0), &a);
        assert_eq!(t.kick_snaps, 0);
    }

    #[test]
    fn kick_counter_change_snaps_and_envelope_follows() {
        let mut t = MusicTracker::new();
        t.update(input(0.0, 0), &AudioFeatures::default());
        let a = AudioFeatures { kick_count: 1, kick: 1.0, ..Default::default() };
        let m = t.update(input(1.0, 1), &a);
        assert_eq!(m.snap[0], 1.0);
        assert_eq!(m.snap[1], 0.0);
        assert!(m.env[0] > 0.9, "kick attack 4 ms over a 16.7 ms frame");
    }

    #[test]
    fn positions_wrap() {
        let mut t = MusicTracker::new();
        let m = t.update(input(4096.0 * 4.0 + 6.5, 0), &AudioFeatures::default());
        assert_eq!(m.phase[0], 0.5);
        assert_eq!(m.phase[1], 0.625);
        assert!(m.phase[3] < 256.0 && m.phrase[2] < 64.0);
    }

    #[test]
    fn nan_inputs_stay_finite() {
        let mut t = MusicTracker::new();
        let a = AudioFeatures { kick: f32::NAN, rms: f32::INFINITY, acid_sweep_rate: f32::NAN, ..Default::default() };
        let m = t.update(input(1.0, 0), &a);
        for v in m.env.iter().chain(m.env2.iter()).chain(m.extra.iter()) {
            assert!(v.is_finite());
        }
    }
}
