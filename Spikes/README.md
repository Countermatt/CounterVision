# M0 spikes: how to run them

Throwaway prototypes that prove the risky parts on **your** Mac and rig before we build the app.
Each spike prints its measurements and ✅/❌ verdicts. Copy the results into `Spikes/RESULTS.md`.

Build everything once (from the project folder, in **Terminal.app**):
```sh
swift build -c release
```
Press **Esc** to stop any fullscreen spike early. Plug the MacBook into power for real measurements.

---

## S1 · Capture rekordbox's master (process tap) ⏳ needs you
Must be started from **Terminal.app**, because the script launches a small `SpikeTap.app` so macOS can ask for permission.

1. **Self-test** (no gear needed):
   ```sh
   Scripts/run-tap.sh --selftest
   ```
   macOS asks to allow **"SpikeTap" to record system audio** → Allow (System Settings › Privacy & Security › Screen & System Audio Recording). Run it again after allowing.
   Expected: `✅ self-test tone level ≈ 0.177 on L and R`. ⚠️ It plays a quiet test tone through your default output for ~6 s.
   **If the script says it can't launch SpikeTap.app** (error -10810): first check for a pending "SpikeTap" prompt. Otherwise use **plan B**: run the binary directly, `.build/release/spike-tap --selftest`, and allow **Terminal** under Screen & System Audio Recording (add it with **+** if no prompt appears). Plan B works for every S1 command below too.
2. **rekordbox + DDJ-FLX4:** plug in the FLX4, open rekordbox (PERFORMANCE mode), then:
   ```sh
   Scripts/run-tap.sh --list                       # check rekordbox shows ▶︎ and note the output device names
   Scripts/run-tap.sh --app rekordbox --device FLX4 --seconds 40
   ```
   **Which device?** A per-device tap only hears audio sent to *that* device. Check rekordbox › Preferences › Audio for the output device it really uses. During M0, `--list` showed a **"rekordbox Aggregate Device"**. If `--device FLX4` comes back silent, retry with `--device "rekordbox Aggregate"`. If the device has several streams and you only see 2 channels, try `--stream 1`.
   While it runs: play track A on the master, then **cue track B in the headphones only** (channel fader down, CUE on).
   ✅ Success = track A moves **ch1/ch2 only**, track B moves **ch3/ch4 only**.
   Then compare with the plain mixdown (expected to mix the cue in, which is why we need the per-device tap):
   ```sh
   Scripts/run-tap.sh --app rekordbox --seconds 20
   ```
3. **Ableton Live:** `Scripts/run-tap.sh --app Live --seconds 20` while a set plays.

## S2 · Ableton Link ✅ mechanism proven, ⏳ needs your apps
```sh
.build/release/spike-link --seconds 30
```
- **Live 12:** click **LINK** (top-left of the Control Bar). Play, change tempo to 200+.
- **rekordbox 7.2:** PERFORMANCE mode → **LINK** in the global section → **LINK** on the deck.
- macOS may ask to allow **Local Network** access → Allow.
✅ Success = `peers ≥ 1`, tempo matches the app, the beat meter moves with the music.
Self-test with no apps: `.build/release/spike-link --emit 200 --seconds 15 &` then `.build/release/spike-link --seconds 10`.

## S3 · Render loop on the projector/TV ✅ passed
```sh
.build/release/spike-render --seconds 20 --load 3      # medium shader
.build/release/spike-render --seconds 20 --load 8      # heavy shader
```
Runs fullscreen on the external display (`--screen main` for the MacBook screen, `--windowed` for a window).

## S4 · Shared MIDI (FLX4 / APC40 mk2) ⏳ needs you
```sh
.build/release/spike-midi --list
.build/release/spike-midi --match FLX4 --seconds 60     # with rekordbox running
.build/release/spike-midi --match APC40 --seconds 60    # with Live running
```
Move faders, press pads, launch clips. ✅ Success = messages print **and** rekordbox/Live keep full control (LEDs, jog wheels, pads all behave normally).

## S5 · Beat-cut video ✅ passed at 1 cut/beat, 250 BPM
```sh
.build/release/spike-video --make-clips 24                  # generates test clips in Spikes/output/clips
.build/release/spike-video --bpm 250 --seconds 30           # cut every beat
.build/release/spike-video --bpm 250 --every 0.5            # cut every half beat (P1 feature, not passing yet)
.build/release/spike-video --dir ~/path/to/your/clips       # try your own clips (.mp4/.mov/.m4v)
```
