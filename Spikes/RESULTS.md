# M0 spike results

Measured 2026-11-15 on the **gig machine** (MacBook Pro, **base Apple M4, 10-core GPU, 24 GB**, confirmed by the user), macOS 27.2, **on battery (26 %)**, BenQ projector over HDMI at 1920×1080 @ 60 Hz. Release builds.

| Spike | Status | Summary |
|---|---|---|
| S1 App audio capture | 🟢 **PASS (rekordbox).** Per-device tap on the DDJ-FLX4 (stream 0, 4 ch, 44.1 kHz): **ch1/2 = master, ch3/4 = headphones**, cue does not leak into the master | Tap and aggregate device created, callbacks every 11.6 ms. Silent until the permission is granted (needs Terminal.app run) |
| S2 Ableton Link | 🟢 **rekordbox peer found**, steady tempo/beat for 30 s · ⏳ tempo changes + beat alignment with the music to confirm | Two local peers lock at 200 BPM in < 0.5 s; capture cost p50 1–5 µs, p99 < 25 µs; no backward beat jumps |
| S3 Render loop | 🟢 **pass** | 0 missed frames in 2 × 20 s; GPU p99 4.2 ms (load 3) / 7.0 ms (load 8) of 16.7 ms |
| S4 Shared MIDI | 🟢 **PASS (FLX4 + rekordbox)** | 3060 messages received read-only while rekordbox owned the FLX4; delivery latency p50 0.03 ms / p99 0.06 ms / max 0.65 ms · ✅ user confirmed rekordbox kept full control (LEDs, jogs, pads) |
| S5 Beat-cut video | 🟢 **pass at 1 cut/beat, 250 BPM** · 🟠 half-beat not yet | Every beat: 0 missed frames, 0 cut misses, ×3 runs. Half beat (120 ms): 0.3–1.3 % missed frames |

## Details

### S3 · Render loop (BenQ PJ, 60 Hz, 1920×1080)
| Load | Present interval p50 / p99 / max | GPU p50 / p99 / max | CPU encode p99 | Missed |
|---|---|---|---|---|
| 3 (medium) | 16.67 / 16.67 / 16.68 ms | 1.88 / 4.15 / 5.77 ms | 0.33 ms | 0 / 1164 |
| 8 (heavy) | 16.67 / 16.67 / 16.67 ms | 3.15 / 7.01 / 9.26 ms | 0.23 ms | 0 / 1163 |

MacBook screen: 120 Hz ProMotion, 8.33 ms every frame.

### S5 · Beat-cut video (24 generated H.264 1080p30 clips, 1–5 s, 4 preload slots)
| Mode | Missed frames | Cut misses | Decoder starved |
|---|---|---|---|
| 250 BPM, every beat (240 ms), run 1–3 | 0 · 0 · 0 | 0 / 83–84 | 0 |
| 250 BPM, every ½ beat (120 ms), run 1–3 | 3 · 15 · 6 (0.3–1.3 %) | 0 / 165 | 0 |

Half-beat hitches line up with slow decoder start-ups (up to 293 ms). The spike creates a new decoder for every cut (~8/s), and Firefox was playing video on the same media engine at the time.

### S2 · Link
Local two-peer test (`--emit 200`): the follower saw the peer in < 0.5 s and locked at 200.00 BPM. Live and rekordbox were running but had LINK off: 0 peers.
**rekordbox 7.2 (user run, LINK on):** peer found within ~1 s; tempo **81.00 BPM** constant for 30 s; capture cost p50 1.25 µs / p99 4.25 µs; 0 backward jumps; no beat jump on join (1.04 → 1.19). Transport stayed **"stopped"**: rekordbox doesn't seem to send Link start/stop, so don't rely on it. Second run (40 s): **175.00 BPM** constant, capture p99 4.33 µs, 0 backward jumps. The tempo changed **between** runs (81 → 175), so rekordbox does update the session. Joining jumped the beat 0.03 → 3.49 (expected; the engine must slew). **Moving the deck tempo fader did NOT change the Link tempo** (user). This matches rekordbox's FAQ: the Link tempo is set on the **Link sub-screen**, and decks with LINK on *follow* it. So if a deck plays with LINK off, or the tempo is moved only with the fader, the music drifts away from Link.
**Next (M1):** automatic **kick-vs-Link-beat offset measurement** (tap the master + Link at the same time and report the offset in ms), instead of judging alignment by eye.

### S1 · Tap
`spike-tap --list` sees rekordbox (`com.pioneerdj.rekordboxdj`) and Live (`com.ableton.live`) as audio processes. Self-test run from a sandboxed shell: callbacks OK (512 frames / 11.6 ms), audio all zero → permission not granted to that host. Later `open` launches of the .app failed with LaunchServices error -10810 (cause unknown, since the first launch from the same shell worked).
The **first** launch as `SpikeTap.app` did start (tap format 48 kHz, 2 ch, float) but received **0 audio callbacks**, which fits macOS holding the audio until the permission prompt is answered. If a "SpikeTap" prompt appeared, allow it, or check System Settings › Privacy & Security › Screen & System Audio Recording.

