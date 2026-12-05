//! COUNTERVISION renderer (Rust port): wgpu on Metal, WGSL ports of the Swift scenes.
//!
//! Rules carried over from the Swift engine (CLAUDE.md §3): shaders and pipelines are built once at
//! creation time, never per frame; per-frame work is `queue.write_buffer` into preallocated uniform
//! buffers plus one draw. Output colour is written as-is: the target must be a non-sRGB 8-bit format
//! (bgra8Unorm / rgba8Unorm), exactly like the Swift output, because the shaders do the sRGB maths
//! themselves (WCAG caps are computed in linear light inside the shader).
//!
//! The flash limiter (`limiter`) is a port of the Swift one; the build is still development only (CLAUDE.md:
//! Rust/wgpu port), never for an audience.

use cv_core::clock::ClockState;
use cv_core::features::AudioFeatures;
use cv_core::uniforms::{FrameUniforms, FxMusic, SceneParams, TunnelU};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

pub mod limiter;
pub mod output_pixels;

pub const PRELUDE_WGSL: &str = include_str!("../shaders/prelude.wgsl");
pub const TUNNEL_WGSL: &str = include_str!("../shaders/tunnel.wgsl");

/// Full tunnel shader source (prelude + scene), as the Swift ShaderLibrary prepends VisCommon.
pub fn tunnel_source() -> String {
    format!("{PRELUDE_WGSL}\n{TUNNEL_WGSL}")
}

#[derive(Debug)]
pub enum RenderError {
    NoAdapter(String),
    NoDevice(String),
    Readback(String),
}

impl std::fmt::Display for RenderError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            RenderError::NoAdapter(e) => write!(f, "no GPU adapter: {e}"),
            RenderError::NoDevice(e) => write!(f, "no GPU device: {e}"),
            RenderError::Readback(e) => write!(f, "readback failed: {e}"),
        }
    }
}

impl std::error::Error for RenderError {}

/// Picks the output format: non-sRGB 8-bit only (bgra8Unorm preferred), like the Swift output (§1b: the
/// flash maths assume the displayed value is the shader's output). `None` = no acceptable format.
pub fn pick_output_format(formats: &[wgpu::TextureFormat]) -> Option<wgpu::TextureFormat> {
    [wgpu::TextureFormat::Bgra8Unorm, wgpu::TextureFormat::Rgba8Unorm].into_iter().find(|f| formats.contains(f))
}

/// `FrameUniforms` for one frame, same maths as `RenderEngine.encodeFrame` (Swift).
pub fn frame_uniforms(
    clock: &ClockState,
    audio: &AudioFeatures,
    time: f64,
    dt: f64,
    size: (u32, u32),
    quality: u32,
    scene_time: f64,
) -> FrameUniforms {
    let q = clock.quantum.max(1.0);
    let beat_frac = clock.beat - clock.beat.floor();
    let (w, h) = (size.0.max(1) as f32, size.1.max(1) as f32);
    FrameUniforms {
        time_beat: [(time % 3600.0) as f32, (clock.beat % 4096.0) as f32, clock.phase() as f32, clock.bpm as f32],
        beat_info: [beat_frac as f32, (clock.phase() / q) as f32, q as f32, dt as f32],
        bands: [audio.sub, audio.low, audio.mid, audio.high],
        bands2: [audio.air, audio.rms, audio.peak, audio.acid],
        perc: [audio.kick, audio.snare, audio.hat, audio.acid_sweep_rate],
        viewport: [w, h, 1.0 / w, 1.0 / h],
        uv_scale: [1.0, 1.0, w, h],
        misc: [quality.min(2) as f32, 1.0, w / h, (scene_time % 1024.0) as f32],
    }
}

/// GPU device + queue.
pub struct Gpu {
    pub instance: wgpu::Instance,
    pub adapter: wgpu::Adapter,
    pub device: wgpu::Device,
    pub queue: wgpu::Queue,
    /// Uncaptured GPU errors (validation, out of memory). wgpu's default handler panics; ours counts.
    pub errors: Arc<AtomicU64>,
    /// Set when the device is lost: the owner must rebuild the GPU objects.
    pub lost: Arc<AtomicBool>,
}

impl Gpu {
    /// Creates a device (Metal on macOS). `surface`: the window surface it must be able to present to.
    pub fn new(instance: wgpu::Instance, surface: Option<&wgpu::Surface<'_>>) -> Result<Self, RenderError> {
        Self::with_features(instance, surface, wgpu::Features::empty())
    }

