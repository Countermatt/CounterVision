//! COUNTERVISION, Rust/wgpu port: development build.
//!
//! ⚠️ NOT FOR AUDIENCES. The flash limiter is ported (golden-matched against the Swift engine, `cv-render`
//! tests) and the display-output rules of CLAUDE.md §3a are in (native drawable, nearest layer filters, the
//! Swift scaled-mode / mirroring / HDR checks), but the on-hardware check of the gig HDMI output (§1b) has not
//! been done and the tap upkeep is untested on the rig. `--output` puts the output borderless on a display, to
//! try that check at home.
//!
//! Usage: `rust/cargo.sh run --release -p countervision [-- options]`
//!   (default)              tap rekordbox (waits for it; the tap is rebuilt when it relaunches or the device changes)
//!   --tap rekordbox|listening|<bundle prefix>   process tap on those apps (macOS 14.2+)
//!   --tap-device <name>    output device to tap (default: DDJ-FLX4 for rekordbox, the system output otherwise;
//!                          `default` = the system output)
//!   --device <name part>   use an input device instead (audio interface, BlackHole…; `default` = default input)
//!   --list-devices         list input devices, output devices and audio processes
//!   --probe <seconds>      audio only, no window: print what the source delivered, then exit
//!   --profile rekordbox|listening|hardcore   clock tempo range (110–220 / 90–180 / 150–260 BPM)
//!   --output external|<index>|<name part>   borderless output on that display (displays are listed at startup);
//!                          back to a window if it disappears, fullscreen again when it returns. The window title
//!                          is hidden there: status changes are printed to the terminal.
//! Keys: Space / T tap tempo · ↑ / ↓ nudge ±10 ms · Backspace reset nudge · 1–4 palette · S speed (rings per beat) · Q quality ·
//!       Esc quit.
//!
//! Live-safety (CLAUDE.md §3a / §4, rt-review 2026-12-04): GPU errors are counted instead of panicking, a lost
//! surface is recreated and a lost device rebuilt, a watchdog re-requests frames if redraws stop, and audio
//! that stops arriving is shown as lost while the visuals keep running on the clock.

mod display;

use cv_audio::classic::BeatTrackerConfiguration;
use cv_core::arbiter::{ArbiterAudio, ClockArbiter, EntryBlock};
use cv_core::clock::{ClockSettings, ClockSource, ClockState, Timebase};
use cv_core::features::AudioFeatures;
use cv_core::music::{MusicInput, MusicTracker};
use cv_core::params::palette_normalized;
use cv_core::tunnel::{self, TunnelState};
use cv_core::uniforms::SceneParams;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::{Duration, Instant};
use winit::application::ApplicationHandler;
use winit::dpi::LogicalSize;
use winit::event::{ElementState, KeyEvent, WindowEvent};
use winit::event_loop::{ActiveEventLoop, ControlFlow, EventLoop};
use winit::keyboard::{Key, NamedKey};
use winit::window::{Window, WindowId};

const TITLE: &str = "COUNTERVISION (Rust dev build) — NOT FOR AUDIENCES";
/// No new frame for this long → the watchdog requests one.
const FRAME_WATCHDOG: Duration = Duration::from_millis(100);
/// No audio snapshot for this long → audio counts as lost.
const AUDIO_TIMEOUT_S: f64 = 0.25;
/// Consecutive surface failures before the whole GPU side is rebuilt.
const REBUILD_AFTER_FAILURES: u32 = 30;
/// Black output after a GPU rebuild (> the limiter's 1.1 s window, with margin for frame latency).
const BLACK_AFTER_REBUILD: Duration = Duration::from_millis(1250);
/// Retry interval while the GPU side can't be rebuilt.
const REBUILD_RETRY: Duration = Duration::from_millis(500);
/// Smallest window (logical points): keeps the render rect from collapsing (a 1080p → few-pixel rect change makes
/// the limiter merge thousands of history texels per thread for one frame).
const MIN_WINDOW: (f64, f64) = (320.0, 180.0);

/// Where the samples come from: an input device (`--device`), or a process tap kept alive by the supervisor.
enum AudioSource {
    Input(cv_audio::Capture),
    Tap(cv_audio::supervisor::TapSupervisor),
}

struct Audio {
    source: AudioSource,
    analyzer: cv_audio::AnalyzerHandle,
}

impl Audio {
    /// Device line for the title / probe (render thread: never blocks).
    fn describe(&self) -> String {
        match &self.source {
            AudioSource::Input(c) => format!("{} ({} Hz)", c.info.device, c.info.sample_rate),
            AudioSource::Tap(t) => t.status.describe().unwrap_or_else(|| "tap".into()),
        }
    }

    /// A warning for the UI, if any.
    fn warning(&self) -> Option<String> {
        use cv_audio::supervisor::TapStatus;
        match &self.source {
            AudioSource::Input(c) => c.warning().map(str::to_string),
            AudioSource::Tap(t) if t.status.stalled() => {
                Some("tap control thread not responding (stuck in Core Audio?): restart the app".to_string())
            }
            AudioSource::Tap(t) => match t.status.status() {
                TapStatus::Running => None,
                s => Some(s.text().to_string()),
            },
        }
    }

    /// Dropped samples + stream errors (input) / dropped samples of all taps (tap).
    fn dropped(&self) -> u64 {
        match &self.source {
            AudioSource::Input(c) => c.dropped() + c.errors(),
            AudioSource::Tap(t) => t.status.dropped.load(Ordering::Relaxed),
        }
    }
}

