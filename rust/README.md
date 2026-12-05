# COUNTERVISION: Rust/wgpu port (experimental)

A port of COUNTERVISION to **Rust + wgpu**, started on macOS (wgpu runs on Metal there), aiming at Windows and Linux later. The Swift app in the repo root **stays the gig app and the reference**. This port is checked against it numerically.

> ⚠️ **Development build: never use it for an audience.** The flash limiter is ported and matches the Swift one exactly on the golden scenarios, and the display-output rules (CLAUDE.md §3a) are in. Still missing: the on-hardware check of the gig HDMI output (CLAUDE.md §1b), which is what clears the limiter for audiences, and live tests of the tap upkeep on the rig. `--output` exists to run that check at home.

## What works today (2026-12-05)

| Part | State |
|---|---|
| `cv-core` | GPU uniform layouts (byte-identical to the Metal structs). **Clock arbiter: a line-for-line port of the Swift `ClockArbiter`** for the chain audio beat tracker → tap tempo → internal (coasting), with its tempo filter, entry gates, tempo-only mode, nudge and `ClockSettings` profiles; golden-tested against Swift (see below). Port of `FXMusicTracker`. Scene parameter mapping. Tunnel CPU logic. |
| `cv-render` | wgpu renderer, non-sRGB `bgra8Unorm` output like the Swift app. WGSL port of the shared shader helpers and of the **Geometric Tunnel** scene. naga validation test. **Golden test against Metal.** **Per-pixel flash limiter** (`limiter.wgsl`, `limiter.rs`): a port of the Swift limiter (WCAG transitions per output pixel, 25 % area rule, recovery mode, strobe cap, skipped frames, render-rect changes, nearest-texel final pass). On the 18 golden scenarios the gain and every output byte are identical to Swift, and an independent CPU WCAG checker on the output bytes agrees. In the app the scene renders into a 1080p internal target, and the final pass is the only way it reaches the window. |
| `cv-audio` | **Core Audio process tap**, ported from the Swift app: a per-device tap on rekordbox (or the Listening-rig apps), read through a private aggregate device. It uses master = tap channels 1/2, never the headphone cue, and `AudioDeviceStart` runs on its own thread with a 3 s timeout. Input devices also work through cpal. Both IO callbacks only downmix into a lock-free ring. **Analysis = a line-for-line port of the Swift analyser and beat tracker** (`src/classic/`: AGC, kick / snare / hat detectors with the kick check and pitch-drop shape test, the 60–180 Hz side-chained-sub detector, bands, acid, tempo estimator + beat-grid PLL), golden-tested against Swift. Not ported: the visual-only `KickTransientDetector`. **Tap upkeep:** the tap is rebuilt when rekordbox relaunches, the device changes or dies, or the rate changes (see below). |
| `countervision` | Window, render loop at vsync, keyboard control. **Live-safety basics** from the first rt-review: GPU errors are counted instead of crashing; a lost surface is recreated and a lost device rebuilt; a frame watchdog restarts redraws that stop; audio that stops arriving shows **AUDIO LOST** while the visuals keep running; the beat is sampled at presentation time; the window is capped at the GPU's texture limit. |

**Beat tracker golden test.** On 10 synthetic scenarios (steady 130 / 175 / 250 BPM, a 170 → 180 fader ramp, breakdown and re-lock, a same-tempo cut ½ beat off, a tempo cut, dnb, rolling bass, an off-beat-bass breakdown), the Rust analyser gives the same kick, snare and hat counts as Swift, with every kick onset within 1 hop. Levels and bands differ by ≤ 2e-5 per hop, and the tracker's lock time, locked share, kick-confirmed share, tempo error and phase error agree to ~1e-8. The lock state never diverges. 250 BPM reads 125 in both, as the 120–220 prior intends.

**Real recordings (2026-12-05).** Four recordings went through both builds: a 26-minute mentalcore mix recorded by rekordbox-dj (master output), an acid track, a 180 BPM track and a 130 BPM house track, about 44 minutes in all. Each build's analyser drives its own arbiter, as in the app.

| | mix (26 min) | acid | 180 BPM | 130 house |
|---|---|---|---|---|
| Kicks, Rust / Swift | 2788 / 2788 | 529 / 529 | 710 / 710 | 796 / 796 |
| Tracker hops in agreement | 98.7 % | 100 % | 100 % | 100 % |
| Clock frames on the same source | 99.6 % | 100 % | 100 % | 100 % |
| Share of time the audio drives the clock (both) | 41 % | 24 % | 61 % | 76 % |

