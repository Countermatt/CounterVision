# Live Music Visualiser — Product Requirements & Roadmap

| | |
|---|---|
| **Product** | Real-time music visualiser for live DJ / live-act performance, macOS (Apple Silicon) |
| **Owner** | COUNTERMATT (artist / operator) · tech lead: main Claude session · specialists: `.claude/agents/` |
| **Document status** | Living document — the agreed feature list and priority order (CLAUDE.md: check it before starting work) |
| **Last updated** | 2026-11-30 |
| **Current release** | **M1 (first gig) built**; not yet cleared for audiences (see §4.2) · M2 (Ableton) parked |
| **Related docs** | `CLAUDE.md` (engineering rules, rig, live-safety) · `KICK_DETECTION.md` (kick detection study) · `Spikes/RESULTS.md` (M0) |

**Conventions**
- **Priority:** **P0** must have for the first gig · **P1** needed for a solid live show · **P2** nice to have / later.
- **Status:** **Done** · **Done – open items** (built, follow-ups listed) · **Planned** · **Parked** · **Superseded**.
- Risk IDs are K1…; decision IDs are D-<date>.
- **IDs are stable** (code comments and CLAUDE.md refer to them); new requirements get the next free number in their area.
- **Owner** = the agent in `.claude/agents/` accountable for the item.
- Dates are when the user decided or the work landed. History lives in the decision log (§7) and changelog (§9), not in the requirement rows.

---

## 1. Overview

### 1.1 Problem
A DJ playing hard, fast electronic music (mentalcore, acidcore, techno, 150–260 BPM) wants geometric / psychedelic / glitchy visuals that land on the beat, run unattended most of the night (auto-pilot), can be taken over instantly, and **never fail on stage**.

### 1.2 Target rig (reference environment)
| Item | Value |
|---|---|
| Computer | MacBook Pro, **base M4** (10-core GPU, 24 GB), **macOS 27** — also the dev machine; all budgets measured on it, on AC power |
| Output | **One HDMI** projector or TV, ≥ 1080p. Render 1080p; 4K screens get the 1080p render upscaled to the panel's native pixels |
| DJ rig (current focus) | rekordbox 7.2 (7.2.8) + **Pioneer DDJ-FLX4** (read-only for us) |
| Live rig (parked) | Ableton Live 12 + **Akai APC40 mk2** (some controls free for visuals) |
| Home use | Listening rig: Spotify Web / any browser / Spotify app on this Mac |
| Style | Geometric, psychedelic, glitchy; beat-cut video / image slides (1–5 s loops); per-song cues in Ableton sets (later) |
| Control style | Auto-pilot by default, instant manual override |

### 1.3 Scope
- **In scope (M1):** rekordbox + FLX4 profile, audio-driven beat clock (+ optional rkbx_link), auto-pilot with override, generative scenes + glitch post-FX, beat-synced slides, HDMI output, Show Mode, flash limiter, pre-gig checklist, presets.
- **In scope later:** Ableton profile (Link, MIDI clock, M4L, APC40), keystone, Syphon / NDI, recording.
- **Out of scope:** Pro DJ Link / CDJs (unless the user adds CDJs), sending MIDI to the controllers (read-only), Windows / Intel Macs.

---

## 2. Goals & success metrics
| # | Goal (priority order) | Metric / acceptance | Current |
|---|---|---|---|
| G1 | **Never fail on stage** | No crash, freeze or black screen; bad content keeps the last good version; relaunch restores in < 3 s; 4 h soak with flat memory | 4 h soak + unplug tests passed at 1080p (user, 2026-11-21) |
| G2 | **Tight sync** | Visuals ≤ 1 frame after the audio (on top of device latency), phase-locked to the active clock | Clock phase-locked 62–88 % on 10 of 13 library tracks; 3 soft-kick tracks tempo-only (see A7) |
| G3 | **Smooth frames** | Locked 60 fps at 1080p on HDMI; GPU ≤ 70 %, CPU ≤ 50 % of the 16.6 ms budget; degrade instead of dropping frames | Worst p99 GPU 5.9 ms; all 8 post-FX 4.4 ms p99 (§8.1) |
| G4 | **Playable** | Every parameter controllable live (MIDI, UI, auto-pilot) without restart | Done for the rekordbox profile; Ableton control parked |
| G5 | **Audience-safe light** | Flashes ≥ 25 % of the screen capped at 3/s (WCAG 2.x flash definition), strobe opt-in per launch | Limiter built and tested; HDMI on-hardware check pending (C8) |

---

## 3. Personas & usage
- **Performer / operator (primary):** plays the set; mostly lets auto-pilot run; grabs scenes, effects, presets or blackout when needed; works from the MacBook screen, global hotkeys and free controller buttons while rekordbox is in front.
- **Home listener:** plays music from Spotify / a browser and wants the same visuals (Listening rig, L17).
- **Tech lead / agents:** build against this list and the rules in CLAUDE.md.

---

## 4. Release plan

### 4.1 Milestones
| Milestone | Scope | Status | Exit criteria |
|---|---|---|---|
| **M0 — Risk spikes** | S1–S5 (Appendix A) | **Done** | All spikes pass on the reference Mac |
| **M1 — First gig** (all P0) | rekordbox + FLX4 profile, master-channel beat clock, auto-pilot with override, style scenes + glitch FX, beat-synced slides, HDMI output, Show Mode | **Built** 2026-11-15 → 22, extended to 2026-11-30 | Gig-readiness gates (§4.2) all green |
| **M2 — Live-ready** (P1) | Ableton profile: MIDI clock, M4L devices, APC40 mk2, per-song cues; keystone; drop detection; more scenes | **Parked** (user, 2026-11-15) | — |
| **M3 — Extras** (P2) | Syphon / NDI, multi-output, text, recording, phone control | Planned | — |

