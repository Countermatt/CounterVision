//! Golden comparison against the Swift/Metal original. Reference frames are written by the Swift test
//! `TunnelGoldenTests` (see its doc comment); this test is skipped unless `CV_GOLDEN_DIR` points to them.
//! Pass criteria per case (RGB, 0..1): mean |Δ| ≤ 0.002 and ≥ 99.5 % of pixels within 1/255 on every
//! channel and max |Δ| ≤ 0.02 (≈ 5/255; 1-px anti-aliased edges can differ slightly: fwidth / fast-math).
//! Covers the shader maths only (Rgba32Float offscreen); the on-screen bgra8Unorm path just quantises it.

#![allow(clippy::panic, clippy::unwrap_used, clippy::expect_used)]

use cv_core::uniforms::{FrameUniforms, FxMusic, SceneParams, TunnelU};

const W: u32 = 960;
const H: u32 = 540;

fn arr4<const N: usize>(v: &[f32]) -> [[f32; 4]; N] {
    let mut out = [[0.0; 4]; N];
    for (i, x) in v.iter().enumerate() {
        out[i / 4][i % 4] = *x;
    }
    out
}

#[test]
fn tunnel_matches_metal_reference() {
    let Ok(dir) = std::env::var("CV_GOLDEN_DIR") else {
        eprintln!("CV_GOLDEN_DIR not set: golden comparison skipped");
        return;
    };
    let fixtures = concat!(env!("CARGO_MANIFEST_DIR"), "/../../fixtures/tunnel-cases.txt");
    let text = std::fs::read_to_string(fixtures).unwrap_or_else(|e| panic!("{fixtures}: {e}"));
    let gpu = cv_render::Gpu::headless().unwrap_or_else(|e| panic!("{e}"));
    let mut failures = Vec::new();
    for line in text.lines().filter(|l| !l.starts_with('#') && !l.is_empty()) {
        let mut it = line.split_whitespace();
        let name = it.next().unwrap_or_default();
        let v: Vec<f32> = it.map(|x| x.parse().unwrap_or(f32::NAN)).collect();
        assert_eq!(v.len(), 100, "{name}");
        let fr: [[f32; 4]; 8] = arr4(&v[0..32]);
        let f = FrameUniforms {
            time_beat: fr[0], beat_info: fr[1], bands: fr[2], bands2: fr[3],
            perc: fr[4], viewport: fr[5], uv_scale: fr[6], misc: fr[7],
        };
        let p = SceneParams { v: arr4(&v[32..64]) };
        let mm: [[f32; 4]; 6] = arr4(&v[64..88]);
        let m = FxMusic { phase: mm[0], phrase: mm[1], snap: mm[2], env: mm[3], env2: mm[4], extra: mm[5] };
        let uu: [[f32; 4]; 3] = arr4(&v[88..100]);
        let u = TunnelU { a: uu[0], b: uu[1], c: uu[2] };

        let ours = cv_render::render_tunnel_offscreen(&gpu, (W, H), &f, &p, &m, &u).unwrap_or_else(|e| panic!("{e}"));
        let bytes = std::fs::read(format!("{dir}/{name}.f32")).unwrap_or_else(|e| panic!("{name}: {e}"));
        let reference: &[f32] = bytemuck::cast_slice(&bytes);
        assert_eq!(reference.len(), ours.len(), "{name}: size");

        let (mut sum, mut max, mut close, mut luma_ref, mut luma_ours) = (0.0f64, 0.0f32, 0usize, 0.0f64, 0.0f64);
        let px = (W * H) as usize;
        for i in 0..px {
            let mut ok = true;
            for c in 0..3 {
                let d = (ours[i * 4 + c] - reference[i * 4 + c]).abs();
                sum += d as f64;
                max = max.max(d);
                ok &= d <= 1.0 / 255.0;
            }
            close += ok as usize;
            luma_ref += (0.2126 * reference[i * 4] + 0.7152 * reference[i * 4 + 1] + 0.0722 * reference[i * 4 + 2]) as f64;
            luma_ours += (0.2126 * ours[i * 4] + 0.7152 * ours[i * 4 + 1] + 0.0722 * ours[i * 4 + 2]) as f64;
        }
        let mean = sum / (px * 3) as f64;
        let within = close as f64 / px as f64;
        println!(
            "{name:10} mean|Δ| {mean:.6}  max|Δ| {max:.4}  within 1/255 {:.3} %  mean luma metal {:.4} rust {:.4}",
            within * 100.0,
            luma_ref / px as f64,
            luma_ours / px as f64
        );
        assert!(luma_ref / px as f64 > 0.005, "{name}: reference is black, fixture is wrong");
        if !(mean <= 0.002 && within >= 0.995 && max <= 0.02) {
            failures.push(name.to_string());
        }
    }
    assert!(failures.is_empty(), "differs from Metal: {failures:?}");
}