struct Gfx {
    window: Arc<Window>,
    surface: wgpu::Surface<'static>,
    gpu: cv_render::Gpu,
    config: wgpu::SurfaceConfiguration,
    tunnel: cv_render::TunnelRenderer,
    /// Fixed 1080p internal target (the scene draws into a render rect of it); kept alive for the limiter's views.
    _internal: wgpu::Texture,
    internal_view: wgpu::TextureView,
    /// Flash limiter (CLAUDE.md §1b): the only way the internal image reaches the surface.
    limiter: cv_render::limiter::FlashLimiter,
    /// After a GPU rebuild the new limiter has no history of what was shown: the output stays black for
    /// `BLACK_AFTER_REBUILD` from the first black frame presented (`black_pending` until then), longer than the
    /// 1.1 s budget window, so no flash can straddle the rebuild.
    black_pending: bool,
    black_until: Option<Instant>,
    /// Seconds from acquiring a drawable to it being on screen (frame latency × refresh period).
    present_offset: f64,
    /// The output layer as read back after the last configure (nearest filters set there).
    layer: Option<display::LayerFacts>,
}

impl Gfx {
    /// (Re)configures the surface and sets the layer's filters to nearest. Every configure goes through here: a
    /// recreated surface can come with a new layer with default (linear) filters.
    fn configure(&mut self) {
        self.surface.configure(&self.gpu.device, &self.config);
        self.layer = display::prepare_layer(&self.surface, self.window.scale_factor());
    }
}

/// Builds everything GPU-side for `window` (load time only: shaders and pipelines are compiled here).
fn build_gfx(window: Arc<Window>, rebuilt: bool) -> Result<Gfx, String> {
    let instance = wgpu::Instance::new(wgpu::InstanceDescriptor {
        backends: wgpu::Backends::METAL,
        ..wgpu::InstanceDescriptor::new_without_display_handle()
    });
    let surface = instance
        .create_surface(window.clone())
        .map_err(|e| e.to_string())?;
    let gpu = cv_render::Gpu::new(instance, Some(&surface)).map_err(|e| e.to_string())?;
    let caps = surface.get_capabilities(&gpu.adapter);
    let format = cv_render::pick_output_format(&caps.formats)
        .ok_or_else(|| format!("no non-sRGB 8-bit surface format in {:?}", caps.formats))?;
    let max = gpu.max_texture_side();
    let size = window.inner_size();
    let mut config = surface
        .get_default_config(
            &gpu.adapter,
            size.width.clamp(1, max),
            size.height.clamp(1, max),
        )
        .ok_or("surface not supported by the adapter")?;
    config.format = format;
    config.present_mode = wgpu::PresentMode::Fifo;
    // Explicit, so a future wgpu default can't change how the output is tagged (the WCAG maths assume sRGB).
    config.color_space = wgpu::SurfaceColorSpace::Srgb;
    config.view_formats = vec![];
    surface.configure(&gpu.device, &config);
    let layer = display::prepare_layer(&surface, window.scale_factor());
    let refresh_hz = window
        .current_monitor()
        .and_then(|m| m.refresh_rate_millihertz())
        .map(|mhz| mhz as f64 / 1000.0)
        .filter(|hz| *hz >= 24.0)
        .unwrap_or(60.0);
    let present_offset = config.desired_maximum_frame_latency.max(1) as f64 / refresh_hz;
    use cv_render::limiter::{FlashLimiter, LimiterConfig, INTERNAL_FORMAT, INTERNAL_MAX};
    let tunnel = cv_render::TunnelRenderer::new(&gpu.device, INTERNAL_FORMAT);
    let internal = gpu.device.create_texture(&wgpu::TextureDescriptor {
        label: Some("internal"),
        size: wgpu::Extent3d { width: INTERNAL_MAX[0], height: INTERNAL_MAX[1], depth_or_array_layers: 1 },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: INTERNAL_FORMAT,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING,
        view_formats: &[],
    });
    let internal_view = internal.create_view(&Default::default());
    let limiter = FlashLimiter::new(&gpu.device, &internal_view, INTERNAL_MAX, format, LimiterConfig::default());
    Ok(Gfx {
        window,
        surface,
        gpu,
        config,
        tunnel,
        _internal: internal,
        internal_view,
        limiter,
        black_pending: rebuilt,
        black_until: None,
        present_offset,
        layer,
    })
}

#[derive(Default)]
struct Health {
    surface_lost: u32,
    skipped: u64,
    failures_in_a_row: u32,
    rebuilds: u32,
    audio_lost: bool,
}

struct App {
    epoch: Instant,
    gfx: Option<Gfx>,
    /// The output window, kept outside `Gfx` so a failed GPU rebuild can be retried (and the window stays open).
    window: Option<Arc<Window>>,
    next_rebuild: Instant,
    audio: Option<Audio>,
    audio_status: String,
    last_audio_t: f64,
    clock: ClockArbiter,
    /// Clock profile name for the title (rekordbox / listening / hardcore).
    profile: &'static str,
    tracker: MusicTracker,
    scene: TunnelState,
    features: AudioFeatures,
    /// Newest snapshot exactly as the analyser published it (the clock arbiter's input; `features` is decayed to
    /// silence for the visuals when audio is lost). None until the first snapshot.
    clock_features: Option<AudioFeatures>,
    /// Normalised (0–1) tunnel parameters, as the control layer holds them.
    params_n: [f32; 10],
    quality: u32,
    frame: u64,
    last_t: f64,
    last_frame_at: Instant,
    last_title: f64,
    health: Health,
    fatal: Option<String>,
    output: OutputCheck,
    /// Last status printed to the terminal (printed on change only).
    last_status: String,
}

