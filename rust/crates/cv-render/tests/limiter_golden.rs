//! Golden test of the flash limiter port against the Swift engine. The Swift test `LimiterGoldenTests`
//! (Tests/VisEngineTests) renders integer test patterns through the real engine and dumps, per frame, the inputs
//! (time, render rect, pattern, colours, controls), the engine's `LimiterState` and the BGRA8 output bytes. This
//! test draws the same patterns (WGSL twin below, bit-identical values: integer pixel maths, colours in 1/256) into
//! an `Rgba16Float` internal texture, runs the ported limiter and final pass, and compares every frame:
//! - exactly: dimmed or not, the gain bin (area rule cut), recovery, area / clamped frame counters, `unapproved`,
//!   the flagged area (a ratio of integer pixel counts);
//! - gain, displayed / measured luminance within 1e-5 (the full-field mean is a float sum in another order);
//! - output bytes: identical on undimmed frames (no maths in that path), ≤ 1 code on dimmed ones (the gain is
//!   applied through pow(): wgpu compiles Metal shaders with fast math, the Swift engine with safe math).
//!
//! On top, an independent CPU WCAG checker on the output bytes (see `WcagChecker`) must find the over-budget
//! area below 25 % on every frame.
//!
//! Opt-in: `CV_LIMITER_GOLDEN=<dir> rust/cargo.sh test --release -p cv-render --test limiter_golden -- --nocapture`.

#![allow(clippy::panic, clippy::unwrap_used, clippy::expect_used, clippy::too_many_arguments)]

use bytemuck::{Pod, Zeroable};
use cv_render::limiter::{FlashLimiter, LimiterConfig, LimiterControls, LimiterState, INTERNAL_FORMAT};

const PATTERN_WGSL: &str = r#"
struct P { i0: vec4<u32>, i1: vec4<u32>, on: vec4<f32>, bg: vec4<f32> };   // i0 = mode a b c, i1 = d phase w h
@group(0) @binding(0) var<uniform> pp: P;

fn golden_on(x: u32, y: u32, w: u32, h: u32, mode: u32, a: u32, b: u32, c: u32, d: u32, ph: u32) -> bool {
    switch (mode) {
        case 0u: { return x * 1024u >= a * w && x * 1024u < c * w && y * 1024u >= b * h && y * 1024u < d * h; }
        case 1u: { return x * 1024u < b * w && (((x + d) / max(a, 1u) + (y + d) / max(a, 1u) + ph) & 1u) == 0u; }
        case 2u: { return (select(0u, 1u, 2u * x >= w) + select(0u, 2u, 2u * y >= h)) == ph; }
        case 3u: { return ((x + y * a + ph) % max(c, 1u)) == 0u; }
        case 4u: { return ((x + ph) % max(a, 1u)) == 0u; }
        default: { return true; }
    }
}

@vertex
fn vs(@builtin(vertex_index) vi: u32) -> @builtin(position) vec4<f32> {
    let uv = vec2<f32>(f32((vi << 1u) & 2u), f32(vi & 2u));
    return vec4<f32>(uv * vec2<f32>(2.0, -2.0) + vec2<f32>(-1.0, 1.0), 0.0, 1.0);
}

@fragment
fn fs(@builtin(position) pos: vec4<f32>) -> @location(0) vec4<f32> {
    let x = u32(pos.x);
    let y = u32(pos.y);
    let mode = pp.i0.x;
    let on = golden_on(x, y, pp.i1.z, pp.i1.w, mode % 8u, pp.i0.y, pp.i0.z, pp.i0.w, pp.i1.x, pp.i1.y);
    var v = select(pp.bg.xyz, pp.on.xyz, on);
    if (on && mode >= 6u && (x & 1u) == 0u) {
        v = vec3<f32>(bitcast<f32>(select(0x7f800000u, 0x7fc00000u, mode == 6u)));
    }
    return vec4<f32>(v, 1.0);
}
"#;

#[repr(C)]
#[derive(Clone, Copy, Pod, Zeroable)]
struct PatternU {
    i0: [u32; 4],
    i1: [u32; 4],
    on: [f32; 4],
    bg: [f32; 4],
}

const F: usize = 36;

/// Independent CPU check on the output bytes (not on the limiter's own numbers): WCAG 2.x general flashes per
/// pixel with the true thresholds (ΔY ≥ 0.1, darker state < 0.8), transition times from the frame clock, a 1.1 s
/// sliding window. A pixel is over budget when it made more than `2·cap` transitions (more than `cap` flashes) in
/// the window; over-budget pixels must stay under the area fraction (25 %) on every frame.
struct WcagChecker {
    ext: Vec<f32>,
    up: Vec<bool>,
    none: Vec<bool>,
    times: Vec<std::collections::VecDeque<f64>>,
}

