//! Flash limiter (CLAUDE.md §1b): a port of the Swift engine's per-pixel WCAG limiter. The GPU passes are in
//! `shaders/limiter.wgsl`; this file holds the CPU side of `RenderEngine.encodeFrame` step 7 (limiter clock, ages,
//! buckets, resets, skipped frames: `LimiterDriver`) and the preallocated GPU resources (`FlashLimiter`).
//!
//! Frame path: scene → internal `Rgba16Float` texture (render rect at the origin) → `FlashLimiter::encode` (three
//! compute passes, no CPU readback) → `FlashLimiter::draw_final` (nearest-texel upscale to the output, master
//! brightness / blackout, the limiter's gain in linear light). Nothing may show the internal image any other way.

use bytemuck::{Pod, Zeroable};

pub const LIMITER_WGSL: &str = include_str!("../shaders/limiter.wgsl");

/// Internal render target format (Swift `RenderEngine.internalPixelFormat`).
pub const INTERNAL_FORMAT: wgpu::TextureFormat = wgpu::TextureFormat::Rgba16Float;

/// Internal texture size: the scene renders at most at 1080p and is upscaled (CLAUDE.md §1b).
pub const INTERNAL_MAX: [u32; 2] = [1920, 1080];

/// Render rect for an output of `out` pixels: the output size, scaled down (aspect kept) to fit `INTERNAL_MAX`.
pub fn render_rect(out: [u32; 2]) -> [u32; 2] {
    let (w, h) = (out[0].max(1) as f64, out[1].max(1) as f64);
    let s = (INTERNAL_MAX[0] as f64 / w).min(INTERNAL_MAX[1] as f64 / h).min(1.0);
    [((w * s).floor() as u32).clamp(1, INTERNAL_MAX[0]), ((h * s).floor() as u32).clamp(1, INTERNAL_MAX[1])]
}

const HIST_BINS: usize = 64;
const CHUNK_STRIDE: usize = 8 + 2 * HIST_BINS;
const CHUNK_AXIS: u32 = 2;
const CHUNKS: usize = (8 * CHUNK_AXIS * 8 * CHUNK_AXIS) as usize;
/// Strobe-budget bucket width (Swift `FlashDefinition.strobeBucketSeconds`).
const STROBE_BUCKET_SECONDS: f64 = 0.22;

/// Swift `FlashDefinition` (WCAG 2.x thresholds) and its detection margins for the 8-bit output.
pub mod definition {
    pub const LUMINANCE_DELTA: f32 = 0.1;
    pub const DARK_LIMIT: f32 = 0.8;
    pub const RED_DELTA: f32 = 0.0625;
    pub const SATURATED_RED_RATIO: f32 = 0.8;

    #[derive(Clone, Copy, Debug, PartialEq)]
    pub struct Detection {
        pub delta_y: f32,
        pub dark_max: f32,
        pub delta_red: f32,
        pub red_ratio: f32,
    }

    /// Detection thresholds for an operator luminance threshold (0.02–0.1; it can only make the rule stricter).
    pub fn detection(threshold: f32) -> Detection {
        let t = if threshold.is_nan() { LUMINANCE_DELTA } else { threshold.clamp(0.02, LUMINANCE_DELTA) };
        Detection {
            delta_y: t * 0.9,
            dark_max: DARK_LIMIT + 0.01,
            delta_red: RED_DELTA * 0.8 * t / LUMINANCE_DELTA,
            red_ratio: SATURATED_RED_RATIO - 0.02,
        }
    }
}

/// Limiter configuration (Swift `EngineConfiguration` flash fields), validated like Swift at creation.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LimiterConfig {
    /// Flashes per sliding second: 1…3 (can't loosen the rule).
    pub flash_cap: f32,
    /// Cap while "strobe allowed" is on: 3…14.
    pub strobe_flash_cap: f32,
    /// Pixels over budget stay below this fraction of the output: 0.01…0.25.
    pub area_fraction: f32,
}

impl Default for LimiterConfig {
    fn default() -> Self {
        Self { flash_cap: 3.0, strobe_flash_cap: 12.0, area_fraction: 0.25 }
    }
}

