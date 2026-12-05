//! Geometric Tunnel (V4), CPU side: a port of `GeometricTunnelScene.encode` (Swift). Produces the per-frame
//! `TunnelU` block; the shader is `cv-render/shaders/tunnel.wgsl` (port of `SceneTunnel.metal`).
//! Flash safety notes are in those two files: the travelling layer fades to low contrast from 1.2 ring
//! passes per second (fully at 1.8/s).

use crate::fx_index;
use crate::fx_mod;
use crate::music::MusicTracker;
use crate::params::{Curve, PALETTE_PARAM, SceneParameter};
use crate::uniforms::TunnelU;
use std::f64::consts::PI;

pub const PARAMS: [SceneParameter; 10] = [
    PALETTE_PARAM,
    SceneParameter::new("sides", 0.6, 3.0, 8.0, Curve::Stepped(6)),
    SceneParameter::new("speed", 0.67, 0.0, 3.0, Curve::Stepped(4)),
    SceneParameter::new("phraseBars", 0.0, 8.0, 16.0, Curve::Stepped(2)),
    SceneParameter::new("lineWidth", 0.4, 0.3, 1.5, Curve::Linear),
    SceneParameter::unit("panels", 0.5),
    SceneParameter::unit("acidTwist", 0.6),
    SceneParameter::unit("kickPulse", 0.7),
    SceneParameter::new("fog", 0.5, 0.5, 2.0, Curve::Exponential),
    SceneParameter::unit("hue", 0.0),
];

/// Rings per beat for the speed index 0…3.
pub fn rings_per_beat(index: i32) -> f64 {
    match index {
        i32::MIN..=0 => 0.25,
        1 => 0.5,
        2 => 1.0,
        _ => 2.0,
    }
}

/// Fast-layer amount 0…1 for a ring pass rate (passes/s): 0 up to 1.2, 1 from 1.8 (smoothstep).
pub fn fast_amount(passes_per_second: f64) -> f32 {
    if !passes_per_second.is_finite() {
        return 1.0;
    }
    let x = ((passes_per_second - 1.2) / 0.6).clamp(0.0, 1.0);
    (x * x * (3.0 - 2.0 * x)) as f32
}

/// Per-scene state (snare panel re-roll, rate-limited in beats).
#[derive(Clone, Debug)]
pub struct TunnelState {
    snare_seen: u32,
    snare_seed: u32,
    snare_beat: f64,
}

impl Default for TunnelState {
    fn default() -> Self {
        Self { snare_seen: 0, snare_seed: 0, snare_beat: -1000.0 }
    }
}

impl TunnelState {
    /// `p` = mapped parameter values (PARAMS order). `tracker` must already be updated for this frame.
    pub fn update(&mut self, beat: f64, quantum: f64, bpm: f64, p: &[f32; 10], tracker: &MusicTracker) -> TunnelU {
        let m = &tracker.music;
        let q = quantum.max(1.0);
        let two_pi = 2.0 * PI;
        let sides = p[1].max(3.0) as f64;
        let rpb = rings_per_beat(fx_index(p[2], 0, 3));
        let travel = fx_mod(beat * rpb, 64.0) as f32;
        let phrase_bars = if p[3] > 12.0 { 16.0 } else { 8.0 };
        let bar_pos = beat / q;
        let phrase_idx = (bar_pos / phrase_bars).floor();
        let into_phrase = bar_pos - phrase_idx * phrase_bars;
        let e = into_phrase.clamp(0.0, 1.0);
        let ease = e * e * (3.0 - 2.0 * e);
        let step_angle = two_pi / sides * 0.5;
        let rot = fx_mod(
            (fx_mod(phrase_idx, 1024.0) + ease) * step_angle + two_pi * fx_mod(beat / (q * 32.0), 1.0),
            two_pi,
        );
        if tracker.snare_snaps != self.snare_seen {
            self.snare_seen = tracker.snare_snaps;
            if !(beat - self.snare_beat < 0.5 && beat >= self.snare_beat) {
                self.snare_seed = self.snare_seed.wrapping_add(1);
                self.snare_beat = beat;
            }
        }
        let since_snare = (beat - self.snare_beat).clamp(0.0, 64.0);
        let snare_hit = if self.snare_seed > 0 { (-6.0 * since_snare).exp() as f32 } else { 0.0 };
        let pal = fx_mod(p[9] as f64 + fx_mod(phrase_idx, 64.0) * 0.125, 1.0);
        let fast = fast_amount(rpb * bpm.max(0.0) / 60.0);
        TunnelU {
            a: [rot as f32, travel, (self.snare_seed % 65_536) as f32, snare_hit],
            b: [pal as f32, m.env[2], m.env[0] * p[7], p[6] * m.env[3]],
            c: [fast, 0.0, 0.0, 0.0],
        }
    }
}

/// Mapped default parameters.
pub fn default_params() -> [f32; 10] {
    PARAMS.map(|s| s.map(s.default))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn defaults_map_like_swift() {
        let p = default_params();
        assert_eq!(p[1], 6.0); // sides
        assert_eq!(fx_index(p[2], 0, 3), 2); // 1 ring / beat
        assert_eq!(p[3], 8.0);
    }

    #[test]
    fn fast_layer_threshold() {
        assert_eq!(fast_amount(1.2), 0.0);
        assert_eq!(fast_amount(1.8), 1.0);
        assert_eq!(fast_amount(f64::NAN), 1.0);
        // 1 ring/beat at 175 BPM = 2.9 passes/s: full fast layer.
        assert_eq!(fast_amount(rings_per_beat(2) * 175.0 / 60.0), 1.0);
    }

    #[test]
    fn rotation_is_continuous_across_a_phrase() {
        let mut s = TunnelState::default();
        let t = MusicTracker::new();
        let p = default_params();
        let mut last = s.update(0.0, 4.0, 150.0, &p, &t).a[0] as f64;
        for i in 1..(40 * 60) {
            let beat = i as f64 / 60.0 * 2.5;
            let r = s.update(beat, 4.0, 150.0, &p, &t).a[0] as f64;
            let d = fx_mod(r - last + PI, 2.0 * PI) - PI;
            assert!(d.abs() < 0.05, "rotation step {d} at beat {beat}");
            last = r;
        }
    }
}
