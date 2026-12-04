# Kick detection — analysis, design and evaluation (2026-11-30)

Task: `prompt.md` (a robust kick-only detector for psytrance / mentalcore / tekno / hard techno / hardcore that ignores
continuous basslines). This file is the analysis, the architecture, the DSP trade-offs, the evaluation method and the
measured results. It also records what did **not** work.

## 1. Existing architecture (before this work)

- **Where kicks come from:** `Sources/VisAudio/AudioAnalyzer.swift` runs on the analysis thread, per hop of 256
  samples (≈ 5.8 ms). It is fed from the capture ring.
  - **Clock's kick detector** (`kickCount`): a 4th-order LP 180 Hz band through `BandOnsetDetector`. Rise ≥ 6 dB over
    the minimum of the previous 3 hops, above the recent max, within 6 dB of a peak-hold reference, 60 ms refractory.
  - **Plus:** a distorted-kick path (mid-band flux) and an upper-band path (60–180 Hz) for side-chained subs ("Lobotomie").
  - **Kick checks 50–95 ms later** (gated-note test, pitch drop, click) decide which kicks may move the beat grid.
- **Visual kick hits** (`kickHitCount`): every clock kick, plus "loose" roll hits while the clock detector is quiet.
  They drive Face on Kick, Invert on Kick and the Code Rain reversed columns (they fall upward for 3–10 kicks; this replaced the inverted columns on 2026-11-30) through `FXMusicTracker.kickHitSnaps`.
- **Integration point chosen:** a new, separate detector inside `AudioAnalyzer`, fed the same raw hop. It may drive the
  visual hits only. The beat clock keeps its own detector: the Lobotomie, off-beat-lock and Aztecorum fixes all depend
  on it, and it is covered by the clock end-to-end tests.

### Gap analysis against the prompt

| Prompt item | Before | Now |
|---|---|---|
| A. Real-time input, small buffers, mono | ✅ (hop 256, mono master) | unchanged |
| B. Configurable LF band-pass | fixed LP 180 Hz | ✅ `lowHz`/`highHz`/`filterOrder` (default 45–180 Hz, 4th order) |
| C. Energy envelope | ✅ per-hop mean square (dB) | ✅ + configurable power smoothing (default 3 hops ≈ one 55 Hz period) |
| D. Energy derivative | ✅ rise vs min of 3 hops | ✅ configurable (default: vs min of 4 hops, level-aware floor) |
| E. LF spectral flux | ❌ | ✅ IIR filterbank flux 35–200 Hz (5 bands), lower / upper halves separately |
| F. Adaptive threshold | peak-hold reference + window | ✅ median + k·MAD of the onset function (1.5 s) with a floor, + level window |
| G. Combined, weighted decision | fixed rules | ✅ weighted onset function (derivative, LF flux high/low, click, amplitude) + LF-rise gate |
| H. Refractory + a second duplicate guard | 60 ms refractory | ✅ refractory (70 ms) + re-arm hysteresis (onset must fall below ½ threshold) |
| I. Structured events + continuous intensity | counters only | ✅ `KickEvent` (onset, report, latency, confidence, intensity, feature values), `KickDetectorTrace`, `kickPulse` |
| Evaluation (P / R / F1 / latency, comparative) | per-feature tests | ✅ `KickEvalTests` (synthetic, exact truth) + `KickRealProxyTests` (real files, grid proxy) |
| Visualisation | ❌ | ✅ `Scripts/kick-plot.py` (waveform, envelope, derivative, flux, click, onset vs threshold, detections) |

## 2. The new detector — `Sources/VisAudio/KickTransientDetector.swift`

Per hop, on the raw (pre-AGC) mono hop:

1. **Main band** (Butterworth BP `lowHz`–`highHz`) → energy E (dB), power-averaged over `envelopeSmoothingHops`.
2. **Derivative** D = E − min(E over the previous `derivativeLagHops`). The previous level is floored at
   `reference − riseFloorDB` and D is capped at `riseFloorDB`. A sound rising out of near-silence therefore counts by
   its loudness against the band's recent peak, not by its distance from the noise floor.
