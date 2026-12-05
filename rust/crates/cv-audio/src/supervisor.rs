//! Tap upkeep: a port of the Swift `AudioCapture.reevaluate` / `maintainTap` / `healthy` for the primary process
//! tap (CLAUDE.md §2 option 1). A control thread (`cv-tap-control`) polls once a second and rebuilds the tap when:
//! - the tapped processes are gone (rekordbox quit or relaunched: new HAL process objects);
//! - new processes appeared (a new helper) and the tap has been silent for 4 s (never mid-song);
//! - the output device changed or died (FLX4 unplugged), or its sample rate changed;
//! - no callbacks for 2 s (after a 3 s start grace).
//!
//! Failed starts back off 2, 4, 8, 16, 32 s (the count resets when the targets or the device change, the timer
//! doesn't). A tap that never calls back counts as failed (no System Audio Recording permission). A start that
//! blocks (macOS waiting for a permission decision, slow coreaudiod) stays pending: no other start meanwhile; when
//! it returns it is adopted if it still matches, retired otherwise. Every new tap is handed to the analysis thread
//! as a new `AudioSession`, continuous when the device, the rate and a tapped process survived (a helper left).
//!
//! Not ported: the explicit fallback input (off by default in Swift; never a built-in microphone), HAL property
//! listeners (Swift reacts immediately; here within a second), and the continuous handover of the old tap's tail.
//!
//! Threads: HAL calls (enumeration, tap creation, the 3 s start timeout) only on the control thread. The render
//! thread reads `SupervisorStatus` through atomics, plus a description string behind a mutex it only `try_lock`s.

use crate::analysis::AudioSession;
use crate::tap::{self, TapSession};
use std::sync::atomic::{AtomicBool, AtomicU8, AtomicU32, AtomicU64, Ordering};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// Tap silent this long → new helper processes may be picked up; never-audio + silent → "no permission?".
pub const SILENCE_TIMEOUT_S: f64 = 4.0;
/// No callbacks for this long (after `START_GRACE_S`) → the tap is dead.
pub const CALLBACK_TIMEOUT_S: f64 = 2.0;
pub const START_GRACE_S: f64 = 3.0;
pub const RETRY_BASE_S: f64 = 2.0;
const POLL: Duration = Duration::from_secs(1);
/// `TapSupervisor::drop` waits this long for the control thread, then detaches it (quitting never hangs).
const STOP_WAIT: Duration = Duration::from_millis(300);
/// No heartbeat for this long → the control thread is stuck in a HAL call (or gone).
pub const HEARTBEAT_STALE_S: f64 = 5.0;

/// What the operator sees (Swift `CaptureStatus`, tap part).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum TapStatus {
    Starting = 0,
    Running = 1,
    /// Callbacks, but never a non-zero sample, for 4 s: System Audio Recording permission missing (or paused).
    SilentNoPermission = 2,
    /// The app to tap is not running (or has not played audio yet).
    TargetNotRunning = 3,
    /// No output device to tap.
    DeviceMissing = 4,
    /// A start is blocked (permission decision pending?); waiting for it, no other start meanwhile.
    StartBlocked = 5,
    /// The last start failed; retrying with backoff.
    Failed = 6,
    Stopped = 7,
    /// The tap started but never called back: macOS gives a tap nothing without System Audio Recording.
    NoCallbacks = 8,
}

impl TapStatus {
    fn from_u8(v: u8) -> Self {
        match v {
            0 => Self::Starting,
            1 => Self::Running,
            2 => Self::SilentNoPermission,
            3 => Self::TargetNotRunning,
            4 => Self::DeviceMissing,
            5 => Self::StartBlocked,
            6 => Self::Failed,
            8 => Self::NoCallbacks,
            _ => Self::Stopped,
        }
    }

    /// Short text for the UI.
    pub fn text(self) -> &'static str {
        match self {
            Self::Starting => "tap starting",
            Self::Running => "tap running",
            Self::SilentNoPermission => {
                "tap silent since start: grant System Audio Recording to your terminal (or the app is paused)"
            }
            Self::TargetNotRunning => "app to tap not running (waiting for it)",
            Self::DeviceMissing => "tap output device missing (waiting for it)",
            Self::StartBlocked => {
                "tap start blocked (waiting for it): add your terminal under Privacy & Security › Screen & System \
                 Audio Recording › System Audio Recording Only"
            }
            Self::Failed => "tap start failed (retrying)",
            Self::Stopped => "tap stopped",
            Self::NoCallbacks => {
                "tap gives no callbacks: add your terminal under Privacy & Security › Screen & System Audio \
                 Recording › System Audio Recording Only, then relaunch (retrying)"
            }
        }
    }
}

