# CLAUDE.md — Live Music Visualiser (macOS)

Real-time music visualiser for **live performance**, driven by **Ableton Live 12** and **rekordbox**, running on macOS (Apple Silicon first).
The main session acts as the **tech lead**: it plans the work, hands focused tasks to the specialist agents in `.claude/agents/`, combines their output and makes sure the live-safety rules below are followed.

> **Stack default (can be changed):** Swift 6 + Metal 3 + Accelerate (vDSP) + CoreAudio/CoreMIDI, with the Ableton Link SDK (C++) bridged into Swift, built with Swift Package Manager plus an Xcode app target. If the user picks another stack (openFrameworks, TouchDesigner, Rust/wgpu, etc.), update this file first.
>
> **Rust/wgpu port (started 2026-12-04, user request, macOS first):** an experimental parallel port lives in `rust/` (Cargo workspace; see `rust/README.md`). **The Swift app stays the gig app and the reference.** The Rust build is **dev-only, never for audiences**. Ported and matched against Swift so far: the beat tracker, the clock arbiter, the process tap (without upkeep), and the **per-pixel flash limiter** (2026-12-05, `rust/crates/cv-render/shaders/limiter.wgsl`; golden test `LimiterGoldenTests` ↔ `limiter_golden.rs`, 18 scenarios, identical gain and output bytes, plus an independent CPU WCAG check). Tap upkeep ported 2026-12-05 (`rust/crates/cv-audio/src/supervisor.rs`, Swift `AudioCapture` policy; FLX4 by default for rekordbox, no implicit microphone), not yet tried on the rig (rekordbox relaunch, FLX4 unplug, 44.1↔48 kHz). Display-output rules (§3a) ported 2026-12-05 (`rust/crates/cv-render/src/output_pixels.rs` + `rust/crates/countervision/src/display.rs`: native drawable, nearest layer filters, Swift scaled-mode / mirroring / HDR checks, `--output` borderless like Swift, `nextDrawable` timeout re-enabled after every configure); tried only on the built-in screen. Still missing before any audience: the on-hardware HDMI check of §1b with `--output`. Any change to `limiter.wgsl` / `limiter.rs` must re-run the limiter golden test. Its render path follows the same §3 rules (no allocation / locks / logging on the audio callback; no shader compilation or allocation per frame). Ported shaders must match the Swift output numerically (golden test against `Tests/VisEngineTests/TunnelGoldenTests.swift`). Build with `rust/cargo.sh` (target dir in `~/Library/Caches`, outside iCloud); rt-reviewer reviews its audio and render code like the Swift code.

---

## 1. Product goals (in priority order)
1. **Never fail on stage.** A frozen frame or a crash in front of an audience is the worst possible outcome. Correctness comes before features.
2. **Tight sync.** Visuals land on the beat. Target an audio-to-photon latency of ≤ 1 frame on top of the device latency, and phase-lock to the active clock: in the **rekordbox profile, the beat tracked from the master output**; in the Ableton profile, the Link beat grid.
3. **Smooth frames.** A locked 60 fps, or 120 fps on ProMotion and high-refresh outputs, with no hitches when switching scenes.
4. **Playable.** Every parameter can be changed live from MIDI controllers, Ableton (M4L/OSC) or the operator UI, without restarting.