### 4.2 Gig-readiness gates (blocking "cleared for audiences")
| Gate | Owner | Status | Action |
|---|---|---|---|
| Flash limiter verified on the gig HDMI output (C8) | `show-control` / user | **Open** | With the display connected and the app running: `log show --last 10m --predicate 'subsystem == "Visualiser" AND category == "output"'` shows drawable = panel's native pixels and `mag/min nearest`; no "scaled mode" warning (user confirmed no warning; log line still to check) |
| Beat clock re-tuned on real FLX4 recordings (A7) | `audio-dsp` / user | **Open** | Record 3–5 min of real sets from the FLX4 master; run `Scripts/clock-survey.sh <recording>`; set kick-shape thresholds from the operator window's "Kick pitch drop" readout |
| Pre-gig checklist on the venue setup (H6) | user | Per gig | Checklist green; TV/projector in PC/Game "just scan", keystone off, HDR off, mirroring off, native resolution |

---

## 5. Requirements

### 5.1 Audio input & analysis — owner `audio-dsp`
| ID | Requirement | Priority | Status |
|---|---|---|---|
| A1 | Pick the audio source: **app capture** (rekordbox or Ableton Live, master channels only) or **any input device** | P0 | Done |
| A2 | Input level meter and "no signal" warning | P0 | Done |
| A3 | Survive device unplug, sample-rate change, and rekordbox / Live quitting or restarting | P0 | Done |
| A4 | Frequency bands (low / low-mid / mid / high / air), each 0–1 and smoothed | P0 | Done |
| A5 | Loudness with auto-gain, tuned for heavily compressed, distorted hard music | P0 | Done |
| A6 | **Kick, snare and hi-hat detection**; must separate distorted kicks at 200+ BPM | P0 | Done |
| A7 | **Beat tracking from audio**, 60–260 BPM, half/double-tempo safe. Main clock in the rekordbox profile (master channel), fallback in Ableton; coasts through beatless passages; tempo-only mode when kicks can't be trusted. Details → §6 A7, Appendix B | P0 | Done – open items |
| A8 | Build-up / drop / breakdown detection | P1 | Planned |
| A9 | Latency compensation so audio triggers land on the beat grid | P1 | Planned |
| A10 | Spectrum and waveform data for scenes | P1 | Planned |
| A11 | Key / harmonic colour | P2 | Planned |
| A12 | **Acid-line detector**: 303-style filter sweep and resonance → 0–1 "acid" signal for psychedelic warping | P0 | Done |
| A13 | **Kick-transient detector** for visual triggers (Setup › Kick detection: Classic / New / Classic + New). Details → §6 A13, `KICK_DETECTION.md` | P1 | Done – open items |