/// Output placement and pixel-exactness state (CLAUDE.md §3a, port of the Swift `OutputController` checks).
#[derive(Default)]
struct OutputCheck {
    /// `--output` spec; None = a normal window.
    spec: Option<String>,
    /// Display we are fullscreen on.
    on: Option<u32>,
    /// (display id, current mode) → native mode, refreshed when either changes (copying every mode is not free).
    native: Option<NativeCache>,
    issue: Option<cv_render::output_pixels::OutputPixelIssue>,
    display: display::DisplayFacts,
    /// Logged state, to print changes only.
    logged: Option<String>,
    next: Option<Instant>,
    /// Re-check at the next `about_to_wait` (resize, scale change, surface reconfigured).
    dirty: bool,
    /// Monitors were listed once.
    listed: bool,
}

/// (display id, current mode pixels, native mode found for them).
type NativeCache = (u32, Option<(u32, u32)>, Option<cv_render::output_pixels::NativeMode>);

/// One-second cadence of the output check (also catches mode changes made in System Settings, which send no event).
const OUTPUT_CHECK: Duration = Duration::from_secs(1);

impl App {
    fn now(&self) -> f64 {
        self.epoch.elapsed().as_secs_f64()
    }

    /// App seconds → the arbiter's host ticks (ns, offset by 1 s so a real time is never the "never" value 0).
    fn ticks(t: f64) -> u64 {
        if t.is_finite() {
            Timebase::NANOS.host(t + 1.0)
        } else {
            0
        }
    }

    /// Audio: take the newest snapshot; if none arrived for a while, treat the input as lost and let the
    /// envelopes fall to silence (never freeze on the last values).
    fn poll_audio(&mut self, t: f64) {
        let mut got = false;
        if let Some(a) = self.audio.as_mut() {
            while let Ok(f) = a.analyzer.features.pop() {
                self.features = f; // counters are cumulative: the newest snapshot carries every onset
                self.clock_features = Some(f);
                got = true;
            }
        }
        if got {
            self.last_audio_t = t;
            self.health.audio_lost = false;
        } else if self.audio.is_some() && t - self.last_audio_t > AUDIO_TIMEOUT_S {
            self.health.audio_lost = true;
            let f = &mut self.features;
            f.silent = true;
            f.kick = 0.0;
            f.snare = 0.0;
            f.hat = 0.0;
            for v in [
                &mut f.sub,
                &mut f.low,
                &mut f.mid,
                &mut f.high,
                &mut f.air,
                &mut f.rms,
                &mut f.peak,
            ] {
                *v *= 0.9;
            }
        }
    }

    /// Drops the GPU side and builds a new one; on failure `gfx` stays `None` and `about_to_wait` / `render` retry
    /// every `REBUILD_RETRY` (the window stays open, black).
    fn rebuild_gfx(&mut self) {
        drop(self.gfx.take());
        let Some(window) = self.window.clone() else { return };
        if Instant::now() < self.next_rebuild {
            return;
        }
        self.next_rebuild = Instant::now() + REBUILD_RETRY;
        self.health.rebuilds += 1;
        match build_gfx(window, true) {
            Ok(g) => {
                self.health.failures_in_a_row = 0;
                g.window.request_redraw();
                self.gfx = Some(g);
                self.output.dirty = true;
            }
            Err(e) => eprintln!("GPU rebuild failed: {e} (retrying in {} ms)", REBUILD_RETRY.as_millis()),
        }
    }

