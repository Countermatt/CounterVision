//! Limiter cost at 1080p and 4K output, the scenario of the Swift `LimiterCostTests.fullScreenStrobeGPUCost1080p`: internal
//! 1920×1080 → output 1920×1080, full-screen white toggling every 3 frames at 60 Hz (the limiter dims, pass 3 runs).
//! GPU time from timestamp queries: the three limiter passes and the final pass. Opt-in, run alone with the app
//! closed (GPU timing is wrong when something else uses the GPU):
//! `CV_PERF=1 rust/cargo.sh test --release -p cv-render --test limiter_perf -- --nocapture`.
//! Reference, Swift on the gig Mac (2026-12-05): whole frame GPU p50 1.53 ms, p99 5.0 ms.

#![allow(clippy::panic, clippy::unwrap_used, clippy::expect_used)]

use cv_render::limiter::{FlashLimiter, LimiterConfig, LimiterControls, INTERNAL_FORMAT};

#[test]
fn limiter_cost_1080p() {
    run([1920, 1080], 2.0);
}

/// 4K output (`--output` on a 4K TV): the scene still renders 1080p, the final pass upscales nearest to 3840×2160
/// and the limiter counts in output pixels. Swift on the gig Mac: whole frame GPU p50 2.46 ms.
#[test]
fn limiter_cost_2160p_output() {
    run([3840, 2160], 3.0);
}

fn run(out: [u32; 2], p50_limit: f64) {
    if std::env::var("CV_PERF").is_err() {
        eprintln!("CV_PERF not set: skipped");
        return;
    }
    let gpu = cv_render::Gpu::headless_with(wgpu::Features::TIMESTAMP_QUERY).unwrap();
    let dev = &gpu.device;
    let period = gpu.queue.get_timestamp_period() as f64;
    let qs = dev.create_query_set(&wgpu::QuerySetDescriptor { label: None, ty: wgpu::QueryType::Timestamp, count: 8 });
    let buf = |usage| dev.create_buffer(&wgpu::BufferDescriptor { label: None, size: 64, usage, mapped_at_creation: false });
    let resolve = buf(wgpu::BufferUsages::QUERY_RESOLVE | wgpu::BufferUsages::COPY_SRC);
    let read = buf(wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ);
    let (w, h) = (1920u32, 1080u32);
    let rect = cv_render::limiter::render_rect(out);
    let tex = |format, usage, [w, h]: [u32; 2]| {
        dev.create_texture(&wgpu::TextureDescriptor {
            label: None,
            size: wgpu::Extent3d { width: w, height: h, depth_or_array_layers: 1 },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format,
            usage,
            view_formats: &[],
        })
    };
    let internal = tex(INTERNAL_FORMAT, wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING, [w, h]);
    let iv = internal.create_view(&Default::default());
    let output = tex(wgpu::TextureFormat::Bgra8Unorm, wgpu::TextureUsages::RENDER_ATTACHMENT, out);
    let ov = output.create_view(&Default::default());
    let mut lim = FlashLimiter::new(dev, &iv, [w, h], wgpu::TextureFormat::Bgra8Unorm, LimiterConfig::default());
    let ctl = LimiterControls::default();
    let mut total = vec![];
    let mut passes: [Vec<f64>; 4] = Default::default();
    for f in 0..360u32 {
        let v = if (f / 3) % 2 == 0 { 1.0 } else { 0.0 };
        let mut enc = dev.create_command_encoder(&Default::default());
        {
            let _clear = enc.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: None,
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &iv,
                    depth_slice: None,
                    resolve_target: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color { r: v, g: v, b: v, a: 1.0 }),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                ..Default::default()
            });
        }
        let lf = lim.driver.frame(f as f64 / 60.0, rect, out, &ctl, false);
        lim.encode_timed(&gpu.queue, &mut enc, &lf, Some(&qs));
        {
            let mut pass = enc.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("final (timed)"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &ov,
                    depth_slice: None,
                    resolve_target: None,
                    ops: wgpu::Operations { load: wgpu::LoadOp::Clear(wgpu::Color::BLACK), store: wgpu::StoreOp::Store },
                })],
                timestamp_writes: Some(wgpu::RenderPassTimestampWrites {
                    query_set: &qs,
                    beginning_of_pass_write_index: Some(6),
                    end_of_pass_write_index: Some(7),
                }),
                ..Default::default()
            });
            lim.record_final(&mut pass);
        }
        enc.resolve_query_set(&qs, 0..8, &resolve, 0);
        enc.copy_buffer_to_buffer(&resolve, 0, &read, 0, 64);
        gpu.queue.submit([enc.finish()]);
        read.slice(..).map_async(wgpu::MapMode::Read, |_| {});
        gpu.device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let ts: Vec<u64> = bytemuck::cast_slice(&read.get_mapped_range(..).unwrap()).to_vec();
        read.unmap();
        if f >= 30 {
            let ms: Vec<f64> = (0..4).map(|i| ts[2 * i + 1].saturating_sub(ts[2 * i]) as f64 * period / 1e6).collect();
            for (i, m) in ms.iter().enumerate() {
                passes[i].push(*m);
            }
            total.push(ms.iter().sum());
        }
    }
    let q = |v: &mut Vec<f64>, p: f64| {
        v.sort_by(f64::total_cmp);
        v[((v.len() - 1) as f64 * p) as usize]
    };
    for (name, v) in ["measure", "gain", "update", "final"].iter().zip(passes.iter_mut()) {
        println!("  {name:8} GPU p50 {:.3} ms  p99 {:.3} ms", q(v, 0.5), q(v, 0.99));
    }
    let (p50, p99, max) = (q(&mut total, 0.5), q(&mut total, 0.99), q(&mut total, 1.0));
    println!("limiter + final, output {}×{}, full-screen strobe: GPU p50 {p50:.3} ms  p99 {p99:.3} ms  max {max:.3} ms", out[0], out[1]);
    assert!(p50 < p50_limit, "limiter p50 {p50:.3} ms at {out:?} (limit {p50_limit} ms)");
}