    /// Like `new`, with optional device features (e.g. timestamp queries for perf tests).
    pub fn with_features(
        instance: wgpu::Instance,
        surface: Option<&wgpu::Surface<'_>>,
        features: wgpu::Features,
    ) -> Result<Self, RenderError> {
        let adapter = pollster::block_on(instance.request_adapter(&wgpu::RequestAdapterOptions {
            power_preference: wgpu::PowerPreference::HighPerformance,
            force_fallback_adapter: false,
            compatible_surface: surface,
            ..Default::default()
        }))
        .map_err(|e| RenderError::NoAdapter(e.to_string()))?;
        let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor {
            label: Some("countervision"),
            required_features: features,
            ..Default::default()
        }))
        .map_err(|e| RenderError::NoDevice(e.to_string()))?;
        let errors = Arc::new(AtomicU64::new(0));
        let lost = Arc::new(AtomicBool::new(false));
        let e = errors.clone();
        device.on_uncaptured_error(Arc::new(move |err: wgpu::Error| {
            // Called on the thread that made the failing call (main / render here), never the audio thread.
            if e.fetch_add(1, Ordering::Relaxed) < 10 {
                eprintln!("GPU error: {err}");
            }
        }));
        let l = lost.clone();
        device.set_device_lost_callback(move |reason, msg| {
            l.store(true, Ordering::Relaxed);
            eprintln!("GPU device lost ({reason:?}): {msg}");
        });
        Ok(Self { instance, adapter, device, queue, errors, lost })
    }

    /// Device without a window (tests, offline rendering).
    /// Largest texture side the device accepts (a surface bigger than this fails to configure).
    pub fn max_texture_side(&self) -> u32 {
        self.device.limits().max_texture_dimension_2d
    }

    pub fn headless() -> Result<Self, RenderError> {
        Self::headless_with(wgpu::Features::empty())
    }

    /// Headless device with optional features.
    pub fn headless_with(features: wgpu::Features) -> Result<Self, RenderError> {
        let instance = wgpu::Instance::new(wgpu::InstanceDescriptor {
            backends: wgpu::Backends::METAL,
            ..wgpu::InstanceDescriptor::new_without_display_handle()
        });
        Self::with_features(instance, None, features)
    }
}

/// The Geometric Tunnel scene on the GPU: one pipeline, four preallocated uniform buffers.
pub struct TunnelRenderer {
    pipeline: wgpu::RenderPipeline,
    bind_group: wgpu::BindGroup,
    frame_buf: wgpu::Buffer,
    params_buf: wgpu::Buffer,
    music_buf: wgpu::Buffer,
    scene_buf: wgpu::Buffer,
}

fn uniform_buffer(device: &wgpu::Device, label: &str, size: usize) -> wgpu::Buffer {
    device.create_buffer(&wgpu::BufferDescriptor {
        label: Some(label),
        size: size as u64,
        usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    })
}

impl TunnelRenderer {
    /// Builds the pipeline for `format`. Load time only (shader compile).
    pub fn new(device: &wgpu::Device, format: wgpu::TextureFormat) -> Self {
        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("tunnel"),
            source: wgpu::ShaderSource::Wgsl(tunnel_source().into()),
        });
        let entry = |binding: u32, vis: wgpu::ShaderStages| wgpu::BindGroupLayoutEntry {
            binding,
            visibility: vis,
            ty: wgpu::BindingType::Buffer {
                ty: wgpu::BufferBindingType::Uniform,
                has_dynamic_offset: false,
                min_binding_size: None,
            },
            count: None,
        };
        let frag = wgpu::ShaderStages::FRAGMENT;
        let layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("tunnel"),
            entries: &[entry(0, frag), entry(1, frag), entry(2, frag), entry(3, frag)],
        });
        let pipeline_layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
            label: Some("tunnel"),
            bind_group_layouts: &[Some(&layout)],
            immediate_size: 0,
        });
        let pipeline = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some("tunnel"),
            layout: Some(&pipeline_layout),
            vertex: wgpu::VertexState {
                module: &module,
                entry_point: Some("vis_fullscreen_vertex"),
                compilation_options: Default::default(),
                buffers: &[],
            },
            primitive: wgpu::PrimitiveState::default(),
            depth_stencil: None,
            multisample: wgpu::MultisampleState::default(),
            fragment: Some(wgpu::FragmentState {
                module: &module,
                entry_point: Some("tunnel_fragment"),
                compilation_options: Default::default(),
                targets: &[Some(wgpu::ColorTargetState {
                    format,
                    blend: None,
                    write_mask: wgpu::ColorWrites::ALL,
                })],
            }),
            multiview_mask: None,
            cache: None,
        });
        let frame_buf = uniform_buffer(device, "frame", size_of::<FrameUniforms>());
        let params_buf = uniform_buffer(device, "params", size_of::<SceneParams>());
        let music_buf = uniform_buffer(device, "music", size_of::<FxMusic>());
        let scene_buf = uniform_buffer(device, "tunnel", size_of::<TunnelU>());
        let bind_group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("tunnel"),
            layout: &layout,
            entries: &[
                wgpu::BindGroupEntry { binding: 0, resource: frame_buf.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 1, resource: params_buf.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 2, resource: music_buf.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 3, resource: scene_buf.as_entire_binding() },
            ],
        });
        Self { pipeline, bind_group, frame_buf, params_buf, music_buf, scene_buf }
    }

    /// Per-frame uniform upload (no allocation on our side).
    pub fn write(&self, queue: &wgpu::Queue, f: &FrameUniforms, p: &SceneParams, m: &FxMusic, u: &TunnelU) {
        queue.write_buffer(&self.frame_buf, 0, bytemuck::bytes_of(f));
        queue.write_buffer(&self.params_buf, 0, bytemuck::bytes_of(p));
        queue.write_buffer(&self.music_buf, 0, bytemuck::bytes_of(m));
        queue.write_buffer(&self.scene_buf, 0, bytemuck::bytes_of(u));
    }

    /// Draws the scene into `target` (cleared to black first).
    pub fn draw(&self, encoder: &mut wgpu::CommandEncoder, target: &wgpu::TextureView) {
        self.draw_rect(encoder, target, None);
    }

    /// Draws the scene into the render rect `rect` (width, height at the origin) of `target`, or the whole target.
    /// The rest of the target is cleared to black (the limiter and final pass read only the rect).
    pub fn draw_rect(&self, encoder: &mut wgpu::CommandEncoder, target: &wgpu::TextureView, rect: Option<[u32; 2]>) {
        let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("tunnel"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: target,
                depth_slice: None,
                resolve_target: None,
                ops: wgpu::Operations { load: wgpu::LoadOp::Clear(wgpu::Color::BLACK), store: wgpu::StoreOp::Store },
            })],
            ..Default::default()
        });
        if let Some([w, h]) = rect {
            pass.set_viewport(0.0, 0.0, w.max(1) as f32, h.max(1) as f32, 0.0, 1.0);
            pass.set_scissor_rect(0, 0, w.max(1), h.max(1));
        }
        pass.set_pipeline(&self.pipeline);
        pass.set_bind_group(0, &self.bind_group, &[]);
        pass.draw(0..3, 0..1);
    }
}

