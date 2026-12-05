//! Core Audio **process tap** (macOS 14.2+): hears an app's output digitally, with no loopback driver.
//! Port of the Swift `AudioCapture.createTapSession` (CLAUDE.md §2, "DDJ-FLX4 audio capture"):
//! a **per-device** tap (`CATapDescription(processes:deviceUID:stream:)`, `isMixdown = false`) on the app's
//! output device, read through a private aggregate device. On the DDJ-FLX4 the tap has 4 channels:
//! tap 1/2 = rekordbox MASTER (used), tap 3/4 = HEADPHONE CUE (never used). A stereo mixdown tap would mix
//! the cue in, so it is never used.
//!
//! Permission: macOS shows **no prompt**. The app that runs this (Terminal for `cargo run`) must be added
//! under Privacy & Security › Screen & System Audio Recording › "System Audio Recording Only". Without it
//! the tap delivers callbacks full of zeros: `TapStats::silent_with_callbacks` reports that.
//! `AudioDeviceStart` can block while macOS waits for a permission decision: it runs on its own thread
//! with a timeout (CLAUDE.md §3a), never on the main or render thread.

use crate::capture::{AudioError, CaptureInfo};
use objc2::AnyThread;
use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2_core_audio::*;
use objc2_core_audio_types::{
    AudioBuffer, AudioBufferList, AudioStreamBasicDescription, AudioTimeStamp, kAudioFormatFlagIsFloat, kAudioFormatLinearPCM,
};
use objc2_core_foundation::{CFDictionary, CFRetained, CFString};
use objc2_foundation::{NSArray, NSDictionary, NSNumber, NSString};
use rtrb::{Consumer, Producer, RingBuffer};
use std::cell::UnsafeCell;
use std::ffi::c_void;
use std::ptr::NonNull;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

/// Bundle-id prefixes (lower case) of the apps to tap.
pub const REKORDBOX_BUNDLES: &[&str] = &["com.pioneerdj.rekordboxdj"];
/// Listening rig (home): Spotify app and browsers, helper processes included (same list as the Swift app).
pub const LISTENING_BUNDLES: &[&str] = &[
    "com.spotify.client",
    "com.google.chrome",
    "com.apple.webkit",
    "com.apple.safari",
    "org.mozilla.firefox",
    "com.microsoft.edgemac",
    "com.brave.browser",
    "company.thebrowser",
    "com.operasoftware.opera",
    "com.vivaldi.vivaldi",
];

/// How long `AudioDeviceStart` may block before we report "waiting for permission".
const START_TIMEOUT: Duration = Duration::from_secs(3);

// ---------------------------------------------------------------------------------------------------
// HAL property helpers (control thread only)