3. **LF flux**: 5 IIR bands (35–50–70–100–140–200 Hz), each smoothed and differenced the same way. F_low is the mean
   rise of the bands below 95 Hz, F_high of those above. A kick's attack sweeps down from ~150–220 Hz, so it rises in
   the upper bands first. A bass note's fundamental stays below.
4. **Click** C: the same rise on a 1.5–6 kHz band. Optional; weight 0 by default, see §4.
5. **Onset function** O = wD·D + wF·F + wH·F_high + wL·F_low + wC·C + wA·A (A = E above its 1.5 s median).
   - Defaults: wD = 1, wH = 0.5, all other weights 0.
   - Modes `.amplitude` / `.derivative` / `.flux` use a single feature (the prompt's baselines).
6. **Threshold** = max(`thresholdFloor`, median(O) + k·MAD(O)) over the previous 1.5 s.
   - `sensitivity` scales k.
   - The floor stops quiet passages from becoming hypersensitive.
7. **Decision**:
   - O ≥ threshold, armed, and a real low-frequency rise (D ≥ 3 dB or F_high ≥ 6 dB).
   - The band level must be within `levelWindowDB` (10 dB) of its peak-hold reference.
   - A candidate may wait ≤ 2 hops for that level: at the attack hop a kick's body is still 10+ dB under its peak.
8. **Duplicates**: 70 ms refractory **and** re-arm hysteresis. After a kick, O must drop below ½ the threshold before
   the next one.
9. **Output**:
   - `KickEvent`: sequence, onset sample (refined from the band envelope), report sample, latency, confidence,
     intensity, feature values.
   - `trace`: every intermediate value of the hop.
   - `pulse`: 1 on a kick, τ 90 ms.

All buffers are allocated in `init`; `process` does not allocate. Cost: **≈ 45 µs per hop in a debug build** (0.8 % of
the 5.8 ms hop; release is faster).

### Configuration (`KickDetectorConfiguration`)

| Group | Settings |
|---|---|
| Band | `lowHz`, `highHz`, `filterOrder` |
| Envelope / derivative | `envelopeSmoothingHops`, `derivativeLagHops`, `riseFloorDB` |
| LF flux | `fluxBandEdges`, `fluxSplitHz` |
| Click | `clickLowHz` / `clickHighHz` |
| Weights | `weightDerivative`, `weightFlux`, `weightFluxHigh`, `weightFluxLow`, `weightClick`, `weightAmplitude` |
| Adaptive threshold | `thresholdWindowSeconds`, `thresholdK`, `thresholdFloor`, `sensitivity` |
| Decision gates | `minDerivativeDB`, `minFluxHighDB`, `levelWindowDB`, `referenceDecayDBPerSecond`, `minLevelDBFS`, `levelPendingHops` |
| Duplicates | `refractorySeconds`, `rearmFraction` |

`mode`, `.promptDefaults` (35–120 Hz, 150 ms) and `.baseline(mode)` are for comparisons.

**FFT size / hop:** the hop is the analyzer's (256 at 44.1/48 kHz). No FFT is used, see §3.

## 3. DSP trade-offs

- **Spectral flux via an IIR filterbank, not an FFT.** An FFT fine enough to resolve 35–120 Hz needs ≥ 2048 points:
  46 ms of window at 44.1 kHz, about 3× the whole latency budget. The analyzer's 512-point FFT has 86 Hz bins, so
  35–120 Hz is about one bin. Narrow biquads give per-band energies at hop resolution, which keeps the flux idea
  (sum of positive band-energy changes) at time-domain latency.
- **dB rises, not linear differences.** They are level-invariant, so the FLX4 master at −30 dBFS behaves like a
  normalised file. They are floored against the band's own reference, so rises out of silence don't explode.
- **Smoothing vs latency.** A 3-hop power mean removes the 2–5 dB per-hop ripple of a 55 Hz body (measured on real
  masters) and adds about one hop of delay. Measured report latency (attack → decision): p50 ≈ 11 ms, p95 ≈ 22 ms.
  The clock detector's p50 is ≈ 12 ms.
- **Refractory: the prompt's 120–220 ms vs the user's rolls.** The user asked for every kick, close kicks included
  (2026-11-29). A 16th roll at 155 BPM is 97 ms apart and at 175 BPM 86 ms. A ≥ 120 ms refractory drops those, so the
  default is 70 ms plus the re-arm hysteresis as the second duplicate guard. The prompt's value is available as
  `.promptDefaults`.
- **Band: the prompt's 35–120 Hz vs side-chained subs.** 35–120 Hz contains the 30–60 Hz side-chained sub that blinded
  the clock detector on "Lobotomie", and it misses the 120–220 Hz start of the kick's sweep. Measured: worse on both
  test sets (`prompt` column). Default 45–180 Hz.
- **Median + k·MAD over all hops** is close to the floor most of the time: the onset function is zero between
  transients, so median and MAD are small. It rises in dense, continuously changing material (rumbles, distorted bass),
  where it protects against junk. The floor and the level window do most of the work.

## 4. Evaluation

### Method

- **Synthetic, exact truth** (`Tests/VisAudioTests/KickEval.swift`, `KickEvalTests`). 19 generated tracks covering the
  prompt's list:
  - psytrance rolling pluck / sine bass;
  - mentalcore 190;
  - hard-techno rumble;
  - tekno 303;
  - sustained and side-chained sub;
  - syncopated bass;
  - distorted / clipped kicks;
  - layered kicks;
  - quiet kicks;
  - bass with no kick (pluck and off-beat sine);
  - snares / claps with no kick;
  - breakdown and return;
  - irregular kicks and rolls;
  - 175 BPM rolls;
  - hardcore 240;
  - a groove with claps.

  Precision / recall / F1 / false positives / latency percentiles are computed. A hit matches when it is reported 5 ms
  before to 50 ms after the true attack.
  - **Held-out variant:** 48 kHz, tempo ×1.08, other seeds, −30 dBFS.
- **Real files, proxy** (`Tests/ClockE2ETests/KickRealProxyTests.swift`). There are no hand-annotated kicks, so the
  reference is the analyzer's own locked beat grid:
  - **on-beat:** the share of hits within ±40 ms of a grid beat (a stand-in for precision);
  - **coverage:** the share of grid beats with a hit, counted only on beats with a clock kick within ±2 beats (a
    stand-in for recall).

  15 library tracks: weights tuned on 6, validated on the other 9. **Not true precision / recall:** rolls and off-beat
  kicks count as "off-beat", and the grid is weak on soft-kick tracks (GaleteK, Mirage).

### What did not work (recorded on purpose)

The first tuning round used only the synthetic set. It weighted the click band heavily and reached synthetic F1 0.93
(held-out 0.88), with almost no false hits on bass notes or snares. **On real masters it found 0–5 kicks per minute**,
against ≈ 100 actual:
- the click band is always full (hats, synths, limiter), so the click rise stays small;
- the per-hop band energy ripples with the sub's waveform;
- kicks build over 4–5 hops, not 2.

Re-tuned on real files (smoothing, min-based rises, derivative + upper flux), the synthetic advantage over the classic
detector shrank (below). The synthetic bass-rejection cases are now about as hard for it as for the classic detector.
**Real music wins over synthetic results.** Synthetic sets are kept as a regression check only.

### Results (2026-11-30, default configuration)

**Synthetic, exact truth** (P / R / F1; latency p50):

| Visual-hit source | Training set (19 tracks) | Held-out (48 kHz, ×1.08, −30 dBFS) |
|---|---|---|
| Classic (clock detector + roll hits) | 0.680 / 0.754 / **0.715**; 12.3 ms | 0.670 / 0.735 / **0.701**; 13.8 ms |
| New (kick-transient) | 0.635 / 0.929 / **0.755**; 11.4 ms | 0.669 / 0.931 / **0.779**; 10.7 ms |
| Classic + New | 0.607 / 0.969 / **0.746**; 10.6 ms | 0.624 / 0.960 / **0.756**; 10.0 ms |

**Prompt baselines** (training set F1):

| Baseline | F1 |
|---|---|
| Amplitude threshold | 0.302 |
| Energy derivative | 0.746 |
| LF flux | 0.645 |
| Combined | 0.755 |
| Combined with the prompt's 35–120 Hz band and 150 ms refractory | 0.667 |

**Real library, grid proxy** (on-beat / coverage, 15 tracks):

| Source | On-beat | Coverage |
|---|---|---|
| Classic | 0.726 | 0.627 |
| New | 0.734 | 0.659 |
| Classic + New | 0.691 | 0.737 |

- **Tune set** (6 tracks): Classic 0.808 / 0.692, New 0.838 / 0.750.
- **Validation** (9 tracks): Classic 0.638 / 0.555, New 0.616 / 0.558, so a tie.
- **Per track:** New is better on Belzebuth, Symbiotik and Acid Division, and worse on Lobotomie (side-chained sub,
  coverage 0.48 against 0.57) and Mirage.

**Conclusion:** the new detector is a modest gain on real music, not a decisive one. "Classic + New" catches clearly
more beats (+11 points of coverage) at the cost of more off-beat hits.

## 5. What ships

- **Setup › Kick detection (visual triggers):** Classic (default, unchanged behaviour), New, or Classic + New.
  - Saved in the show file.
  - Locked in Show Mode.
  - Switching rebuilds the audio engine break-before-make; the beat clock coasts on its own meanwhile.
- **Visual triggers only.** The beat clock always uses the classic detector, and `kickCount` is identical in every mode
  (tested).
- **Flash safety is unchanged:** the kick effects stay rate-limited (0.11 s). The stacked Invert + Face + Code Rain
  limiter test is never dimmed.
- `AudioFeatures.kickPulse` (0–1, τ 90 ms) and `lastKickHitHostTime` are exposed for any consumer.

## 6. How to run

```
Scripts/test.sh --scratch-path .build-shared --filter KickEvalTests                     # synthetic tables (+ held-out)
KICK_TRACE_DIR=/tmp/kt Scripts/test.sh --scratch-path .build-shared --filter KickEvalTests/compareDetectors
Scripts/kick-plot.py /tmp/kt psy-rolling-pluck 4 7                                          # debug plot → PNG
# real files (build first with Scripts/test.sh … --filter KickRealProxyTests):
VIS_KICK_FILES="a.aiff|b.mp3" swift test --skip-build --scratch-path .build-shared --filter KickRealProxyTests/realFilesProxy
VIS_KICK_FILES="…" KICK_TRACE_DIR=/tmp/rt swift test --skip-build --scratch-path .build-shared --filter KickRealProxyTests/realFilesTrace
VIS_KICK_FILES="…" KICK_SWEEP=1 KICK_CANDS="A:1,0.5,0,0,8;B:1,1,0,0,10" KICK_UNION=A \
  swift test --skip-build --scratch-path .build-shared --filter KickRealProxyTests/realFilesSweep   # weights d,h,l,c,floor
```

## 7. Limitations and next steps

- **Real precision / recall needs annotated kicks.** Tapping or labelling 2–3 tracks (an Audacity label track is
  enough) would replace the grid proxy with true F1 and allow a proper tune.
- **Weak spots of the new detector:** side-chained subs ("Lobotomie"; the classic detector's dedicated path is better
  there), quiet kicks under a louder bassline, and continuous bass notes with a sharp attack. Pluck basslines with no
  kick still fire it.
- **Switching the mode restarts audio capture** (rt-review 2026-11-30 m2): a short dropout, during which the clock
  coasts and the beat tracker re-locks. That's fine as a soundcheck action (locked in Show Mode). A glitch-free version
  would read the source from an atomic setting each hop instead of rebuilding the engine.
- **New-mode hits wait for 1.5 s of signal after a start or reset** (rt-review m1), like the classic roll hits.
- **Not the fix for "DJ mode finds fewer kicks than Spotify"** (still open). That needs a rekordbox REC recording of the
  same track. "Classic + New" may hide it in practice; the cause is unknown.