fn srgb_to_linear(c: u8) -> f32 {
    let c = c as f32 / 255.0;
    if c <= 0.04045 { c / 12.92 } else { ((c + 0.055) / 1.055).powf(2.4) }
}

impl WcagChecker {
    fn new(n: usize) -> Self {
        Self { ext: vec![0.0; n], up: vec![false; n], none: vec![true; n], times: vec![Default::default(); n] }
    }

    /// Feeds one BGRA8 frame; returns the over-budget fraction.
    fn frame(&mut self, bgra: &[u8], row: usize, w: usize, h: usize, t: f64, cap: usize, first: bool) -> f64 {
        let mut over = 0usize;
        for y in 0..h {
            for x in 0..w {
                let i = y * w + x;
                let px = &bgra[y * row + x * 4..y * row + x * 4 + 3];
                let v = 0.2126 * srgb_to_linear(px[2]) + 0.7152 * srgb_to_linear(px[1]) + 0.0722 * srgb_to_linear(px[0]);
                if first {
                    self.ext[i] = v;
                    continue;
                }
                let (e, up, none) = (self.ext[i], self.up[i], self.none[i]);
                let rise = (none || !up) && v - e >= 0.1 && e < 0.8;
                let fall = (none || up) && e - v >= 0.1 && v < 0.8;
                if rise || fall {
                    self.up[i] = rise;
                    self.none[i] = false;
                    self.ext[i] = v;
                    self.times[i].push_back(t);
                } else if !none {
                    self.ext[i] = if up { e.max(v) } else { e.min(v) };
                }
                let q = &mut self.times[i];
                while q.front().is_some_and(|&a| t - a >= 1.1) {
                    q.pop_front();
                }
                if q.len() > 2 * cap {
                    over += 1;
                }
            }
        }
        over as f64 / (w * h) as f64
    }
}

fn read_back(gpu: &cv_render::Gpu, buf: &wgpu::Buffer) -> Vec<u8> {
    let (tx, rx) = std::sync::mpsc::channel();
    buf.slice(..).map_async(wgpu::MapMode::Read, move |r| {
        let _ = tx.send(r);
    });
    gpu.device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
    rx.recv().unwrap().unwrap();
    let v = buf.get_mapped_range(..).unwrap().to_vec();
    buf.unmap();
    v
}