### S1 · User runs (Terminal.app)
- `--selftest` and `--global`: callbacks OK, **all samples zero**, even for all system audio → macOS is withholding the audio from the terminal-launched process (permission), not a targeting bug.
- 🆕 **The DDJ-FLX4 exposes 2 USB audio INPUT channels** (44.1 kHz). If they carry rekordbox's master, that's the simplest capture path (Microphone permission only, no cue leak). To test: `spike-tap --input FLX4`.
- ❌ **FLX4 USB inputs are silent** while rekordbox plays through the FLX4 (checked at the same moment the MacBook mic read 0.020 through the same code). So they don't carry the master, and that route is out.
- User's `run-tap.sh --global` (SpikeTap.app) also gave zeros. The System Audio Recording permission isn't granted to either SpikeTap or Terminal yet, and no prompt was reported.
- ✅ **After manually adding Terminal + SpikeTap under "System Audio Recording Only" and restarting Terminal, `spike-tap --global` captures real audio** (T1/T2 up to 0.048 RMS). **No prompt ever appeared**, so the real app needs a first-run screen that opens this settings page and explains the step (pre-gig checklist H6).
- `--selftest` (per-process tap on afplay) gave zeros for the user even with the permission granted. The tap was created 0.5 s after launching afplay, before it started outputting (it takes ~0.2 s). Fixed: wait for the process to output first. **Re-test pending.**
- In a shell without the permission, a tap on an *already outputting* process **blocked forever in `AudioDeviceStart`** (stack: mach_msg into coreaudiod, TCC loaded).
- ✅ **`spike-tap --app rekordbox --device FLX4` works** (user, 2026-11-15): rekordbox audio captured through a per-device tap on the FLX4. **Separation confirmed** (2 × 40 s runs): with a different track cued, T3/T4 (0.026–0.035) differed from T1/T2 (0.015–0.020) and the master did not react; with cue off, T3/T4 = 0; when the headphone mix was on MASTER, T3/T4 = T1/T2 exactly. Master level is low (RMS 0.03–0.11 ≈ −30…−19 dBFS), so auto-gain is needed. Blocks are 512 frames @ 44.1 kHz = 11.6 ms; try smaller in M1.
- ❌ `--selftest` (afplay launched as a child of spike-tap) still gives zeros even after the start-up fix. Probably specific to tapping a process we spawned ourselves (no bundle ID, same responsible process); irrelevant for real apps. Not pursued.
- rekordbox's own **"rekordbox Aggregate Device" = DDJ-FLX4 (clock) + MacBook Pro Speakers**. rekordbox can route outputs across an aggregate; whether it can send a *copy of the master* to a second device (e.g. BlackHole) is **unverified**.
- The private capture device also exposes the output device's own inputs: channels are now labelled `devIn` (ignore) vs `T` (tap).

### S4 · FLX4 MIDI (user run with rekordbox)
Messages seen: jog wheels as relative CCs around 64 (ch1 CC33, ch2 CC34) plus jog-touch notes (e.g. ch2 note 54); knobs/faders as absolute CCs 0–127 on ch1 (CC 0, 4, 7, 11, 15) and ch7 (CC 8); buttons/pads as note on/off pairs (e.g. ch1 notes 16/17, ch2 note 11). Exact control names will come from MIDI-learn rather than a hand-written map.

## Engineering findings (now rules in `CLAUDE.md` §3a)
1. **CAMetalDisplayLink on the external display silently never fired** in the first runs (intermittent → black screen). Stand-alone tests could not reproduce it, so the exact cause is **not isolated** (most likely attaching before the window was fully on that screen). Mitigation, which then gave 5 clean runs out of 5: attach after the window is on screen, plus a **watchdog that recreates the link** if callbacks stop. Keep testing this in the soak test.
2. **Never set `CAMetalLayer.maximumDrawableCount` after creating a `CAMetalDisplayLink`**: it throws `CAMetalLayerInvalidOperation` (= crash).
3. **Flush `CVMetalTextureCache` regularly** in the video decoder. Without it, the first S5 run had a 116 ms hitch and 12 dropped drawables.
4. **Joining a Link session makes the beat jump** (0.4 → 22 beats here). The clock must slew the visual phase, never show the jump.
5. **Video engine design for M1:** reuse decoders instead of creating one per cut, and keep the first frames of every clip in a GPU "cut-head" cache. Needed for half-beat cuts (M6).
6. Spikes compile shaders at runtime (no `metal` compiler without Xcode). The app will precompile them.

## Still to run (needs you at the Mac)
> Focus: rekordbox only. Ableton items (Live capture, Link with Live, APC40) are parked.
- [ ] S1 self-test from Terminal.app + allow permission
- [ ] S1 rekordbox + FLX4: master on ch1/2 vs cue on ch3/4 (check which output device rekordbox uses: FLX4 or "rekordbox Aggregate Device")
- [ ] S1 Ableton Live capture
- [ ] S2 with Live (LINK on), then rekordbox (PERFORMANCE + LINK on), at 200+ BPM
- [ ] S4 FLX4 with rekordbox, APC40 mk2 with Live
- [ ] Re-run S3 + S5 **plugged into power**, other video apps closed
- [ ] **S5 with your own clips**: `--dir ~/your/clips`. The pass above is only for synthetic H.264 1080p30 clips; your codecs and resolutions are untested
