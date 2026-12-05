//! Input capture with cpal (CoreAudio on macOS).

use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use rtrb::{Consumer, RingBuffer};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

#[derive(Debug)]
pub enum AudioError {
    NoDevice(String),
    Unsupported(String),
    Stream(String),
    /// `AudioDeviceStart` did not return in time (macOS waiting for a permission decision). The session was
    /// parked (leaked on purpose); retrying piles up more of them, so callers cap the attempts.
    StartBlocked(String),
}

impl std::fmt::Display for AudioError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            AudioError::NoDevice(e) => write!(f, "no audio input: {e}"),
            AudioError::Unsupported(e) => write!(f, "unsupported audio input: {e}"),
            AudioError::Stream(e) => write!(f, "audio stream failed: {e}"),
            AudioError::StartBlocked(e) => write!(f, "audio start blocked: {e}"),
        }
    }
}

impl std::error::Error for AudioError {}

#[derive(Clone, Debug)]
pub struct CaptureInfo {
    pub device: String,
    pub sample_rate: u32,
    pub channels: u16,
}

enum Keep {
    Input { _stream: cpal::Stream, dropped: Arc<AtomicU64>, errors: Arc<AtomicU64> },
    #[cfg(target_os = "macos")]
    Tap(crate::tap::TapSession),
}

/// A running capture (input device or process tap). Keep it alive (on the thread that created it) for as
/// long as audio is needed; dropping it stops the audio.
pub struct Capture {
    keep: Keep,
    pub info: CaptureInfo,
    /// Rolling 2 s health window for taps (main thread only).
    window: std::cell::Cell<HealthWindow>,
}

#[derive(Clone, Copy)]
struct HealthWindow {
    at: std::time::Instant,
    callbacks: u64,
    nonzero: u64,
    missing: u64,
    verdict: Option<&'static str>,
}

impl HealthWindow {
    fn new() -> Self {
        Self { at: std::time::Instant::now(), callbacks: 0, nonzero: 0, missing: 0, verdict: None }
    }
}

impl Capture {
    /// Samples dropped because the analysis thread fell behind (ring full).
    pub fn dropped(&self) -> u64 {
        match &self.keep {
            Keep::Input { dropped, .. } => dropped.load(Ordering::Relaxed),
            #[cfg(target_os = "macos")]
            Keep::Tap(t) => t.stats.dropped(),
        }
    }

    /// A thread-safe reader of the exact count of samples the IO callback dropped (ring full), for the analysis
    /// thread (`spawn_analyzer`). Built once at setup.
    pub fn drop_probe(&self) -> Box<dyn Fn() -> u64 + Send> {
        match &self.keep {
            Keep::Input { dropped, .. } => {
                let d = dropped.clone();
                Box::new(move || d.load(Ordering::Relaxed))
            }
            #[cfg(target_os = "macos")]
            Keep::Tap(t) => {
                let s = t.stats.clone();
                Box::new(move || s.dropped())
            }
        }
    }

    /// Stream errors reported by CoreAudio (device lost, overload...). Input devices only.
    pub fn errors(&self) -> u64 {
        match &self.keep {
            Keep::Input { errors, .. } => errors.load(Ordering::Relaxed),
            #[cfg(target_os = "macos")]
            Keep::Tap(_) => 0,
        }
    }

    /// (callbacks, frames, non-zero samples) for a process tap; `None` for input devices.
    pub fn tap_counters(&self) -> Option<(u64, u64, u64)> {
        match &self.keep {
            Keep::Input { .. } => None,
            #[cfg(target_os = "macos")]
            Keep::Tap(t) => Some((t.stats.callbacks(), t.stats.frames(), t.stats.nonzero_samples())),
        }
    }

    /// A short warning for the UI, if any. For taps it is judged over the last ~2 s (not since start), so a
    /// tap that dies after working (device unplugged, app relaunched) is reported too. Main thread.
    pub fn warning(&self) -> Option<&'static str> {
        match &self.keep {
            Keep::Input { .. } => None,
            #[cfg(target_os = "macos")]
            Keep::Tap(t) => {
                if t.stats.no_callbacks() {
                    return Some("tap gives no callbacks: grant System Audio Recording to your terminal, then relaunch");
                }
                let mut w = self.window.get();
                if w.at.elapsed() >= std::time::Duration::from_secs(2) {
                    let (cb, nz, miss) = (t.stats.callbacks(), t.stats.nonzero_samples(), t.stats.missing_channels());
                    w.verdict = if cb == w.callbacks {
                        Some("tap stopped delivering audio (device unplugged?): restart the app")
                    } else if miss > w.missing {
                        Some("tap channels missing from the aggregate: restart the app")
                    } else if nz == w.nonzero {
                        Some("tap silent for 2 s: app paused, relaunched (restart us), or no permission")
                    } else {
                        None
                    };
                    w = HealthWindow { at: std::time::Instant::now(), callbacks: cb, nonzero: nz, missing: miss, verdict: w.verdict };
                    self.window.set(w);
                }
                w.verdict
            }
        }
    }
}