/// The running tap as the policy sees it (times in seconds on the supervisor's clock).
#[derive(Clone, Debug, PartialEq)]
pub struct SessionView {
    /// Sorted HAL process objects the tap covers.
    pub processes: Vec<u32>,
    pub device: u32,
    pub device_alive: bool,
    /// The device's nominal rate still equals the session's.
    pub rate_ok: bool,
    pub age_s: f64,
    /// Since the callback counter last moved (or since start).
    pub since_callback_s: f64,
    /// Since the last non-zero sample (or since start).
    pub silent_s: f64,
    /// Not a single non-zero sample since start.
    pub never_audio: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct PolicyInput<'a> {
    /// Sorted HAL process objects matching the bundles now.
    pub targets: &'a [u32],
    /// The device to tap now (None: none found).
    pub device: Option<u32>,
    pub session: Option<&'a SessionView>,
    pub now: f64,
    /// Time of the last start attempt for the current (targets, device) key.
    pub last_attempt: Option<f64>,
    /// Failed starts in a row for the current key.
    pub failures: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Decision {
    /// Keep the session (status to show).
    Keep(TapStatus),
    /// Drop the session if any, start nothing (status to show).
    Drop(TapStatus),
    /// Drop the session if any and start a new one.
    Rebuild,
    /// A rebuild is needed but not now (backoff / blocked): keep whatever runs.
    Wait(TapStatus),
}

/// Swift `healthy`: started, device alive, same nominal rate, and callbacks within 2 s once past the 3 s grace.
pub fn healthy(s: &SessionView) -> bool {
    s.device_alive && s.rate_ok && (s.age_s < START_GRACE_S || s.since_callback_s < CALLBACK_TIMEOUT_S)
}

/// Backoff before the next start attempt after `failures` failures: 2, 4, 8, 16, 32 s.
pub fn backoff_s(failures: u32) -> f64 {
    RETRY_BASE_S * f64::from(1u32 << failures.min(4))
}

/// Swift `reevaluate` + `maintainTap` for the primary tap (pure).
pub fn decide(i: &PolicyInput<'_>) -> Decision {
    let Some(device) = i.device.filter(|_| !i.targets.is_empty()) else {
        return Decision::Drop(if i.targets.is_empty() { TapStatus::TargetNotRunning } else { TapStatus::DeviceMissing });
    };
    if let Some(s) = i.session {
        let lost = !s.processes.iter().all(|p| i.targets.contains(p));
        let grew = s.processes.as_slice() != i.targets;
        let silent = s.silent_s >= SILENCE_TIMEOUT_S;
        // New helpers are picked up only at a natural moment (tap silent), never mid-song.
        let need = lost || (grew && silent) || s.device != device || !healthy(s);
        if !need {
            return Decision::Keep(if s.never_audio && silent { TapStatus::SilentNoPermission } else { TapStatus::Running });
        }
    }
    if let Some(t) = i.last_attempt
        && i.now - t < backoff_s(i.failures)
    {
        return Decision::Wait(if i.failures > 0 { TapStatus::Failed } else { TapStatus::Starting });
    }
    Decision::Rebuild
}

/// Live status for the UI (render thread: atomics; `describe` never blocks).
pub struct SupervisorStatus {
    status: AtomicU8,
    /// Taps created so far (1 = the first one).
    pub sessions: AtomicU64,
    pub sample_rate: AtomicU32,
    /// Samples dropped by the IO callbacks (ring full), all sessions.
    pub dropped: AtomicU64,
    /// Callbacks and non-zero samples of the current session.
    pub callbacks: AtomicU64,
    pub nonzero: AtomicU64,
    /// The current tap ("tap rekordbox → DDJ-FLX4 (4 tap ch…)"), or the last error. Written only outside HAL calls.
    description: Mutex<String>,
    created: Instant,
    /// Milliseconds since `created` at the control thread's last pass.
    heartbeat_ms: AtomicU64,
}

impl SupervisorStatus {
    pub fn status(&self) -> TapStatus {
        TapStatus::from_u8(self.status.load(Ordering::Relaxed))
    }