- Levels and bands differ by ≤ 1e-5 per hop on every file. Snare and hat counts are identical.
- In the mix, one tracker decision flips at 196 s (one extra re-seed in Swift). The two then follow slightly different paths for a while.
- When both follow the audio at the same tempo, the visual beats differ by 0.000 ms (p95).

So the Rust port behaves like the Swift app on real music, including its weak spots. The kick confirmation is the bottleneck in both. On the mix, audio sets the phase 41 % of the time; for about a third of the time the tracker is locked but the gate is waiting for kicks, and the clock follows the tempo only. This is the open risk already noted in CLAUDE.md §2, not a port difference.

**Clock arbiter golden test.** A Swift test runs the Swift analyser and `ClockArbiter` at 60 fps on the tracker scenarios (plus a 100 BPM one for the half-time fold) with scripted disturbances: taps during the cold start, a nudge, a 1.2 s feature freeze, NaN confidence frames and profile switches. It dumps the exact inputs the arbiter saw each frame. The Rust arbiter, fed the same inputs (raw host ticks, Swift's timebase), makes the **same decision on every frame** (source, health, pending tempo change, entry block, tempo-only, locked, coasting) and gives the **same beat and tempo bit for bit**. A planted 10 ms change to one hold time makes the test fail at the first divergent frame.

What the arbiter does (same as the Swift app's rekordbox / Listening chain):
- Audio drives only a stable, kick-backed grid (2 beats without a re-seed, kick confirmation held 1 beat, or the 8-beat valve with a kick-shaped hit), with a 0.5 s health hold. A re-seed no kick backs drops it at once.
- Its tempo goes through the filter: EMA for small changes, held tempo steps, octave flips folded back unless they persist, the preferred range (110–220 rekordbox, 90–180 listening, 150–260 hardcore).
- A grid the kick gate rejects sets the tempo only (≤ 8 %/s), never the phase. Otherwise the clock coasts at the last tempo.
- The visual beat is never set: it advances at the source tempo plus a correction capped at ±8 % (τ = ½ beat), so every source change, tap and nudge is slewed.
- Tap tempo counts only when tapped after the last frame audio drove the clock.

`--profile` sets the beat tracker's tempo prior and the clock's range together, as the Swift app pairs them. Key autorepeat is ignored, so a held Space or ↑ does nothing more than one press.

Not ported yet, next to the Swift clock:
- Ableton Link and rkbx_link sources, and the clock warnings that go with them.
- `ClockRecorder` replay, the command queue and the diagnostics triple buffer (commands are direct calls on the render loop).
- Profile switching while running (`--profile` is a launch option).
- Real presentation times: the frame time is now + an estimated present delay (± 1 frame), not the display link's timestamp.
- Event-time taps: a tap is stamped when the render loop handles the key (0 to 1 frame late).

Golden-test coverage: the test needs the Swift dumps (`CV_TRACKER_GOLDEN`), otherwise it skips. It runs at a fixed 60 fps, so the relock after a render gap > 1 s and `handover` are only checked by reading; the ×2 tracker give-up never triggers in these scenarios (a pending octave flip does, in steady-250).

**Audio timing.** Feature times come from a sample clock anchored to when samples become readable. It is corrected every second towards the lower envelope of the measured offsets, since that reading can only be late. Samples the IO callback drops (ring full) are skipped on the tracker's axis using the exact drop counter. A device that stops delivering is skipped by its wall-clock gap when it resumes.

Known gaps:
- No anchoring to the IO proc's host time, and no output-latency compensation, so expect a fixed offset against the speakers.
- No handling of a sample-rate change (restart the app).
- The comparison with Swift only covers 44.1 kHz; 96 and 192 kHz cases are still to add.

**Tunnel golden test.** The Rust tunnel matches the Metal original on four fixed frames (960×540; all 4 palettes, quality 0/1/2, slow / mid / fast layer). 100 % of pixels are within 1/255, and the worst single difference is 0.006. The test fails if the mean difference exceeds 0.002, if fewer than 99.5 % of pixels are within 1/255, or if any pixel differs by more than 0.02. It checks the shader maths offscreen in 32-bit float; the on-screen 8-bit output only rounds it.

## Output (CLAUDE.md §3a, port of the Swift `OutputController` / `OutputPixels` rules)

`cv-render/src/output_pixels.rs` is the pure check (the Swift `OutputPixelsTests` cases are its unit tests); `countervision/src/display.rs` is the macOS glue.
- **Native drawable, uncapped:** the drawable is the window's backing pixels (a 4K panel gets 3840×2160). The scene still renders at most 1080p and the limiter's nearest final pass is the only upscale.
- **Nearest layer filters**, set again after every surface configure (a recreated surface can bring a new layer) and every second, and read back for the log.
- **The check**, once a second and on resize / scale / surface changes: the drawable against the layer's own bounds × backing scale (re-synced if they differ), fullscreen against the whole screen, the display mode against the panel's native mode (`kDisplayModeNativeFlag`, else the largest 1× mode, "guessed"), and the screen's backing store against the mode. Severity as in Swift: fullscreen = audience (a certain scaled mode fails, a guessed one or a mismatch warns), a window = info. Display mirroring and HDR/EDR on the output are flagged too.
- **`--output`:** a borderless window at screen-saver level framed to that display, cursor hidden, like the Swift app. Never winit's fullscreen: its "borderless" opens a native fullscreen Space and `Exclusive` switches the display mode. When the display disappears the output goes back to a window, and fullscreen again when it returns.
- **No frozen main thread:** wgpu turns `CAMetalLayer.allowsNextDrawableTimeout` off on every configure, so a display whose vsync stops (the M0 external display that never fired) would block `get_current_texture` for good. It is turned back on after each configure: a stall costs ≤ 1 s per frame, counted as skipped, and 30 in a row rebuild the GPU side. The frame watchdog re-requests redraws if they stop.
- **Status in fullscreen:** the title is hidden there, so status changes (audio, GPU errors, output warnings) are printed to the terminal, along with Swift's log fields:

```
output layer: drawable 3024×1964 contentsScale 2 native 3024×1964 mag nearest min nearest drawable timeout on (fullscreen)
```

**The §1b check, to do on the gig HDMI output:** that line must show the drawable equal to the panel's native pixels and `mag nearest min nearest`, with no "OUTPUT FAIL/WARN" line. Then the residuals outside the app (CLAUDE.md §1b: TV processing, scaled "looks like" modes, HDR, mirroring).

Checked so far on the MacBook's built-in screen only (window, and `--output 0` for a few seconds): clean at native 3024×1964. No external display has been tried. Limiter GPU cost with a 4K output (`limiter_perf`, render 1080p → output 3840×2160, full-screen strobe): p50 0.86 ms (0.84 ms at 1080p), p99 7.3 ms (5.2 ms at 1080p), max 8.8 ms; the p99 spikes are in the update and final passes. Check the frame budget on the TV before relying on 4K.

Not ported: the Swift scale-change gate (a smoothness heuristic; the limiter's output-change handling covers safety), `CAMetalDisplayLink` pacing (winit redraws with Fifo instead), the operator preview on a second window, Show Mode (App Nap, display sleep).

## Not ported yet (in order)

1. **The on-hardware check of the gig HDMI output** (above), which clears the limiter for audiences (CLAUDE.md §1b), and the live tap-upkeep cases (below).
2. **Tap upkeep, rest:** HAL property listeners (Swift reacts at once, the port within a second), the explicit fallback input (off by default in Swift too), the continuous hand-over of the old tap's last samples, and sample timestamps from the IO proc's host time.
3. The other scenes, post-FX, slides, auto-pilot, operator UI, MIDI, Show Mode.

Open render-path item (rt-review 2026-12-05, m1): each `queue.write_buffer` allocates a staging buffer inside wgpu (3 per frame for the limiter, 4 for the tunnel). Move them to immediates or a reused `StagingBelt` before calling the frame path allocation-free.

## Build and run

Needs Rust ≥ 1.95. Always go through `cargo.sh`: it builds in `~/Library/Caches/countervision-rust-target`, outside the iCloud-synced project, as one shared build folder.

```sh
rust/cargo.sh test --workspace                                  # unit + shader validation tests
rust/cargo.sh run --release -p countervision -- --list-devices  # audio inputs
rust/cargo.sh run --release -p countervision -- --device blackhole
```

**Audio source.** With no option, it taps rekordbox. If rekordbox isn't running yet, it waits for it (the title says so). It never falls back to the Mac's microphone on its own, like the Swift app: a paused deck must not make the visuals follow the room. Use `--device` to pick an input on purpose.

**Tap upkeep** (port of the Swift `AudioCapture` policy, `cv-audio/src/supervisor.rs`). A control thread checks the tap every second and rebuilds it when:
- rekordbox quits or relaunches (new processes);
- a new helper process appears while the tap has been silent for 4 s (never mid-song);
- the output device changes or disappears (FLX4 unplugged), or its sample rate changes;
- the tap stops calling back for 2 s.

Failed starts retry after 2, 4, 8, 16, then 32 s. A tap that never calls back counts as failed: that is what macOS does without the System Audio Recording permission, and the title then says so. A start that blocks on a permission decision stays pending: no other start meanwhile, and it is adopted if it still matches when it returns. When only a helper process came or went on the same device and rate, the hand-over is continuous: the beat tracker keeps its lock and only the time the rebuild took is skipped. Quitting never waits more than 0.3 s for the tap thread, and the title warns if that thread stops responding. Each new tap reaches the analyser as a new session: at the same sample rate the beat tracker restarts and the clock coasts meanwhile; at a new rate the analyser is rebuilt, and the kick counters and grid epoch carry on. Old taps' buffers are freed 2 s after they stop, once no callback is running.

Checked with unit tests on the policy, a synthetic hand-over on the analysis thread (44.1 → 44.1 → 48 kHz) and live probes (rekordbox not running; a tap without permission). **Not checked live yet:** a rekordbox relaunch, an FLX4 unplug and replug, a 44.1 ↔ 48 kHz switch. Run these at home with `--probe 60` and watch the `taps` counter and the warnings.

| Option | Audio source |
|---|---|
| `--tap rekordbox` | Tap rekordbox on the DDJ-FLX4 (as in the Swift app). With the FLX4 unplugged the title says "device missing" and the tap comes back when it's plugged in again. Another device: `--tap-device <name>`, or `--tap-device default` for the system output. |
| `--tap-device <name>` | Output device to tap (name or UID part). Default: DDJ-FLX4 for rekordbox, the system output for other apps (followed when you switch outputs). |
| `--tap listening` | Tap Spotify and the browsers (home use). |
| `--tap <bundle prefix>` | Tap any app. |
| `--device <name>` | Use an input device instead (audio interface, BlackHole…). `--device default` is the default input. |
| `--list-devices` | List the inputs, the outputs and the apps currently producing audio. |
| `--output external\|<index>\|<name>` | Borderless output on that display (the displays are listed at startup). Esc quits. |
| `--probe 10` | Audio only, no window. Prints the tap callbacks, non-zero samples, level and kicks every second, so a setup can be checked from the terminal. |
| `--profile rekordbox\|listening\|hardcore` | Clock tempo range: 110–220 (default), 90–180 (default with `--tap listening`), 150–260. |

**Permissions** are needed for the terminal app you run it from (Terminal, iTerm…):
- **Tap:** System Settings › Privacy & Security › **Screen & System Audio Recording** › **System Audio Recording Only**. macOS shows no prompt. Without it, the tap gives no callbacks at all, and the title says so.
- **Input device:** the **Microphone** permission.

The visuals still run without audio, on the internal clock.

| Key | Action |
|---|---|
| Space / T | Tap tempo (2 taps give a tempo; used while audio isn't driving) |
| ↑ / ↓ | Nudge the visuals 10 ms earlier / later (slewed) |
| Backspace | Reset the nudge |
| 1–4 | Palette (acid neon, UV, monochrome, B/W) |
| S | Speed: ¼, ½, 1 or 2 rings per beat |
| Q | Quality 2 → 1 → 0 |
| Esc | Quit |

The window title shows the BPM, the clock source (audio, locked / audio / tap / audio tempo only / coasting / internal) and why audio isn't driving (grid settling, waiting for kicks, tempo change or octave flip pending…), any nudge, the profile, the audio device, the tracker state (searching, locked, kick-confirmed, coasting, with its confidence), the kick count, and any dropped samples or stream errors.

## Golden test against the Swift app

```sh
# 1. Metal reference frames (Swift; build first with Scripts/test.sh … --filter TunnelGoldenTests)
VIS_TUNNEL_GOLDEN=/tmp/golden swift test --skip-build --scratch-path .build-shared --filter TunnelGoldenTests
# 2. Compare the Rust port
CV_GOLDEN_DIR=/tmp/golden rust/cargo.sh test -p cv-render --test golden -- --nocapture
```

The cases are in `fixtures/tunnel-cases.txt`, with the raw uniform values shared by both sides. Add a case there whenever a ported shader path isn't covered. Every new scene port gets the same kind of golden test.

The analyser and beat tracker are compared the same way. The Swift test renders the scenarios and writes the PCM, a per-hop dump and the true beats. The files are large (≈ 60 MB), so write them to a scratch folder, never into the repo:

```sh
VIS_TRACKER_GOLDEN=/tmp/tracker swift test --skip-build --scratch-path .build-shared --filter TrackerGoldenTests
CV_TRACKER_GOLDEN=/tmp/tracker rust/cargo.sh test --release -p cv-audio --test tracker_golden -- --nocapture
# Clock arbiter (reads the PCM written above)
VIS_TRACKER_GOLDEN=/tmp/tracker swift test --skip-build --scratch-path .build-shared --filter ArbiterGoldenTests
CV_TRACKER_GOLDEN=/tmp/tracker rust/cargo.sh test -p cv-core --test arbiter_golden -- --nocapture
# Real recordings: analyser, tracker and clock end to end (files are only read locally; dumps ≈ 10 × the audio)
VIS_REAL_GOLDEN=/tmp/real VIS_REAL_FILES="mix.wav|track.mp3" swift test --skip-build --scratch-path .build-shared --filter RealGoldenTests
CV_REAL_GOLDEN=/tmp/real rust/cargo.sh test --release -p cv-audio --test real_golden -- --nocapture
```

**Flash limiter.** The Swift test runs integer test patterns through the real engine (pattern → limiter → final pass) and dumps, per frame, the inputs, the engine's limiter state and the output bytes. The Rust test draws the same patterns bit for bit and runs the ported limiter on them. It requires an identical dimming decision, gain bin, recovery state and counters on every frame, the gain within 1e-5, and identical output bytes (±1 code allowed on dimmed frames, unused so far). A CPU WCAG checker (true thresholds ΔY ≥ 0.1, dark < 0.8, 1.1 s window) must also find the over-budget area under 25 % on every frame. Planted errors fail the test: a 1 % change of the prevent margin, a shorter budget window, or the gain turned off in the final pass.

```sh
VIS_LIMITER_GOLDEN=/tmp/limiter swift test --skip-build --scratch-path .build-shared --filter LimiterGoldenTests
CV_LIMITER_GOLDEN=/tmp/limiter rust/cargo.sh test --release -p cv-render --test limiter_golden -- --nocapture
# GPU cost at 1080p (run alone, app closed): Rust limiter + final p50 ≈ 0.9 ms, p99 ≈ 5 ms; Swift whole frame p50 1.53 ms, p99 5.0 ms
CV_PERF=1 rust/cargo.sh test --release -p cv-render --test limiter_perf -- --nocapture
```

## Layout

```
rust/
  cargo.sh                 cargo with the shared, off-iCloud build folder
  fixtures/                golden-test cases shared with the Swift test
  crates/cv-core/          pure types and maths (no I/O)
  crates/cv-audio/         capture + analysis threads
  crates/cv-render/        wgpu renderer, shaders/*.wgsl, tests/ (naga validation, golden)
  crates/countervision/    the dev app
```

## Rules (same as the Swift app, CLAUDE.md §3–§4)

- **Audio IO callback:** no allocation, locks, logging or blocking. It only pushes into the preallocated ring and counts drops in an atomic.
- **Render:** pipelines, shaders and textures are built at start-up only. Per frame there are only uniform uploads, the scene draw, the three limiter compute passes and the final draw. Nothing is read back from the GPU.
- **Flash limiter:** nothing reaches the window except through `FlashLimiter::draw_final`. A frame whose command buffer fails (GPU error, presented black by wgpu) is counted as black by the limiter's next frame. A frame the limiter can't run is shown black. After a GPU rebuild the output stays black for 1.1 s, because the new limiter has no history of what was shown.
- `unwrap`, `expect` and `panic` are denied by clippy outside tests (`rust/cargo.sh clippy --workspace --all-targets`).
- Changes to the audio callback, analysis or render loop go through the `rt-reviewer` agent.