/// What to capture.
#[derive(Clone, Debug)]
pub enum Source {
    /// An input device whose name contains this text (case-insensitive), or the default input.
    Input(Option<String>),
    /// A Core Audio process tap on the apps with these bundle-id prefixes, on the output device whose name
    /// contains `device` (or the default output). macOS 14.2+.
    Tap { bundles: Vec<String>, device: Option<String> },
}

/// Starts `source`, returning the capture handle and the mono sample ring for the analysis thread.
pub fn start(source: &Source) -> Result<(Capture, Consumer<f32>), AudioError> {
    match source {
        Source::Input(name) => start_capture(name.as_deref()),
        #[cfg(target_os = "macos")]
        Source::Tap { bundles, device } => {
            let b: Vec<&str> = bundles.iter().map(String::as_str).collect();
            let (session, consumer, info) = crate::tap::start_tap(&b, device.as_deref())?;
            Ok((Capture { keep: Keep::Tap(session), info, window: std::cell::Cell::new(HealthWindow::new()) }, consumer))
        }
        #[cfg(not(target_os = "macos"))]
        Source::Tap { .. } => Err(AudioError::Unsupported("process taps need macOS 14.2+".into())),
    }
}

/// Names of the input devices (for `--list-devices`).
pub fn list_input_devices() -> Vec<String> {
    let host = cpal::default_host();
    match host.input_devices() {
        Ok(devs) => devs.map(|d| d.to_string()).collect(),
        Err(_) => Vec::new(),
    }
}

/// Opens an input device (the first whose name contains `name_contains`, case-insensitive; otherwise the
/// default input) and starts streaming its mono downmix into a lock-free ring of ~2 s.
pub fn start_capture(name_contains: Option<&str>) -> Result<(Capture, Consumer<f32>), AudioError> {
    let host = cpal::default_host();
    let device = match name_contains {
        Some(want) => {
            let want = want.to_lowercase();
            host.input_devices()
                .map_err(|e| AudioError::NoDevice(e.to_string()))?
                .find(|d| d.to_string().to_lowercase().contains(&want))
                .ok_or_else(|| AudioError::NoDevice(format!("no input device matching \"{want}\"")))?
        }
        None => host.default_input_device().ok_or_else(|| AudioError::NoDevice("no default input".into()))?,
    };
    let name = device.to_string();
    let supported = device.default_input_config().map_err(|e| AudioError::Unsupported(e.to_string()))?;
    if supported.sample_format() != cpal::SampleFormat::F32 {
        return Err(AudioError::Unsupported(format!("{name}: sample format {:?} (f32 needed)", supported.sample_format())));
    }
    let config: cpal::StreamConfig = supported.into();
    let channels = config.channels.max(1);
    let sample_rate = config.sample_rate;
    let (mut producer, consumer) = RingBuffer::<f32>::new((sample_rate as usize * 2).max(8192));
    let dropped = Arc::new(AtomicU64::new(0));
    let errors = Arc::new(AtomicU64::new(0));
    let (d, e) = (dropped.clone(), errors.clone());
    let ch = channels as usize;
    let inv = 1.0 / ch as f32;

    // RT-SAFE: CoreAudio IO thread. Downmix + push into the preallocated ring; count drops in an atomic.
    // No allocation, no locks, no logging, no Arc clone (the Arcs were moved in once).
    let data_cb = move |data: &[f32], _: &cpal::InputCallbackInfo| {
        let mut lost = 0u64;
        for frame in data.chunks_exact(ch) {
            let mut s = 0.0f32;
            for x in frame {
                s += *x;
            }
            if producer.push(s * inv).is_err() {
                lost += 1;
            }
        }
        if lost > 0 {
            d.fetch_add(lost, Ordering::Relaxed);
        }
    };
    // May run on the IO thread too: count only, the UI reads the counter.
    let err_cb = move |_err: cpal::Error| {
        e.fetch_add(1, Ordering::Relaxed);
    };
    let stream = device
        .build_input_stream::<f32, _, _>(config, data_cb, err_cb, None)
        .map_err(|e| AudioError::Stream(e.to_string()))?;
    stream.play().map_err(|e| AudioError::Stream(e.to_string()))?;
    Ok((
        Capture {
            keep: Keep::Input { _stream: stream, dropped, errors },
            info: CaptureInfo { device: name, sample_rate, channels },
            window: std::cell::Cell::new(HealthWindow::new()),
        },
        consumer,
    ))
}
