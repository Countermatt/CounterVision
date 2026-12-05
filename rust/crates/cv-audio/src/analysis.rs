//! Analysis thread: runs the port of the Swift analyser + beat tracker (`crate::classic`) on the mono sample
//! ring and publishes `AudioFeatures` snapshots (one per 256-sample hop) to the render loop.
//! Allocation-free between session changes: samples are read in place from the ring, the analyser preallocates
//! everything (a new session at another sample rate builds a new analyser on this thread, never on the IO thread).

use crate::classic::{AnalyzerConfiguration, AudioAnalyzer, BeatTrackerConfiguration, Features};
use cv_core::features::AudioFeatures;
use rtrb::{Consumer, Producer, RingBuffer};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// The sample clock's anchor is corrected towards the LOWER envelope of the measured offsets over this window:
/// `now − backlog / sr` is always late by 0 … one IO period + the poll interval, never early.
const ANCHOR_WINDOW_S: f64 = 1.0;
/// Envelope offsets smaller than this are left alone (no needless time steps).
const ANCHOR_DEADBAND_S: f64 = 0.003;
/// The ring stayed empty this long (device stopped / unplugged / app paused): on resume, the wall-clock gap is
/// skipped on the tracker's axis.
const IDLE_GAP_S: f64 = 0.25;
/// Samples handled per ring commit (keeps the producer's free space growing while a backlog is analysed).
const CHUNK: usize = 4096;

pub struct AnalyzerHandle {
    pub features: Consumer<AudioFeatures>,
    /// Samples the analysis thread declared lost (gaps skipped on the beat tracker's axis).
    pub skipped: Arc<AtomicU64>,
    stop: Arc<AtomicBool>,
    join: Option<JoinHandle<()>>,
}

impl Drop for AnalyzerHandle {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
    }
}

/// Maps the analyser's sample axis to seconds since the app epoch.
#[derive(Clone, Copy, Debug)]
struct SampleClock {
    anchor_sample: i64,
    anchor_t: f64,
    sr: f64,
}

impl SampleClock {
    fn time(&self, sample: f64) -> f64 {
        self.anchor_t + (sample - self.anchor_sample as f64) / self.sr
    }
}

/// Converts one analyser hop to the render loop's snapshot.
pub fn to_snapshot(f: &Features, time_of: impl Fn(f64) -> f64) -> AudioFeatures {
    AudioFeatures {
        time: time_of(f.hop_end as f64),
        sub: f.sub,
        low: f.low,
        mid: f.mid,
        high: f.high,
        air: f.air,
        rms: f.rms,
        peak: f.peak,
        kick: f.kick,
        snare: f.snare,
        hat: f.hat,
        acid: f.acid,
        acid_sweep_rate: f.acid_sweep_rate,
        kick_count: f.kick_count,
        snare_count: f.snare_count,
        hat_count: f.hat_count,
        silent: f.silent,
        audio_bpm: f.audio_bpm,
        audio_beat_time: f.audio_beat_sample.map(&time_of).unwrap_or(f64::NAN),
        audio_confidence: f.audio_tempo_confidence,
        audio_locked: f.audio_beat_locked,
        audio_coasting: f.audio_coasting,
        audio_kick_confirmed: f.audio_grid_kick_confirmed,
        audio_grid_epoch: f.audio_grid_epoch,
        audio_kick_shaped: f.audio_grid_kick_shaped_since_seed,
    }
}

/// One producing session: a capture's mono ring, its rate, and a reader of its exact drop counter. A new session
/// replaces the previous one (tap rebuilt after rekordbox relaunched, device change, sample-rate change).
pub struct AudioSession {
    pub samples: Consumer<f32>,
    pub sample_rate: u32,
    pub drops: Box<dyn Fn() -> u64 + Send>,
    /// The same audio continues (tap rebuilt on the same device and rate while a tapped process kept playing,
    /// e.g. a helper process left): the analyser keeps its beat state and only the time the rebuild took is
    /// skipped. False after a relaunch, a device or rate change, or a stall.
    pub continuous: bool,
}

