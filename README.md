<p align="center">
  <img src="docs/images/icon.png" width="128" alt="COUNTERVISION icon">
</p>

<h1 align="center">COUNTERVISION</h1>

<p align="center">
  <b>Real-time, beat-locked visuals for live DJ sets on macOS.</b><br>
  Swift 6 · Metal 3 · CoreAudio process taps · Apple Silicon
</p>

---

COUNTERVISION listens to what the DJ software is actually playing, finds the beat, and drives geometric, psychedelic and glitchy visuals on a projector or TV. It is built for fast, hard music (mentalcore, acidcore, techno, 150–260 BPM, distorted kicks, 303 lines) and for one rule above all: **never fail on stage.**

![Operator window (Neon theme)](docs/images/operator-neon.png)

## Highlights

- **Beat clock from the master output.** A Core Audio process tap captures rekordbox's master channel digitally: no extra hardware, no loopback driver. The beat tracker follows tempo faders, pitch bends and nudges. It coasts through breakdowns and re-locks without a visible jump.
- **Optional rekordbox bridge.** When [`rkbx_link`](https://github.com/grufkork/rkbx_link) is running, its master-deck BPM and beat drive the clock. If it stops or sends bad data, the audio clock takes over without a jump in phase.
- **Generative scenes:** Sacred Geometry, Kaleido Fractal, Glitch, Geometric Tunnel, Sacred Logo, Idle.
- **Post-FX:** Chroma Split, Slice Shift, VHS, Kaleido Mirror, Feedback Zoom, Code Rain, and kick-driven effects (Invert on Kick, Face on Kick, Bouncing Face).
- **Beat-synced slides.** Folders of 1–5 s video loops or images cut on the beat, with several cut and mix modes.
- **Auto-pilot with instant override.** Phrase-aware scene, palette and FX changes with energy and chaos dials. Touch anything to take it over; it hands back after a set number of bars.
- **Playable.** MIDI-learn (read-only, so the DJ app keeps its controller), global hotkeys that work while rekordbox is in front, and presets.
- **Show Mode.** Locks the UI and blocks quit, close and minimise. It keeps the Mac awake and responsive and hides the cursor on the output.
- **Audience-safe flashing.** A per-pixel flash limiter (WCAG 2.x flash definition) caps any flash covering 25 % or more of the screen at 3 per second. Strobe is opt-in per launch.
- **Operator UI for dark booths.** Sidebar status (clock, audio, output), preview, pinned master controls, and three colour themes: Neon, Graphite and Matrix.

| Graphite | Matrix |
|---|---|
| ![Graphite theme](docs/images/operator-graphite.png) | ![Matrix theme](docs/images/operator-matrix.png) |

## Status

| | |
|---|---|
| rekordbox 7.2 + Pioneer DDJ-FLX4 rig | **Built** (M1). Not yet cleared for audiences: the on-hardware HDMI check of the flash limiter is pending. See the pre-gig checklist in the [user guide](docs/USER_GUIDE.md#12-pre-gig-checklist). |
| Listening rig (Spotify / browser at home) | Built |
| Ableton Live 12 rig (Link, MIDI clock, Max for Live, APC40) | Parked. Link is already used inside the clock. |
| Syphon / NDI output, keystone, recording | Planned |
| Rust/wgpu port (towards Windows / Linux) | **Experimental, dev only, never for audiences.** Geometric Tunnel, beat tracker, clock, flash limiter, tap upkeep and output rules ported and matched against Swift; see [`rust/README.md`](rust/README.md). |

See [`FEATURES.md`](FEATURES.md) for the full feature list, priorities and decision log.

## Requirements

- Apple Silicon Mac, **macOS 15 or later**. The process tap needs 14.2+; the app targets 15.
  Reference machine: MacBook Pro, base M4, macOS 27.
- Swift 6 toolchain. Xcode, or the Command Line Tools alone (shaders are compiled at runtime).
- An HDMI projector or TV (1080p or more) for the output.
- For the rekordbox rig: rekordbox 7.2 in PERFORMANCE mode, here unlocked by a DDJ-FLX4.

## Build and run

```sh
git clone <this repo> countervision && cd countervision

# Build the app bundle → ~/Applications/COUNTERVISION.app (release, ad-hoc signed)
Scripts/make-app.sh --scratch-path .build-shared
open ~/Applications/COUNTERVISION.app
```

**First run: grant the audio permission by hand.** macOS shows *no prompt* for process taps.
1. Open System Settings › Privacy & Security › **Screen & System Audio Recording**.
2. Add COUNTERVISION under **System Audio Recording Only**.
3. Relaunch the app.
4. Play a track and check that the level meter moves.

The CHECKLIST tab walks through this and the rest of the setup.

> Every rebuild re-signs the app ad-hoc and may need the permission granted again. Don't rebuild after soundcheck.

## Tests

```sh
Scripts/test.sh --scratch-path .build-shared                         # everything
Scripts/test.sh --scratch-path .build-shared --filter AppLogicTests  # one suite
```

- Use `Scripts/test.sh` rather than plain `swift test`: it passes the Swift Testing macro plugin path, which a Command Line Tools-only toolchain needs.
- GPU timing tests only run with `VIS_PERF=1`. Run them alone, with the app closed.
- Offline tools:
  - `Scripts/clock-survey.sh <audio files…>`: tempo and phase-lock survey.
  - `KickRealProxyTests`: kick detection on real files.
  - `SceneDumpTests`: contact sheet of scenes and effects.
  - Commands are in [`CLAUDE.md` §7](CLAUDE.md).

## Architecture in one picture

```
[CoreAudio IO thread] --lock-free SPSC ring--> [Analysis: vDSP FFT, onsets, beat tracker]
[rkbx_link / Link / CoreMIDI] --atomics--> [Clock arbiter: phase-continuous handovers]
                                   |
                     immutable per-frame snapshot
                                   v
          [Render thread: CAMetalDisplayLink → Metal → flash limiter → HDMI]
[Main thread: SwiftUI operator UI, auto-pilot, presets, MIDI-learn]   (never in the frame path)
```

Hard real-time rules apply. The audio IO thread does no allocation, locks, ARC or logging. The render thread does no blocking I/O, runtime shader compilation or per-frame allocation. Under load it degrades (lower resolution, fewer particles, no post-FX) instead of dropping frames.

| Path | Contents |
|---|---|
| `App/` | AppKit + SwiftUI app: operator UI, Show Mode, MIDI, outputs, persistence |
| `Sources/VisCore` | Shared contracts, host time, lock-free primitives |
| `Sources/VisAudio` | Capture (process tap), analysis, beat tracker, kick detection |
| `Sources/VisSync` | Clock arbitration, rkbx_link OSC receiver, Ableton Link bridge |
| `Sources/VisEngine` | Metal render engine, scenes, post-FX, media (slides), flash limiter, quality governor |
| `Tests/` | Swift Testing suites (unit, offline replay, fault injection, GPU timing) |
| `Scripts/` | Build, test, icon, clock and kick analysis tools |
| `Spikes/` | M0 feasibility spikes and their results |
| `ThirdParty/link` | Ableton Link 4.1.1 (vendored) |
| `rust/` | Experimental Rust/wgpu port (dev only) |

## Documentation

- [**User guide**](docs/USER_GUIDE.md): install, rigs, operator window, scenes and effects, auto-pilot, MIDI-learn, Show Mode, pre-gig checklist, troubleshooting.
- [**Architecture guide**](docs/ARCHITECTURE.md): threads and data flow, audio, clock, render, the flash limiter in depth, how to add a scene or effect, the operator UI.
- [`FEATURES.md`](FEATURES.md): requirements, roadmap and decision log.
- [`KICK_DETECTION.md`](KICK_DETECTION.md): the kick detection study.
- [`CLAUDE.md`](CLAUDE.md): engineering rules, live-safety rules, commands.

## Safety notes

- **Photosensitivity.** The flash limiter reduces risk but does not make the output WCAG-compliant. Its area rule is 25 % of the output, looser than WCAG's 10° field. Processing in the TV or projector after our signal is outside the app's control. Follow the pre-gig checklist, and tell your audience when strobe is in use.
- **rkbx_link is unofficial.** It reads rekordbox's memory, needs rekordbox re-signed and runs as root. A rekordbox update can break it. COUNTERVISION never depends on it: the audio clock always stands by.
- **Face on Kick / Bouncing Face** read photos from a folder the operator picks at runtime. No photos are bundled or committed. Cut-outs are made on-device (`Scripts/photo-tools/`, macOS Vision). Only use photos of people who agreed.

## Licence

COUNTERVISION is free software: you can redistribute it and/or modify it under the terms of the **GNU General Public License, version 3 or (at your option) any later version** (GPL-3.0-or-later). It comes with no warranty. See [`LICENSE`](LICENSE).

This repository vendors **Ableton Link** (`ThirdParty/link`), licensed under GPLv2 or later (or a commercial licence from Ableton), which is compatible with GPL-3.0-or-later. Its own licence files are in `ThirdParty/link`.

**Name and logo are not covered by the GPL.** "COUNTERVISION", "COUNTERMATT" and the COUNTERMATT logo (`logo/`, the idle-screen image and the app icon generated from it) © COUNTERMATT, all rights reserved. A fork may use the code under the GPL, but must not present itself as COUNTERVISION or use the logo; replace them in a distributed fork.
