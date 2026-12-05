//! Golden comparison of the ported analyser + beat tracker against the Swift app.
//! Reference runs: `VIS_TRACKER_GOLDEN=<dir> swift test --skip-build --scratch-path .build-shared --filter TrackerGoldenTests`
//! (from the repo root), then `CV_TRACKER_GOLDEN=<dir> rust/cargo.sh test -p cv-audio --test tracker_golden -- --nocapture`.
//! Skipped (passes) when `CV_TRACKER_GOLDEN` is unset.
//!
//! Tiers (the tracker has thresholds and hysteresis: a 1e-7 FFT difference may flip a branch, so the two runs are not
//! compared hop by hop beyond the stateless streams):
//! 1. Levels / bands / AGC per hop, tight tolerance; the first divergent hop is printed.
//! 2. Onsets: kick / snare / hat counts, kick onset times matched within 1 hop.
//! 3. Tracker behaviour against the ground-truth beats: time to first lock, share of hops locked, tempo and phase
//!    error while locked, kick-confirmed share.
#![allow(clippy::panic, clippy::unwrap_used, clippy::expect_used)]

use cv_audio::classic::{AnalyzerConfiguration, AudioAnalyzer};
use std::path::Path;

mod common;
use common::*;

#[derive(Debug, Default)]
struct Behaviour {
    first_lock_s: f64,
    locked_share: f64,
    confirmed_share: f64,
    median_bpm_err: f64,
    median_phase_err_ms: f64,
    phase_ok_share: f64,
    seeds: f64,
}


/// Tracker behaviour against the truth beats, judged from 4 s on.
fn behaviour(rows: &[[f64; F]], beats: &[f64], sr: f64, hop: f64) -> Behaviour {
    let mut b = Behaviour { first_lock_s: f64::NAN, ..Default::default() };
    let (mut locked, mut confirmed, mut n) = (0usize, 0usize, 0usize);
    let mut bpm_errs = vec![];
    let mut ph_errs = vec![];
    for r in rows {
        let t = r[0] * hop / sr;
        if r[4] > 0.5 && b.first_lock_s.is_nan() {
            b.first_lock_s = t;
        }
        if t < 4.0 {
            continue;
        }
        n += 1;
        if r[4] > 0.5 {
            locked += 1;
            if r[7] > 0.5 {
                confirmed += 1;
            }
            // Truth: the local beat period around t, and the distance of the estimated beat to the nearest truth beat.
            let i = beats.partition_point(|&x| x <= t);
            if i >= 1 && i < beats.len() {
                let period = beats[i] - beats[i - 1];
                bpm_errs.push((r[1] - 60.0 / period).abs());
                if r[2] >= 0.0 {
                    let bt = r[2] * hop / sr;
                    let j = beats.partition_point(|&x| x <= bt);
                    let d = [j.wrapping_sub(1), j].iter().filter_map(|&k| beats.get(k)).map(|&x| (x - bt).abs()).fold(f64::MAX, f64::min);
                    ph_errs.push(d * 1000.0);
                }
            }
        }
    }
    let med = |v: &mut Vec<f64>| {
        if v.is_empty() {
            return f64::NAN;
        }
        v.sort_by(f64::total_cmp);
        v[v.len() / 2]
    };
    b.phase_ok_share = if ph_errs.is_empty() { 0.0 } else { ph_errs.iter().filter(|&&e| e < 30.0).count() as f64 / ph_errs.len() as f64 };
    b.locked_share = locked as f64 / n.max(1) as f64;
    b.confirmed_share = confirmed as f64 / n.max(1) as f64;
    b.median_bpm_err = med(&mut bpm_errs);
    b.median_phase_err_ms = med(&mut ph_errs);
    b.seeds = rows.last().map(|r| r[6]).unwrap_or(0.0);
    b
}