    /// The control thread has not completed a pass for `HEARTBEAT_STALE_S` (stuck in a HAL call, or dead).
    pub fn stalled(&self) -> bool {
        let now = self.created.elapsed().as_millis() as u64;
        now.saturating_sub(self.heartbeat_ms.load(Ordering::Relaxed)) as f64 / 1000.0 > HEARTBEAT_STALE_S
    }

    fn beat(&self) {
        self.heartbeat_ms.store(self.created.elapsed().as_millis() as u64, Ordering::Relaxed);
    }

    /// The description, if the lock is free right now (never waits: the render thread calls this).
    pub fn describe(&self) -> Option<String> {
        self.description.try_lock().ok().map(|s| s.clone())
    }

    fn set_description(&self, d: String) {
        if let Ok(mut s) = self.description.lock() {
            *s = d;
        }
    }
}

/// The running supervisor. Dropping it stops the control thread, which drops the tap.
pub struct TapSupervisor {
    pub status: Arc<SupervisorStatus>,
    stop: Arc<AtomicBool>,
    done: Arc<AtomicBool>,
    join: Option<JoinHandle<()>>,
}

impl Drop for TapSupervisor {
    /// Asks the control thread to stop and waits at most `STOP_WAIT` (main thread: a HAL call or a pending start
    /// must not hold up quitting); after that the thread is detached.
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        let until = Instant::now() + STOP_WAIT;
        while !self.done.load(Ordering::Acquire) && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(5));
        }
        if let Some(j) = self.join.take()
            && self.done.load(Ordering::Acquire)
        {
            let _ = j.join();
        }
    }
}

/// Marks the supervisor stopped and done when the control thread ends, also by a panic (the status must never
/// stay frozen at "running").
struct EndGuard(Arc<SupervisorStatus>, Arc<AtomicBool>);

impl Drop for EndGuard {
    fn drop(&mut self) {
        self.0.status.store(TapStatus::Stopped as u8, Ordering::Relaxed);
        self.1.store(true, Ordering::Release);
    }
}

/// The session the control thread owns, plus what it tracks about it.
struct Live {
    session: TapSession,
    started: Instant,
    callbacks: u64,
    callback_at: Instant,
    nonzero: u64,
    nonzero_at: Option<Instant>,
}

impl Live {
    fn view(&mut self, now: Instant) -> SessionView {
        let s = &self.session;
        let (cb, nz) = (s.stats.callbacks(), s.stats.nonzero_samples());
        if cb != self.callbacks {
            self.callbacks = cb;
            self.callback_at = now;
        }
        if nz != self.nonzero {
            self.nonzero = nz;
            self.nonzero_at = Some(now);
        }
        let nominal = s.nominal_rate();
        let since = |t: Instant| now.saturating_duration_since(t).as_secs_f64();
        SessionView {
            processes: s.processes.clone(),
            device: s.device,
            device_alive: s.device_alive(),
            rate_ok: nominal <= 0.0 || (nominal - f64::from(s.sample_rate)).abs() <= 1.0,
            age_s: since(self.started),
            since_callback_s: since(self.callback_at),
            silent_s: since(self.nonzero_at.unwrap_or(self.started)),
            never_audio: self.nonzero_at.is_none(),
        }
    }
}

