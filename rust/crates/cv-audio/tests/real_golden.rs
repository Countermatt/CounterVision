//! Real recordings through both builds: the Rust analyser + beat tracker + clock arbiter against the Swift app.
//! Reference runs: `VIS_REAL_GOLDEN=<dir> VIS_REAL_FILES="a.wav|b.mp3" swift test --skip-build --scratch-path
//! .build-shared --filter RealGoldenTests` (repo root), then
//! `CV_REAL_GOLDEN=<dir> rust/cargo.sh test --release -p cv-audio --test real_golden -- --nocapture`.
//! Skipped (passes) when `CV_REAL_GOLDEN` is unset.
//!
//! There is no ground truth on real music, and a real track has thousands of threshold crossings: a 1e-7 FFT
//! difference can flip one decision and the trackers then follow slightly different paths for a while. So beyond
//! the stateless per-hop streams this compares the two runs' behaviour:
//! 1. Levels / bands / AGC per hop (tight).
//! 2. Kick / snare / hat counts; kick onsets matched within 1 hop.
//! 3. Tracker: hops where both agree (same lock state, tempo within 0.5 %), lock / confirmed / coasting shares,
//!    beat phase difference when both are locked at the same tempo.
//! 4. Clock, end to end (each build's analyser → its own arbiter at 60 fps, as `ArbiterGoldenTests` feeds it):
//!    frames with the same source, source shares, visual beat phase difference when both follow the audio.
#![allow(clippy::panic, clippy::unwrap_used, clippy::expect_used)]

mod common;
use common::*;

use cv_audio::classic::{AnalyzerConfiguration, AudioAnalyzer};
use cv_core::arbiter::{ArbiterAudio, ClockArbiter};
use cv_core::clock::{ClockSettings, ClockSource, Timebase};
use std::path::Path;

const ARB_FIELDS: usize = 28;

fn pct(v: &mut [f64], p: f64) -> f64 {
    if v.is_empty() {
        return f64::NAN;
    }
    v.sort_by(|a, b| a.total_cmp(b));
    v[((v.len() - 1) as f64 * p).round() as usize]
}

fn wrap1(x: f64) -> f64 {
    x - x.round()
}

#[derive(Debug, Default)]
#[allow(dead_code)] // read through Debug
struct Shares {
    locked: f64,
    confirmed: f64,
    coasting: f64,
    seeds: f64,
}

fn shares(rows: &[[f64; F]]) -> Shares {
    let n = rows.len().max(1) as f64;
    Shares {
        locked: rows.iter().filter(|r| r[4] != 0.0).count() as f64 / n,
        confirmed: rows.iter().filter(|r| r[7] != 0.0).count() as f64 / n,
        coasting: rows.iter().filter(|r| r[5] != 0.0).count() as f64 / n,
        seeds: rows.last().map(|r| r[6]).unwrap_or(0.0),
    }
}