## 1b. The user's rig & style (from the FEATURES.md review)
- **Mac (gig machine):** MacBook Pro, **base Apple M4 (10-core GPU), 24 GB**, macOS 27. All performance budgets are measured on it, plugged into power. It's also the dev machine.
- **Output:** one **HDMI** projector or TV, ≥ 1080p. Target a locked **60 fps at 1080p**. Render internally at 1080p; on a 4K screen, **upscale** the 1080p render (native 4K is roughly 4× the GPU cost, which doesn't fit heavy scenes on a base M4). The control UI is on the MacBook screen.
- **Rigs (one at a time):** rekordbox 7.2 + **DDJ-FLX4**, or Ableton Live 12 live sets + **Akai APC40 mk2**. Both controllers are **read-only** for us; the DJ/DAW app owns them. Some APC40 controls are free during live sets and can be MIDI-learned to visual parameters.
- **Music:** mentalcore, acidcore, techno, so **150–260 BPM**, heavily distorted kicks, 303 acid lines. All tempo, beat and onset code must work up to 260 BPM (a beat every ~230 ms). **Tempo-range decision (user, 2026-11-28):** the audio clock's half/double prior is **~110–220 BPM** (tracker prior 120–220, clock fold 110–220), so 130 BPM house/techno (e.g. "Rock With Me", Will Clarke) reads 130, not 260. Accepted cost: hardcore above ~220 can read at half tempo (visuals on every other kick). The old 150–260 prior is kept as `BeatTrackerConfiguration.hardcore` / `ClockSettings.rekordboxHardcore` (used by the >220 tests). With rkbx_link, rekordbox's BPM is used exactly as rekordbox shows it (no doubling/halving).
- **Look:** geometric, psychedelic, glitchy. **Beat-synced video/image slides** (a cut on every beat, clips are **1–5 s loops**) are a core P0 feature. Ableton live sets will carry **per-song visual cues** (M4L device / MIDI clips).
- **Control style:** auto-pilot by default, with instant manual override.
- **Operator UI (2026-12-04):** app name **COUNTERVISION** (display only; internal names stay `Visualiser`). One layout: sidebar (nav + clock / audio / output status cards, Show Mode button) | stage (preview + scenes, palette, FX, slides) | inspector (Master pinned). Colour themes Neon (default) / Graphite / Matrix in SETUP (`UITheme`, UserDefaults `ui.theme`, not in the show file). Views take colours only from `Stage`; **status colours (ok / warn / fail / info / manual) never change with the theme**. Night use: no white surfaces, no animation, no flashing in the operator UI. Details: `docs/ARCHITECTURE.md` §10.1.
- **Visual identity:** the COUNTERMATT logo lives in `./logo/` (`logo_countermatt_transparent.png`, white on transparent). It is used by the Idle scene (bundled copy `Sources/VisEngine/Images/idle-logo.png`; rebuild it when the logo changes), the **Sacred Logo** scene and the **Logo** shape of Sacred Geometry (both drawn from proportions measured on it). The app icon (`App/AppIcon.icns`: the logo over a circular neon spectrum) is generated from it by `swift Scripts/make-icon.swift`; rebuild it too when the logo changes.
- **Private photos (2026-11-28):** `face_photo/`, `face_to_do/`, `face_to_filter/` and `invert kick photo/` hold photos of real people for **Face on Kick**. They are git-ignored: **never commit them, never bundle them into the app**; the effect reads the operator-chosen folder at runtime. Cut-outs are made locally with `Scripts/photo-tools/` (macOS Vision, nothing uploaded); `enhance-faces.swift` sharpens / denoises them on-device (2026-11-30; originals backed up in git-ignored `face_photo_original/`, any `face_photo_*/` folder is ignored). Never view these photos through an external service (including sending them to a model) to judge quality: check numerically (alpha unchanged, sharpness, clipping).
- **Flash safety:** white or strobe flashes covering **≥ 25 % of the screen** (any region, not just full-screen) are capped at 3/s even when the beat is faster (user decision 2026-11-15: quarter-screen flashes count, accepting that some very bright per-beat pulses get dimmed). Beat pulses, slide cuts and colour changes may follow every beat (**approved by the user**). A "strobe allowed" switch can raise the cap; it is off by default and resets on every launch. **What counts as a flash (user decision 2026-11-16): the WCAG 2.x definition.** A general flash is a pair of opposing changes in relative luminance of ≥ 0.1 (of max) where the darker state is < 0.8. A red flash is any pair of opposing transitions involving saturated red. This replaces the old absolute "crosses luma 0.5" test, so mid-contrast swings (e.g. 0.3↔0.8) count. The area stays at 25 % of the render area (user decision). This is **looser** than WCAG, whose limit is 25 % of any 10° visual field (≈ 2.8 % of a typical screen), so never describe the app as WCAG-compliant on area. Consequence: per-beat pulses over ≥ 25 % of the screen pass only if their swing is ΔY < 0.1 once the beat exceeds ~164 BPM (the 1.1 s window is conservative; pure WCAG would be 180 BPM). Cuts and same-brightness hue changes on every beat still pass. The operator's `flashThreshold` can only make the rule stricter (0.02–0.1).
- **Current focus (user, 2026-11-15): rekordbox integration only** (rekordbox 7.2 + DDJ-FLX4 profile). Ableton work (MIDI clock, M4L/OSC, APC40, Live capture) is parked until the user asks for it.
- ⚠️ **Flash limiter status (rt-review pass 7, 2026-11-17): closed in code, NOT yet cleared for audiences.** The staggered-onset, creeping-threshold and upscale-bypass gaps are closed. The limiter counts WCAG transitions per pixel over 1.1 s in **output pixels** (footprint-weighted). The final pass is the only scaling (nearest texel). The audience drawable is the panel's native pixels (no cap, CA filters nearest). Output formats are restricted to bgra8/rgba8Unorm. Resolution changes wait while flashing is busy; when a wait runs out, the limiter only dims (≤ 1.1 s, never an unapproved rise). **Cleared only after an on-hardware check of the gig HDMI output:** `log show --last 10m --predicate 'subsystem == "Visualiser" AND category == "output"'` must show the drawable equal to the panel's native pixels and `mag/min nearest`, and the status bar must show no "scaled mode" warning. **Residuals (outside the app → pre-gig checklist):** (1) TV/projector processing after our signal (scaler, overscan, keystone, sharpening, motion interpolation, dynamic contrast/local dimming): use PC/Game mode, "just scan"/1:1, keystone off. (2) macOS scaled "looks like" modes are detected and warned about, not prevented: set native resolution (or exact 2× HiDPI). (3) The panel's transfer curve differs from sRGB by ≤ ~0.01 ΔY per pair; turn HDR/EDR off on the external display. (4) Display mirroring must be off (the operator preview is not pixel-exact). (5) The scale-change gate is a smoothness heuristic, not a safety mechanism. (6) The area rule is 25 % of the output, looser than WCAG's 10° field. (7) **"Any region ≥ 25 %" is counted per pixel (user decision 2026-12-04, review F4):** each pixel may change at most 3 times/s, so a pattern that lights disjoint quarter-screen regions in rotation (e.g. four quarters at 10 Hz, 2.5 flashes/s per pixel, constant mean brightness) is not dimmed, although an area-based analyser (Harding-style) would count 10 flashes/s. Accepted; no area-event counter. User slide clips go through the same limiter (strobe-heavy clips are dimmed). History: pass 3 (276a884) found staggered-onset and creeping flashes → per-pixel redesign (976736f); pass 5 found the bilinear upscale bypass → nearest final pass + footprint counting; pass 6 found the app's 1920 drawable cap → native drawable.
- **Kick effects stack (2026-11-29, updated 2026-11-30):** Invert on Kick and Face on Kick fire on every kick (`kickHitSnaps`, 0.11 s spacing) and are full-contrast changes that rely on the per-pixel limiter; Code Rain's reversed columns also flip on kicks but stay under the rain's layer cap. All three plus Bouncing Face (max size / speed 0.6 / pulse) together at the fastest rate stay under the limit (never dimmed, `CodeRainReverseTests.stackedKickEffectsNeverDimmed`); Bouncing Face at 1.5 screen heights/s pushed that stack over (dimmed), hence its 0.6 cap; its white logo mode (thin strokes, 60 % of the face area) reaches 0.232 of 0.25 in that stack at 0.2 screen heights/s; **user decision 2026-11-30: the logo keeps the faces' full speed range (to 0.6)**, so above 0.2 that full stack makes the limiter dim (0.3 → 7/700 frames, 0.4 → 51/700), accepted — alone the logo never needs the limiter — the tightest margin: any change to Bouncing Face's logo, speed or the other kick effects must re-run `stackedKickEffectsNeverDimmed`. Any new full-contrast kick effect must be added to that stacked test.
- `FEATURES.md` is the agreed feature list and priority order. Check it before starting any work.

## 2. Input sources
| Source | Transport | What we get | Confidence |
|---|---|---|---|
| Ableton Live 12 | **Ableton Link** (UDP multicast, LAN or same machine) | tempo, beat, phase, start/stop (Link 3) | Supported, the main clock |
| Ableton Live 12 | **MIDI clock / notes / CC** (IAC Driver or hardware) | 24 ppqn clock, transport, clip-launch triggers | Supported |
| Ableton Live 12 | **OSC from Max for Live** devices | track names, clip names, scene index, macro values | Supported (we write the M4L devices) |
| rekordbox **7.2** | **Ableton Link**: PERFORMANCE mode only (global [LINK] on, then [LINK] on each deck to sync); not available in EXPORT mode | tempo, beat, phase | ❌ **Not used for the clock** (user decision 2026-11-17). It carries the tempo from rekordbox's Link sub-screen, not the master deck's BPM (tempo faders don't move it, verified in M0) |
| rekordbox 7.2 | Native MIDI clock out | n/a | ❌ No evidence of it in the official docs or FAQ, so treat it as **unavailable**. Don't build on it. |
| rekordbox 7.2 | Pro DJ Link | tempo, beat, track metadata | ⚠️ Only with CDJ/XDJ players on the network (read by tools like Beat Link Trigger). Not a laptop-only path. Out of scope unless the user adds CDJs. |
| rekordbox 7.2 | Third-party bridges (e.g. `rkbx_link`, which reads rekordbox's process memory → Link/OSC) | master-deck BPM, beat, phase, track info | ⚠️ Unofficial; can break on any rekordbox update. **User decision 2026-11-26: optional clock source in the rekordbox profile** (user runs rekordbox 7.2.8, the version rkbx_link lists for macOS / Apple Silicon). **User decision 2026-11-28: trusted, it replaces the audio clock while it runs** (`ClockSettings.rkbxTrusted`): it drives as soon as its packets are healthy, with no wait for audio agreement and no rejection when the audio disagrees (only an info line: a wrong rekordbox beatgrid now shows on screen). Exception (user decision 2026-12-04, review S2): while rkbx_link has not yet sent a reported BPM, disagreeing with a kick-confirmed audio grid for `rkbxDisagreeBeats` (4) beats counts as bad data and hands back to audio. The audio clock takes over, phase-continuous, only when rkbx_link stops / goes stale / sends bad data. Never a dependency. **Setup risk (user's choice, test at home first):** on macOS rkbx_link needs rekordbox re-signed (notarization removed, ad-hoc + get-task-allow) and runs as root. Check after re-signing, with the network off: rekordbox login, FLX4 Hardware Unlock / PERFORMANCE mode, USB library access, and our process tap on rekordbox. Any rekordbox update undoes the re-sign and may break rkbx_link's offsets: turn off auto-update and keep the notarized rekordbox.app to revert to. |
| Any | **Audio input** (interface input, or a loopback such as BlackHole/Loopback) | waveform → FFT, energy bands, onsets, beat detection | Supported. **The main clock in the rekordbox profile** (master channel, FLX4 tap ch1/2); fallback in the Ableton profile |

**rekordbox 7.2 notes**
- Track names, cue points and phrase or structure data are **not** shared through Link. Link carries only tempo, beat and phase. Anything that reacts to track-level structure must come from audio analysis.
- **Clock source (user decision 2026-11-17): the BPM and beat come from the master channel's audio**, not from Link. The audio beat tracker runs on the master output captured by the process tap (FLX4 ch1/2), so it follows what is actually playing: tempo faders, pitch bends, nudges and decks without LINK. rekordbox needs no Link setup for the visualiser.
- The tracker must handle 150–260 BPM (its half/double prior is ~110–220 since 2026-11-28, see §1b), distorted kicks and half/double-tempo confusion, and smooth pitch-bend jitter without lagging real tempo changes. On breakdowns, intros or beatless passages it **coasts** on the last tempo and phase (internal clock), then re-locks phase-continuously when the beat returns. The UI shows tracker confidence and "coasting".
- ⚠️ **Audio clock open risks (rt-review 16, 2026-11-22; synthetic tests only):** **kick-shape thresholds were lowered at the user's request (2.5 / 4.0 dB, real kicks failed the old ones), which re-opens the off-beat lock for tracks whose kicks are masked by a louder off-beat bass** (synthetic: enters ½ beat off ~68 s after such a cut); re-tune from the operator-window kick pitch-drop readout. Also, an off-beat audio lock is possible after a long track when a same-tempo cut lands ½ beat off into kicks masked by a louder off-beat bass (no coast or re-seed tells the tracker the track changed; tap to sync fixes it). A tracker phase jump or re-seed while on audio drops to tempo-only until kicks confirm (~1.1–2 s). The old track's tempo can be kept on audio for up to ~10 s after a cut into flat kicks; a quiet-kick cut may not re-lock for > 20 s (tempo-only). Kicks below the shape thresholds (now 2.5 dB shaped / 4.0 dB strong) and flat kicks stay tempo-only (user decisions 2026-11-17/22). Details: FEATURES.md A7. Re-check with real FLX4 recordings before calling the clock gig-ready.
- ⚠️ **Open (2026-11-29): DJ mode finds fewer kicks than the Listening rig on the same track** (user report). Not reproduced offline (same code, level and limiter ruled out); needs a rekordbox REC recording. Suspects: key lock time-stretch, rekordbox Auto Gain / limiter / FX. Details: FEATURES.md A7.
- **Kick detection for visuals (2026-11-30):** `KickTransientDetector` (see `KICK_DETECTION.md`) can drive the visual kick hits (Face / Invert on Kick, Code Rain), chosen in Setup › Kick detection: Classic (default) / New / Classic + New. The beat clock always uses the classic detector. **Tune kick detection on real files** (`KickRealProxyTests`), not only on synthetic tracks: a synthetic-only tuning scored F1 0.93 and found 0–5 kicks/min on real masters.
- **Kick detection under a side-chained sub (2026-11-28, "Lobotomie"):** a loud, continuous 30–60 Hz sub that ducks exactly on the kick cancels the kick's rise in the < 180 Hz kick band (kicks were only found after a silence). A second detector on 60–180 Hz (8-hop rise, high-band click, and only while the full band found ≤ 1 kick in 2 s under a loud sub) stands in; tracks where the full band works are unchanged. Details: FEATURES.md A7.
- **Verified in M0:** moving a deck's **tempo fader does not change the Link tempo**. The Link tempo comes from rekordbox's **Link sub-screen**, and if a deck plays with LINK off the music and Link diverge. That is why the rekordbox profile no longer uses Link for the clock (the earlier Link-vs-audio guard is replaced by audio-only clocking). Link may still be shown in the UI for information only.
- PERFORMANCE mode needs a subscription plan or a Hardware Unlock controller. The user's **DDJ-FLX4** is sold as a rekordbox Hardware Unlock controller (check that it is plugged in before launching). Include this in the pre-gig checklist.

**Clock priority (per rig profile):** Ableton: Link → MIDI clock → audio beat tracking → internal free-running clock. rekordbox: audio beat tracking on the master channel → internal free-running clock (coasting). Switching between them must be **phase-continuous**: never jump the visual phase, slew it.

### DDJ-FLX4 audio capture (rekordbox profile)
The user's rekordbox rig is a **Pioneer DDJ-FLX4 + this Mac**. The FLX4 is a software-mixer controller: rekordbox does the mixing on the Mac and sends the master and headphone channels out through the FLX4's built-in USB sound card. The FLX4 has **one RCA MASTER output, no booth output, and its mic input is not on the USB audio interface**, so there is no input from the controller that the visualiser can record.

Options, in order of preference:
1. **Core Audio process tap on rekordbox** (macOS 14.2+, `CATapDescription` / `AudioHardwareCreateProcessTap`, read through a private aggregate device). It captures rekordbox's output digitally with no extra hardware or driver, and rekordbox keeps using the FLX4 normally. ✅ **Verified in M0:** use a **per-device tap** (`CATapDescription(processes: [rekordbox…], deviceUID: FLX4, stream: 0)`, `isMixdown = false`). It returns the FLX4's 4 channels at 44.1 kHz: **ch1/2 = master (use these), ch3/4 = headphones (ignore)**. A plain stereo mixdown tap would mix the cue in, so never use it here. The master level is low (≈ −30…−19 dBFS), so auto-gain is required. The permission key is `NSAudioCaptureUsageDescription`, but **macOS showed no prompt**: the user had to add the app under Privacy & Security › Screen & System Audio Recording › System Audio Recording Only.
   ❌ The FLX4's 2 USB *input* channels are silent while rekordbox plays, so they're not a capture route.
2. **Hardware fallback:** split the FLX4 MASTER RCA (Y-splitter or the venue mixer's REC out) → a small USB audio interface → normal device input. It always works and doesn't depend on any rekordbox or macOS behaviour, but needs extra gear.
3. **Avoid:** routing rekordbox to a multi-output or aggregate device (FLX4 + BlackHole). It adds drift correction and latency and can break headphone cueing.

### Rig profiles: one host at a time
The user plays **either** Ableton Live 12 **or** rekordbox 7.2 in a set, **never both at once**. So there is never more than one tempo master, and there's no logic for choosing between Ableton and rekordbox. Instead the app has a **rig profile**, chosen in the operator UI and saved with the show:

| | **Ableton profile** | **rekordbox profile** |
|---|---|---|
| Clock chain | Link → MIDI clock (IAC) → audio beat tracker → internal | **rkbx_link master deck (optional, trusted whenever healthy, 2026-11-28) → master-channel audio beat tracker → internal (coasting)**. No Link, no MIDI clock |
| Extra inputs | OSC from M4L devices (track/clip/scene names, macros), MIDI notes/CC triggers | Nothing from rekordbox itself; structure comes from audio analysis. **Optional:** listen to the DDJ-FLX4's MIDI port read-only (crossfader, channel faders, play/cue, pads, FX on/off) as visual triggers. CoreMIDI lets several apps read one source, but check this doesn't disturb rekordbox's control of the FLX4 |
| Audio capture | **Core Audio process tap** on Live (preferred), or Live's output → loopback device (e.g. BlackHole) | See *DDJ-FLX4 audio capture* below |
| Expected Link peers | Live | None needed (Link isn't used for the clock) |
| Expected behaviour | Steady tempo, clip-launch cues via OSC | Tempo nudges, pitch-bend jitter and tempo-fader moves (all followed from the audio); beatless passages coast |

- **Listening rig (2026-11-29, home use):** a third profile for music played in a browser (Spotify Web…) or the Spotify app on this Mac: process tap on the browsers / Spotify on the default output device, audio clock only, tempo prior 90–180 BPM. Selected in Setup › Rig, saved in the show file. Not a gig profile (no FLX4 checks).
- Changing profile is a full re-setup of the inputs (done off the frame path, no restart, with a phase-continuous clock handover). It's a soundcheck action, not something done mid-song.
- Ableton profile: any number of Link peers in the session is fine. The app follows the session, it doesn't need to know which app is the master. The profile only changes which other inputs are on and how hard the tempo is smoothed.
- A changeover between performers who use different software in the same night = switch profile between sets. Keep that switch quick (under 2 s) and safe while the visuals keep running on the internal clock.

## 3. Architecture & thread model
```
[CoreAudio IO thread] --lock-free SPSC ring--> [Analysis thread: vDSP FFT, onsets, bands]
[Link / CoreMIDI / OSC threads] --atomics / SPSC--> [Clock & Control state]
                                     |
                       snapshot once per frame (triple-buffered, immutable)
                                     v
                [Render thread: CAMetalDisplayLink -> Metal command buffers]
                                     v
          [Outputs: fullscreen display(s) · Syphon · NDI (optional) · preview]
[Main thread: SwiftUI operator UI, presets, MIDI-learn]  (never in the frame path)
```

### Hard real-time rules (reviewers must reject any violation)
- **Audio IO thread:** no allocation, no locks or `DispatchQueue.sync`, no Swift ARC retain/release on class instances, no ObjC messaging, no logging, no file or network I/O. Copy into a preallocated ring buffer and return.
- **Render thread:** no blocking I/O, no locks shared with the main thread, no shader compilation at runtime (build all PSOs at load or scene-prepare time), no texture allocation per frame (use pools).
- **CoreMIDI callback thread (user decision 2026-12-04, review S5):** not a real-time thread. The `Mutex` shared with main (filter + names) and the per-packet-list `[MIDIMessage]` allocation in `MIDIInput` are accepted; timing is safe because packet host times are kept. Never extend this to the audio IO or render threads.
- **Cross-thread data:** SPSC lock-free rings, `Atomics`, or immutable per-frame snapshots. No shared mutable state without an ownership note.
- **Frame budget:** 16.6 ms @ 60 Hz and 8.3 ms @ 120 Hz, aiming for ≤ 70 % GPU and ≤ 50 % CPU of the budget on the reference machine.
- **Under load, degrade instead of dropping frames:** lower internal resolution, cut particle count, skip post-FX, in that order.

### 3a. Rules learned in M0 (see `Spikes/RESULTS.md`)
- **Display link:** attach `CAMetalDisplayLink` only after the output window is on its screen, and run a **watchdog** that recreates the link if callbacks stop. On the external display it intermittently never fired (= black screen; exact cause not isolated, so the watchdog is mandatory).
- Never set `CAMetalLayer.maximumDrawableCount` once a `CAMetalDisplayLink` uses the layer: it throws (crash).
- Video: flush `CVMetalTextureCache` regularly; **reuse decoders** (don't create one per cut); keep a GPU cache of each clip's first frames for fast cut modes.
- Link: joining a session makes the beat jump. Always slew the visual phase.
- Audio capture: **`AudioDeviceStart` on a tap aggregate can block indefinitely** while macOS waits for a permission decision. Start it on a background thread with a timeout, never on main/render, and show "waiting for permission" in the UI.
- **No permission prompt appears for process taps** (seen in M0). Silence with callbacks = permission missing. The app needs a first-run screen that opens Privacy & Security › Screen & System Audio Recording and checks the result with a short global-tap level test.

## 4. Live-safety rules
- No `fatalError`, `try!`, `!` force-unwraps or `precondition` in runtime paths. Recover and log (off the RT thread).
- Every external input can disappear at any moment. On timeout, fall back to the next clock source and show its state in the UI.
- Scene and preset changes are **prepared off-thread and swapped atomically** at a frame (or beat) boundary.
- Shader or preset errors mean the last good version stays active. Hot-reload is for development; in **Show Mode** it is disabled.
- **Show Mode:** locks the UI, turns off App Nap (`ProcessInfo.beginActivity` with `.latencyCritical`) and display sleep, and hides the cursor on output displays.
- Persist the session state continuously so a relaunch restores the same scene, output routing and mappings in under 3 s.

## 5. macOS platform requirements
- `NSMicrophoneUsageDescription` plus the audio-input entitlement (`com.apple.security.device.audio-input`), required with the Hardened Runtime.
- Process taps (macOS 14.2+) trigger their own system-audio-recording permission prompt (key believed to be `NSAudioCaptureUsageDescription`, check it). Grant it before the gig, never on stage.
- **Local Network privacy prompt** (`NSLocalNetworkUsageDescription` + `NSBonjourServices` where relevant). Link, NDI, OSC and Pro DJ Link all trigger it. Test on a clean user account before a gig.
- Hardened Runtime + notarisation for distribution. Syphon/NDI frameworks must be signed and embedded.
- Minimum **macOS 15** (Synchronization `Atomic`; process taps need 14.2+); **reference machine: the user's MacBook Pro, base M4 (10-core GPU, 24 GB), macOS 27**. Apple Silicon only.

## 6. Repo layout (intended, create as needed)
```
App/                 SwiftUI app target, operator UI, Show Mode
Sources/Engine/      Render loop, scene graph, Metal resources
Sources/Shaders/     .metal files (+ shared C headers for structs)
Sources/Audio/       Capture, ring buffers, DSP/feature extraction
Sources/Sync/        Link bridge (C++), CoreMIDI, OSC, clock arbitration
Sources/Output/      Display mgmt, Syphon, NDI
Sources/Control/     Parameter system, mappings, presets
M4L/                 Max for Live devices (OSC senders)
Tests/               Unit + offline replay tests
Fixtures/            Audio clips, recorded MIDI/Link sessions
```

## 7. Commands
- Build (all spikes): `swift build -c release`. `Package.swift` is the project; open it in Xcode with File › Open.
- Spikes: see `Spikes/README.md`. Results go in `Spikes/RESULTS.md`.
- `Scripts/run-tap.sh` wraps `spike-tap` in an .app for the audio-capture permission. Run it from Terminal.app. In M0 the first `open` worked but later launches failed with LaunchServices error -10810 (**cause unknown**). Plan B: run `.build/release/spike-tap` directly and grant Terminal the System Audio Recording permission.
- Toolchain today: **Command Line Tools only (no Xcode)**, so there's no `metal` compiler and spikes compile shaders at runtime. Full Xcode is needed for M1 (app target, entitlements, precompiled shaders, signing).
- App: **`Scripts/make-app.sh`** builds `~/Applications/COUNTERVISION.app` (the app's name since 2026-12-04; internal names — executable, bundle ID `dev.visualiser.app`, show-file folder, log subsystem — stay `Visualiser`) (release, signed ad-hoc; outside the iCloud-synced project). Quit the running app before relaunching to pick up a new build.
- Real track through the analyser + clock (offline): `VIS_TRACK_FILE="/path/track.mp3" VIS_TRACK_BPM=<bpm> swift test --skip-build --scratch-path .build-shared --filter RealTrackTests` (build first with `Scripts/test.sh … --filter RealTrackTests`).
- Clock survey over audio files (tempo, % phase-locked, tempo-only): `Scripts/clock-survey.sh <file>...` (use it on FLX4 master recordings). Compare settings with `VIS_PROFILE=listening`, `VIS_PRIOR=lo-hi` (tracker prior), `VIS_CLOCK_RANGE=lo-hi` (clock fold).
- Kick detection evaluation: `Scripts/test.sh --scratch-path .build-shared --filter KickEvalTests` (synthetic P/R/F1/latency tables); real files: `VIS_KICK_FILES="a|b" swift test --skip-build --scratch-path .build-shared --filter KickRealProxyTests/realFilesProxy` (also `realFilesTrace`, `realFilesSweep`; see `KICK_DETECTION.md`); plot a trace with `Scripts/kick-plot.py <dir> <case> [t0 t1]`.
- Scene / effect contact sheet: `FX_DUMP_DIR=/tmp/fx swift test --skip-build --scratch-path .build-shared --filter SceneDumpTests`. Shaders are copied into the build bundle: rebuild before dumping after a `.metal` change.
- GPU timing tests (`perfTable1080p`, `LimiterCostTests`, `offscreenPerf1080p`, `arbiterCostWithRealLink`, `ScenePerfTests`, `GovernorLoadTests`) run only with `VIS_PERF=1` (skipped otherwise, review P4) and fail when the app or another build uses the GPU at the same time: run them alone with the app closed, e.g. `VIS_PERF=1 swift test --skip-build --scratch-path .build-shared --filter LimiterCostTests`.
- Test: **`Scripts/test.sh`** (optionally `--filter VisAudioTests`). Plain `swift test` can fail with "plugin for module 'TestingMacros' not found" (CLT-only toolchain); the script passes the plugin path. **All agents share ONE build folder: `--scratch-path .build-shared`** (SwiftPM serialises concurrent builds on it). Never create per-agent build folders: each one is several GB and they filled the disk in M1 (≈ 14 GB free on this Mac). Clean with `rm -rf .build .build-*`. Tests use Swift Testing: put `import Foundation` before `import Testing`.
- Lint: `swift-format lint -r Sources` *(intended)*
- Third-party: `ThirdParty/link` = Ableton Link 4.1.1 (vendored, with asio). **GPLv2+**, or a commercial licence from Ableton for closed-source distribution.

## 8. Testing strategy
- **Offline determinism:** the analysis and render pipeline can run from an audio file plus a recorded clock log (Link/MIDI events with timestamps) at a fixed timestep. Golden tests compare feature vectors and sampled frame hashes.
- **Fault injection:** tests for dropping Link peers, unplugging the audio device, stopping the MIDI clock, sample-rate change (44.1 ↔ 48 kHz) and display hot-plug.
- **Soak test:** run for 4 hours with scene cycling. Memory must stay flat and the maximum frame time stays within budget.
- Performance claims must come with Instruments data (Metal System Trace / Time Profiler), not guesses.

## 9. Team & delegation
| Agent | Owns |
|---|---|
| `metal-render` | Metal pipeline, render loop, frame pacing, resource management, compute |
| `visual-fx` | Shader content: generators, post-FX, transitions, audio-reactive mapping design |
| `audio-dsp` | Audio capture, ring buffers, FFT, bands, onsets, beat tracking |
| `live-sync` | Ableton Link, CoreMIDI, OSC/M4L, rekordbox, clock arbitration |
| `show-control` | Outputs (displays/Syphon/NDI), parameter system, MIDI mapping, presets, operator UI, Show Mode |
| `perf-reliability` | Profiling, budgets, soak/fault tests, crash safety, packaging/signing |
| `rt-reviewer` | Read-only review against §3–§5 before anything is considered done |

**Handoff rules**
- Each task has exactly one owning agent. Cross-cutting changes are split: the owner of the producing side defines the interface (a Swift protocol or C struct in a shared header), and the consumer adapts to it.
- Any change touching the audio thread, render thread or clock arbitration → **`rt-reviewer` must review it**, and `perf-reliability` must re-measure if the frame path changed.
- New visual effects: `visual-fx` writes them, `metal-render` integrates them if they need new pipeline features.
- Agents report back: what changed (files), how it was verified, open risks.

## 10. Conventions
- Swift strict concurrency on. RT code lives in clearly marked `// RT-SAFE` files or types and uses structs, unsafe buffers and preallocated storage.
- Shared GPU/CPU structs are defined once in a C header (`ShaderTypes.h`) included by both Swift and Metal.
- Time is always in **beats** (Double) for musical things and **host time** (`mach_absolute_time` / Link micros) for scheduling. Never use wall-clock `Date()` in the frame path.
- Parameters are normalised 0–1 at the control layer and mapped to ranges in the scene.
- Keep commits small. Never commit generated build output or large media (use Git LFS for fixtures).