impl LimiterConfig {
    pub fn validated(self) -> Self {
        let cap = |v: f32, lo: f32, hi: f32, d: f32| if v.is_nan() { d } else { v.floor().clamp(lo, hi) };
        Self {
            flash_cap: cap(self.flash_cap, 1.0, 3.0, 3.0),
            strobe_flash_cap: cap(self.strobe_flash_cap, 3.0, 14.0, 12.0),
            area_fraction: if self.area_fraction.is_nan() { 0.25 } else { self.area_fraction.clamp(0.01, 0.25) },
        }
    }
}

/// Per-frame master controls the limiter depends on.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LimiterControls {
    /// Master brightness 0–1 (applied before the limiter measures).
    pub brightness: f32,
    pub blackout: bool,
    /// "Strobe allowed": raises the cap. Off by default and never persisted (resets on every launch).
    pub strobe_allowed: bool,
    /// Operator flash threshold, 0.02–0.1 (stricter only).
    pub flash_threshold: f32,
}

impl Default for LimiterControls {
    fn default() -> Self {
        Self { brightness: 1.0, blackout: false, strobe_allowed: false, flash_threshold: 0.1 }
    }
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Pod, Zeroable)]
pub struct MeasureParams {
    pub grid: [u32; 2],
    pub brightness: f32,
    pub blackout: f32,
    pub delta_y: f32,
    pub dark_max: f32,
    pub delta_red: f32,
    pub red_ratio: f32,
    pub reset: u32,
    pub age_step: u32,
    pub bucket_shift: u32,
    pub bucket_mode: u32,
    pub prev_grid: [u32; 2],
    pub v_limit: u32,
    pub linear_content: u32,
    pub prev_black: u32,
    pub out_changed: u32,
    pub out_size: [u32; 2],
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Pod, Zeroable)]
pub struct LimiterParams {
    pub time: f32,
    pub dt: f32,
    pub delta_y: f32,
    pub dark_max: f32,
    pub delta_red: f32,
    pub red_ratio: f32,
    pub partial_count: u32,
    pub sample_count: u32,
    pub enabled: u32,
    pub v_limit: u32,
    pub time_shift: f32,
    pub area_fraction: f32,
    pub update_groups_x: u32,
    pub update_groups_y: u32,
    pub prev_black: u32,
    pub pad0: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Pod, Zeroable)]
pub struct FinalParams {
    pub rect: [u32; 2],
    pub out_size: [u32; 2],
    pub brightness: f32,
    pub blackout: f32,
    /// 1 = the target stores sRGB-encoded values (bgra8Unorm).
    pub encoded: u32,
    /// 1 = the internal values are linear light.
    pub linear_content: u32,
}

/// GPU `LimiterState` (same layout as the WGSL struct). Read back only by tests.
#[repr(C)]
#[derive(Clone, Copy, Debug, PartialEq, Pod, Zeroable)]
pub struct LimiterState {
    pub displayed_luma: f32,
    pub gain: f32,
    pub measured_luma: f32,
    pub head: u32,
    pub flash_count: u32,
    pub clamped_frames: u32,
    pub full_flags: u32,
    pub recover: u32,
    pub displayed_red: f32,
    pub measured_red: f32,
    pub full_ext_y: f32,
    pub full_ext_q: f32,
    pub flash_times: [f32; 32],
    pub flashed_this_frame: u32,
    pub flagged_area: f32,
    pub area_flashes: u32,
    pub gain_bin: u32,
    pub recover_frames: u32,
    pub full_init: u32,
    pub pad0: u32,
    pub pad1: u32,
}

impl Default for LimiterState {
    fn default() -> Self {
        Self {
            displayed_luma: 0.0,
            gain: 1.0,
            measured_luma: 0.0,
            head: 0,
            flash_count: 0,
            clamped_frames: 0,
            full_flags: 0,
            recover: 0,
            displayed_red: 0.0,
            measured_red: 0.0,
            full_ext_y: 0.0,
            full_ext_q: 0.0,
            flash_times: [-1000.0; 32],
            flashed_this_frame: 0,
            flagged_area: 0.0,
            area_flashes: 0,
            gain_bin: 0,
            recover_frames: 0,
            full_init: 0,
            pad0: 0,
            pad1: 0,
        }
    }
}