### 5.2 Sync & external control — owner `live-sync`
| ID | Requirement | Priority | Status |
|---|---|---|---|
| L1 | **Ableton Link**: tempo, beat, bar, phase, start/stop (Live 12; not used for the rekordbox clock) | P0 | Done |
| L2 | **Rig profile**: Ableton, rekordbox or Listening (one at a time), chosen in Setup › Rig, saved in the show file | P0 | Done |
| L3 | Clock fallback chain per profile (Ableton: Link → MIDI clock → audio beat → internal; rekordbox: rkbx_link (optional) → master-channel audio beat → internal), no visual jump | P0 | Done |
| L4 | Clock status: source, BPM, phase, peers, health | P0 | Done |
| L5 | Tap tempo + manual nudge | P0 | Done |
| L6 | Bar and phrase length settings | P1 | Planned |
| L7 | **MIDI clock** in from Ableton (IAC Driver) | P1 | Parked (M2) |
| L8 | **Max for Live devices** sending OSC: track / clip names, scene, macros, clip launches | P1 | Parked (M2) |
| L9 | **DDJ-FLX4 controls as triggers** (read-only): crossfader, faders, play/cue, pads, FX | P1 | Planned |
| L10 | **Per-song visual cues** from Ableton: a "Visual Cue" M4L device / MIDI clips trigger scenes, decks, palettes, FX and drops; cues override auto-pilot for that part (confirmed by the user) | P1 | Parked (M2) |
| L11 | ~~Link-vs-audio guard (rekordbox)~~ | — | **Superseded** 2026-11-17: the rekordbox clock is the master-channel audio, nothing to guard |
| L12 | Recorder of Link / MIDI / OSC sessions for replay tests | P1 (dev) | Done (clock recorder) |
| L13 | **APC40 mk2 as triggers** (read-only, Ableton profile): clip / scene launches, faders and knobs drive visuals | P1 | Parked (M2) |
| L14 | **Free APC40 mk2 controls → visual parameters** via MIDI-learn (only controls Live doesn't use; listen-only) | P1 | Parked (M2) |
| L15 | APC40 LED feedback for the visual controls (only if it doesn't fight Live's LEDs) | P2 | Parked (M2) |
| L16 | **rkbx_link master-deck tempo**: optional, trusted rekordbox-profile clock source (rekordbox 7.2.8). Details → §6 L16 | P0 | Done – open items |
| L17 | **Listening rig**: visuals for a browser (Spotify Web, YouTube…) or the Spotify app on this Mac. Details → §6 L17 | P1 | Done |

### 5.3 Visual engine — owner `metal-render`
| ID | Requirement | Priority | Status |
|---|---|---|---|
| R1 | Metal renderer: locked **60 fps at 1080p on HDMI**; 4K screens get the 1080p render upscaled to native pixels (nearest-neighbour, so the flash limiter stays exact) | P0 | Done |
| R2 | **Scenes** with their own parameters | P0 | Done |
| R3 | Scene **transitions** (crossfade, cut on beat, wipe), quantised to beat / bar | P0 | Done |
| R4 | **Layers**: 2+ layers with blend modes (video slides under / over generative visuals) | P0 | Done |
| R5 | Global **post-effect chain** (glitch is core to the style) | P0 | Done |
| R6 | **Automatic quality scaling**, never dropping frames | P0 | Done |
| R7 | Render resolution independent from output | P1 | Planned |
| R8 | Feedback buffers (trails, echoes) | P1 | Planned |
| R10 | Text rendering (track names, messages) | P2 | Planned |
| R11 | Shader hot-reload while developing | P1 (dev) | Planned |
| R12 | Native 4K rendering for light scenes only (if the base M4 budget allows) | P2 | Planned |

### 5.4 Media engine: beat-synced video & image slides — owners `metal-render` + `visual-fx`
Clips are decoded by the M4's hardware video engine and the next slides are **preloaded**, so a cut never waits on the disk or decoder.

| ID | Requirement | Priority | Status |
|---|---|---|---|
| M1 | Load a **folder** of video clips and images as a "slide deck" (drag & drop) | P0 | Done |
| M2 | **Change slide on every beat**, or every 2 / 4 beats, bar or phrase; switchable live | P0 | Done |
| M3 | Order: sequence, random, random without repeats, ping-pong | P0 | Done |
| M4 | Video clips (1–5 s loops): random start / loop, playback speed locked to BPM, reverse | P1 | Planned |
| M5 | Slides as a layer: blend with generative scenes, mask through geometry, run through glitch FX | P0 | Done |
| M6 | Faster cut modes for build-ups: every ½ or ¼ beat (subject to the flash limiter) | P1 | Planned |
| M7 | Several decks per show, switched by auto-pilot or manually | P1 | Planned |
| M8 | Clip prep guide + optional converter to an instantly-cutting format (short all-keyframe H.264 / HEVC or ProRes 1080p) | P1 | Planned |

### 5.5 Visual content — owner `visual-fx`
Geometric, psychedelic and glitchy, built for 150–260 BPM hard music; all original; every item has a low-quality mode.

| ID | Scene / effect | Priority | Status |
|---|---|---|---|
| V1 | **Sacred geometry / polyhedra**: wireframe shapes that fold, multiply and snap on the kick; includes the **3D logo** shape | P0 | Done |
| V2 | Spectrum landscape | P2 | Planned |
| V3 | **Particle field**: pushed by the bass, scattered by hi-hats | P1 | Planned |
| V4 | **Tunnel / flythrough**: speed locked to BPM, rotates on phrase | P0 | Done |
| V5 | Fluid / smoke simulation | P2 | Planned |
| V6 | **Psychedelic kaleidoscope / fractal**: warped by the acid line (A12), colour cycles on bars | P0 | Done |
| V7 | Oscilloscope / waveform lines (acid-line driven) | P1 | Planned |
| V8 | **Post-FX glitch pack**: RGB split, slice, block shift, scanlines, VHS, bloom, kaleido mirror, feedback zoom, Invert on Kick, colour grading, strobe. Details → §6 V8 | P0 | Done |
| V9 | **Colour palettes**: acid neon, UV / black-light, monochrome techno, high-contrast black/white; change on phrase or drop | P0 | Done |
| V10 | Build-up / drop behaviours | P1 | Planned |
| V11 | **Idle scene** for silence between sets, showing the COUNTERMATT logo | P0 | Done |
| V12 | **Glitch scene**: pixel sorting, slice displacement, datamosh-style smearing, triggered by snares and fills | P0 | Done |
| V13 | **Op-art / moiré patterns** pulsing on the beat | P1 | Planned |
| V14 | **Face on Kick**: a face cut-out from a chosen folder pops on every kick. Details → §6 V14 | P1 | Done |
| V15 | **Sacred Logo** scene: the COUNTERMATT symbol as a glowing wireframe | P1 | Done |
| V16 | **Code Rain** post-FX: falling glyph columns locked to the beat, with the reversed-column glitch | P1 | Done |
| V17 | **Bouncing Face** post-FX: DVD-screensaver motion with the face photos or the white logo. Details → §6 V17 | P2 | Done |

### 5.6 Outputs — owner `show-control`
| ID | Requirement | Priority | Status |
|---|---|---|---|
| O1 | Fullscreen on the **HDMI** projector or TV, remembered across replugging | P0 | Done |
| O2 | Preview in the control window (MacBook screen) | P0 | Done |
| O3 | Syphon output (no other VJ software in use) | P2 | Planned |
| O4 | Multiple outputs | P2 | Planned |
| O5 | NDI output | P2 | Planned |
| O6 | **Projector keystone / corner-pin + crop** | P1 | Planned |
| O7 | Record output to a video file | P2 | Planned |

### 5.7 Control & performance — owner `show-control`
| ID | Requirement | Priority | Status |
|---|---|---|---|
| C1 | **Operator window**: scene browser, parameters, status | P0 | Done |
| C2 | Mappable parameters, smoothed, soft takeover | P0 | Done |
| C3 | MIDI-learn + ready-made mappings for FLX4 and APC40 mk2 | P1 | Done – open items (FLX4 MIDI-learn built; ready-made maps planned) |
| C4 | Keyboard shortcuts for everything critical | P0 | Done |
| C5 | **Presets** and cue list. Details → §6 C5 | P1 | Done – open items (presets done; cue list planned) |
| C6 | **Auto-pilot** (default mode): picks scenes, palettes, FX and slide decks, changes on phrases and drops; **pool** of allowed scenes / FX / palettes. Details → §6 C6 | P0 | Done |
| C7 | Master: brightness, intensity, speed, **blackout**, **freeze**, **panic** | P0 | Done |
| C8 | **Flash limiter**: flashes covering ≥ 25 % of the screen capped at 3/s (WCAG 2.x flash definition, per pixel, in output pixels); beat pulses, cuts and colour changes may follow every beat | P0 | Done – open items (HDMI check, §4.2) |
| C9 | Phone / tablet control via OSC | P2 | Planned |
| C10 | Show file (everything in one file) | P1 | Planned |
| C11 | **Manual override**: touching a control takes over that part instantly; auto-pilot resumes after a set time or on a button press | P0 | Done |
| C12 | Auto-pilot **energy** and **chaos** dials | P0 | Done |
| C13 | **"Strobe allowed" switch** for venues that announce strobe; off by default, reset on every launch | P1 | Done |

### 5.8 Show Mode & reliability — owners `perf-reliability` + `show-control`
| ID | Requirement | Priority | Status |
|---|---|---|---|
| H1 | **Show Mode**: UI locked, no sleep, cursor hidden on output, no popups | P0 | Done |
| H2 | Never crash on stage; bad shader / preset / video file → keep the last good one | P0 | Done |
| H3 | Auto-save; relaunch restores the show in < 3 s | P0 | Done |
| H4 | Status bar: FPS, frame time, GPU load, thermal state, clock, audio level | P0 | Done |
| H5 | Thermal protection for long sets on a MacBook | P0 | Done |
| H6 | **Pre-gig checklist**: permissions, controllers connected, rekordbox PERFORMANCE playing through the FLX4, HDMI mapped, Focus on, power adapter connected | P1 | Done |
| H7 | Soak (4 h) and fault tests | P1 (dev) | Done (1080p, by the user 2026-11-21; native-4K path not soak-tested on hardware) |
| H8 | Signed + notarised app | P1 | Planned |

---

## 6. Feature notes (details behind the requirement rows)

**A7 — Audio beat clock.** Follows the master-channel audio (user decision 2026-11-17). Tempo-only mode (right speed, own phase, "tap to sync") when kick evidence can't be trusted (2026-11-20). Kick evidence uses the kick's pitch drop, thresholds 2.5 dB (kick-shaped) / 4.0 dB (strong) in `Sources/VisAudio/KickShapeThresholds.swift`, shown in the operator window ("Kick pitch drop: median · p10 · % shaped"). Tempo prior ~110–220 BPM (tracker 120–220, clock fold 110–220); `.hardcore` presets keep 150–260. A second kick detector on 60–180 Hz stands in under a loud side-chained sub ("Lobotomie"). Open risks: §7.1 K1–K4; full investigation log: Appendix B. Check any track offline: `VIS_TRACK_FILE="/path/track.mp3" VIS_TRACK_BPM=<bpm> Scripts/test.sh --scratch-path .build-shared --filter RealTrackTests`; survey files: `Scripts/clock-survey.sh <file>…` (`VIS_PROFILE=listening`, `VIS_PRIOR=lo-hi`, `VIS_CLOCK_RANGE=lo-hi` to compare settings).

**A13 — Kick-transient detector.** Separate detector for visual triggers only (the beat clock keeps the classic detector). Kick band 45–180 Hz energy rise (3-hop smoothing, rise vs the minimum of 4 hops) + low-frequency IIR-filterbank flux (35–200 Hz, upper half weighted), adaptive threshold (median + k·MAD, floor 8), level gate with a ≤ 2-hop wait, 70 ms refractory + re-arm hysteresis; outputs `KickEvent`s and `kickPulse`. Setup › Kick detection: **Classic** (default, unchanged) / **New** / **Classic + New**, saved in the show file. Harness: synthetic P/R/F1/latency (`KickEvalTests`), real-file grid proxy and weight sweep (`KickRealProxyTests`), debug plot (`Scripts/kick-plot.py`). Results in §8.3. Weak on side-chained subs and quiet kicks; true precision / recall needs hand-annotated real tracks.

**L16 — rkbx_link.** OSC on 127.0.0.1:4460 from rkbx_link (unofficial; reads rekordbox's memory; needs rekordbox re-signed, runs as root). Built 2026-11-27 as a verified source (checked against the audio, half-tempo grids folded once per track, rejected on disagreement). **Trusted since 2026-11-28:** drives whenever its packets are healthy, exactly the BPM rekordbox shows (never folded), no audio agreement needed; an info line reports disagreement; the audio clock takes over phase-continuously when it stops / goes stale. Verified mode still available (`rkbxTrusted = false`). Open: not yet tried with a real rkbx_link; a big unsynced master-deck tempo change while rkbx drives slews at 10 %/s (≈ 1 s at the wrong rate).

**L17 — Listening rig.** Setup › Rig › "Listening (Spotify / browser)". Process tap on Chrome, Safari/WebKit, Firefox, Edge, Brave, Arc, Opera, Vivaldi and Spotify (helper processes included) on the current default output device (followed when switching speakers / headphones); audio clock only (no rkbx_link / Link), tempo prior 90–180 BPM, start 120; no FLX4 / rekordbox checks; same System Audio Recording permission. Not yet tried with real Spotify Web playback.

**V1 — Sacred geometry.** 3D logo shape (2026-11-28): the COUNTERMATT symbol as a two-layer wireframe badge with struts (single copy, no 4D fold, 3D tumble + kick snap), also in the Auto cycle (every 6th 8-bar phrase); the `shape` slider gained a step and show file v2 migrates saved shapes.

**V8 — Glitch pack timing.** Kick-triggered FX (Mirror snap) fire at most every max(¾ beat, 0.45 s). **Invert on Kick** fires on every kick hit incl. double kicks / rolls, ≥ 0.11 s apart, each region away from the previous one (2026-11-29). Slice Shift re-layouts at most every 0.9 s (≈ once per bar).

**V11 — Idle logo.** From `logo/logo_countermatt_transparent.png` (symbol only, cropped and centred → `Sources/VisEngine/Images/idle-logo.png`), palette-tinted, slow breath + light sweep; params `logo` amount and `logo size`.

**V14 — Face on Kick.**
- *Trigger:* every kick hit incl. double kicks and rolls (`AudioFeatures.kickHitCount`; `every` 1–4, default 1; 0.11 s / 0.2-beat spacing; never skipped under load). Fully visible 0.5 s (`hold` 0.2–3 s), then a 0.1 s fade; a new face replaces the current one, placed away from the previous one; box ≤ 20 % of the frame.
- *Choice:* a face comes back only after 20 other faces (all the others first when the folder has ≤ 20).
- *Photos:* Setup › "Face on Kick photos" (choose / reload / clear / drop; PNG with transparency). Up to **200** per folder, loaded at **768 px with mipmaps**, streamed to the GPU (≈ 630 MB for a full folder; 8 s load budget, 200 photos measured 4.4 s); loaded last after a launch; iCloud-evicted files skipped. Photos are user content: read at runtime, never bundled or committed (`face_photo/`, `face_photo_*/`, `face_to_do/`, `face_to_filter/`, `invert kick photo/` are git-ignored). Cut-outs: `Scripts/photo-tools/extract-faces.swift` (Vision person mask, `--heads` keeps headwear), `clean-edges.py`; `enhance-faces.swift` denoises / sharpens on-device with the alpha kept exactly.
- *Controls:* operator panel **Opacity** (independent of master Intensity), **Size**, **Rotation** Off / ±15° / 0–360° (locked in Show Mode). Params: opacity, size, hold, rotation, invert, every. Saved-value migrations: "amount" → "opacity", "tilt" → "rotation".

**V15 — Sacred Logo.** Rings, wings, rays on black (hexagram, seed-of-life ring, flower-of-life lattice and ray-tip circles removed at the user's request); the kick brightens the logo and sends a burst ring, the acid line widens its glow. Static logo in the slow layer, all fast motion WCAG-capped. Params: palette, kickSnap, glow, hue, logo size.

**V16 — Code Rain.** Mirrored 5×7 dot glyphs changing every few beats; column speeds ½/1/1½/2× in cells per beat with a beat pump (`pulse`); heads flash and letters glow on beats and kicks. Added as a WCAG layer cap (ΔY ≤ 0.07) over the statically dimmed image, so it never counts as a flash. **Reversed-column glitch:** random columns fall upward for 3–10 kicks (param `reverse`, default 0.6; replaced a colour inversion on 2026-11-30, saved `invert` values carry over). Params: amount, density, speed, size, dim, hue (0 = green), pulse, glow, reverse.

**V17 — Bouncing Face.** One face glides diagonally at constant speed and bounces off the frame edges; a different face at every bounce (`corners` = only on a true corner hit). Uses Face on Kick's loaded photos (no extra memory) and its shader; **Opacity / Size shared with the Face on Kick sliders**; **Speed** 0.03–0.6 screen heights/s and **Use my logo** in the Bouncing Face panel; kick `pulse` grows the area ≤ 24 %. **Logo mode:** the COUNTERMATT logo in white (no colour change, user choice), walls follow its outline, drawn at 60 % of the face area. Speed 0.6 cap and logo trade-off: §7.2 D-2026-11-30c, §8.2.

**C5 — Presets.** Operator-window "Presets" panel: save the current look under a name (scene, palette, enabled effects, all scene / effect parameters, slides setup; never the live controls: master, blackout, freeze, strobe); recall any time incl. Show Mode (cut on the beat, counts as a manual change for auto-pilot); update / rename / reorder / delete (locked in Show Mode). Slots 1–8 from global hotkeys ⌃⌥⌘1…8 (remappable in Setup, work while rekordbox is in front) and MIDI-learn actions "Preset 1…8". Stored in the auto-saved show file (survives quit / crash / reboot); up to 64; renamed or removed content is skipped on recall. Cue list: planned.

**C6 — Auto-pilot pool.** "Auto-pilot may use…" in the auto-pilot panel: a checkbox per scene, effect and palette. Unticked ones are never picked by auto-pilot (an unticked effect is dropped at auto's next FX change); manual picks are not limited; saved with the auto-pilot settings (exclusion lists, so new content is allowed by default).

---

## 7. Risks, open issues & decisions

### 7.1 Risk & issue register
| ID | Risk / issue | Impact | Mitigation / status | Next step |
|---|---|---|---|---|
| K1 | **Off-beat lock** re-opened by the lowered kick-shape thresholds: kicks masked by a louder off-beat bass can lock the visuals ½ beat off (synthetic: ~68 s after such a cut; a 70 Hz off-beat bass in a breakdown also locks off-beat) | Visuals off the beat | On stage: tap to sync | Re-tune thresholds from real FLX4 readings (§4.2) |
| K2 | After a long track, a same-tempo cut landing ½ beat off into masked kicks keeps the old grid | Visuals off the beat | Tap to sync | Real recordings |
| K3 | After a cut into flat kicks the clock can keep the old track's tempo on audio for up to ~10 s | Wrong tempo briefly | — | Real recordings |
| K4 | Soft / flat-kick tracks run tempo-only (GaleteK, Mirage, Acid Division: 0–25 % phase-locked) | Phase not locked | Tap to sync | Check on the FLX4 output; softer-kick detection path if they matter |
| K5 | **DJ mode finds fewer kicks than the Listening rig on the same track** (user report 2026-11-29) | Face / Invert on Kick miss kicks in DJ mode | Not reproduced offline: same code, −25 dB level and a simulated limiter ruled out. Suspects: key lock (Master Tempo) time-stretch, rekordbox Auto Gain / limiter / EQ / FX. "Classic + New" kick detection may help in practice | **Needs a rekordbox REC recording of the same track** + the original file |
| K6 | **Layer blending** in sRGB-encoded space: stacked layers can flash more than each alone (only seen with a kick detector firing every frame, MixDimmingTests) | Extra limiter dimming | Limiter covers the output | Blend in linear light |
| K7 | **Stacked kick effects** (Invert on Kick + Code Rain + Face on Kick + Bouncing Face) at their worst (16th rolls, max sizes) use most of the flash area budget: faces 0.19, white logo at 0.2 screen heights/s 0.232 of 0.25; faster logo → the limiter dims (user-accepted) | Brief dimming in extreme stacks | Limiter guarantees the output; `stackedKickEffectsNeverDimmed` guards it | Re-run that test after any change to these effects |
| K8 | rkbx_link is unofficial: any rekordbox update can break it; re-signing rekordbox (ad-hoc, get-task-allow) and running as root are needed | Lose the rekordbox BPM source | Audio clock takes over automatically; auto-update off, keep the notarised rekordbox.app to revert | Test at home first (login, FLX4 Hardware Unlock / PERFORMANCE, USB library, process tap) |
| K9 | Native-4K output path not soak-tested on hardware | Unknown long-run behaviour at 4K | 1080p soak passed | Soak on a 4K screen before a 4K gig |
| K10 | Before the first kick, an ambiguous kickless pattern (3-against-4 acid accents, a triplet roll) could re-seed a correct grid to a wrong tempo until kicks arrive | Wrong tempo in intros | Stale re-seed limited to the previous tempo | — |

**Known clock limitations (accepted):** quiet-kick hard cut (new kick ~9 dB quieter): no re-lock within 20 s, tempo-only meanwhile · unsynced drifting blend (190 vs 192 BPM): on the beat ~85–94 % of the time · flat-kick hard cut 200→160: re-lock 12.5 s (175→150: 3.3 s) · after a long flat-kick track, a beatmatched normal track takes ~5.6 s to confirm · dnb with many flat kicks confirms less often · each re-seed on audio spends ~1.1–2 s tempo-only · a valve-only track may not re-enter the audio phase after a breakdown.

### 7.2 Decision log
| ID | Date | Decision | Rationale / consequence |
|---|---|---|---|
| D-2026-11-15 | 2026-11-15 | Focus on **rekordbox + FLX4** only; Ableton (M2) parked | First gig is a DJ set |
| D-2026-11-15b | 2026-11-15 | Flash rule: flashes covering ≥ 25 % of the screen (any region) capped at 3/s; beat pulses, cuts, colour changes may follow every beat | Approved by the user; some very bright per-beat pulses get dimmed |
| D-2026-11-16 | 2026-11-16 | Flash = **WCAG 2.x** definition (ΔY ≥ 0.1 with the darker state < 0.8, or a saturated-red flash), per pixel; area stays 25 % of the output | Looser than WCAG's 10° field (≈ 2.8 % of a screen): never call the app WCAG-compliant on area. Full-screen beat pulses with ΔY ≥ 0.1 limited from ~164 BPM (1.1 s window) |
| D-2026-11-17 | 2026-11-17 | rekordbox clock = **master-channel audio**, not Link | Link carries rekordbox's Link sub-screen tempo; deck tempo faders don't move it (verified in M0) |
| D-2026-11-17b | 2026-11-17 | 4K screens get the 1080p render at the panel's native pixels, nearest-neighbour upscale | The flash limiter sees exactly what is shown; native 4K costs ~4× GPU |
| D-2026-11-20 | 2026-11-20 | Untrusted kick evidence → **tempo-only** (right speed, own phase, "tap to sync") | Better than locking off-beat |
| D-2026-11-22 | 2026-11-22 | Kick evidence uses the kick's **pitch drop**; later lowered to 2.5 / 4.0 dB because real kicks failed 4.0 / 6.5 | Re-opens K1; re-tune from real readings |
| D-2026-11-25 | 2026-11-25 | Kick-triggered FX rate-limited (max(¾ beat, 0.45 s)) | Flash safety; relaxed for Invert / Face on Kick on 2026-11-29 |
| D-2026-11-26 | 2026-11-26 | rkbx_link as an optional rekordbox clock source | Exact rekordbox BPM when available |
| D-2026-11-28 | 2026-11-28 | **rkbx_link trusted** over the audio whenever healthy | A wrong rekordbox beatgrid now shows on screen (info line) |
| D-2026-11-28b | 2026-11-28 | Tempo prior **~110–220 BPM** | 130 BPM house reads 130; hardcore > 220 may read at half tempo (`.hardcore` presets keep 150–260) |
| D-2026-11-28c | 2026-11-28 | Face photos are private: git-ignored, never bundled, processed on-device only | Real people's photos |
| D-2026-11-29 | 2026-11-29 | Face / Invert on Kick fire on **every kick hit** incl. double kicks and rolls (≥ 0.11 s apart) | Real-limiter worst cases never dimmed |
| D-2026-11-30 | 2026-11-30 | Visual kick hits stay **Classic** by default; the new detector is opt-in | Real-track gain modest (§8.3) |
| D-2026-11-30b | 2026-11-30 | Beat assist for kick hits **reverted** at the user's request | — |
| D-2026-11-30c | 2026-11-30 | Bouncing Face logo keeps the faces' **full speed range** (to 0.6) | Above 0.2 with all kick effects stacked during rolls the limiter dims briefly (0.3 → 7/700 frames, 0.4 → 51/700, 0.6 → 166/700); alone it never needs the limiter |

---

## 8. Quality evidence

### 8.1 Performance (base M4, on AC, re-measured 2026-11-29, app closed, thermal nominal)
- **True GPU cost (unpaced, 1080p), p50 / p99:**
  - Sacred Geometry: 1.5 / 1.9 ms alone, **3.6 / 4.4 ms with all 8 post-FX at once**; each effect adds ≈ 0.1–0.45 ms (VHS and Feedback Zoom most).
  - Scene table (+ Slice Shift, quality 2): worst p99 5.9 ms (Glitch).
  - Sacred Logo 1.1 / 2.0 ms; Idle with the logo 0.8 / 1.5 ms; Code Rain 0.3 / 0.7 ms; Face on Kick 0.2 / 0.7 ms.
- **Paced 60 fps** (1080p internal → 1080p / 4K / 5K output): 0 dimmed frames, p99 8–14 ms once warm. The first two runs of a session show warm-up outliers (p99 26–29 ms, GPU clock ramp).
- **Limiter:** strobe 1.5 / 2.9 ms at 4K output (one cold-start run 3.1 ms median; repeat passes).
- **Quality governor:** degrades within 2 frames under real overload, 2 frames over 16.7 ms, no oscillation in simulations; no endless resolution cycling, ≤ 2 over-budget frames per 60 tolerated, bounded overload (≈ 1.3 s worst case). Accepted: under sustained flashing a slow cycle of ≈ 2 resolution changes per ~40 s (dims only).
- **Audio:** kick-transient detector ≈ 45 µs per hop in a debug build (< 1 % of the 5.8 ms hop).

### 8.2 Flash safety (real engine + limiter, worst cases)
- Face on Kick at max size, every kick hit incl. the fastest 0.11 s rate (16ths at 133 BPM, 16th triplets at 180 BPM), 16:9 / 16:10 / 4:3: never dimmed, ≤ 0.214 of pixels over budget.
- Invert on Kick, same worst cases: never dimmed, ≤ 0.11–0.14.
- Code Rain reversed columns at 175 / 260 BPM and in rolls: 0 pixels over budget.
- Bouncing Face alone at max size / speed / pulse: ≤ 0.02 (faces), 0.09 (white logo at 0.6).
- Stacked Invert + Code Rain + Face on Kick + Bouncing Face (16ths at 133 BPM, 4:3): faces 0.190, white logo at 0.2: 0.232 of 0.25 — never dimmed (logo faster: the limiter dims, user-accepted).
- Output checks in the operator window: limiter dimming and held resolution changes; scaled-mode warning is a fail on the audience output; checklist items for native resolution, mirroring off (auto) and Just Scan / keystone off / HDR off (manual).

### 8.3 Beat clock & kick detection on real music
- **Clock, library survey 2026-11-29** (13 tracks, offline, after the first 20 s): tempo right on all 13, no octave or tempo jumps while locked; phase-locked 62–88 % on 10 tracks (Symbiotik 88 %, Loco Loco 79 %, koracin 77 %, Progression 76 %, Aztecorum / Belzebuth 72 %, Mentos 71 %, Phage 67 %, Vortek's 65 %, Hopeless Desires 62 %); tempo-only on 3 (GaleteK 0 %, Mirage 0 %, Acid Division 25 %).
- **Named tracks:** "Rock With Me" (130 BPM) reads 130 from 2.5 s, 87 % within 3 %; "Lobotomie" (155) reads 155, 100 %, kicks under its side-chained sub found (0 → 30–45 per 20 s, ~95 % on the beat).
- **Kick detection for visuals** (`KICK_DETECTION.md`): synthetic F1 Classic 0.72 → New 0.76 (held-out 0.70 → 0.78); 15 real tracks (grid proxy, on-beat / coverage): Classic 0.73 / 0.63, New 0.73 / 0.66, Classic + New 0.69 / 0.74. A synthetic-only tuning (F1 0.93) found 0–5 kicks/min on real masters and was replaced.

### 8.4 Reviews
All audio-thread, render-thread and clock changes are reviewed by `rt-reviewer` before they count as done: kick-threshold change (881b29e) 2026-11-26; M1 follow-ups (governor, scenes / FX, output UI) 2026-11-26 over 3 rounds; 2026-11-28 work (trusted rkbx, tempo range, stale re-seed, upper-band kicks, Face on Kick, Sacred Logo, 3D logo, Code Rain); 2026-11-29 Code Rain columns; 2026-11-30 kick-transient detector, Face on Kick 768 px / 200 photos / no-repeat, Bouncing Face (4 rounds). All committable; review fixes applied.

---

## 9. Changelog
| Date | Changes |
|---|---|
| 2026-11-30 | Kick-transient detector + evaluation harness (A13, opt-in); Code Rain reversed columns (replaces colour inversion); Face on Kick: 768 px + mipmaps, up to 200 photos, no repeat within 20 faces, on-device photo enhancer; Bouncing Face (V17) with white logo mode and its panel; auto-pilot pool (C6); beat assist tried and reverted |
| 2026-11-29 | Presets with hotkeys / MIDI slots (C5); Listening rig (L17); Face on Kick opacity independent of Intensity, rotation modes; Invert / Face on Kick on every kick hit; library clock survey; AC performance re-measure |
| 2026-11-28 | rkbx_link trusted (L16); tempo prior ~110–220 + stale re-seed; kicks under a side-chained sub; Face on Kick (V14), Sacred Logo (V15), Code Rain (V16), 3D logo shape (V1), logo in Idle (V11); show file v2 |
| 2026-11-26 | Quality governor rework; rkbx_link decision; real-track "Lobotomie" fixes |
| 2026-11-22 | Kick pitch-drop evidence and lowered thresholds |
| 2026-11-21 | User 4 h soak + fault tests at 1080p passed |
| 2026-11-15 → 22 | M1 built |
| 2026-11-15 | Feature review with the user (Appendix C); rekordbox-first focus |

---

## Appendix A — Risk spikes (M0)
| ID | Spike | What it proves | Owner | Result |
|---|---|---|---|---|
| S1 | rekordbox audio capture | Capture rekordbox's **master only** (not the headphone cue) through a process tap while the FLX4 is in use | `audio-dsp` | Pass |
| S2 | Ableton Link bridge | Tempo and phase from Live 12, including at 200+ BPM | `live-sync` | Pass |
| S3 | Render loop | Locked 60 fps at 1080p on an HDMI display from the M4, frame-time graph shown | `metal-render` | Pass |
| S4 | Shared MIDI | Read FLX4 (with rekordbox) and APC40 mk2 (with Live) alongside those apps, no side effects | `live-sync` | Pass (FLX4; APC40 untested) |
| S5 | Beat-cut video | Cut between 20+ preloaded 1080p clips on **every beat at 250 BPM** (one cut every 240 ms), zero dropped frames | `metal-render` | Pass (synthetic clips; ½-beat cuts and the user's own clips untested) |

Fallback if S1 had failed: FLX4 master out → splitter → USB audio interface (still available as the backup input).

## Appendix B — Audio clock investigation log (detail for A7, K1–K4)
- **2026-11-26 ("Lobotomie", 155 BPM):** a kickless intro seeded a 3:2 grid (232.5) that nothing replaced while the kicks stayed masked by a sustained distorted sub. Fixed: a grid no kick has backed is re-seeded when hats / snares clearly point to another tempo for 2 s (155 from 21.8 s).
- **2026-11-28 ("Rock With Me", Will Clarke, 130 BPM):** read ~259 — the 150–260 prior doubled it and a dotted-kick section (~136 s) locked a 4:3 grid (173). Fix: prior ~110–220 (tracker 120–220: at 110 a dnb pattern's 2/3 tempo slowed re-locks by ~2 s; clock fold 110–220) plus a stale-backing re-seed (a grid no confirmed kick has landed on for 4 s returns to the tempo that ran before it when the estimator holds that tempo for 4 s; never to a new tempo). Result: 130 from 2.5 s, 87 % within 3 % (was 60 %); the dotted section (~144–160 s) still reads 173.
- **2026-11-28 ("Lobotomie", kicks only after a silence):** its 30–60 Hz sub is loud, continuous and side-chained (ducks ~17 dB on the kick), cancelling the kick's rise below 180 Hz; the kick is a ~20 dB beat-periodic peak in 60–180 Hz with a distorted click. Fix: a second detector on 60–180 Hz (≥ 6 dB over 8 hops ≈ 43 ms, high-band click ≥ 2× mean, only while the full band found ≤ 1 kick in 2 s; closed after a reset). Real file 20–260 s: 0 → 30–45 kicks per 20 s (≈ 60–85 % of beats), ~95 % on the beat. Also: a stale-backed grid outside the preferred range may re-seed to an in-range candidate (intro had seeded 260). Regression test `kicksUnderSidechainedSubAreDetected`.
- **2026-11-29 ("Aztecorum", 155 BPM, effects miss close kicks):** the strict detector finds ~95 % of on-beat kicks but rejects build-up rolls 10–18 dB under the main kicks. Fix: `AudioFeatures.kickHitCount` (visual triggers only) = strict kicks + looser kick-band hits (18 dB window, 2× high-band click, 70 ms apart) only while the strict detector is quiet (< 2 kicks in 1.5 s); grooves unchanged, build-ups get hits (300–320 s: +16 over 14 kicks; 425–442 s: +7 over 3; Lobotomie +32 over 830). Still missed: the ~150 s roll (> 18 dB under, echo-like).
- **2026-11-29 (user report "Spotify finds more kicks than DJ mode"):** on 15 library tracks DJ and Listening settings give the same kick counts; −25 dB: identical (auto-gain); simulated master limiter: kick counts unchanged (386 → 408), kick shapes fewer (336 → 196). → K5.
- **Next:** record 3–5 min of real sets from the FLX4 master (fader moves, breakdowns, hard cuts) to tune on real kicks and 303 lines.

## Appendix C — Stakeholder review answers (round 2, 2026-11-15)
| Topic | Answer | Effect |
|---|---|---|
| Flash limits | Approved | C8, C13 |
| Video slides | 1–5 s loops | Preload strategy and clip guide (M1, M8) |
| APC40 mk2 | Some controls free during live sets | L14 |
| Per-song cues in Ableton | Yes | L10 |
| Mac | MacBook Pro, base M4 (10-core GPU, 24 GB), the gig machine | Performance reference |
| Other VJ software | None | Syphon → P2 |
| Projector keystone | Needed | O6 → P1 |
| Video source / clips per deck | Still open (not blocking) | The clip guide (M8) will recommend formats and lengths |