/// Renders one tunnel frame offscreen into an `Rgba32Float` texture and reads it back (RGBA, row-major,
/// top row first). For tests and golden comparisons; allocates, never call it in a frame loop.
pub fn render_tunnel_offscreen(
    gpu: &Gpu,
    size: (u32, u32),
    f: &FrameUniforms,
    p: &SceneParams,
    m: &FxMusic,
    u: &TunnelU,
) -> Result<Vec<f32>, RenderError> {
    let (w, h) = size;
    let format = wgpu::TextureFormat::Rgba32Float;
    let r = TunnelRenderer::new(&gpu.device, format);
    let tex = gpu.device.create_texture(&wgpu::TextureDescriptor {
        label: Some("offscreen"),
        size: wgpu::Extent3d { width: w, height: h, depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
        view_formats: &[],
    });
    let row = (w * 16).div_ceil(256) * 256;
    let buf = gpu.device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("readback"),
        size: (row * h) as u64,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    r.write(&gpu.queue, f, p, m, u);
    let mut enc = gpu.device.create_command_encoder(&wgpu::CommandEncoderDescriptor { label: Some("offscreen") });
    r.draw(&mut enc, &tex.create_view(&Default::default()));
    enc.copy_texture_to_buffer(
        wgpu::TexelCopyTextureInfo { texture: &tex, mip_level: 0, origin: wgpu::Origin3d::ZERO, aspect: wgpu::TextureAspect::All },
        wgpu::TexelCopyBufferInfo {
            buffer: &buf,
            layout: wgpu::TexelCopyBufferLayout { offset: 0, bytes_per_row: Some(row), rows_per_image: Some(h) },
        },
        wgpu::Extent3d { width: w, height: h, depth_or_array_layers: 1 },
    );
    gpu.queue.submit([enc.finish()]);
    let (tx, rx) = std::sync::mpsc::channel();
    buf.slice(..).map_async(wgpu::MapMode::Read, move |res| {
        let _ = tx.send(res);
    });
    gpu.device
        .poll(wgpu::PollType::wait_indefinitely())
        .map_err(|e| RenderError::Readback(e.to_string()))?;
    rx.recv()
        .map_err(|e| RenderError::Readback(e.to_string()))?
        .map_err(|e| RenderError::Readback(e.to_string()))?;
    let data = buf.get_mapped_range(..).map_err(|e| RenderError::Readback(e.to_string()))?;
    let mut out = Vec::with_capacity((w * h * 4) as usize);
    for y in 0..h as usize {
        let start = y * row as usize;
        let line: &[f32] = bytemuck::cast_slice(&data[start..start + w as usize * 16]);
        out.extend_from_slice(line);
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn output_format_is_never_srgb() {
        use wgpu::TextureFormat as F;
        assert_eq!(pick_output_format(&[F::Bgra8UnormSrgb, F::Bgra8Unorm]), Some(F::Bgra8Unorm));
        assert_eq!(pick_output_format(&[F::Rgba8UnormSrgb, F::Rgba8Unorm]), Some(F::Rgba8Unorm));
        assert_eq!(pick_output_format(&[F::Bgra8UnormSrgb, F::Rgba16Float]), None);
    }
}