/// What one frame needs from the driver.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct LimiterFrame {
    pub measure: MeasureParams,
    pub limiter: LimiterParams,
    pub final_params: FinalParams,
    /// False: the limiter passes are not encoded this frame and the output is black (Swift: encoder failure).
    pub run: bool,
}

/// CPU side of the Swift limiter step (RenderEngine.encodeFrame, step 7): monotonic limiter clock with hourly
/// rebase, whole-unit ages / buckets, reset on the first frame, `prevBlack` after a frame the limiter didn't run.
#[derive(Clone, Debug)]
pub struct LimiterDriver {
    pub config: LimiterConfig,
    limiter_clock: f64,
    limiter_base: f64,
    flash_grid: [u32; 2],
    flash_out_size: [u32; 2],
    flash_age_clock: i64,
    flash_bucket_clock: i64,
    limiter_skipped: bool,
    last_time: f64,
    /// The per-pixel state covers this rect at most (the internal texture size); larger grids are clamped.
    max_grid: [u32; 2],
}

impl LimiterDriver {
    pub fn new(config: LimiterConfig) -> Self {
        Self {
            config: config.validated(),
            limiter_clock: f64::NEG_INFINITY,
            limiter_base: 0.0,
            flash_grid: [0, 0],
            flash_out_size: [0, 0],
            flash_age_clock: 0,
            flash_bucket_clock: 0,
            limiter_skipped: false,
            last_time: f64::NAN,
            max_grid: [u32::MAX, u32::MAX],
        }
    }

    /// The frame just encoded was not shown as measured (its command buffer failed and the drawable was presented
    /// black): the next frame steps the history through a black frame (Swift: `limiterSkipped` when not written).
    pub fn mark_output_black(&mut self) {
        self.limiter_skipped = true;
    }