/// Starts the control thread: taps the processes matching `bundles` on `device_match` (or the device they play
/// to), keeps the tap alive, and sends each new tap to the analysis thread through `sessions`.
pub fn spawn_tap_supervisor(
    bundles: Vec<String>,
    device_match: Option<String>,
    sessions: Sender<AudioSession>,
) -> std::io::Result<TapSupervisor> {
    let status = Arc::new(SupervisorStatus {
        status: AtomicU8::new(TapStatus::Starting as u8),
        sessions: AtomicU64::new(0),
        sample_rate: AtomicU32::new(0),
        dropped: AtomicU64::new(0),
        callbacks: AtomicU64::new(0),
        nonzero: AtomicU64::new(0),
        description: Mutex::new(format!("tap {}", bundles.join("|"))),
        created: Instant::now(),
        heartbeat_ms: AtomicU64::new(0),
    });
    let stop = Arc::new(AtomicBool::new(false));
    let done = Arc::new(AtomicBool::new(false));
    let (st, stop2, done2) = (status.clone(), stop.clone(), done.clone());
    let join = std::thread::Builder::new().name("cv-tap-control".into()).spawn(move || {
        let _end = EndGuard(st.clone(), done2);
        let prefixes: Vec<&str> = bundles.iter().map(String::as_str).collect();
        let label = bundles.join("|");
        let t0 = Instant::now();
        let mut live: Option<Live> = None;
        let mut pending: Option<(tap::PendingTap, Instant)> = None;
        let mut graveyard: Vec<tap::RetiredTap> = Vec::new();
        // The last tap died without a single callback (no permission): its rebuild counts as a failure.
        let mut dead_start = false;
        let mut dropped_before = 0u64;
        let mut key: (Vec<u32>, u32) = (Vec::new(), 0);
        let (mut last_attempt, mut failures) = (None::<f64>, 0u32);
        // Hands a started tap to the analysis thread and makes it the live one.
        let adopt = |session: TapSession, samples, info: crate::capture::CaptureInfo, continuous: bool| {
            let stats = session.stats.clone();
            let _ = sessions.send(AudioSession {
                samples,
                sample_rate: info.sample_rate,
                drops: Box::new(move || stats.dropped()),
                continuous,
            });
            st.sessions.fetch_add(1, Ordering::Relaxed);
            st.sample_rate.store(info.sample_rate, Ordering::Relaxed);
            st.set_description(format!("{} ({} Hz)", info.device, info.sample_rate));
            let at = Instant::now();
            Live { session, started: at, callbacks: 0, callback_at: at, nonzero: 0, nonzero_at: None }
        };
        let retire = |live: &mut Option<Live>, dropped_before: &mut u64, graveyard: &mut Vec<tap::RetiredTap>| {
            let l = live.take()?;
            *dropped_before += l.session.stats.dropped();
            let never_called = l.session.stats.callbacks() == 0;
            if let Some(r) = l.session.retire() {
                graveyard.push(r);
            }
            Some(never_called)
        };
        while !stop2.load(Ordering::Relaxed) {
            st.beat();
            let now = Instant::now();
            graveyard.retain_mut(|g| !g.try_free());
            let list: Vec<(u32, String)> = tap::processes().into_iter().map(|p| (p.object, p.bundle_id)).collect();
            let mut targets = tap::matching_processes(&list, &prefixes);
            targets.sort_unstable();
            targets.dedup();
            let dev = if targets.is_empty() { None } else { tap::choose_tap_device(device_match.as_deref()) };
            let k = (targets.clone(), dev.as_ref().map_or(0, |d| d.id));
            if k != key {
                // Swift resets the failure count, not the attempt timer: a flapping key can't defeat the backoff.
                key = k;
                failures = 0;
            }
            let status = if let Some((p, since)) = pending.take() {
                // A start that blocked: nothing else starts until it returns.
                match p.poll() {
                    Ok(tap::TapStart::Pending(p)) => {
                        pending = Some((p, since));
                        TapStatus::StartBlocked
                    }
                    Ok(tap::TapStart::Started(session, samples, info)) => {
                        // Same test as `decide`: every tapped process still there (new helpers are fine), same device.
                        let still = session.processes.iter().all(|p| targets.contains(p));
                        if still && Some(session.device) == dev.as_ref().map(|d| d.id) {
                            failures = if dead_start { failures + 1 } else { 0 };
                            dead_start = false;
                            live = Some(adopt(session, samples, info, false));
                            if failures > 0 { TapStatus::NoCallbacks } else { TapStatus::Starting }
                        } else {
                            // Late success for targets that changed meanwhile: retire it, rebuild next pass.
                            if let Some(r) = session.retire() {
                                graveyard.push(r);
                            }
                            TapStatus::Starting
                        }
                    }
                    Err(e) => {
                        failures += 1;
                        // Back off from when the blocked start failed, not from when it began.
                        last_attempt = Some(now.duration_since(t0).as_secs_f64());
                        st.set_description(format!("tap {label}: {e}"));
                        TapStatus::Failed
                    }
                }
            } else {
                let view = live.as_mut().map(|l| l.view(now));
                let decision = decide(&PolicyInput {
                    targets: &targets,
                    device: dev.as_ref().map(|d| d.id),
                    session: view.as_ref(),
                    now: now.duration_since(t0).as_secs_f64(),
                    last_attempt,
                    failures,
                });
                if live.as_ref().is_some_and(|l| l.callbacks == 0 && l.started.elapsed().as_secs_f64() >= START_GRACE_S) {
                    dead_start = true;
                }
                let no_calls = live.as_ref().is_some_and(|l| l.callbacks == 0);
                match decision {
                    // Until the first callback: "starting", or "no callbacks" after callback-less predecessors.
                    Decision::Keep(TapStatus::Running) if no_calls => {
                        if failures > 0 { TapStatus::NoCallbacks } else { TapStatus::Starting }
                    }
                    Decision::Keep(s) => s,
                    Decision::Wait(s) => {
                        if dead_start && s == TapStatus::Failed { TapStatus::NoCallbacks } else { s }
                    }
                    Decision::Drop(s) => {
                        retire(&mut live, &mut dropped_before, &mut graveyard);
                        dead_start = false;
                        st.set_description(format!("tap {label}"));
                        s
                    }
                    Decision::Rebuild => {
                        let prev = view.filter(|v| healthy(v) && !v.never_audio);
                        let prev_rate = live.as_ref().map_or(0, |l| l.session.sample_rate);
                        if retire(&mut live, &mut dropped_before, &mut graveyard) == Some(true) {
                            dead_start = true;
                        }
                        last_attempt = Some(now.duration_since(t0).as_secs_f64());
                        match dev.as_ref().map(|d| tap::start_tap_on(&targets, d, &label)) {
                            Some(Ok(tap::TapStart::Started(session, samples, info))) => {
                                // A start whose predecessor never called back is not a success yet: keep backing off.
                                failures = if dead_start { failures + 1 } else { 0 };
                                dead_start = false;
                                // Same device and rate, a tapped process still playing: the same audio goes on.
                                let continuous = prev.as_ref().is_some_and(|v| {
                                    v.device == session.device
                                        && prev_rate == info.sample_rate
                                        && v.processes.iter().any(|p| session.processes.contains(p))
                                });
                                live = Some(adopt(session, samples, info, continuous));
                                if failures > 0 { TapStatus::NoCallbacks } else { TapStatus::Starting }
                            }
                            Some(Ok(tap::TapStart::Pending(p))) => {
                                st.set_description(format!("tap {label}: {}", tap::START_BLOCKED_HELP));
                                pending = Some((p, now));
                                TapStatus::StartBlocked
                            }
                            Some(Err(e)) => {
                                failures += 1;
                                st.set_description(format!("tap {label}: {e}"));
                                TapStatus::Failed
                            }
                            None => TapStatus::DeviceMissing,
                        }
                    }
                }
            };
            st.status.store(status as u8, Ordering::Relaxed);
            let cur = live.as_ref().map(|l| &l.session.stats);
            st.dropped.store(dropped_before + cur.map_or(0, |s| s.dropped()), Ordering::Relaxed);
            st.callbacks.store(cur.map_or(0, |s| s.callbacks()), Ordering::Relaxed);
            st.nonzero.store(cur.map_or(0, |s| s.nonzero_samples()), Ordering::Relaxed);
            st.beat();
            // Sleep in short steps so a stop request is seen quickly.
            let until = now + POLL;
            while Instant::now() < until && !stop2.load(Ordering::Relaxed) {
                std::thread::sleep(Duration::from_millis(50));
            }
        }
        // Quitting: stop the live tap; a pending start and the graveyard are left (leaked at exit, safe).
        if let Some(l) = live.take() {
            // The retired context is leaked at exit (no 2 s graveyard wait while quitting).
            let _ = l.session.retire();
        }
        drop(pending);
    })?;
    Ok(TapSupervisor { status, stop, done, join: Some(join) })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn running(processes: &[u32], device: u32) -> SessionView {
        SessionView {
            processes: processes.to_vec(),
            device,
            device_alive: true,
            rate_ok: true,
            age_s: 60.0,
            since_callback_s: 0.01,
            silent_s: 0.0,
            never_audio: false,
        }
    }

    fn input<'a>(targets: &'a [u32], device: Option<u32>, session: Option<&'a SessionView>) -> PolicyInput<'a> {
        PolicyInput { targets, device, session, now: 100.0, last_attempt: None, failures: 0 }
    }

    #[test]
    fn healthy_tap_is_kept() {
        let s = running(&[7], 50);
        assert_eq!(decide(&input(&[7], Some(50), Some(&s))), Decision::Keep(TapStatus::Running));
    }

    #[test]
    fn relaunch_device_change_and_death_rebuild() {
        let s = running(&[7], 50);
        assert_eq!(decide(&input(&[9], Some(50), Some(&s))), Decision::Rebuild, "rekordbox relaunched (new object)");
        assert_eq!(decide(&input(&[7], Some(51), Some(&s))), Decision::Rebuild, "other device");
        let dead = SessionView { device_alive: false, ..s.clone() };
        assert_eq!(decide(&input(&[7], Some(50), Some(&dead))), Decision::Rebuild, "unplugged");
        let rate = SessionView { rate_ok: false, ..s.clone() };
        assert_eq!(decide(&input(&[7], Some(50), Some(&rate))), Decision::Rebuild, "44.1 → 48 kHz");
        let stalled = SessionView { since_callback_s: 2.5, ..s.clone() };
        assert_eq!(decide(&input(&[7], Some(50), Some(&stalled))), Decision::Rebuild, "no callbacks");
        let young = SessionView { age_s: 1.0, since_callback_s: 1.0, ..s };
        assert_eq!(decide(&input(&[7], Some(50), Some(&young))), Decision::Keep(TapStatus::Running), "start grace");
    }

    #[test]
    fn new_helpers_only_when_silent() {
        let s = running(&[7], 50);
        assert_eq!(decide(&input(&[7, 8], Some(50), Some(&s))), Decision::Keep(TapStatus::Running), "mid-song: keep");
        let quiet = SessionView { silent_s: 5.0, ..s };
        assert_eq!(decide(&input(&[7, 8], Some(50), Some(&quiet))), Decision::Rebuild);
    }

    #[test]
    fn missing_target_or_device_drops_the_tap() {
        let s = running(&[7], 50);
        assert_eq!(decide(&input(&[], Some(50), Some(&s))), Decision::Drop(TapStatus::TargetNotRunning));
        assert_eq!(decide(&input(&[7], None, Some(&s))), Decision::Drop(TapStatus::DeviceMissing));
        assert_eq!(decide(&input(&[], None, None)), Decision::Drop(TapStatus::TargetNotRunning));
    }

    #[test]
    fn silent_since_start_reports_permission() {
        let s = SessionView { silent_s: 4.5, never_audio: true, ..running(&[7], 50) };
        assert_eq!(decide(&input(&[7], Some(50), Some(&s))), Decision::Keep(TapStatus::SilentNoPermission));
    }

    #[test]
    fn retries_back_off() {
        assert_eq!([0, 1, 2, 3, 4, 9].map(backoff_s), [2.0, 4.0, 8.0, 16.0, 32.0, 32.0]);
        let mut i = input(&[7], Some(50), None);
        assert_eq!(decide(&i), Decision::Rebuild, "first attempt");
        i.last_attempt = Some(97.0);
        i.failures = 1;
        assert_eq!(decide(&i), Decision::Wait(TapStatus::Failed), "3 s < 4 s backoff");
        i.last_attempt = Some(95.0);
        assert_eq!(decide(&i), Decision::Rebuild);
    }

    #[test]
    fn status_round_trips() {
        for s in [
            TapStatus::Starting,
            TapStatus::Running,
            TapStatus::SilentNoPermission,
            TapStatus::TargetNotRunning,
            TapStatus::DeviceMissing,
            TapStatus::StartBlocked,
            TapStatus::Failed,
            TapStatus::Stopped,
            TapStatus::NoCallbacks,
        ] {
            assert_eq!(TapStatus::from_u8(s as u8), s);
        }
    }
}