    fn render(&mut self) {
        self.last_frame_at = Instant::now();
        // Drain the audio snapshots first, even if no frame is acquired below (occluded window, timeouts): the
        // features ring must never fill with old snapshots.
        let t0 = self.now();
        self.poll_audio(t0);
        let needs_rebuild = match self.gfx.as_ref() {
            Some(g) => {
                g.gpu.lost.load(Ordering::Relaxed)
                    || self.health.failures_in_a_row >= REBUILD_AFTER_FAILURES
            }
            None => self.window.is_some(),
        };
        if needs_rebuild {
            self.rebuild_gfx();
        }
        let Some(g) = self.gfx.as_mut() else { return };

        // Acquire first (this blocks on vsync with Fifo), then read the clock: the beat drawn is the beat
        // at presentation, not at the start of the wait. Uniforms are written only for a frame we got.
        let frame = match g.surface.get_current_texture() {
            wgpu::CurrentSurfaceTexture::Success(f)
            | wgpu::CurrentSurfaceTexture::Suboptimal(f) => {
                self.health.failures_in_a_row = 0;
                f
            }
            wgpu::CurrentSurfaceTexture::Outdated => {
                g.configure();
                self.output.dirty = true;
                self.health.failures_in_a_row += 1;
                return;
            }
            wgpu::CurrentSurfaceTexture::Lost => {
                // A lost surface must be recreated, not just reconfigured.
                self.health.surface_lost += 1;
                self.health.failures_in_a_row += 1;
                match g.gpu.instance.create_surface(g.window.clone()) {
                    Ok(s) => {
                        g.surface = s;
                        g.configure();
                        self.output.dirty = true;
                    }
                    Err(e) => eprintln!("surface recreate failed: {e}"),
                }
                return;
            }
            _ => {
                // Timeout / occluded / validation: skip, counted and shown in the title.
                self.health.skipped += 1;
                self.health.failures_in_a_row += 1;
                return;
            }
        };
        let t = self.now();
        let dt = (t - self.last_t).clamp(0.0, 0.1);
        self.last_t = t;
        self.poll_audio(t);
        let Some(g) = self.gfx.as_mut() else { return };
        // Audio beat tracker → clock arbiter (port of the Swift `ClockArbiter`), sampled at presentation time.
        // It gets the newest real snapshot with its own time and judges staleness itself (0.5 s, like Swift); no
        // snapshot yet / no audio = default input (host time 0, never fresh).
        let a = match &self.clock_features {
            Some(f) => ArbiterAudio {
                host_time: Self::ticks(f.time),
                bpm: f.audio_bpm,
                beat_host_time: if f.audio_beat_time.is_finite() {
                    Self::ticks(f.audio_beat_time)
                } else {
                    0
                },
                confidence: f.audio_confidence,
                beat_locked: f.audio_locked,
                coasting: f.audio_coasting,
                grid_epoch: f.audio_grid_epoch,
                kick_confirmed: f.audio_kick_confirmed,
                kick_shaped_since_seed: f.audio_kick_shaped,
                kick_count: f.kick_count,
                silent: f.silent,
            },
            None => ArbiterAudio::default(),
        };
        let clock = self.clock.step(Self::ticks(t + g.present_offset), &a);
        let out = [g.config.width, g.config.height];
        let rect = cv_render::limiter::render_rect(out);
        let size = (rect[0], rect[1]);
        let mapped: [f32; 10] = std::array::from_fn(|i| tunnel::PARAMS[i].map(self.params_n[i]));
        let music = self.tracker.update(
            MusicInput {
                beat: clock.beat,
                bpm: clock.bpm,
                quantum: clock.quantum,
                dt,
                frame_index: self.frame,
                scene_time: t,
            },
            &self.features,
        );
        let u = self
            .scene
            .update(clock.beat, clock.quantum, clock.bpm, &mapped, &self.tracker);
        let fu = cv_render::frame_uniforms(&clock, &self.features, t, dt, size, self.quality, t);
        g.tunnel.write(
            &g.gpu.queue,
            &fu,
            &SceneParams::from_values(&mapped),
            &music,
            &u,
        );
        let view = frame.texture.create_view(&Default::default());
        let mut enc = g.gpu.device.create_command_encoder(&Default::default());
        g.tunnel.draw_rect(&mut enc, &g.internal_view, Some(rect));
        if g.black_until.is_some_and(|b| Instant::now() >= b) {
            g.black_until = None;
        }
        let controls = cv_render::limiter::LimiterControls {
            blackout: g.black_pending || g.black_until.is_some(),
            ..Default::default()
        };
        // GPU errors are reported synchronously by the failing call (native wgpu). An invalid encoder submits
        // nothing and the drawable is presented cleared to black: the limiter must count that black frame.
        let errors_before = g.gpu.errors.load(Ordering::Relaxed);
        let lf = g.limiter.driver.frame(t, rect, out, &controls, false);
        g.limiter.encode(&g.gpu.queue, &mut enc, &lf);
        g.limiter.draw_final(&mut enc, &view);
        g.gpu.queue.submit([enc.finish()]);
        if g.gpu.errors.load(Ordering::Relaxed) != errors_before {
            g.limiter.mark_output_black();
        }
        g.window.pre_present_notify();
        g.gpu.queue.present(frame);
        if g.black_pending {
            g.black_pending = false;
            g.black_until = Some(Instant::now() + BLACK_AFTER_REBUILD);
        }
        self.frame += 1;

        if t - self.last_title > 0.5 {
            self.last_title = t;
            self.update_title(&clock);
            self.print_status();
        }
    }

    /// Status in the window title, twice a second (main thread; formatting is fine here in a dev build).
    fn update_title(&self, clock: &ClockState) {
        let Some(g) = self.gfx.as_ref() else { return };
        let d = self.clock.diagnostics();
        let mut src = match clock.source {
            ClockSource::Audio if clock.locked => "audio, locked".to_string(),
            ClockSource::Audio => "audio".to_string(),
            ClockSource::Tap => "tap".to_string(),
            ClockSource::FreeRun if d.audio_tempo_only => "audio tempo only".to_string(),
            ClockSource::FreeRun if clock.coasting => {
                format!("coasting {:.0} s", clock.coasting_seconds)
            }
            _ => "internal".to_string(),
        };
        // Why audio isn't driving (the Swift operator UI's entry-block line).
        let why = match d.audio_entry_blocked {
            EntryBlock::None | EntryBlock::Stale => "",
            EntryBlock::Coasting => "tracker coasting",
            EntryBlock::NotLocked => "not locked",
            EntryBlock::Step => "tempo change pending",
            EntryBlock::Octave => "octave flip pending",
            EntryBlock::Grid => "grid settling",
            EntryBlock::Kick => "waiting for kicks",
        };
        if !why.is_empty() && clock.source != ClockSource::Audio {
            src = format!("{src}; {why}");
        }
        if d.user_offset_ms != 0.0 {
            src = format!("{src}; nudge {:+.0} ms", d.user_offset_ms);
        }
        let bpm = clock.bpm;
        let profile = self.profile;
        let audio = match &self.audio {
            Some(a) if self.health.audio_lost => {
                format!("AUDIO LOST{}", a.warning().map(|w| format!(" · {w}")).unwrap_or_default())
            }
            Some(a) => format!(
                "{} · {} · kicks {} · {}{}",
                a.describe(),
                tracker_status(&self.features),
                self.features.kick_count,
                if self.features.silent {
                    "silent"
                } else {
                    "signal"
                },
                match (a.warning(), a.dropped()) {
                    (Some(w), _) => format!(" · {w}"),
                    (None, 0) => String::new(),
                    (None, n) => format!(" · {n} dropped/errors"),
                }
            ),
            None => self.audio_status.clone(),
        };
        let h = &self.health;
        let gpu_errors = g.gpu.errors.load(Ordering::Relaxed);
        let gpu = if gpu_errors + h.skipped + h.surface_lost as u64 + h.rebuilds as u64 == 0 {
            String::new()
        } else {
            format!(
                " · GPU errors {gpu_errors}, skipped {}, surface lost {}, rebuilds {}",
                h.skipped, h.surface_lost, h.rebuilds
            )
        };
        let output = self.output_status().map(|o| format!(" · {o}")).unwrap_or_default();
        g.window.set_title(&format!(
            "{TITLE} · {bpm:.1} BPM ({src}) · {profile} · {audio}{gpu}{output}"
        ));
    }

