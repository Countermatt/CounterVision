//! Golden test of the clock arbiter port against the Swift `ClockArbiter`. The Swift test `ArbiterGoldenTests`
//! (Tests/ClockE2ETests) runs the Swift analyser + arbiter on the tracker golden scenarios with scripted
//! disturbances (taps, a nudge, a feature freeze, NaN confidence, profile switches) and dumps, per 60 fps frame,
//! the exact inputs the arbiter saw and its outputs. This test feeds the same inputs (raw host ticks, Swift's
//! timebase) to the Rust arbiter and requires the same decisions on every frame and the same beat to ~1e-9.
//! Opt-in: `CV_TRACKER_GOLDEN=<dir> rust/cargo.sh test -p cv-core --test arbiter_golden -- --nocapture`.

#![allow(clippy::panic, clippy::unwrap_used, clippy::expect_used)]

use cv_core::arbiter::{ArbiterAudio, ClockArbiter};
use cv_core::clock::{ClockSettings, Timebase};

fn settings(code: f64) -> ClockSettings {
    match code as i64 {
        1 => ClockSettings::listening(),
        2 => ClockSettings::rekordbox_hardcore(),
        _ => ClockSettings::rekordbox(),
    }
}

#[test]
fn arbiter_matches_swift() {
    let Ok(dir) = std::env::var("CV_TRACKER_GOLDEN") else {
        eprintln!("CV_TRACKER_GOLDEN not set: skipped");
        return;
    };
    let manifest = std::fs::read_to_string(format!("{dir}/arbiter-manifest.txt")).expect("arbiter manifest");
    let mut cases = 0;
    for line in manifest.lines() {
        let p: Vec<&str> = line.split_whitespace().collect();
        let (name, fields, numer, denom): (&str, usize, u32, u32) =
            (p[0], p[1].parse().unwrap(), p[2].parse().unwrap(), p[3].parse().unwrap());
        assert_eq!(fields, 28);
        let bytes = std::fs::read(format!("{dir}/{name}.arb")).expect("arb file");
        let v: Vec<f64> = bytes.chunks_exact(8).map(|c| f64::from_le_bytes(c.try_into().unwrap())).collect();
        let tb = Timebase { numer, denom };
        let mut arb = ClockArbiter::new(ClockSettings::rekordbox(), tb);
        let mut worst_beat = 0.0f64;
        let mut worst_bpm = 0.0f64;
        let mut frames = 0;
        for (i, r) in v.chunks_exact(fields).enumerate() {
            let a = ArbiterAudio {
                host_time: r[1] as u64,
                bpm: r[2],
                beat_host_time: r[3] as u64,
                confidence: r[4] as f32,
                beat_locked: r[5] != 0.0,
                coasting: r[6] != 0.0,
                grid_epoch: r[7] as u32,
                kick_confirmed: r[8] != 0.0,
                kick_shaped_since_seed: r[9] != 0.0,
                kick_count: r[10] as u32,
                silent: r[11] != 0.0,
            };
            match r[12] as i64 {
                1 => arb.tap(r[13] as u64),
                2 => arb.nudge(r[13]),
                3 => arb.set_settings(settings(r[13])),
                _ => {}
            }
            let s = arb.step(r[0] as u64, &a);
            let d = *arb.diagnostics();
            let ctx = || {
                format!(
                    "{name} frame {i} (t {:.4} s): swift src {} bpm {:.6} beat {:.9} healthy {} pending {} block {} | \
                     rust src {} bpm {:.6} beat {:.9} healthy {} pending {} block {}",
                    tb.seconds(r[0] as u64) - 1000.0, r[14], r[15], r[16], r[21], r[22], r[25],
                    s.source as u8, s.bpm, s.beat, d.audio_healthy, d.audio_tempo_pending as u8, d.audio_entry_blocked as u8
                )
            };
            assert_eq!(s.source as u8 as f64, r[14], "source: {}", ctx());
            assert_eq!(d.audio_healthy as u8 as f64, r[21], "audio healthy: {}", ctx());
            assert_eq!(d.audio_tempo_pending as u8 as f64, r[22], "tempo pending: {}", ctx());
            assert_eq!(d.audio_tempo_only as u8 as f64, r[24], "tempo only: {}", ctx());
            assert_eq!(d.audio_entry_blocked as u8 as f64, r[25], "entry block: {}", ctx());
            assert_eq!(d.audio_tracker_double as u8 as f64, r[27], "tracker double: {}", ctx());
            assert_eq!(s.locked as u8 as f64, r[18], "locked: {}", ctx());
            assert_eq!(s.coasting as u8 as f64, r[19], "coasting: {}", ctx());
            assert_eq!(s.confidence as f64, r[17], "confidence: {}", ctx());
            let db = (s.beat - r[16]).abs();
            let dp = (s.bpm - r[15]).abs();
            assert!(db < 1e-9, "beat: {}", ctx());
            assert!(dp < 1e-9, "bpm: {}", ctx());
            assert!((d.smoothed_audio_bpm - r[23]).abs() < 1e-9, "smoothed bpm: {}", ctx());
            assert!((d.phase_error_beats - r[26]).abs() < 1e-9, "phase error: {}", ctx());
            assert!((s.coasting_seconds - r[20]).abs() < 1e-9, "coasting seconds: {}", ctx());
            worst_beat = worst_beat.max(db);
            worst_bpm = worst_bpm.max(dp);
            frames += 1;
        }
        println!("{name:24} {frames:5} frames  worst |Δbeat| {worst_beat:.2e}  |Δbpm| {worst_bpm:.2e}");
        cases += 1;
    }
    assert!(cases >= 10, "expected the 11 scenarios, found {cases}");
}