/// Starts the analysis thread. Sessions arrive on `sessions` (the first one usually right away); while there is
/// none, the thread waits. Feature times are seconds since `epoch`, from a sample clock anchored to when samples
/// become readable (≈ capture + device buffer), corrected every second towards the lower envelope of the
/// measured offsets (3 ms deadband).
/// TODO: anchor to the IO proc's host time (Swift `CaptureTimeline`).
///
/// Gaps: samples the IO callback dropped (ring full; the session's `drops` reads its exact counter) are skipped
/// on the analyser's axis after the backlog that preceded them (rtrb drops the NEWEST samples, so the hole follows
/// what is queued — approximately: samples pushed after the hole may already be queued too). A device that stops
/// delivering is detected from an empty ring for `IDLE_GAP_S` and its wall-clock gap skipped on resume.
///
/// Session handover (Swift `beginNewSession`): the old ring and its unread tail are dropped (the old tap's tail is
/// not analysed, unlike Swift's continuous case). `continuous` and same rate → the analyser keeps its state and
/// the wall-clock time the rebuild took is skipped on its axis (tempo and phase kept). Otherwise, same rate → the
/// analyser is reset for a discontinuity (the beat tracker re-seeds; the clock arbiter coasts meanwhile); new
/// rate → a new analyser that carries the monotonic counters and the grid epoch over; the sample clock is
/// re-anchored on the new session.
pub fn spawn_analyzer(
    sessions: std::sync::mpsc::Receiver<AudioSession>,
    epoch: Instant,
    tracker: BeatTrackerConfiguration,
) -> std::io::Result<AnalyzerHandle> {
    let (mut out, features): (Producer<AudioFeatures>, Consumer<AudioFeatures>) = RingBuffer::new(256);
    let stop = Arc::new(AtomicBool::new(false));
    let stop2 = stop.clone();
    let skipped = Arc::new(AtomicU64::new(0));
    let skipped2 = skipped.clone();
    let join = std::thread::Builder::new().name("cv-analysis".into()).spawn(move || {
        let mut session: Option<AudioSession> = None;
        let mut analyzer: Option<AudioAnalyzer> = None;
        let mut sr = 1.0f64;
        let mut clock: Option<SampleClock> = None;
        // Time just after the last sample analysed: a new session's anchor never goes before it (feature times
        // stay monotonic across a handover even if the new ring starts with a large backlog).
        let mut last_end = f64::NEG_INFINITY;
        let mut seen_drops = 0u64;
        // A continuous handover: on the first samples of the new session, skip the gap the rebuild left.
        let mut rebase = false;
        let mut idle_since: Option<f64> = None;
        let (mut window_start, mut window_min) = (0.0f64, f64::INFINITY);
        while !stop2.load(Ordering::Relaxed) {
            // Newest session wins (a burst of rebuilds hands over only the last one).
            let mut fresh = None;
            while let Ok(s) = sessions.try_recv() {
                fresh = Some(s);
            }
            if let Some(s) = fresh {
                let rate = s.sample_rate.max(1) as f64;
                let same_rate = (rate - sr).abs() <= 0.5;
                rebase = s.continuous && same_rate && analyzer.is_some() && clock.is_some();
                match analyzer.as_mut() {
                    Some(_) if rebase => {}
                    Some(a) if same_rate => a.reset_for_discontinuity(),
                    _ => {
                        // The tracker's tempo prior follows the clock profile (Swift pairs them).
                        let mut a = AudioAnalyzer::new(AnalyzerConfiguration { beat: tracker, ..AnalyzerConfiguration::new(rate) });
                        if let Some(old) = analyzer.as_ref() {
                            a.carry_over(&old.features);
                        }
                        analyzer = Some(a);
                    }
                }
                sr = rate;
                if !rebase {
                    clock = None;
                }
                idle_since = None;
                window_min = f64::INFINITY;
                seen_drops = (s.drops)();
                session = Some(s); // drops the previous ring and its tail
            }
            let (Some(sess), Some(analyzer)) = (session.as_mut(), analyzer.as_mut()) else {
                std::thread::sleep(Duration::from_millis(10));
                continue;
            };
            let samples = &mut sess.samples;
            let d0 = (sess.drops)();
            let backlog = samples.slots();
            let now = epoch.elapsed().as_secs_f64();
            if backlog == 0 {
                idle_since.get_or_insert(now);
                std::thread::sleep(Duration::from_millis(2));
                continue;
            }
            // Where the first unread sample sits on the wall clock (≈ now − backlog; late, never early).
            let measured = now - backlog as f64 / sr;
            let next = analyzer.samples_in();
            let c = match clock {
                None => {
                    window_start = now;
                    *clock.insert(SampleClock { anchor_sample: next, anchor_t: measured.max(last_end), sr })
                }
                Some(mut c) => {
                    let offset = measured - c.time(next as f64);
                    if rebase {
                        // Continuous handover: the samples missing while the tap was rebuilt.
                        rebase = false;
                        if offset > 0.0 {
                            let gap = (offset * sr).round() as usize;
                            analyzer.skip(gap);
                            skipped2.fetch_add(gap as u64, Ordering::Relaxed);
                        }
                    } else if let Some(idle) = idle_since
                        && now - idle >= IDLE_GAP_S
                        && offset > IDLE_GAP_S / 2.0
                    {
                        // The device stopped: skip the silent gap on the tracker's axis (keeps the tempo and phase).
                        let gap = (offset * sr).round() as usize;
                        analyzer.skip(gap);
                        skipped2.fetch_add(gap as u64, Ordering::Relaxed);
                    } else {
                        window_min = window_min.min(offset);
                        if now - window_start >= ANCHOR_WINDOW_S {
                            if window_min.abs() > ANCHOR_DEADBAND_S && window_min.is_finite() {
                                c.anchor_t += window_min;
                                clock = Some(c);
                            }
                            window_start = now;
                            window_min = f64::INFINITY;
                        }
                    }
                    c
                }
            };
            idle_since = None;
            let mut left = backlog;
            while left > 0 {
                let Ok(chunk) = samples.read_chunk(left.min(CHUNK)) else { break };
                let (a, b) = chunk.as_slices();
                for part in [a, b] {
                    analyzer.process(part, |an| {
                        // Render drains to the latest; if it is not reading, drop (never block).
                        let _ = out.push(to_snapshot(&an.features, |s| c.time(s)));
                    });
                }
                left -= chunk.len();
                chunk.commit_all();
            }
            last_end = c.time(analyzer.samples_in() as f64);
            // Samples dropped by the IO callback since the last pass: the hole follows the backlog just analysed.
            if d0 > seen_drops {
                let gap = (d0 - seen_drops) as usize;
                analyzer.skip(gap);
                skipped2.fetch_add(gap as u64, Ordering::Relaxed);
            }
            seen_drops = d0;
        }
    })?;
    Ok(AnalyzerHandle { features, skipped, stop, join: Some(join) })
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;

    const SR: f64 = 44_100.0;

    /// Pitch-swept kicks on every beat (150 → 50 Hz), off-beat high-passed noise hats, a quiet pad.
    fn synth(seconds: f64, bpm: f64, kicks: bool) -> Vec<f32> {
        let n = (seconds * SR) as usize;
        let beat = 60.0 / bpm;
        let mut seed = 12345u32;
        let (mut w1, mut w2) = (0.0f64, 0.0f64);
        (0..n)
            .map(|i| {
                let t = i as f64 / SR;
                // Quiet pad (A3 + A4) under everything: hats never play over digital silence in a mix.
                let pad = 2.0 * std::f64::consts::PI * 220.0 * t;
                let mut x = 0.02 * (pad.sin() + 0.5 * (2.0 * pad).sin());
                let tb = t % beat;
                if kicks && tb < 0.2 {
                    let ph = 2.0 * std::f64::consts::PI * (50.0 * tb + 100.0 * 0.03 * (1.0 - (-tb / 0.03).exp()));
                    x += 0.5 * ph.sin() * (-tb / 0.07).exp();
                }
                let th = (t + beat / 2.0) % beat;
                if th < 0.05 {
                    // Hat = white noise differentiated twice (≈ +12 dB/oct: no kick-band energy, like a real hat).
                    seed = seed.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
                    let w = (seed >> 8) as f64 / (1u32 << 24) as f64 - 0.5;
                    x += 0.1 * (w - 2.0 * w1 + w2) * (-th / 0.012).exp();
                    w2 = w1;
                    w1 = w;
                }
                x as f32
            })
            .collect()
    }

    fn run(x: &[f32]) -> Features {
        let mut a = AudioAnalyzer::new(AnalyzerConfiguration::new(SR));
        for block in x.chunks(512) {
            a.process(block, |_| {});
        }
        a.features
    }

    #[test]
    fn locks_to_175_bpm_kicks() {
        let f = run(&synth(12.0, 175.0, true));
        assert!(f.kick_count >= 30, "kicks {}", f.kick_count);
        assert!(f.audio_beat_locked, "not locked");
        assert!((f.audio_bpm - 175.0).abs() < 1.0, "bpm {}", f.audio_bpm);
    }

    /// Like the Swift FeatureTests, counted after the first 2 s (the kick detector's reference starts from nothing).
    #[test]
    fn hats_alone_are_not_kicks() {
        let mut a = AudioAnalyzer::new(AnalyzerConfiguration::new(SR));
        let mut at2 = None;
        for block in synth(8.0, 175.0, false).chunks(512) {
            a.process(block, |an| {
                if at2.is_none() && an.features.hop_end as f64 >= 2.0 * SR {
                    at2 = Some(an.features.kick_count);
                }
            });
        }
        let after2 = a.features.kick_count - at2.unwrap();
        assert!(after2 <= 1, "kicks after 2 s: {after2}");
    }

    /// Session handover on the real analysis thread: kicks on session A (44.1 kHz), then a new session at the same
    /// rate (B: discontinuity reset), then one at 48 kHz (C: new analyser, counters carried). Counters and the grid
    /// epoch never go backwards, times stay finite and increasing, and nothing goes through the idle-gap skip.
    #[test]
    fn sessions_hand_over_without_going_backwards() {
        use std::sync::mpsc::channel;
        let (tx, rx) = channel();
        let epoch = Instant::now();
        let mut h = spawn_analyzer(rx, epoch, BeatTrackerConfiguration::default()).unwrap();
        let mut all: Vec<AudioFeatures> = vec![];
        let mut feed = |rate: u32, seconds: f64, continuous: bool| {
            let x: Vec<f32> = if rate == 44_100 {
                synth(seconds, 175.0, true)
            } else {
                // Same synth, resampled by index (pitch shift is fine: kicks stay kicks).
                let src = synth(seconds * 48_000.0 / SR, 175.0, true);
                (0..(seconds * 48_000.0) as usize).map(|i| src[(i as f64 * SR / 48_000.0) as usize % src.len()]).collect()
            };
            let (mut p, c) = RingBuffer::<f32>::new(x.len());
            for v in &x {
                p.push(*v).unwrap();
            }
            tx.send(AudioSession { samples: c, sample_rate: rate, drops: Box::new(|| 0), continuous }).unwrap();
            // Wait until this session's ring is drained.
            let t = Instant::now();
            while p.slots() < x.len() && t.elapsed() < Duration::from_secs(20) {
                std::thread::sleep(Duration::from_millis(5));
                while let Ok(f) = h.features.pop() {
                    all.push(f);
                }
            }
            std::thread::sleep(Duration::from_millis(50));
            while let Ok(f) = h.features.pop() {
                all.push(f);
            }
            all.len()
        };
        let a0 = feed(44_100, 8.0, false);
        // Continuous rebuild (a helper left): the lock and the grid survive.
        let a = feed(44_100, 3.0, true);
        let b = feed(44_100, 4.0, false);
        let c = feed(48_000, 4.0, false);
        assert!(all[a0 - 1].audio_locked && all[a0].audio_locked, "continuous handover keeps the lock");
        assert_eq!(all[a0].audio_grid_epoch, all[a0 - 1].audio_grid_epoch, "same grid");
        assert!(a > a0 && b > a && c > b, "snapshots {a0} {a} {b} {c}");
        let kicks_a = all[a - 1].kick_count;
        assert!(kicks_a >= 15, "kicks in A: {kicks_a}");
        assert!(all[c - 1].kick_count > all[b - 1].kick_count, "kicks continue after the 48 kHz rebuild");
        for w in all.windows(2) {
            assert!(w[1].kick_count >= w[0].kick_count, "kick count went backwards");
            assert!(w[1].audio_grid_epoch >= w[0].audio_grid_epoch, "grid epoch went backwards");
            assert!(w[1].time.is_finite() && w[1].time >= w[0].time - 1e-9, "time went backwards");
        }
        // First snapshot of B / C against the last one of the session before.
        assert!(!all[a].audio_locked, "B starts unlocked (discontinuity reset)");
        assert!(all[b].audio_grid_epoch > all[b - 1].audio_grid_epoch, "the 48 kHz rebuild counts as a re-seed");
        assert_eq!(h.skipped.load(Ordering::Relaxed), 0, "no idle-gap skip across a handover");
        h.features.pop().ok();
        drop(h);
    }

    #[test]
    fn silence_is_silent_and_finite() {
        let f = run(&vec![0.0; 44_100 * 3]);
        assert!(f.silent && f.audio_bpm == 0.0 && f.kick_count == 0);
    }

    #[test]
    fn non_finite_input_is_survived() {
        let mut x = synth(6.0, 160.0, true);
        for i in (0..x.len()).step_by(997) {
            x[i] = if i % 2 == 0 { f32::NAN } else { f32::INFINITY };
        }
        let f = run(&x);
        assert!(f.rms.is_finite() && f.low.is_finite() && f.audio_bpm.is_finite());
    }
}