    /// Output warnings: pixel exactness (Swift severities: fullscreen = audience), mirroring, HDR.
    fn output_status(&self) -> Option<String> {
        use cv_render::output_pixels::{Severity, line};
        let o = &self.output;
        let audience = o.on.is_some();
        let mut parts = vec![];
        if let Some((sev, text)) = line(o.issue, audience) {
            let tag = match sev {
                Severity::Fail => "OUTPUT FAIL",
                Severity::Warn => "OUTPUT WARN",
                Severity::Info => "output",
            };
            parts.push(format!("{tag}: {text}"));
        }
        if o.display.mirrored {
            parts.push("display mirroring is on: turn it off (the output must be pixel-exact)".into());
        }
        if audience && o.display.edr {
            parts.push("HDR / EDR is on for the output display: turn it off (flash limiter accuracy)".into());
        }
        (!parts.is_empty()).then(|| parts.join(" · "))
    }

    /// Status that matters when the title is hidden (borderless output): printed to the terminal on change.
    fn print_status(&mut self) {
        let audio = match &self.audio {
            Some(a) if self.health.audio_lost => format!("AUDIO LOST{}", a.warning().map(|w| format!(" · {w}")).unwrap_or_default()),
            Some(a) => a.warning().unwrap_or_default(),
            None => self.audio_status.clone(),
        };
        let gpu = self.gfx.as_ref().map_or(0, |g| g.gpu.errors.load(Ordering::Relaxed));
        let h = &self.health;
        let mut parts = vec![];
        if !audio.is_empty() {
            parts.push(audio);
        }
        if gpu + h.skipped + u64::from(h.surface_lost) + u64::from(h.rebuilds) > 0 {
            parts.push(format!("GPU errors {gpu}, skipped {}, surface lost {}, rebuilds {}", h.skipped, h.surface_lost, h.rebuilds));
        }
        if let Some(o) = self.output_status() {
            parts.push(o);
        }
        let s = if parts.is_empty() { "ok".to_string() } else { parts.join(" · ") };
        if s != self.last_status {
            eprintln!("[status] {s}");
            self.last_status = s;
        }
    }