#[test]
fn analyzer_and_tracker_match_swift() {
    let Ok(dir) = std::env::var("CV_TRACKER_GOLDEN") else {
        eprintln!("CV_TRACKER_GOLDEN not set: skipped");
        return;
    };
    let dir = Path::new(&dir);
    let manifest = std::fs::read_to_string(dir.join("manifest.txt")).unwrap();
    let mut failures = vec![];
    for line in manifest.lines().filter(|l| !l.trim().is_empty()) {
        let parts: Vec<&str> = line.split_whitespace().collect();
        let (name, sr, fields) = (parts[0], parts[1].parse::<f64>().unwrap(), parts[2].parse::<usize>().unwrap());
        assert_eq!(fields, F, "{name}: field count");
        let pcm = read_f32(&dir.join(format!("{name}.pcm")));
        let swift: Vec<[f64; F]> = read_f64(&dir.join(format!("{name}.hops"))).chunks_exact(F).map(|c| c.try_into().unwrap()).collect();
        let beats: Vec<f64> = std::fs::read_to_string(dir.join(format!("{name}.beats")))
            .unwrap()
            .lines()
            .filter_map(|l| l.trim().parse().ok())
            .collect();

        let mut a = AudioAnalyzer::new(AnalyzerConfiguration::new(sr));
        let hop = a.hop as f64;
        let mut rust: Vec<[f64; F]> = Vec::with_capacity(swift.len());
        for block in pcm.chunks(512) {
            a.process(block, |a| rust.push(record(a)));
        }
        assert_eq!(rust.len(), swift.len(), "{name}: hop count");

        // Tier 1: per-hop streams.
        let tol = |i: usize| match NAMES[i] {
            "inputDB" => 0.01,
            "agcGain" => 0.002,
            _ => 0.002,
        };
        let mut tier1 = String::new();
        for &i in &[13usize, 14, 15, 16, 17, 18, 19, 20, 21, 25] {
            let (mut worst, mut at) = (0.0f64, 0usize);
            let mut first: Option<usize> = None;
            for (h, (r, s)) in rust.iter().zip(&swift).enumerate() {
                let d = (r[i] - s[i]).abs() / if NAMES[i] == "agcGain" { s[i].abs().max(1.0) } else { 1.0 };
                if d > worst {
                    worst = d;
                    at = h;
                }
                if d > tol(i) && first.is_none() {
                    first = Some(h);
                }
            }
            tier1 += &format!(" {}={:.1e}@{}", NAMES[i], worst, at);
            if let Some(h) = first {
                failures.push(format!(
                    "{name}: {} diverges at hop {h} (rust {} vs swift {}), worst {worst:.3e} at hop {at}",
                    NAMES[i], rust[h][i], swift[h][i]
                ));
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
            "kicks {}/{} (matched {matched}) snares {}/{} hats {}/{} kickHits {}/{}",
            last(&rust, 9),
            last(&swift, 9),
            last(&rust, 10),
            last(&swift, 10),
            last(&rust, 11),
            last(&swift, 11),
            last(&rust, 12),
            last(&swift, 12)
        );
        let close = |r: f64, s: f64, rel: f64| (r - s).abs() <= (s.abs() * rel).max(2.0);
        if !(close(last(&rust, 9), last(&swift, 9), 0.01) && matched as f64 >= 0.98 * sk.len() as f64) {
            failures.push(format!("{name}: kick onsets differ: {counts}"));
        }
        if !close(last(&rust, 10), last(&swift, 10), 0.03) || !close(last(&rust, 11), last(&swift, 11), 0.03) {
            failures.push(format!("{name}: snare/hat counts differ: {counts}"));
        }

        // Tier 3: tracker behaviour.
        let (br, bs) = (behaviour(&rust, &beats, sr, hop), behaviour(&swift, &beats, sr, hop));
        let first_div = rust.iter().zip(&swift).position(|(r, s)| r[4] != s[4] || (r[1] - s[1]).abs() > 0.05);
        eprintln!("── {name}\n   tier1:{tier1}\n   tier2: {counts}\n   rust  {br:?}\n   swift {bs:?}\n   first tracker divergence: {:?}",
            first_div.map(|h| format!("hop {h} ({:.2} s): rust bpm {:.2} locked {} / swift bpm {:.2} locked {}",
                h as f64 * hop / sr, rust[h][1], rust[h][4], swift[h][1], swift[h][4])));
        let lock_ok = (br.first_lock_s.is_nan() && bs.first_lock_s.is_nan()) || (br.first_lock_s - bs.first_lock_s).abs() <= 0.5;
        if !lock_ok
            || (br.locked_share - bs.locked_share).abs() > 0.03
            || (br.confirmed_share - bs.confirmed_share).abs() > 0.05
            || (br.median_bpm_err - bs.median_bpm_err).abs() > 0.3
            || (br.median_phase_err_ms - bs.median_phase_err_ms).abs() > 3.0
            || (br.phase_ok_share - bs.phase_ok_share).abs() > 0.03
        {
            failures.push(format!("{name}: tracker behaviour differs\n     rust  {br:?}\n     swift {bs:?}"));
        }
    }
    assert!(failures.is_empty(), "\n{}", failures.join("\n"));
}