    /// Parameters for the frame at engine time `time` (seconds, monotonic source), render rect `grid` (internal
    /// texels at the origin), output size `out`. `limiter_fails`: the limiter can't run this frame (test hook /
    /// encoder failure): the frame is shown black and the next one steps the history through that black frame.
    pub fn frame(
        &mut self,
        time: f64,
        grid: [u32; 2],
        out: [u32; 2],
        ctl: &LimiterControls,
        limiter_fails: bool,
    ) -> LimiterFrame {
        let cfg = self.config;
        // Brightness can only dim (fast math: an overflowing raw × brightness must never reach the shader).
        let brightness = if ctl.brightness.is_nan() { 0.0 } else { ctl.brightness.clamp(0.0, 1.0) };
        let mut blackout: f32 = if ctl.blackout { 1.0 } else { 0.0 };
        let grid = [grid[0].clamp(1, self.max_grid[0].max(1)), grid[1].clamp(1, self.max_grid[1].max(1))];
        let out_size = [out[0].max(1), out[1].max(1)];
        let dt = if self.last_time.is_finite() && time.is_finite() { time - self.last_time } else { 0.0 };
        if time.is_finite() {
            self.last_time = time;
        }
        let mut measure = MeasureParams::default();
        let mut limiter = LimiterParams::default();
        let run = !limiter_fails;
        if run {
            if time.is_finite() {
                self.limiter_clock = self.limiter_clock.max(time);
            }
            let ltime = if self.limiter_clock.is_finite() { self.limiter_clock } else { 0.0 };
            let mut time_shift: f32 = 0.0;
            if ltime - self.limiter_base >= 3600.0 {
                let shift = ((ltime - self.limiter_base) / 3600.0).floor() * 3600.0;
                self.limiter_base += shift;
                time_shift = shift as f32;
            }
            let reset = self.flash_grid == [0, 0];
            let prev_grid = if reset { grid } else { self.flash_grid };
            self.flash_grid = grid;
            let age_clock = (ltime * 120.0).floor() as i64;
            let age_step = if reset { 0 } else { (age_clock - self.flash_age_clock).clamp(0, 255) as u32 };
            self.flash_age_clock = age_clock;
            let bucket_clock = (ltime / STROBE_BUCKET_SECONDS).floor() as i64;
            let bucket_shift = if reset { 0 } else { (bucket_clock - self.flash_bucket_clock).clamp(0, 6) as u32 };
            self.flash_bucket_clock = bucket_clock;
            let cap = if ctl.strobe_allowed { cfg.strobe_flash_cap } else { cfg.flash_cap };
            let cap_int = cap.max(1.0) as u32;
            let d = definition::detection(ctl.flash_threshold);
            let prev_black = u32::from(self.limiter_skipped && !reset);
            self.limiter_skipped = false;
            measure = MeasureParams {
                grid,
                brightness,
                blackout,
                delta_y: d.delta_y,
                dark_max: d.dark_max,
                delta_red: d.delta_red,
                red_ratio: d.red_ratio,
                reset: u32::from(reset),
                age_step,
                bucket_shift,
                bucket_mode: u32::from(cap_int > 3),
                prev_grid,
                v_limit: 2 * cap_int + 1,
                linear_content: 0,
                prev_black,
                out_changed: u32::from(out_size != self.flash_out_size),
                out_size,
            };
            self.flash_out_size = out_size;
            limiter = LimiterParams {
                time: (ltime - self.limiter_base) as f32,
                dt: dt as f32,
                delta_y: d.delta_y.max(cfg.area_fraction),
                dark_max: d.dark_max,
                delta_red: d.delta_red.max(cfg.area_fraction),
                red_ratio: d.red_ratio,
                partial_count: CHUNKS as u32,
                sample_count: grid[0] * grid[1],
                enabled: 1,
                v_limit: 2 * cap_int + 1,
                time_shift,
                area_fraction: cfg.area_fraction,
                update_groups_x: grid[0].div_ceil(16),
                update_groups_y: grid[1].div_ceil(16),
                prev_black,
                pad0: 0,
            };
        } else {
            // Never unlimited: this frame is shown black, and the next limited frame steps through it.
            blackout = 1.0;
            self.limiter_skipped = true;
        }
        let final_params =
            FinalParams { rect: grid, out_size, brightness, blackout, encoded: 1, linear_content: 0 };
        LimiterFrame { measure, limiter, final_params, run }
    }
}

/// Preallocated GPU side: pipelines, double-buffered per-pixel state, partial sums, limiter state, indirect args.
pub struct FlashLimiter {
    measure: wgpu::ComputePipeline,
    limiter: wgpu::ComputePipeline,
    update: wgpu::ComputePipeline,
    final_pipe: wgpu::RenderPipeline,
    measure_ub: wgpu::Buffer,
    limiter_ub: wgpu::Buffer,
    final_ub: wgpu::Buffer,
    state_buf: wgpu::Buffer,
    counters: wgpu::Buffer,
    indirect: wgpu::Buffer,
    /// [set]: reads state[set], writes state[1 − set].
    pass_bg: [wgpu::BindGroup; 2],
    limiter_bg: wgpu::BindGroup,
    final_bg: wgpu::BindGroup,
    set: usize,
    /// `set` was flipped by the last `encode` (undone by `mark_output_black`).
    flipped: bool,
    pub driver: LimiterDriver,
    max_size: [u32; 2],
}

fn storage_entry(binding: u32, vis: wgpu::ShaderStages, read_only: bool) -> wgpu::BindGroupLayoutEntry {
    wgpu::BindGroupLayoutEntry {
        binding,
        visibility: vis,
        ty: wgpu::BindingType::Buffer {
            ty: wgpu::BufferBindingType::Storage { read_only },
            has_dynamic_offset: false,
            min_binding_size: None,
        },
        count: None,
    }
}

fn uniform_entry(binding: u32, vis: wgpu::ShaderStages) -> wgpu::BindGroupLayoutEntry {
    wgpu::BindGroupLayoutEntry {
        binding,
        visibility: vis,
        ty: wgpu::BindingType::Buffer {
            ty: wgpu::BufferBindingType::Uniform,
            has_dynamic_offset: false,
            min_binding_size: None,
        },
        count: None,
    }
}