    /// Output placement (`--output`, hot-plug) and the pixel-exactness check. Main thread, once a second or on
    /// resize / scale / surface changes; never inside `render`.
    fn check_output(&mut self, el: &ActiveEventLoop) {
        use cv_render::output_pixels::{OutputPixelFacts, OutputPixelIssue, describe, issue};
        self.output.dirty = false;
        self.output.next = Some(Instant::now() + OUTPUT_CHECK);
        let Some(window) = self.window.clone() else { return };
        let monitors: Vec<_> = el.available_monitors().collect();
        if !self.output.listed {
            self.output.listed = true;
            eprintln!("displays:");
            for (i, m) in monitors.iter().enumerate() {
                eprintln!("{}", display::describe(i, m));
            }
        }
        // Placement: fullscreen on the `--output` display while it is there, a normal window otherwise.
        use winit::platform::macos::MonitorHandleExtMacOS;
        let target = self.output.spec.as_deref().and_then(|s| display::find_output(&monitors, s));
        match (&target, self.output.on) {
            (Some(m), on) => {
                let covers = window.inner_size() == m.size();
                if (on != Some(m.native_id()) || !covers) && display::place_fullscreen(&window, m) {
                    if on != Some(m.native_id()) {
                        eprintln!(
                            "output: borderless on {} (NOT FOR AUDIENCES: the on-hardware HDMI check of CLAUDE.md §1b is still to do; Esc quits)",
                            m.name().unwrap_or_default()
                        );
                    }
                    self.output.on = Some(m.native_id());
                    self.output.dirty = true;
                }
            }
            (None, Some(_)) => {
                eprintln!("output: display gone, back to a window (fullscreen again when it returns)");
                display::place_windowed(&window);
                self.output.on = None;
                self.output.dirty = true;
            }
            (None, None) => {
                if let Some(spec) = self.output.spec.as_deref()
                    && self.output.logged.is_none()
                {
                    eprintln!("output: no display matches \"{spec}\" (waiting for it, windowed meanwhile)");
                }
            }
        }
        let Some(monitor) = target.or_else(|| window.current_monitor()) else { return };
        let Some(g) = self.gfx.as_mut() else { return };
        // Re-asserted every check: costs two property sets and keeps the filters nearest whatever happened.
        g.layer = display::prepare_layer(&g.surface, g.window.scale_factor());
        let Some(layer) = g.layer.clone() else { return };
        let df = display::display_facts(&monitor);
        let native = match self.output.native {
            Some((id, mode, n)) if id == df.id && mode == df.mode_pixels => n,
            _ => {
                let n = display::native_mode(df.id);
                self.output.native = Some((df.id, df.mode_pixels, n));
                n
            }
        };
        let facts = OutputPixelFacts {
            drawable: layer.drawable,
            window_pixels: layer.expected,
            screen_pixels: df.screen_pixels,
            mode_pixels: df.mode_pixels,
            native,
            fullscreen: self.output.on.is_some(),
        };
        let found = issue(&facts);
        // A drawable that doesn't match the layer's backing pixels is re-synced (Swift "re-syncing"): to the
        // layer's own measure in a window; in fullscreen a window not covering the screen is placed again.
        if let Some(OutputPixelIssue::DrawableMismatch { expected, .. }) = found {
            let max = g.gpu.max_texture_side();
            if expected == layer.expected && expected.0 <= max && expected.1 <= max {
                g.config.width = expected.0;
                g.config.height = expected.1;
                g.configure();
            } else if self.output.on.is_some() {
                self.output.on = None; // placed again at the next check
            }
            // No `dirty` here: a mismatch that persists is re-tried at the 1 s cadence, never every loop pass.
        }
        self.output.issue = found;
        self.output.display = df;
        // Logged on changes only, with Swift's fields, so the §1b check reads the same.
        let native_s = native.map_or("unknown".to_string(), |n| format!("{}×{}{}", n.size.0, n.size.1, if n.flagged { "" } else { " (guessed)" }));
        let mut log = format!(
            "output layer: drawable {}×{} contentsScale {} native {native_s} mag {} min {} drawable timeout {}{}",
            layer.drawable.0,
            layer.drawable.1,
            layer.contents_scale,
            layer.mag,
            layer.min,
            if layer.drawable_timeout { "on" } else { "OFF" },
            if self.output.on.is_some() { " (fullscreen)" } else { " (window)" }
        );
        if let Some(i) = &found {
            log.push_str(&format!("\noutput not pixel-exact: {}", describe(i)));
        }
        if self.output.logged.as_deref() != Some(log.as_str()) {
            eprintln!("{log}");
            self.output.logged = Some(log);
        }
    }

    fn key(&mut self, el: &ActiveEventLoop, ev: &KeyEvent) {
        // Key autorepeat is ignored: a held Space would tap at the repeat rate (→ 300 BPM), a held ↑/↓ would nudge
        // faster than the ±8 % slew absorbs.
        if ev.state != ElementState::Pressed || ev.repeat {
            return;
        }
        let t = self.now();
        match &ev.logical_key {
            Key::Named(NamedKey::Escape) => el.exit(),
            Key::Named(NamedKey::Space) => self.clock.tap(Self::ticks(t)),
            // Nudge (Swift `ClockCommand.nudge`): visuals 10 ms earlier / later, slewed; Backspace resets.
            Key::Named(NamedKey::ArrowUp) => self.clock.nudge(10.0),
            Key::Named(NamedKey::ArrowDown) => self.clock.nudge(-10.0),
            Key::Named(NamedKey::Backspace) => self.clock.reset_nudge(),
            Key::Character(c) => match c.as_str() {
                "t" | "T" => self.clock.tap(Self::ticks(t)),
                "1" => self.params_n[0] = palette_normalized(0),
                "2" => self.params_n[0] = palette_normalized(1),
                "3" => self.params_n[0] = palette_normalized(2),
                "4" => self.params_n[0] = palette_normalized(3),
                "s" | "S" => {
                    // speed: 4 steps → normalised 0, 1/3, 2/3, 1
                    let step = (self.params_n[2] * 3.0).round() as u32;
                    self.params_n[2] = ((step + 1) % 4) as f32 / 3.0;
                }
                "q" | "Q" => self.quality = (self.quality + 2) % 3, // 2 → 1 → 0 → 2
                _ => {}
            },
            _ => {}
        }
    }
}

impl ApplicationHandler for App {
    fn resumed(&mut self, el: &ActiveEventLoop) {
        if self.gfx.is_some() {
            return;
        }
        let attrs = Window::default_attributes()
            .with_title(TITLE)
            .with_inner_size(LogicalSize::new(1280.0, 720.0))
            .with_min_inner_size(LogicalSize::new(MIN_WINDOW.0, MIN_WINDOW.1));
        let made = el.create_window(attrs).map_err(|e| e.to_string()).and_then(|w| {
            let w = Arc::new(w);
            self.window = Some(w.clone());
            build_gfx(w, false)
        });
        match made {
            Ok(g) => {
                g.window.request_redraw();
                self.gfx = Some(g);
            }
            Err(e) => {
                self.fatal = Some(e);
                el.exit();
            }
        }
    }

