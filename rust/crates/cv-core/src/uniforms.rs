//! GPU uniform blocks. Byte-for-byte twins of the Metal structs (`VisCommon.metal`, `SceneCommon.metal`,
//! `SceneTunnel.metal`) and of the WGSL structs in `cv-render/shaders`. Only `[f32; 4]` fields, so the Metal,
//! WGSL (uniform address space, 16-byte alignment) and Rust layouts agree without padding rules.

use bytemuck::{Pod, Zeroable};

/// `FrameUniforms` (8 × float4 = 128 bytes), bound at binding 0.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Pod, Zeroable)]
pub struct FrameUniforms {
    /// x time s (wrapped hourly), y beat (wrapped mod 4096), z phase in bar, w bpm.
    pub time_beat: [f32; 4],
    /// x beat fraction, y bar fraction, z quantum, w dt.
    pub beat_info: [f32; 4],
    /// sub, low, mid, high.
    pub bands: [f32; 4],
    /// air, rms, peak, acid.
    pub bands2: [f32; 4],
    /// kick, snare, hat, acid sweep rate.
    pub perc: [f32; 4],
    /// xy render size px, zw 1 / size.
    pub viewport: [f32; 4],
    /// xy rect / texture size, zw texture size px.
    pub uv_scale: [f32; 4],
    /// x quality 0..2, y layer, z aspect, w scene time.
    pub misc: [f32; 4],
}

/// `SceneParams` (32 mapped parameter values = 128 bytes), bound at binding 1.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Pod, Zeroable)]
pub struct SceneParams {
    pub v: [[f32; 4]; 8],
}

impl SceneParams {
    pub fn from_values(values: &[f32]) -> Self {
        let mut p = Self::default();
        for (i, &x) in values.iter().take(32).enumerate() {
            p.v[i / 4][i % 4] = x;
        }
        p
    }

    pub fn get(&self, i: usize) -> f32 {
        if i < 32 { self.v[i / 4][i % 4] } else { 0.0 }
    }
}

/// `FXMusic` (6 × float4 = 96 bytes), bound at binding 2. See `music::MusicTracker`.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Pod, Zeroable)]
pub struct FxMusic {
    /// x beat frac, y bar frac, z bar index mod 64, w beat mod 256.
    pub phase: [f32; 4],
    /// x frac over 8 bars, y frac over 16 bars, z 8-bar phrase index mod 64, w half-time frac.
    pub phrase: [f32; 4],
    /// x kick snaps mod 4096, y beats since kick (≤ 64), z snare snaps mod 4096, w beats since snare.
    pub snap: [f32; 4],
    /// Smoothed x kick, y snare, z hat, w acid.
    pub env: [f32; 4],
    /// x acid sweep rate, y fill, z energy, w active.
    pub env2: [f32; 4],
    /// x scene time mod 1024 s, y acid phase (wraps at 16π), z hat snaps mod 4096, w frame mod 4096.
    pub extra: [f32; 4],
}

/// Geometric Tunnel per-frame block (3 × float4 = 48 bytes), bound at binding 3.
#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Pod, Zeroable)]
pub struct TunnelU {
    /// x rotation (rad), y travel (rings, mod 64), z snare seed, w snare hit 0..1.
    pub a: [f32; 4],
    /// x palette offset, y hat sparkle, z kick env × pulse, w acid twist amount.
    pub b: [f32; 4],
    /// x fast-layer amount 0..1.
    pub c: [f32; 4],
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sizes_match_metal() {
        assert_eq!(size_of::<FrameUniforms>(), 128);
        assert_eq!(size_of::<SceneParams>(), 128);
        assert_eq!(size_of::<FxMusic>(), 96);
        assert_eq!(size_of::<TunnelU>(), 48);
    }

    #[test]
    fn scene_params_pack_in_order() {
        let p = SceneParams::from_values(&[0.0, 1.0, 2.0, 3.0, 4.0, 5.0]);
        assert_eq!(p.v[0], [0.0, 1.0, 2.0, 3.0]);
        assert_eq!(p.v[1][1], 5.0);
        assert_eq!(p.get(5), 5.0);
        assert_eq!(p.get(40), 0.0);
    }
}