#[test]
fn limiter_matches_swift() {
    let Ok(dir) = std::env::var("CV_LIMITER_GOLDEN") else {
        eprintln!("CV_LIMITER_GOLDEN not set: skipped");
        return;
    };
    let gpu = cv_render::Gpu::headless().unwrap();
    let dev = &gpu.device;
    let module = dev.create_shader_module(wgpu::ShaderModuleDescriptor {
        label: Some("pattern"),
        source: wgpu::ShaderSource::Wgsl(PATTERN_WGSL.into()),
    });
    let pattern = dev.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: Some("pattern"),
        layout: None,
        vertex: wgpu::VertexState { module: &module, entry_point: Some("vs"), compilation_options: Default::default(), buffers: &[] },
        primitive: Default::default(),
        depth_stencil: None,
        multisample: Default::default(),
        fragment: Some(wgpu::FragmentState {
            module: &module,
            entry_point: Some("fs"),
            compilation_options: Default::default(),
            targets: &[Some(wgpu::ColorTargetState { format: INTERNAL_FORMAT, blend: None, write_mask: wgpu::ColorWrites::ALL })],
        }),
        multiview_mask: None,
        cache: None,
    });
    let pattern_ub = dev.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: size_of::<PatternU>() as u64,
        usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let pattern_bg = dev.create_bind_group(&wgpu::BindGroupDescriptor {
        label: None,
        layout: &pattern.get_bind_group_layout(0),
        entries: &[wgpu::BindGroupEntry { binding: 0, resource: pattern_ub.as_entire_binding() }],
    });

    let manifest = std::fs::read_to_string(format!("{dir}/limiter-manifest.txt")).unwrap();
    let mut failures = vec![];
    for line in manifest.lines().filter(|l| !l.trim().is_empty()) {
        let p: Vec<&str> = line.split_whitespace().collect();
        let (name, ow, oh, frames) = (p[0], p[1].parse::<u32>().unwrap(), p[2].parse::<u32>().unwrap(), p[3].parse::<usize>().unwrap());
        assert_eq!(p[4].parse::<usize>().unwrap(), F);
        let bytes = std::fs::read(format!("{dir}/{name}.frames")).unwrap();
        let rows: Vec<f64> = bytes.chunks_exact(8).map(|c| f64::from_le_bytes(c.try_into().unwrap())).collect();
        let swift_out = std::fs::read(format!("{dir}/{name}.out")).unwrap();
        let frame_bytes = (ow * oh * 4) as usize;
        assert_eq!(swift_out.len(), frame_bytes * frames, "{name}: output size");
        let max_grid = rows.chunks_exact(F).fold([1u32, 1], |m, r| [m[0].max(r[1] as u32), m[1].max(r[2] as u32)]);

        let internal = dev.create_texture(&wgpu::TextureDescriptor {
            label: Some("internal"),
            size: wgpu::Extent3d { width: max_grid[0], height: max_grid[1], depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: INTERNAL_FORMAT,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING,
            view_formats: &[],
        });
        let internal_view = internal.create_view(&Default::default());
        let out_format = wgpu::TextureFormat::Bgra8Unorm;
        let output = dev.create_texture(&wgpu::TextureDescriptor {
            label: Some("output"),
            size: wgpu::Extent3d { width: ow, height: oh, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: out_format,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
            view_formats: &[],
        });
        let output_view = output.create_view(&Default::default());
        let mut lim = FlashLimiter::new(dev, &internal_view, max_grid, out_format, LimiterConfig::default());
        let row = (ow * 4).div_ceil(256) * 256;
        let out_buf = dev.create_buffer(&wgpu::BufferDescriptor {
            label: None,
            size: (row * oh) as u64,
            usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
            mapped_at_creation: false,
        });
        let st_buf = dev.create_buffer(&wgpu::BufferDescriptor {
            label: None,
            size: (size_of::<LimiterState>() + 16) as u64,
            usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
            mapped_at_creation: false,
        });

        let mut worst_gain = 0.0f64;
        let mut byte_diffs = 0usize;
        let mut worst_byte = 0u8;
        let mut dimmed_frames = 0;
        let mut first_fail: Option<String> = None;
        let mut wcag = WcagChecker::new((ow * oh) as usize);
        let mut worst_over = 0.0f64;
        let mut strobe_until = f64::NEG_INFINITY;
        for (fi, r) in rows.chunks_exact(F).enumerate() {
            let grid = [r[1] as u32, r[2] as u32];
            let u = PatternU {
                i0: [r[3] as u32, r[4] as u32, r[5] as u32, r[6] as u32],
                i1: [r[7] as u32, r[8] as u32, grid[0], grid[1]],
                on: [r[9] as f32 / 256.0, r[10] as f32 / 256.0, r[11] as f32 / 256.0, 1.0],
                bg: [r[12] as f32 / 256.0, r[13] as f32 / 256.0, r[14] as f32 / 256.0, 1.0],
            };
            gpu.queue.write_buffer(&pattern_ub, 0, bytemuck::bytes_of(&u));
            let ctl = LimiterControls {
                brightness: r[15] as f32,
                blackout: r[16] != 0.0,
                strobe_allowed: r[17] != 0.0,
                flash_threshold: r[18] as f32,
            };
            let lf = lim.driver.frame(r[0], grid, [ow, oh], &ctl, r[19] != 0.0);
            let mut enc = dev.create_command_encoder(&Default::default());
            {
                let mut pass = enc.begin_render_pass(&wgpu::RenderPassDescriptor {
                    label: Some("pattern"),
                    color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                        view: &internal_view,
                        depth_slice: None,
                        resolve_target: None,
                        ops: wgpu::Operations { load: wgpu::LoadOp::Load, store: wgpu::StoreOp::Store },
                    })],
                    ..Default::default()
                });
                pass.set_viewport(0.0, 0.0, grid[0] as f32, grid[1] as f32, 0.0, 1.0);
                pass.set_scissor_rect(0, 0, grid[0], grid[1]);
                pass.set_pipeline(&pattern);
                pass.set_bind_group(0, &pattern_bg, &[]);
                pass.draw(0..3, 0..1);
            }
            lim.encode(&gpu.queue, &mut enc, &lf);
            lim.draw_final(&mut enc, &output_view);
            enc.copy_texture_to_buffer(
                wgpu::TexelCopyTextureInfo { texture: &output, mip_level: 0, origin: wgpu::Origin3d::ZERO, aspect: wgpu::TextureAspect::All },
                wgpu::TexelCopyBufferInfo {
                    buffer: &out_buf,
                    layout: wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(row), rows_per_image: Some(oh) },
                },
                wgpu::Extent3d { width: ow, height: oh, depth_or_array_layers: 1 },
            );
            let (state, counters) = lim.debug_buffers();
            enc.copy_buffer_to_buffer(state, 0, &st_buf, 0, size_of::<LimiterState>() as u64);
            enc.copy_buffer_to_buffer(counters, 0, &st_buf, size_of::<LimiterState>() as u64, 16);
            gpu.queue.submit([enc.finish()]);
            let sb = read_back(&gpu, &st_buf);
            let s: LimiterState = *bytemuck::from_bytes(&sb[..size_of::<LimiterState>()]);
            let unapproved = u32::from_le_bytes(sb[size_of::<LimiterState>()..size_of::<LimiterState>() + 4].try_into().unwrap());
            let ob = read_back(&gpu, &out_buf);

            // Swift columns: 20 gain, 21 gainBin, 22 recover, 23 flaggedArea, 24 areaFlashes, 25 clampedFrames,
            // 26 unapproved, 27 flashCount, 28 displayedLuma, 29 measuredLuma, 35 recoverFrames.
            let sw_dim = r[20] < 1.0;
            let dim = s.gain < 1.0;
            if sw_dim {
                dimmed_frames += 1;
            }
            worst_gain = worst_gain.max((s.gain as f64 - r[20]).abs());
            let mut errs = vec![];
            if dim != sw_dim {
                errs.push(format!("dimmed {dim} vs {sw_dim}"));
            }
            if (s.gain as f64 - r[20]).abs() > 1e-5 {
                errs.push(format!("gain {} vs {}", s.gain, r[20]));
            }
            for (label, a, b) in [
                ("gainBin", s.gain_bin as f64, r[21]),
                ("recover", s.recover as f64, r[22]),
                ("flaggedArea", s.flagged_area as f64, r[23]),
                ("areaFlashes", s.area_flashes as f64, r[24]),
                ("clampedFrames", s.clamped_frames as f64, r[25]),
                ("unapproved", unapproved as f64, r[26]),
                ("recoverFrames", s.recover_frames as f64, r[35]),
            ] {
                if a != b {
                    errs.push(format!("{label} {a} vs {b}"));
                }
            }
            for (label, a, b) in [("displayedLuma", s.displayed_luma as f64, r[28]), ("measuredLuma", s.measured_luma as f64, r[29])] {
                if (a - b).abs() > 1e-5 {
                    errs.push(format!("{label} {a} vs {b}"));
                }
            }
            let sw = &swift_out[fi * frame_bytes..(fi + 1) * frame_bytes];
            let mut frame_worst = 0u8;
            let mut frame_diffs = 0;
            for y in 0..oh as usize {
                let a = &ob[y * row as usize..y * row as usize + ow as usize * 4];
                let b = &sw[y * ow as usize * 4..(y + 1) * ow as usize * 4];
                for (x, z) in a.iter().zip(b) {
                    let d = x.abs_diff(*z);
                    if d > 0 {
                        frame_diffs += 1;
                        frame_worst = frame_worst.max(d);
                    }
                }
            }
            // Flashes shown under the strobe cap can't be taken back: the strobe cap holds for 1.1 s after the
            // switch goes off (the limiter's recovery mode), the strict cap from then on.
            if ctl.strobe_allowed {
                strobe_until = r[0] + 1.1;
            }
            let cap = if r[0] < strobe_until { 12 } else { 3 };
            let over = wcag.frame(&ob, row as usize, ow as usize, oh as usize, r[0], cap, fi == 0);
            worst_over = worst_over.max(over);
            if over >= 0.25 {
                errs.push(format!("WCAG check: {:.1} % of the output over {cap} flashes / 1.1 s", over * 100.0));
            }
            byte_diffs += frame_diffs;
            worst_byte = worst_byte.max(frame_worst);
            if frame_worst > if sw_dim { 1 } else { 0 } {
                errs.push(format!("{frame_diffs} output bytes differ (worst {frame_worst})"));
            }
            if !errs.is_empty() && first_fail.is_none() {
                first_fail = Some(format!("{name} frame {fi} (t {:.3}, grid {:?}): {}", r[0], grid, errs.join(", ")));
            }
        }
        println!(
            "{name:22} {frames:4} frames, dimmed {dimmed_frames:3}  worst |Δgain| {worst_gain:.1e}  output bytes differing {byte_diffs} (worst {worst_byte})  WCAG over-budget area ≤ {:.1} %",
            worst_over * 100.0
        );
        if let Some(f) = first_fail {
            failures.push(f);
        }
    }
    assert!(failures.is_empty(), "\n{}", failures.join("\n"));
}