    fn window_event(&mut self, el: &ActiveEventLoop, _id: WindowId, event: WindowEvent) {
        match event {
            WindowEvent::CloseRequested => el.exit(),
            WindowEvent::Resized(s) => {
                if let Some(g) = self.gfx.as_mut() {
                    // Clamp to the device limit: a window stretched past it would fail to configure.
                    let max = g.gpu.max_texture_side();
                    g.config.width = s.width.clamp(1, max);
                    g.config.height = s.height.clamp(1, max);
                    g.configure();
                }
                self.output.dirty = true;
            }
            WindowEvent::ScaleFactorChanged { .. } | WindowEvent::Moved(_) => self.output.dirty = true,
            WindowEvent::KeyboardInput { event, .. } => self.key(el, &event),
            WindowEvent::RedrawRequested => {
                self.render();
                if let Some(g) = &self.gfx {
                    g.window.request_redraw();
                }
            }
            _ => {}
        }
    }

    /// Watchdog (CLAUDE.md §3a): if the redraw chain stopped (dropped redraw, occlusion, display change),
    /// ask for a frame again. The loop always wakes at least every 50 ms.
    fn about_to_wait(&mut self, el: &ActiveEventLoop) {
        if self.output.dirty || self.output.next.is_none_or(|n| Instant::now() >= n) {
            self.check_output(el);
        }
        if let Some(w) = &self.window
            && self.last_frame_at.elapsed() > FRAME_WATCHDOG
        {
            // Also while `gfx` is None: `render` retries the GPU rebuild.
            w.request_redraw();
        }
        el.set_control_flow(ControlFlow::WaitUntil(
            Instant::now() + Duration::from_millis(50),
        ));
    }
}

/// Beat tracker state for the title / probe.
fn tracker_status(f: &AudioFeatures) -> String {
    if f.audio_locked {
        format!(
            "tracker {:.1} BPM {} conf {:.2}",
            f.audio_bpm,
            if f.audio_kick_confirmed {
                "kick-confirmed"
            } else {
                "locked (tempo only)"
            },
            f.audio_confidence
        )
    } else if f.audio_coasting && f.audio_bpm > 0.0 {
        format!("tracker coasting {:.1} BPM", f.audio_bpm)
    } else {
        "tracker searching".to_string()
    }
}

fn bundles_for(name: &str) -> Vec<String> {
    match name.to_lowercase().as_str() {
        "rekordbox" => cv_audio::tap::REKORDBOX_BUNDLES
            .iter()
            .map(|s| s.to_string())
            .collect(),
        "listening" | "spotify" | "browser" => cv_audio::tap::LISTENING_BUNDLES
            .iter()
            .map(|s| s.to_string())
            .collect(),
        other => vec![other.to_string()],
    }
}

/// `--device` → that input device (`--device default`: the default input); otherwise a supervised tap on
/// `--tap` (default rekordbox), which waits for the app if it isn't running. Never an implicit microphone (the
/// Swift app never falls back to a built-in mic either: a paused deck must not make the visuals follow the room).
fn choose_source(
    tap: Option<String>,
    tap_device: Option<String>,
    device: Option<String>,
) -> cv_audio::Source {
    if let Some(d) = device {
        return cv_audio::Source::Input((d != "default").then_some(d));
    }
    let app = tap.as_deref().unwrap_or("rekordbox");
    // Device to tap (Swift `tapDeviceMatch`): the FLX4 for rekordbox, so an unplugged controller reads "device
    // missing" instead of tapping the speakers; the default output otherwise. `--tap-device default` = default output.
    let device = match tap_device.as_deref() {
        Some("default") => None,
        Some(d) => Some(d.to_string()),
        None if app == "rekordbox" => Some("DDJ-FLX4".to_string()),
        None => None,
    };
    cv_audio::Source::Tap { bundles: bundles_for(app), device }
}

/// Starts the analysis thread and the source: an input device sends one session; a tap runs under the supervisor,
/// which sends a new session each time it (re)builds the tap.
fn start_audio(
    source: &cv_audio::Source,
    epoch: Instant,
    tracker: BeatTrackerConfiguration,
) -> Result<Audio, String> {
    let (tx, rx) = std::sync::mpsc::channel();
    let analyzer = cv_audio::spawn_analyzer(rx, epoch, tracker).map_err(|e| format!("analysis thread failed: {e}"))?;
    let source = match source {
        cv_audio::Source::Input(name) => {
            let (capture, samples) = cv_audio::start_capture(name.as_deref()).map_err(|e| e.to_string())?;
            tx.send(cv_audio::AudioSession {
                samples,
                sample_rate: capture.info.sample_rate,
                drops: capture.drop_probe(),
                continuous: false,
            })
            .map_err(|e| e.to_string())?;
            eprintln!(
                "audio: {} ({} Hz). Input devices need the Microphone permission for your terminal.",
                capture.info.device, capture.info.sample_rate
            );
            AudioSource::Input(capture)
        }
        cv_audio::Source::Tap { bundles, device } => {
            eprintln!(
                "audio: tap on {} (kept alive: rebuilt when the app relaunches or the device changes). Taps need \
                 Screen & System Audio Recording › System Audio Recording Only for your terminal.",
                bundles.join("|")
            );
            AudioSource::Tap(
                cv_audio::supervisor::spawn_tap_supervisor(bundles.clone(), device.clone(), tx)
                    .map_err(|e| format!("tap control thread failed: {e}"))?,
            )
        }
    };
    Ok(Audio { source, analyzer })
}