#[test]
fn real_recordings_match_swift() {
    let Ok(dir) = std::env::var("CV_REAL_GOLDEN") else {
        eprintln!("CV_REAL_GOLDEN not set: skipped");
        return;
    };
    let dir = Path::new(&dir);
    let manifest = std::fs::read_to_string(dir.join("real-manifest.txt")).unwrap();
    let mut failures = vec![];
    for line in manifest.lines().filter(|l| !l.trim().is_empty()) {
        let p: Vec<&str> = line.split_whitespace().collect();
        let (name, sr) = (p[0], p[1].parse::<f64>().unwrap());
        let tb = Timebase { numer: p[3].parse().unwrap(), denom: p[4].parse().unwrap() };
        let pcm = read_f32(&dir.join(format!("{name}.pcm")));
        let swift: Vec<[f64; F]> =
            read_f64(&dir.join(format!("{name}.hops"))).chunks_exact(F).map(|c| c.try_into().unwrap()).collect();
        let sarb = read_f64(&dir.join(format!("{name}.arb")));

        // Rust analyser, recording each hop and the arbiter input it publishes.
        let base = tb.host(1000.0);
        let at = |s: f64| base + tb.host(s / sr);
        let mut a = AudioAnalyzer::new(AnalyzerConfiguration::new(sr));
        let hop = a.hop as f64;
        let mut rust: Vec<[f64; F]> = Vec::with_capacity(swift.len());
        let mut feats: Vec<ArbiterAudio> = Vec::with_capacity(swift.len());
        for block in pcm.chunks(512) {
            a.process(block, |a| {
                rust.push(record(a));
                let f = &a.features;
                feats.push(ArbiterAudio {
                    host_time: at(f.hop_end as f64),
                    bpm: f.audio_bpm,
                    beat_host_time: f.audio_beat_sample.map(at).unwrap_or(0),
                    confidence: f.audio_tempo_confidence,
                    beat_locked: f.audio_beat_locked,
                    coasting: f.audio_coasting,
                    grid_epoch: f.audio_grid_epoch,
                    kick_confirmed: f.audio_grid_kick_confirmed,
                    kick_shaped_since_seed: f.audio_grid_kick_shaped_since_seed,
                    kick_count: f.kick_count,
                    silent: f.silent,
                });
            });
        }
        assert_eq!(rust.len(), swift.len(), "{name}: hop count");
        let secs = pcm.len() as f64 / sr;

        // Tier 1: stateless per-hop streams.
        let mut tier1 = String::new();
        for &i in &[13usize, 14, 15, 16, 17, 18, 19, 20, 21, 25] {
            let tol = if NAMES[i] == "inputDB" { 0.01 } else { 0.002 };
            let mut worst = 0.0f64;
            let mut over = 0usize;
            for (r, s) in rust.iter().zip(&swift) {
                let d = (r[i] - s[i]).abs() / if NAMES[i] == "agcGain" { s[i].abs().max(1.0) } else { 1.0 };
                worst = worst.max(d);
                if d > tol {
                    over += 1;
                }
            }
            tier1 += &format!(" {}={worst:.1e}", NAMES[i]);
            if over > 0 {
                failures.push(format!("{name}: {} over tolerance on {over} hops (worst {worst:.3e})", NAMES[i]));
            }
        }

        // Tier 2: onsets.
        let (rk, sk) = (kick_times(&rust), kick_times(&swift));
        let mut matched = 0;
        let mut j = 0;
        for &t in &sk {
            while j < rk.len() && rk[j] < t - hop / sr {
                j += 1;
            }
            if j < rk.len() && (rk[j] - t).abs() <= hop / sr {
                matched += 1;
                j += 1;
            }
        }
        let last = |v: &[[f64; F]], i: usize| v.last().map(|r| r[i]).unwrap_or(0.0);
        let counts = format!(
            "kicks {}/{} (matched {matched}, {:.0}/min) snares {}/{} hats {}/{}",
            last(&rust, 9),
            last(&swift, 9),
            last(&swift, 9) / secs * 60.0,
            last(&rust, 10),
            last(&swift, 10),
            last(&rust, 11),
            last(&swift, 11)
        );
        let close = |r: f64, s: f64, rel: f64| (r - s).abs() <= (s.abs() * rel).max(2.0);
        if !(close(last(&rust, 9), last(&swift, 9), 0.01) && matched as f64 >= 0.98 * sk.len() as f64) {
            failures.push(format!("{name}: kick onsets differ: {counts}"));
        }
        if !close(last(&rust, 10), last(&swift, 10), 0.03) || !close(last(&rust, 11), last(&swift, 11), 0.03) {
            failures.push(format!("{name}: snare/hat counts differ: {counts}"));
        }

        // Tier 3: tracker agreement.
        let mut agree = 0usize;
        let mut phase_ms = vec![];
        let mut first_div: Option<usize> = None;
        for (h, (r, s)) in rust.iter().zip(&swift).enumerate() {
            let same_tempo = s[1] > 0.0 && (r[1] / s[1] - 1.0).abs() < 0.005;
            let ok = r[4] == s[4] && (same_tempo || (r[1] == 0.0 && s[1] == 0.0));
            if ok {
                agree += 1;
            } else if first_div.is_none() {
                first_div = Some(h);
            }
            if r[4] != 0.0 && s[4] != 0.0 && same_tempo && r[2] >= 0.0 && s[2] >= 0.0 {
                // lastBeatFrame is in hops; compare modulo the beat period.
                let period_hops = 60.0 / s[1] * sr / hop;
                phase_ms.push(wrap1((r[2] - s[2]) / period_hops).abs() * 60_000.0 / s[1]);
            }
        }
        let agree_share = agree as f64 / rust.len().max(1) as f64;
        let (shr, shs) = (shares(&rust), shares(&swift));
        let (ph50, ph95) = (pct(&mut phase_ms.clone(), 0.5), pct(&mut phase_ms, 0.95));
        if agree_share < 0.95
            || (shr.locked - shs.locked).abs() > 0.03
            || (shr.confirmed - shs.confirmed).abs() > 0.03
            || ph95 > 2.0
        {
            failures.push(format!(
                "{name}: trackers differ: agree {agree_share:.3}, phase p95 {ph95:.2} ms\n     rust  {shr:?}\n     swift {shs:?}"
            ));
        }

        // Tier 4: clock end to end.
        let mut arb = ClockArbiter::new(ClockSettings::rekordbox(), tb);
        let (fps, lead) = (60.0, 0.02);
        let mut k = 0;
        let mut cur = ArbiterAudio::default();
        let mut same_src = 0usize;
        let mut src_r = [0usize; 5];
        let mut src_s = [0usize; 5];
        let mut beat_ms = vec![];
        let mut frames = 0usize;
        for (fi, srow) in sarb.chunks_exact(ARB_FIELDS).enumerate() {
            let ts = (fi + 1) as f64 / fps;
            let t = base + tb.host(ts);
            while k < feats.len() && tb.delta(feats[k].host_time, base) <= ts - lead {
                cur = feats[k];
                k += 1;
            }
            let s = arb.step(t, &cur);
            let ss = srow[14] as usize;
            src_r[s.source as usize] += 1;
            src_s[ss.min(4)] += 1;
            if s.source as usize == ss {
                same_src += 1;
            }
            if s.source == ClockSource::Audio && ss == 1 && (s.bpm / srow[15] - 1.0).abs() < 0.005 {
                beat_ms.push(wrap1(s.beat - srow[16]).abs() * 60_000.0 / srow[15]);
            }
            frames += 1;
        }
        let n = frames.max(1) as f64;
        let audio_r = src_r[1] as f64 / n;
        let audio_s = src_s[1] as f64 / n;
        let same_share = same_src as f64 / n;
        let (b50, b95) = (pct(&mut beat_ms.clone(), 0.5), pct(&mut beat_ms, 0.95));
        if same_share < 0.95 || (audio_r - audio_s).abs() > 0.03 || b95 > 2.0 {
            failures.push(format!(
                "{name}: clocks differ: same source {same_share:.3}, audio {audio_r:.3} vs {audio_s:.3}, beat p95 {b95:.2} ms"
            ));
        }

        eprintln!(
            "── {name} ({secs:.0} s)\n   tier1:{tier1}\n   tier2: {counts}\n   tracker: agree {agree_share:.4}, first \
             divergence {}, phase |Δ| p50 {ph50:.3} p95 {ph95:.3} ms\n     rust  {shr:?}\n     swift {shs:?}\n   \
             clock: same source {same_share:.4}; audio/tap/free rust {:.3}/{:.3}/{:.3} swift {:.3}/{:.3}/{:.3}; visual \
             beat |Δ| p50 {b50:.3} p95 {b95:.3} ms",
            first_div.map(|h| format!(
                "hop {h} ({:.1} s: rust {:.2} BPM locked {} / swift {:.2} locked {})",
                h as f64 * hop / sr,
                rust[h][1],
                rust[h][4],
                swift[h][1],
                swift[h][4]
            ))
            .unwrap_or_else(|| "none".into()),
            audio_r,
            src_r[2] as f64 / n,
            src_r[3] as f64 / n,
            audio_s,
            src_s[2] as f64 / n,
            src_s[3] as f64 / n,
        );
    }
    assert!(failures.is_empty(), "\n{}", failures.join("\n"));
}