fn texture_entry(binding: u32, vis: wgpu::ShaderStages, sample: wgpu::TextureSampleType) -> wgpu::BindGroupLayoutEntry {
    wgpu::BindGroupLayoutEntry {
        binding,
        visibility: vis,
        ty: wgpu::BindingType::Texture {
            sample_type: sample,
            view_dimension: wgpu::TextureViewDimension::D2,
            multisampled: false,
        },
        count: None,
    }
}

impl FlashLimiter {
    /// Builds everything for an internal texture of `max_size` (its view: `internal`) and an output `format`
    /// (bgra8Unorm / rgba8Unorm). Load time only. The state starts fresh: the first frame resets it.
    pub fn new(
        device: &wgpu::Device,
        internal: &wgpu::TextureView,
        max_size: [u32; 2],
        format: wgpu::TextureFormat,
        config: LimiterConfig,
    ) -> Self {
        use wgpu::util::DeviceExt;
        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor {
            label: Some("limiter"),
            source: wgpu::ShaderSource::Wgsl(LIMITER_WGSL.into()),
        });
        let cs = wgpu::ShaderStages::COMPUTE;
        let fs = wgpu::ShaderStages::FRAGMENT;
        let pass_layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("limiter.pass"),
            entries: &[
                texture_entry(0, cs, wgpu::TextureSampleType::Float { filterable: false }),
                texture_entry(1, cs, wgpu::TextureSampleType::Uint),
                wgpu::BindGroupLayoutEntry {
                    binding: 2,
                    visibility: cs,
                    ty: wgpu::BindingType::StorageTexture {
                        access: wgpu::StorageTextureAccess::WriteOnly,
                        format: wgpu::TextureFormat::Rgba32Uint,
                        view_dimension: wgpu::TextureViewDimension::D2,
                    },
                    count: None,
                },
                uniform_entry(3, cs),
                storage_entry(4, cs, false),
                storage_entry(5, cs, true),
                storage_entry(6, cs, false),
            ],
        });
        let limiter_layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("limiter.gain"),
            entries: &[uniform_entry(0, cs), storage_entry(1, cs, true), storage_entry(2, cs, false), storage_entry(3, cs, false)],
        });
        let final_layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("limiter.final"),
            entries: &[
                texture_entry(0, fs, wgpu::TextureSampleType::Float { filterable: false }),
                uniform_entry(1, fs),
                storage_entry(2, fs, true),
            ],
        });
        let pl = |label: &str, groups: &[Option<&wgpu::BindGroupLayout>]| {
            device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                label: Some(label),
                bind_group_layouts: groups,
                immediate_size: 0,
            })
        };
        let pass_pl = pl("limiter.pass", &[Some(&pass_layout)]);
        let limiter_pl = pl("limiter.gain", &[None, Some(&limiter_layout)]);
        let final_pl = pl("limiter.final", &[None, None, Some(&final_layout)]);
        let compute = |label: &str, layout: &wgpu::PipelineLayout, entry: &str| {
            device.create_compute_pipeline(&wgpu::ComputePipelineDescriptor {
                label: Some(label),
                layout: Some(layout),
                module: &module,
                entry_point: Some(entry),
                compilation_options: Default::default(),
                cache: None,
            })
        };
        let measure = compute("limiter.measure", &pass_pl, "vis_flash_measure");
        let update = compute("limiter.update", &pass_pl, "vis_flash_update");
        let limiter = compute("limiter.gain", &limiter_pl, "vis_limiter");
        let final_pipe = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: Some("limiter.final"),
            layout: Some(&final_pl),
            vertex: wgpu::VertexState {
                module: &module,
                entry_point: Some("vis_final_vertex"),
                compilation_options: Default::default(),
                buffers: &[],
            },
            primitive: wgpu::PrimitiveState::default(),
            depth_stencil: None,
            multisample: wgpu::MultisampleState::default(),
            fragment: Some(wgpu::FragmentState {
                module: &module,
                entry_point: Some("vis_final_fragment"),
                compilation_options: Default::default(),
                targets: &[Some(wgpu::ColorTargetState { format, blend: None, write_mask: wgpu::ColorWrites::ALL })],
            }),
            multiview_mask: None,
            cache: None,
        });
        let ub = |label: &str, size: usize| {
            device.create_buffer(&wgpu::BufferDescriptor {
                label: Some(label),
                size: size as u64,
                usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
                mapped_at_creation: false,
            })
        };
        let measure_ub = ub("limiter.measure.params", size_of::<MeasureParams>());
        let limiter_ub = ub("limiter.gain.params", size_of::<LimiterParams>());
        let final_ub = ub("limiter.final.params", size_of::<FinalParams>());
        let partials = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("limiter.partials"),
            size: (CHUNKS * CHUNK_STRIDE * 4) as u64,
            usage: wgpu::BufferUsages::STORAGE,
            mapped_at_creation: false,
        });
        let state_buf = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("limiter.state"),
            contents: bytemuck::bytes_of(&LimiterState::default()),
            usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC | wgpu::BufferUsages::COPY_DST,
        });
        let counters = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("limiter.counters"),
            contents: bytemuck::bytes_of(&[0u32; 4]),
            usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::COPY_SRC,
        });
        let indirect = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("limiter.indirect"),
            contents: bytemuck::bytes_of(&[0u32, 0, 1]),
            usage: wgpu::BufferUsages::STORAGE | wgpu::BufferUsages::INDIRECT,
        });
        let state_tex: [wgpu::Texture; 2] = std::array::from_fn(|i| {
            device.create_texture(&wgpu::TextureDescriptor {
                label: Some(if i == 0 { "flash state 0" } else { "flash state 1" }),
                size: wgpu::Extent3d { width: max_size[0].max(1), height: max_size[1].max(1), depth_or_array_layers: 1 },
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format: wgpu::TextureFormat::Rgba32Uint,
                usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::STORAGE_BINDING,
                view_formats: &[],
            })
        });
        let views: [wgpu::TextureView; 2] = std::array::from_fn(|i| state_tex[i].create_view(&Default::default()));
        let pass_bg: [wgpu::BindGroup; 2] = std::array::from_fn(|set| {
            device.create_bind_group(&wgpu::BindGroupDescriptor {
                label: Some("limiter.pass"),
                layout: &pass_layout,
                entries: &[
                    wgpu::BindGroupEntry { binding: 0, resource: wgpu::BindingResource::TextureView(internal) },
                    wgpu::BindGroupEntry { binding: 1, resource: wgpu::BindingResource::TextureView(&views[set]) },
                    wgpu::BindGroupEntry { binding: 2, resource: wgpu::BindingResource::TextureView(&views[1 - set]) },
                    wgpu::BindGroupEntry { binding: 3, resource: measure_ub.as_entire_binding() },
                    wgpu::BindGroupEntry { binding: 4, resource: partials.as_entire_binding() },
                    wgpu::BindGroupEntry { binding: 5, resource: state_buf.as_entire_binding() },
                    wgpu::BindGroupEntry { binding: 6, resource: counters.as_entire_binding() },
                ],
            })
        });
        let limiter_bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("limiter.gain"),
            layout: &limiter_layout,
            entries: &[
                wgpu::BindGroupEntry { binding: 0, resource: limiter_ub.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 1, resource: partials.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 2, resource: state_buf.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 3, resource: indirect.as_entire_binding() },
            ],
        });
        let final_bg = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("limiter.final"),
            layout: &final_layout,
            entries: &[
                wgpu::BindGroupEntry { binding: 0, resource: wgpu::BindingResource::TextureView(internal) },
                wgpu::BindGroupEntry { binding: 1, resource: final_ub.as_entire_binding() },
                wgpu::BindGroupEntry { binding: 2, resource: state_buf.as_entire_binding() },
            ],
        });
        Self {
            measure,
            limiter,
            update,
            final_pipe,
            measure_ub,
            limiter_ub,
            final_ub,
            state_buf,
            counters,
            indirect,
            pass_bg,
            limiter_bg,
            final_bg,
            set: 0,
            flipped: false,
            driver: LimiterDriver { max_grid: [max_size[0].max(1), max_size[1].max(1)], ..LimiterDriver::new(config) },
            max_size,
        }
    }

    /// Largest render rect this limiter's state covers (the internal texture size).
    pub fn max_size(&self) -> [u32; 2] {
        self.max_size
    }

    /// Encodes the limiter for one frame (uniform uploads + three compute passes; no readback) and returns the
    /// final pass parameters. The driver clamps the grid to the internal texture.
    pub fn encode(&mut self, queue: &wgpu::Queue, encoder: &mut wgpu::CommandEncoder, f: &LimiterFrame) {
        self.encode_timed(queue, encoder, f, None);
    }

    /// `encode`, writing begin/end timestamps of the three passes to `timestamps` indices 0–5 (perf tests).
    pub fn encode_timed(
        &mut self,
        queue: &wgpu::Queue,
        encoder: &mut wgpu::CommandEncoder,
        f: &LimiterFrame,
        timestamps: Option<&wgpu::QuerySet>,
    ) {
        let tw = |i: u32| {
            timestamps.map(|q| wgpu::ComputePassTimestampWrites {
                query_set: q,
                beginning_of_pass_write_index: Some(2 * i),
                end_of_pass_write_index: Some(2 * i + 1),
            })
        };
        queue.write_buffer(&self.final_ub, 0, bytemuck::bytes_of(&f.final_params));
        self.flipped = false;
        if !f.run {
            return;
        }
        queue.write_buffer(&self.measure_ub, 0, bytemuck::bytes_of(&f.measure));
        queue.write_buffer(&self.limiter_ub, 0, bytemuck::bytes_of(&f.limiter));
        let tg = 8 * CHUNK_AXIS;
        {
            let mut p = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor { label: Some("limiter.measure"), timestamp_writes: tw(0) });
            p.set_pipeline(&self.measure);
            p.set_bind_group(0, &self.pass_bg[self.set], &[]);
            p.dispatch_workgroups(tg, tg, 1);
        }
        {
            let mut p = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor { label: Some("limiter.gain"), timestamp_writes: tw(1) });
            p.set_pipeline(&self.limiter);
            p.set_bind_group(1, &self.limiter_bg, &[]);
            p.dispatch_workgroups(1, 1, 1);
        }
        {
            // 0 workgroups unless dimmed (indirect): pass 1's gain-1 state stands otherwise.
            let mut p = encoder.begin_compute_pass(&wgpu::ComputePassDescriptor { label: Some("limiter.update"), timestamp_writes: tw(2) });
            p.set_pipeline(&self.update);
            p.set_bind_group(0, &self.pass_bg[self.set], &[]);
            p.dispatch_workgroups_indirect(&self.indirect, 0);
        }
        self.set = 1 - self.set;
        self.flipped = true;
    }

    /// The command buffer with the last `encode` failed (nothing ran) and the output was presented black: keep
    /// reading the state the failed frame would have replaced, and step the history through a black frame.
    pub fn mark_output_black(&mut self) {
        if self.flipped {
            self.set = 1 - self.set;
            self.flipped = false;
        }
        self.driver.mark_output_black();
    }

    /// Final pass into `target` (the output, cleared first): nearest texel of the render rect, brightness,
    /// blackout, the limiter's gain. The only way the internal image may reach a screen.
    pub fn draw_final(&self, encoder: &mut wgpu::CommandEncoder, target: &wgpu::TextureView) {
        let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("limiter.final"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: target,
                depth_slice: None,
                resolve_target: None,
                ops: wgpu::Operations { load: wgpu::LoadOp::Clear(wgpu::Color::BLACK), store: wgpu::StoreOp::Store },
            })],
            ..Default::default()
        });
        self.record_final(&mut pass);
    }

    /// The final pass's draw inside a render pass the caller opened on the output (e.g. with timestamp writes).
    pub fn record_final(&self, pass: &mut wgpu::RenderPass<'_>) {
        pass.set_pipeline(&self.final_pipe);
        pass.set_bind_group(2, &self.final_bg, &[]);
        pass.draw(0..3, 0..1);
    }

    /// Tests only: the state and counters buffers (to copy for a readback).
    pub fn debug_buffers(&self) -> (&wgpu::Buffer, &wgpu::Buffer) {
        (&self.state_buf, &self.counters)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn layouts_match_the_wgsl_structs() {
        assert_eq!(size_of::<MeasureParams>(), 80);
        assert_eq!(size_of::<LimiterParams>(), 64);
        assert_eq!(size_of::<FinalParams>(), 32);
        assert_eq!(size_of::<LimiterState>(), 208);
    }

    #[test]
    fn render_rect_fits_1080p() {
        assert_eq!(render_rect([1280, 720]), [1280, 720]);
        assert_eq!(render_rect([3840, 2160]), [1920, 1080]);
        assert_eq!(render_rect([2560, 1600]), [1728, 1080]);
        assert_eq!(render_rect([1000, 4000]), [270, 1080]);
        assert_eq!(render_rect([0, 0]), [1, 1]);
    }

    #[test]
    fn detection_is_stricter_only() {
        let d = definition::detection(1.0);
        assert!((d.delta_y - 0.09).abs() < 1e-7);
        assert_eq!(definition::detection(f32::NAN), d);
        let s = definition::detection(0.0);
        assert!((s.delta_y - 0.018).abs() < 1e-7, "clamped to 0.02");
    }

    #[test]
    fn config_cannot_loosen_the_rule() {
        let c = LimiterConfig { flash_cap: 9.0, strobe_flash_cap: 99.0, area_fraction: 0.9 }.validated();
        assert_eq!(c, LimiterConfig { flash_cap: 3.0, strobe_flash_cap: 14.0, area_fraction: 0.25 });
    }

    #[test]
    fn driver_resets_once_and_steps_through_skipped_frames() {
        let mut d = LimiterDriver::new(LimiterConfig::default());
        let c = LimiterControls::default();
        let f0 = d.frame(0.0, [96, 54], [144, 81], &c, false);
        assert_eq!((f0.measure.reset, f0.measure.out_changed), (1, 1));
        let f1 = d.frame(1.0 / 60.0, [96, 54], [144, 81], &c, false);
        assert_eq!((f1.measure.reset, f1.measure.age_step, f1.measure.out_changed), (0, 2, 0));
        let f2 = d.frame(2.0 / 60.0, [96, 54], [144, 81], &c, true);
        assert!(!f2.run);
        assert_eq!(f2.final_params.blackout, 1.0, "a frame without the limiter is black");
        let f3 = d.frame(3.0 / 60.0, [96, 54], [144, 81], &c, false);
        assert_eq!(f3.measure.prev_black, 1);
        assert_eq!(f3.measure.age_step, 4, "ages cover the skipped frame");
        let strobe = LimiterControls { strobe_allowed: true, ..c };
        let f4 = d.frame(4.0 / 60.0, [96, 54], [144, 81], &strobe, false);
        assert_eq!((f4.measure.v_limit, f4.measure.bucket_mode), (25, 1));
        d.mark_output_black();
        let f5 = d.frame(5.0 / 60.0, [96, 54], [144, 81], &c, false);
        assert_eq!(f5.measure.prev_black, 1, "a failed frame counts as black");
        let bright = LimiterControls { brightness: f32::INFINITY, ..c };
        assert_eq!(d.frame(6.0 / 60.0, [96, 54], [144, 81], &bright, false).measure.brightness, 1.0);
        let nan = LimiterControls { brightness: f32::NAN, ..c };
        assert_eq!(d.frame(7.0 / 60.0, [96, 54], [144, 81], &nan, false).measure.brightness, 0.0);
        d.max_grid = [100, 60];
        assert_eq!(d.frame(8.0 / 60.0, [4000, 4000], [144, 81], &c, false).measure.grid, [100, 60]);
    }
}