fn list_devices() {
    println!("Input devices (--device):");
    for d in cv_audio::list_input_devices() {
        println!("  {d}");
    }
    println!("Output devices (--tap-device):");
    for d in cv_audio::tap::output_devices() {
        println!("  {}  [{}]", d.name, d.uid);
    }
    println!("Audio processes (--tap <bundle prefix>):");
    let mut b: Vec<String> = cv_audio::tap::processes()
        .into_iter()
        .map(|p| p.bundle_id)
        .filter(|b| !b.is_empty())
        .collect();
    b.sort();
    b.dedup();
    for x in b {
        println!("  {x}");
    }
}

/// Audio-only check: runs the source for `secs` seconds and prints counters every second.
fn probe(audio: Option<Audio>, secs: f64) {
    let Some(mut a) = audio else {
        eprintln!("probe: no audio source");
        std::process::exit(2);
    };
    let start = Instant::now();
    let mut last = AudioFeatures {
        silent: true,
        ..Default::default()
    };
    let mut snapshots = 0u64;
    while start.elapsed().as_secs_f64() < secs {
        std::thread::sleep(Duration::from_millis(1000));
        while let Ok(f) = a.analyzer.features.pop() {
            last = f;
            snapshots += 1;
        }
        let tap = match &a.source {
            AudioSource::Tap(t) => format!(
                " · {} · taps {} · callbacks {} · non-zero samples {}",
                a.describe(),
                t.status.sessions.load(Ordering::Relaxed),
                t.status.callbacks.load(Ordering::Relaxed),
                t.status.nonzero.load(Ordering::Relaxed)
            ),
            AudioSource::Input(_) => format!(" · {}", a.describe()),
        };
        println!(
            "{:4.1}s · snapshots {snapshots} · {} · rms {:.3} low {:.2} · kicks {} snares {} hats {} · {}{tap}{}",
            start.elapsed().as_secs_f64(),
            tracker_status(&last),
            last.rms,
            last.low,
            last.kick_count,
            last.snare_count,
            last.hat_count,
            if last.silent { "silent" } else { "signal" },
            a.warning().map(|w| format!(" · {w}")).unwrap_or_default()
        );
    }
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let arg = |flag: &str| {
        args.iter()
            .position(|a| a == flag)
            .and_then(|i| args.get(i + 1))
            .cloned()
    };
    if args.iter().any(|a| a == "--list-devices") {
        list_devices();
        return;
    }
    let source = choose_source(arg("--tap"), arg("--tap-device"), arg("--device"));
    // Clock profile: --profile rekordbox|listening|hardcore; default listening for `--tap listening`, else rekordbox.
    let profile_arg = arg("--profile").or_else(|| {
        arg("--tap")
            .filter(|t| matches!(t.as_str(), "listening" | "spotify" | "browser"))
            .map(|_| "listening".into())
    });
    // The beat tracker's prior and the clock's preferred range change together (as in the Swift app).
    let (profile, settings, tracker): (&'static str, ClockSettings, BeatTrackerConfiguration) =
        match profile_arg.as_deref() {
            Some("listening") => (
                "listening",
                ClockSettings::listening(),
                BeatTrackerConfiguration {
                    preferred_range: (90.0, 180.0),
                    ..Default::default()
                },
            ),
            Some("hardcore") => (
                "hardcore 150-260",
                ClockSettings::rekordbox_hardcore(),
                BeatTrackerConfiguration::hardcore(),
            ),
            _ => (
                "rekordbox",
                ClockSettings::rekordbox(),
                BeatTrackerConfiguration::default(),
            ),
        };
    eprintln!("audio source: {source:?}");
    let epoch = Instant::now();

    // No audio is not fatal: visuals run on the internal clock (tap to sync).
    let (audio, audio_status) = match start_audio(&source, epoch, tracker) {
        Ok(a) => (Some(a), String::new()),
        Err(e) => (None, format!("no audio ({e})")),
    };
    if audio.is_none() {
        eprintln!("{audio_status}");
    }

    if let Some(secs) = arg("--probe").and_then(|s| s.parse::<f64>().ok()) {
        probe(audio, secs);
        return;
    }

    let event_loop = match EventLoop::new() {
        Ok(el) => el,
        Err(e) => {
            eprintln!("cannot create the event loop: {e}");
            std::process::exit(1);
        }
    };
    event_loop.set_control_flow(ControlFlow::WaitUntil(
        Instant::now() + Duration::from_millis(50),
    ));
    let mut app = App {
        epoch,
        gfx: None,
        window: None,
        next_rebuild: Instant::now(),
        audio,
        audio_status,
        last_audio_t: 0.0,
        clock: ClockArbiter::new(settings, Timebase::NANOS),
        profile,
        tracker: MusicTracker::new(),
        scene: TunnelState::default(),
        features: AudioFeatures {
            silent: true,
            ..Default::default()
        },
        clock_features: None,
        params_n: tunnel::PARAMS.map(|p| p.default),
        quality: 2,
        frame: 0,
        last_t: 0.0,
        last_frame_at: Instant::now(),
        last_title: 0.0,
        health: Health::default(),
        fatal: None,
        output: OutputCheck { spec: arg("--output"), ..Default::default() },
        last_status: String::new(),
    };
    if let Err(e) = event_loop.run_app(&mut app) {
        eprintln!("event loop error: {e}");
    }
    if let Some(e) = app.fatal {
        eprintln!("could not start: {e}");
        std::process::exit(1);
    }
}