fn addr(selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> AudioObjectPropertyAddress {
    AudioObjectPropertyAddress { mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain }
}

fn get<T: Copy>(obj: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope, init: T) -> Option<T> {
    let a = addr(selector, scope);
    let mut value = init;
    let mut size = size_of::<T>() as u32;
    // SAFETY: `value` is a valid, writable T of `size` bytes; the HAL writes at most `size` bytes.
    let st = unsafe {
        AudioObjectGetPropertyData(obj, NonNull::from(&a), 0, std::ptr::null(), NonNull::from(&mut size), NonNull::from(&mut value).cast())
    };
    (st == 0 && size as usize == size_of::<T>()).then_some(value)
}

fn get_ids(obj: AudioObjectID, selector: AudioObjectPropertySelector) -> Vec<AudioObjectID> {
    get_ids_in(obj, selector, kAudioObjectPropertyScopeGlobal)
}

fn get_ids_in(obj: AudioObjectID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> Vec<AudioObjectID> {
    let a = addr(selector, scope);
    let mut size = 0u32;
    // SAFETY: size query with a valid address.
    let st = unsafe { AudioObjectGetPropertyDataSize(obj, NonNull::from(&a), 0, std::ptr::null(), NonNull::from(&mut size)) };
    if st != 0 || size == 0 {
        return Vec::new();
    }
    let mut ids = vec![0 as AudioObjectID; size as usize / size_of::<AudioObjectID>()];
    let mut bytes = (ids.len() * size_of::<AudioObjectID>()) as u32;
    // SAFETY: `ids` has room for `bytes` bytes.
    let st = unsafe {
        AudioObjectGetPropertyData(obj, NonNull::from(&a), 0, std::ptr::null(), NonNull::from(&mut bytes), NonNull::new_unchecked(ids.as_mut_ptr()).cast())
    };
    if st != 0 {
        return Vec::new();
    }
    ids.truncate(bytes as usize / size_of::<AudioObjectID>());
    ids
}

fn get_string(obj: AudioObjectID, selector: AudioObjectPropertySelector) -> Option<String> {
    let a = addr(selector, kAudioObjectPropertyScopeGlobal);
    let mut s: *const CFString = std::ptr::null();
    let mut size = size_of::<*const CFString>() as u32;
    // SAFETY: the HAL writes a +1 retained CFStringRef into `s`.
    let st = unsafe {
        AudioObjectGetPropertyData(obj, NonNull::from(&a), 0, std::ptr::null(), NonNull::from(&mut size), NonNull::from(&mut s).cast())
    };
    if st != 0 {
        return None;
    }
    let p = NonNull::new(s.cast_mut())?;
    // SAFETY: we own the +1 reference returned by the HAL.
    let cf: CFRetained<CFString> = unsafe { CFRetained::from_raw(p) };
    Some(cf.to_string())
}

/// Number of channels a device has in `scope` (from its stream configuration).
fn channel_count(dev: AudioObjectID, scope: AudioObjectPropertyScope) -> u32 {
    let a = addr(kAudioDevicePropertyStreamConfiguration, scope);
    let mut size = 0u32;
    // SAFETY: size query.
    if unsafe { AudioObjectGetPropertyDataSize(dev, NonNull::from(&a), 0, std::ptr::null(), NonNull::from(&mut size)) } != 0
        || (size as usize) < size_of::<AudioBufferList>()
    {
        return 0;
    }
    // u64 storage keeps the buffer list 8-byte aligned (it holds pointers).
    let mut buf = vec![0u64; (size as usize).div_ceil(8)];
    // SAFETY: `buf` has `size` bytes, aligned for AudioBufferList.
    let st = unsafe {
        AudioObjectGetPropertyData(dev, NonNull::from(&a), 0, std::ptr::null(), NonNull::from(&mut size), NonNull::new_unchecked(buf.as_mut_ptr()).cast())
    };
    if st != 0 {
        return 0;
    }
    let abl = buf.as_ptr().cast::<AudioBufferList>();
    // SAFETY: the HAL filled a valid AudioBufferList of `mNumberBuffers` entries within `size` bytes.
    unsafe {
        let n = (*abl).mNumberBuffers as usize;
        let first = std::ptr::addr_of!((*abl).mBuffers).cast::<AudioBuffer>();
        (0..n).map(|i| (*first.add(i)).mNumberChannels).sum()
    }
}

fn empty_asbd() -> AudioStreamBasicDescription {
    AudioStreamBasicDescription {
        mSampleRate: 0.0,
        mFormatID: 0,
        mFormatFlags: 0,
        mBytesPerPacket: 0,
        mFramesPerPacket: 0,
        mBytesPerFrame: 0,
        mChannelsPerFrame: 0,
        mBitsPerChannel: 0,
        mReserved: 0,
    }
}

/// Every stream of `dev` in `scope` is 32-bit float linear PCM (Swift `HAL.streamsAreFloat32`): the IO
/// proc reads the buffers as f32.
fn streams_are_float32(dev: AudioObjectID, scope: AudioObjectPropertyScope) -> bool {
    let streams = get_ids_in(dev, kAudioDevicePropertyStreams, scope);
    !streams.is_empty()
        && streams.iter().all(|s| {
            get(*s, kAudioStreamPropertyVirtualFormat, kAudioObjectPropertyScopeGlobal, empty_asbd()).is_some_and(|f| {
                f.mFormatID == kAudioFormatLinearPCM && f.mFormatFlags & kAudioFormatFlagIsFloat != 0 && f.mBitsPerChannel == 32
            })
        })
}

/// An audio-producing process known to the HAL.
#[derive(Clone, Debug)]
pub struct ProcessInfo {
    pub object: AudioObjectID,
    pub pid: i32,
    pub bundle_id: String,
}

pub fn processes() -> Vec<ProcessInfo> {
    get_ids(kAudioObjectSystemObject as AudioObjectID, kAudioHardwarePropertyProcessObjectList)
        .into_iter()
        .map(|o| ProcessInfo {
            object: o,
            pid: get(o, kAudioProcessPropertyPID, kAudioObjectPropertyScopeGlobal, -1i32).unwrap_or(-1),
            bundle_id: get_string(o, kAudioProcessPropertyBundleID).unwrap_or_default(),
        })
        .collect()
}

/// Process objects whose bundle id starts with one of `prefixes` (case-insensitive), sorted, unique.
pub fn matching_processes(list: &[(AudioObjectID, String)], prefixes: &[&str]) -> Vec<AudioObjectID> {
    let mut out: Vec<AudioObjectID> = list
        .iter()
        .filter(|(_, b)| {
            let b = b.to_lowercase();
            !b.is_empty() && prefixes.iter().any(|p| !p.is_empty() && b.starts_with(&p.to_lowercase()))
        })
        .map(|(o, _)| *o)
        .collect();
    out.sort_unstable();
    out.dedup();
    out
}

#[derive(Clone, Debug)]
pub struct OutputDevice {
    pub id: AudioObjectID,
    pub name: String,
    pub uid: String,
}

pub fn output_devices() -> Vec<OutputDevice> {
    get_ids(kAudioObjectSystemObject as AudioObjectID, kAudioHardwarePropertyDevices)
        .into_iter()
        .filter(|d| channel_count(*d, kAudioObjectPropertyScopeOutput) > 0)
        .filter_map(|d| {
            Some(OutputDevice { id: d, name: get_string(d, kAudioObjectPropertyName)?, uid: get_string(d, kAudioDevicePropertyDeviceUID)? })
        })
        .collect()
}

pub(crate) fn default_output_device() -> Option<AudioObjectID> {
    get(kAudioObjectSystemObject as AudioObjectID, kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, 0u32)
        .filter(|d| *d != kAudioObjectUnknown)
}

// ---------------------------------------------------------------------------------------------------
// IO proc (RT-SAFE)

/// Shared with the IO proc. Lives in a `Box` owned by the session; freed only after the IO proc is
/// stopped and destroyed.
struct IoContext {
    /// Only the IO proc touches the producer (one IO proc on one device: a single producer).
    producer: UnsafeCell<Producer<f32>>,
    /// Tap channels are the LAST `tap_channels` channels of the aggregate's input buffer list (the main
    /// sub-device's own inputs come first).
    tap_channels: usize,
    /// Master L / R within the tap channels (0-based).
    left: usize,
    right: usize,
    stats: Arc<TapStatsInner>,
    /// True while the IO proc runs (set on entry, cleared on exit). Best effort only: a callback could load the
    /// context and not yet have set the flag. The real guarantee is the HAL (Stop + DestroyIOProcID + aggregate
    /// destroyed) plus the 2 s grace, as in Swift; the flag only catches a callback that is visibly still running,
    /// and its Release store makes the producer's last writes visible before the context is freed.
    in_flight: std::sync::atomic::AtomicBool,
}

#[derive(Default)]
struct TapStatsInner {
    callbacks: AtomicU64,
    frames: AtomicU64,
    nonzero: AtomicU64,
    dropped: AtomicU64,
    missing_channels: AtomicU64,
}

/// Where one channel lives in a (possibly multi-buffer, interleaved) buffer list.
/// Returns (buffer index, offset within an interleaved frame, channels in that buffer).
/// Pure, allocation-free: used by the IO proc.
fn locate(channels_per_buffer: impl Iterator<Item = usize>, channel: usize) -> Option<(usize, usize, usize)> {
    let mut start = 0;
    for (i, n) in channels_per_buffer.enumerate() {
        if channel < start + n {
            return Some((i, channel - start, n));
        }
        start += n;
    }
    None
}

#[inline]
fn sanitize(x: f32) -> f32 {
    if x.is_finite() { x.clamp(-4.0, 4.0) } else { 0.0 }
}

/// RT-SAFE: CoreAudio IO thread. Reads the master L/R from the input buffer list, downmixes to mono and
/// pushes into the preallocated ring. No allocation, locks, logging or Objective-C messaging.
unsafe extern "C-unwind" fn io_proc(
    _device: AudioObjectID,
    _now: NonNull<AudioTimeStamp>,
    input: NonNull<AudioBufferList>,
    _input_time: NonNull<AudioTimeStamp>,
    _output: NonNull<AudioBufferList>,
    _output_time: NonNull<AudioTimeStamp>,
    client: *mut c_void,
) -> i32 {
    // A panic must never unwind into CoreAudio's C/C++ frames: abort instead (zero cost when not panicking).
    struct AbortOnUnwind;
    impl Drop for AbortOnUnwind {
        fn drop(&mut self) {
            std::process::abort();
        }
    }
    let guard = AbortOnUnwind;
    // SAFETY: `client` is null or the session's IoContext. It is freed only 2 s after the IO proc was stopped and
    // destroyed (and not while `in_flight` is seen true): the HAL does not call a destroyed IO proc.
    let ctx = unsafe { (client as *const IoContext).as_ref() };
    if let Some(c) = ctx {
        c.in_flight.store(true, Ordering::SeqCst);
    }
    // SAFETY: called by CoreAudio with a valid input buffer list and our client pointer.
    let r = unsafe { io_proc_body(input, client) };
    if let Some(c) = ctx {
        c.in_flight.store(false, Ordering::Release);
    }
    std::mem::forget(guard);
    r
}

/// RT-SAFE body of `io_proc`.
///
/// # Safety
/// `input` must be a valid buffer list and `client` null or the session's `IoContext`.
unsafe fn io_proc_body(input: NonNull<AudioBufferList>, client: *mut c_void) -> i32 {
    if client.is_null() {
        return 0;
    }
    // SAFETY: `client` is the session's boxed IoContext, alive until after AudioDeviceStop + DestroyIOProcID.
    let ctx = unsafe { &*(client as *const IoContext) };
    ctx.stats.callbacks.fetch_add(1, Ordering::Relaxed);
    let abl = input.as_ptr();
    // SAFETY: CoreAudio passes a valid buffer list of `mNumberBuffers` buffers.
    let (n_buf, first) = unsafe { ((*abl).mNumberBuffers as usize, std::ptr::addr_of!((*abl).mBuffers).cast::<AudioBuffer>()) };
    // SAFETY (closure): index < n_buf.
    let buf = |i: usize| unsafe { *first.add(i) };
    let total: usize = (0..n_buf).map(|i| buf(i).mNumberChannels as usize).sum();
    let producer = unsafe { &mut *ctx.producer.get() };

    let base = total.checked_sub(ctx.tap_channels);
    let l = base.and_then(|b| locate((0..n_buf).map(|i| buf(i).mNumberChannels as usize), b + ctx.left));
    let r = base.and_then(|b| locate((0..n_buf).map(|i| buf(i).mNumberChannels as usize), b + ctx.right));
    let (Some((lb, lo, ln)), Some((rb, ro, rn))) = (l, r) else {
        // Tap channels missing (aggregate lost the tap): keep the timeline moving with zeros.
        ctx.stats.missing_channels.fetch_add(1, Ordering::Relaxed);
        let frames = if n_buf > 0 && buf(0).mNumberChannels > 0 {
            buf(0).mDataByteSize as usize / (4 * buf(0).mNumberChannels as usize)
        } else {
            0
        };
        let mut lost = 0u64;
        for _ in 0..frames {
            lost += producer.push(0.0).is_err() as u64;
        }
        ctx.stats.dropped.fetch_add(lost, Ordering::Relaxed);
        return 0;
    };
    let (lbuf, rbuf) = (buf(lb), buf(rb));
    if lbuf.mData.is_null() || rbuf.mData.is_null() {
        // Keep the sample timeline moving (Swift does the same).
        let frames = lbuf.mDataByteSize as usize / (4 * ln);
        let mut lost = 0u64;
        for _ in 0..frames {
            lost += producer.push(0.0).is_err() as u64;
        }
        ctx.stats.dropped.fetch_add(lost, Ordering::Relaxed);
        return 0;
    }
    let frames = (lbuf.mDataByteSize as usize / (4 * ln)).min(rbuf.mDataByteSize as usize / (4 * rn));
    let (lp, rp) = (lbuf.mData as *const f32, rbuf.mData as *const f32);
    let (mut lost, mut nonzero) = (0u64, 0u64);
    for i in 0..frames {
        // SAFETY: i < frames, so i * n + offset < mDataByteSize / 4 (32-bit float: streams_are_float32 at setup).
        let (a, b) = unsafe { (*lp.add(i * ln + lo), *rp.add(i * rn + ro)) };
        let s = sanitize(0.5 * (a + b));
        nonzero += (s != 0.0) as u64;
        lost += producer.push(s).is_err() as u64;
    }
    ctx.stats.frames.fetch_add(frames as u64, Ordering::Relaxed);
    if nonzero > 0 {
        ctx.stats.nonzero.fetch_add(nonzero, Ordering::Relaxed);
    }
    if lost > 0 {
        ctx.stats.dropped.fetch_add(lost, Ordering::Relaxed);
    }
    0
}

// ---------------------------------------------------------------------------------------------------
// Session

/// Live counters for the UI (read from any thread).
#[derive(Clone)]
pub struct TapStats(Arc<TapStatsInner>, std::time::Instant);

impl TapStats {
    pub fn callbacks(&self) -> u64 {
        self.0.callbacks.load(Ordering::Relaxed)
    }
    pub fn dropped(&self) -> u64 {
        self.0.dropped.load(Ordering::Relaxed)
    }
    pub fn frames(&self) -> u64 {
        self.0.frames.load(Ordering::Relaxed)
    }
    pub fn nonzero_samples(&self) -> u64 {
        self.0.nonzero.load(Ordering::Relaxed)
    }
    /// Callbacks arrive but every sample so far was exactly zero: permission missing, or the app is paused.
    pub fn silent_with_callbacks(&self) -> bool {
        self.callbacks() > 50 && self.nonzero_samples() == 0
    }

    pub fn missing_channels(&self) -> u64 {
        self.0.missing_channels.load(Ordering::Relaxed)
    }

    /// Started more than 2 s ago and not a single callback. Seen when the process running us has no System
    /// Audio Recording permission (both this port and the Swift M0 spike, run from a shell without it).
    pub fn no_callbacks(&self) -> bool {
        self.callbacks() == 0 && self.1.elapsed() > Duration::from_secs(2)
    }
}

/// A running process tap. Dropping it stops and destroys everything (control thread).
pub struct TapSession {
    tap: AudioObjectID,
    aggregate: AudioObjectID,
    proc_id: AudioDeviceIOProcID,
    started: bool,
    /// Created with `Box::leak`. Never freed by `Drop` (≈ 350 KB): we don't rely on Stop / DestroyIOProcID being
    /// proven synchronous with an in-flight callback. `retire` hands it to a `RetiredTap`, which frees it 2 s later
    /// if no callback is seen in flight (the Swift graveyard: a margin, not a proof).
    ctx: Option<NonNull<IoContext>>,
    pub stats: TapStats,
    /// The HAL process objects tapped (sorted), the output device tapped, the session's sample rate.
    pub processes: Vec<AudioObjectID>,
    pub device: AudioObjectID,
    pub sample_rate: u32,
}

/// The IO context of a stopped tap, kept `GRAVE_SECONDS` after the session was destroyed and until no callback is
/// seen in flight (Swift's graveyard). Like Swift, this relies on the HAL not calling a destroyed IO proc: the
/// grace and the flag are margins, not a proof.
pub struct RetiredTap {
    ctx: NonNull<IoContext>,
    at: std::time::Instant,
}

// SAFETY: the context is only read by the (stopped) IO proc and freed once, by the owner of this value.
unsafe impl Send for RetiredTap {}

const GRAVE_SECONDS: f64 = 2.0;

impl RetiredTap {
    /// Frees the context if it is safe now; true when freed (drop the value then). A value dropped without being
    /// freed leaks the context (the previous behaviour, safe).
    pub fn try_free(&mut self) -> bool {
        if self.at.elapsed().as_secs_f64() < GRAVE_SECONDS {
            return false;
        }
        // SAFETY: `ctx` came from Box::leak in start_tap_on and is freed only here, once.
        let busy = unsafe { self.ctx.as_ref() }.in_flight.load(Ordering::Acquire);
        if busy {
            return false;
        }
        // SAFETY: the IO proc was stopped and destroyed ≥ 2 s ago and no callback is running.
        drop(unsafe { Box::from_raw(self.ctx.as_ptr()) });
        true
    }
}

impl TapSession {
    /// Destroys a session whose IO proc never ran (not created, or its start failed) and frees its context now.
    fn discard_unstarted(mut self) {
        let ctx = self.ctx.take();
        let started = self.started;
        drop(self);
        if let Some(c) = ctx
            && !started
        {
            // SAFETY: from Box::leak in start_tap_on; the IO proc was never started, so nothing else uses it.
            drop(unsafe { Box::from_raw(c.as_ptr()) });
        }
    }

    /// Stops and destroys the tap (like dropping it) and returns its IO context for delayed freeing.
    pub fn retire(mut self) -> Option<RetiredTap> {
        let ctx = self.ctx.take();
        drop(self);
        ctx.map(|ctx| RetiredTap { ctx, at: std::time::Instant::now() })
    }

    /// The tapped output device still exists (unplugged → false).
    pub fn device_alive(&self) -> bool {
        get(self.device, kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, 0u32).is_some_and(|v| v != 0)
    }

    /// The aggregate's current nominal rate (0 if unreadable). Differs from `sample_rate` → rebuild.
    pub fn nominal_rate(&self) -> f64 {
        get(self.aggregate, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 0f64)
            .filter(|r| r.is_finite())
            .unwrap_or(0.0)
    }
}

// SAFETY: HAL ids and the IO proc id are plain values usable from any thread; `ctx` is never dereferenced
// by the session (only by the IO proc); it is freed only through `RetiredTap::try_free`.
unsafe impl Send for TapSession {}

impl Drop for TapSession {
    fn drop(&mut self) {
        // SAFETY: valid ids created by this session; Stop returns once the IO proc can no longer run, so the
        // context is freed after the last callback.
        unsafe {
            if self.started {
                AudioDeviceStop(self.aggregate, self.proc_id);
            }
            if self.proc_id.is_some() {
                AudioDeviceDestroyIOProcID(self.aggregate, self.proc_id);
            }
            if self.aggregate != kAudioObjectUnknown {
                AudioHardwareDestroyAggregateDevice(self.aggregate);
            }
            if self.tap != kAudioObjectUnknown {
                AudioHardwareDestroyProcessTap(self.tap);
            }
        }
        // `ctx`, if still here, is intentionally leaked (see the field doc); `retire` takes it out first.
    }
}

fn ns(s: &str) -> Retained<NSString> {
    NSString::from_str(s)
}

fn key(k: &std::ffi::CStr) -> Retained<NSString> {
    ns(k.to_str().unwrap_or_default())
}

fn obj<T: objc2::Message>(r: &Retained<T>) -> &AnyObject {
    // SAFETY: every Objective-C object is an AnyObject.
    unsafe { &*(Retained::as_ptr(r) as *const AnyObject) }
}

/// Starts a per-device process tap on the apps matching `bundle_prefixes`, on the output device whose name
/// contains `device_match` (case-insensitive) or the default output device.
pub fn start_tap(bundle_prefixes: &[&str], device_match: Option<&str>) -> Result<(TapSession, Consumer<f32>, CaptureInfo), AudioError> {
    let procs = processes();
    let list: Vec<(AudioObjectID, String)> = procs.iter().map(|p| (p.object, p.bundle_id.clone())).collect();
    let targets = matching_processes(&list, bundle_prefixes);
    if targets.is_empty() {
        return Err(AudioError::NoDevice(format!(
            "no audio process matching {bundle_prefixes:?} (is the app running and has it played audio?)"
        )));
    }
    let dev = choose_tap_device(device_match).ok_or_else(|| AudioError::NoDevice("tap output device not found".into()))?;
    match start_tap_on(&targets, &dev, &bundle_prefixes.join("|"))? {
        TapStart::Started(s, c, i) => Ok((s, c, i)),
        // Dropping the pending start leaks it (safe); one-shot callers get the permission message.
        TapStart::Pending(_) => Err(AudioError::StartBlocked(START_BLOCKED_HELP.into())),
    }
}

/// What to do when `AudioDeviceStart` blocks.
pub const START_BLOCKED_HELP: &str = "macOS is waiting for a permission answer: add your terminal under Privacy & \
     Security › Screen & System Audio Recording › System Audio Recording Only, then relaunch";

/// The output device to tap (Swift `tapDeviceMatch`): the device whose name or UID contains `device_match`
/// (case-insensitive; the rekordbox profile passes "DDJ-FLX4", so an unplugged FLX4 reads "device missing"), or
/// with no match given the system default output (followed when the user switches outputs: Listening rig).
pub fn choose_tap_device(device_match: Option<&str>) -> Option<OutputDevice> {
    let outs = output_devices();
    match device_match {
        Some(m) => {
            let m = m.to_lowercase();
            outs.into_iter().find(|d| d.name.to_lowercase().contains(&m) || d.uid.to_lowercase().contains(&m))
        }
        None => default_output_device().and_then(|id| outs.into_iter().find(|d| d.id == id)),
    }
}

/// Waits up to 3 s for `AudioDeviceStart`; if it hasn't returned by then, the start is handed back as `Pending`.
pub fn start_tap_on(targets: &[AudioObjectID], dev: &OutputDevice, label: &str) -> Result<TapStart, AudioError> {
    if targets.is_empty() {
        return Err(AudioError::NoDevice("no process to tap".into()));
    }
    let mut sorted = targets.to_vec();
    sorted.sort_unstable();
    sorted.dedup();

    // Per-device tap, stream 0, no mixdown (keeps master and cue apart), private, audio not muted.
    let nums: Vec<Retained<NSNumber>> = targets.iter().map(|t| NSNumber::numberWithUnsignedInt(*t)).collect();
    let arr = NSArray::from_retained_slice(&nums);
    // SAFETY: plain Objective-C initialisers / setters on a fresh object.
    let desc = unsafe {
        let d = CATapDescription::initWithProcesses_andDeviceUID_withStream(CATapDescription::alloc(), &arr, &ns(&dev.uid), 0);
        d.setMixdown(false);
        d.setPrivate(true);
        d.setMuteBehavior(CATapMuteBehavior::Unmuted);
        d.setName(&ns("countervision-rust-tap"));
        d
    };
    let mut session = TapSession {
        tap: kAudioObjectUnknown,
        aggregate: kAudioObjectUnknown,
        proc_id: None,
        started: false,
        ctx: None,
        stats: TapStats(Arc::new(TapStatsInner::default()), std::time::Instant::now()),
        processes: sorted,
        device: dev.id,
        sample_rate: 0,
    };
    let mut tap_id: AudioObjectID = kAudioObjectUnknown;
    // SAFETY: valid description, valid out pointer.
    let st = unsafe { AudioHardwareCreateProcessTap(Some(&desc), &mut tap_id) };
    if st != 0 || tap_id == kAudioObjectUnknown {
        return Err(AudioError::Stream(format!("AudioHardwareCreateProcessTap failed ({st}); macOS 14.2+ needed")));
    }
    session.tap = tap_id;

    let fmt = get(tap_id, kAudioTapPropertyFormat, kAudioObjectPropertyScopeGlobal, empty_asbd())
    .ok_or_else(|| AudioError::Unsupported("tap format unreadable".into()))?;
    let tap_channels = fmt.mChannelsPerFrame as usize;
    if tap_channels == 0 {
        return Err(AudioError::Unsupported("tap has no channels".into()));
    }
    // Master = tap channels 1/2 (index 0/1); mono taps use channel 1 for both.
    let (left, right) = (0, if tap_channels >= 2 { 1 } else { 0 });

    // SAFETY: CATapDescription UUID is always set.
    let tap_uuid = unsafe { desc.UUID() }.UUIDString().to_string();
    let sub_dev = NSDictionary::from_slices(&[&*key(kAudioSubDeviceUIDKey)], &[obj(&ns(&dev.uid))]);
    let sub_tap = NSDictionary::from_slices(
        &[&*key(kAudioSubTapDriftCompensationKey), &*key(kAudioSubTapUIDKey)],
        &[obj(&NSNumber::numberWithBool(true)), obj(&ns(&tap_uuid))],
    );
    let keys = [
        key(kAudioAggregateDeviceNameKey),
        key(kAudioAggregateDeviceUIDKey),
        key(kAudioAggregateDeviceMainSubDeviceKey),
        key(kAudioAggregateDeviceIsPrivateKey),
        key(kAudioAggregateDeviceIsStackedKey),
        key(kAudioAggregateDeviceTapAutoStartKey),
        key(kAudioAggregateDeviceSubDeviceListKey),
        key(kAudioAggregateDeviceTapListKey),
    ];
    let name = ns("COUNTERVISION Rust Tap");
    let uid = ns(&format!("countervision.rust.tap.{tap_uuid}"));
    let main_uid = ns(&dev.uid);
    let (t, f) = (NSNumber::numberWithBool(true), NSNumber::numberWithBool(false));
    let subs = NSArray::from_retained_slice(&[sub_dev]);
    let taps = NSArray::from_retained_slice(&[sub_tap]);
    let key_refs: Vec<&NSString> = keys.iter().map(|k| &**k).collect();
    let values = [obj(&name), obj(&uid), obj(&main_uid), obj(&t), obj(&f), obj(&t), obj(&subs), obj(&taps)];
    let dict = NSDictionary::from_slices(&key_refs, &values);
    // SAFETY: NSDictionary is toll-free bridged to CFDictionary.
    let cf: &CFDictionary = unsafe { &*(Retained::as_ptr(&dict) as *const CFDictionary) };
    let mut agg: AudioObjectID = kAudioObjectUnknown;
    // SAFETY: valid dictionary and out pointer.
    let st = unsafe { AudioHardwareCreateAggregateDevice(cf, NonNull::from(&mut agg)) };
    if st != 0 || agg == kAudioObjectUnknown {
        return Err(AudioError::Stream(format!("AudioHardwareCreateAggregateDevice failed ({st})")));
    }
    session.aggregate = agg;
    if !streams_are_float32(agg, kAudioObjectPropertyScopeInput) {
        return Err(AudioError::Unsupported("tap aggregate is not 32-bit float".into()));
    }
    // Small IO buffer like the Swift app (256 frames ≈ 5.8 ms at 44.1 kHz); best effort.
    let frames: u32 = 256;
    let a = addr(kAudioDevicePropertyBufferFrameSize, kAudioObjectPropertyScopeGlobal);
    // SAFETY: valid address and a u32 value.
    unsafe {
        AudioObjectSetPropertyData(agg, NonNull::from(&a), 0, std::ptr::null(), size_of::<u32>() as u32, NonNull::from(&frames).cast());
    }

    let mut sr = get(agg, kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, 0f64).unwrap_or(0.0);
    if !(sr.is_finite() && sr > 0.0) {
        sr = fmt.mSampleRate;
    }
    if !(sr.is_finite() && sr > 0.0) {
        sr = 44_100.0;
    }
    let sample_rate = sr.round() as u32;
    session.sample_rate = sample_rate;
    let (producer, consumer) = RingBuffer::<f32>::new((sample_rate as usize * 2).max(8192));
    let ctx = Box::new(IoContext { producer: UnsafeCell::new(producer), tap_channels, left, right, stats: session.stats.0.clone(),
        in_flight: std::sync::atomic::AtomicBool::new(false),
    });
    // One raw pointer for the IO proc's lifetime; the Box is never touched again (no aliasing moves).
    let raw = NonNull::from(Box::leak(ctx));
    let client = raw.as_ptr().cast::<c_void>();
    session.ctx = Some(raw);
    let mut proc_id: AudioDeviceIOProcID = None;
    // SAFETY: `client` stays valid until Drop (after the IO proc is destroyed).
    let st = unsafe { AudioDeviceCreateIOProcID(agg, Some(io_proc), client, NonNull::from(&mut proc_id)) };
    if st != 0 || proc_id.is_none() {
        session.discard_unstarted();
        return Err(AudioError::Stream(format!("AudioDeviceCreateIOProcID failed ({st})")));
    }
    session.proc_id = proc_id;
    let info = CaptureInfo {
        device: format!("tap {label} → {} ({} tap ch, master 1/2)", dev.name, tap_channels),
        sample_rate,
        channels: tap_channels as u16,
    };

    // AudioDeviceStart may block while macOS waits for the permission decision: run it on its own thread.
    let (tx, rx) = std::sync::mpsc::channel();
    let pid_copy = proc_id;
    let spawned = std::thread::Builder::new()
        .name("cv-tap-start".into())
        // SAFETY: valid aggregate + IO proc ids.
        .spawn(move || {
            let st = unsafe { AudioDeviceStart(agg, pid_copy) };
            let _ = tx.send(st);
        });
    if let Err(e) = spawned {
        session.discard_unstarted();
        return Err(AudioError::Stream(e.to_string()));
    }
    let pending = PendingTap { session: std::mem::ManuallyDrop::new(session), consumer: Some(consumer), info, rx };
    rx_wait(pending, START_TIMEOUT)
}

/// Waits up to `timeout` for a pending start to return.
fn rx_wait(p: PendingTap, timeout: Duration) -> Result<TapStart, AudioError> {
    let deadline = std::time::Instant::now() + timeout;
    let mut p = p;
    loop {
        match p.poll()? {
            TapStart::Pending(q) if std::time::Instant::now() < deadline => {
                p = q;
                std::thread::sleep(Duration::from_millis(5));
            }
            r => return Ok(r),
        }
    }
}

/// Result of a tap start.
pub enum TapStart {
    Started(TapSession, Consumer<f32>, CaptureInfo),
    /// `AudioDeviceStart` has not returned yet (macOS waiting for a permission decision, or a slow coreaudiod).
    /// Keep polling it; never start another tap meanwhile.
    Pending(PendingTap),
}

/// A tap whose `AudioDeviceStart` is still running on its thread. Destroying the device under a pending start is
/// unsafe, so dropping a `PendingTap` leaks the session (aggregate, IO proc, context) instead of destroying it.
pub struct PendingTap {
    session: std::mem::ManuallyDrop<TapSession>,
    consumer: Option<Consumer<f32>>,
    info: CaptureInfo,
    rx: std::sync::mpsc::Receiver<i32>,
}

impl PendingTap {
    /// The processes and device this start is for.
    pub fn target(&self) -> (&[AudioObjectID], AudioObjectID) {
        (&self.session.processes, self.session.device)
    }

    /// `Started` once the start returned 0, `Pending` while it runs, `Err` if it failed (then the session is
    /// destroyed: the start returned, so that is safe).
    pub fn poll(mut self) -> Result<TapStart, AudioError> {
        match self.rx.try_recv() {
            Err(std::sync::mpsc::TryRecvError::Empty) => Ok(TapStart::Pending(self)),
            Ok(0) => {
                // SAFETY: taken once; `self` is forgotten field by field below (ManuallyDrop is not dropped).
                let mut session = unsafe { std::mem::ManuallyDrop::take(&mut self.session) };
                session.started = true;
                let consumer = self.consumer.take().ok_or_else(|| AudioError::Stream("tap ring missing".into()))?;
                Ok(TapStart::Started(session, consumer, self.info.clone()))
            }
            Ok(st) => {
                // SAFETY: as above.
                let session = unsafe { std::mem::ManuallyDrop::take(&mut self.session) };
                session.discard_unstarted();
                Err(AudioError::Stream(format!("AudioDeviceStart failed ({st})")))
            }
            Err(std::sync::mpsc::TryRecvError::Disconnected) => {
                // The start thread ended without an answer: whether the device started is unknown, so the session
                // stays leaked (never destroyed under a possibly running start).
                Err(AudioError::Stream("tap start thread failed".into()))
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn locate_handles_multi_buffer_layouts() {
        // FLX4 aggregate: 2 device inputs, then a 4-channel tap; master = last 4 → channels 2, 3.
        assert_eq!(locate([2usize, 4].into_iter(), 2), Some((1, 0, 4)));
        assert_eq!(locate([2usize, 4].into_iter(), 3), Some((1, 1, 4)));
        // Non-interleaved (one channel per buffer).
        assert_eq!(locate([1usize, 1, 1, 1].into_iter(), 2), Some((2, 0, 1)));
        assert_eq!(locate([2usize].into_iter(), 2), None);
    }

    #[test]
    fn matching_is_prefix_and_case_insensitive() {
        let list = vec![
            (7, "com.pioneerdj.rekordboxdj".to_string()),
            (3, "com.pioneerdj.rekordboxdj.helper".to_string()),
            (9, "com.spotify.client".to_string()),
            (4, String::new()),
            (3, "com.pioneerdj.rekordboxdj.helper".to_string()),
        ];
        assert_eq!(matching_processes(&list, REKORDBOX_BUNDLES), vec![3, 7]);
        assert_eq!(matching_processes(&list, &["COM.SPOTIFY"]), vec![9]);
        assert!(matching_processes(&list, &[""]).is_empty());
    }

    #[test]
    fn sanitize_clamps() {
        assert_eq!(sanitize(f32::NAN), 0.0);
        assert_eq!(sanitize(100.0), 4.0);
        assert_eq!(sanitize(-0.5), -0.5);
    }

    /// Talks to the real HAL: enumerates processes and output devices (no tap is created).
    #[test]
    fn hal_enumeration_works() {
        let outs = output_devices();
        assert!(!outs.is_empty(), "no output device");
        assert!(outs.iter().all(|d| !d.uid.is_empty()));
        let _ = processes();
    }
}
