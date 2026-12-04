# M1 plan: first gig-ready version (rekordbox + DDJ-FLX4)

Scope: **rekordbox profile only** (Ableton parked). All P0 features from `FEATURES.md` that apply to rekordbox.
Built with SwiftPM + Command Line Tools (no Xcode needed); shaders compiled from source **at load time** (never per frame); the app is bundled and ad-hoc signed by a script (same method as SpikeTap).

## Modules
| Module | Owner | Contents |
|---|---|---|
| `VisCore` | lead | Shared contracts: `AudioFeatures`, `ClockState`, `HostTime`, lock-free `SPSCRing`, `TripleBuffer` |
| `VisAudio` | `audio-dsp` | FLX4 per-device tap capture (ch 1/2) + device-input fallback, analysis (bands, AGC, kick/snare/hat, acid), audio tempo/beat tracker |
| `VisSync` | `live-sync` | Link wrapper, `ClockArbiter` (Link → audio → internal, phase slew, Link-vs-audio guard), tap tempo |
| `VisEngine` | `metal-render` + `visual-fx` | Render loop (watchdog), scenes, post-FX, palettes, flash limiter, media engine (beat-cut slides) |
| `VisualiserApp` | `show-control` | SwiftUI operator window, output window, auto-pilot + override, Show Mode, permission onboarding, persistence |
| reviews | `rt-reviewer`, `perf-reliability` | RT-safety review of every step; measurements |

## Steps
| Step | What | Done when |
|---|---|---|
| **M1.1** | Audio engine (`VisAudio`) | Offline tests on synthetic signals pass: kick/snare/hat detection, bands, AGC, acid, tempo 150–260 BPM ±1 BPM; live capture of rekordbox master works |
| **M1.2** | Clock (`VisSync`) | Tests: phase-continuous source switching, slew on Link join, guard detects Link/audio mismatch and falls back; Link wrapper works with rekordbox |
| **M1.3** | Sync check tool | Live **kick-vs-Link offset** measurement in ms on your rig |
| **M1.4** | Render engine + 4 P0 scenes + glitch FX + palettes + flash limiter | 60 fps at 1080p on the projector, GPU p99 < 70 % |
| **M1.5** | Media engine (beat-cut slides) | 1 cut/beat at 250 BPM with your clips, 0 missed frames; decoders reused |
| **M1.6** | App: operator UI, auto-pilot + override, Show Mode, permission onboarding, auto-save | You can play a set hands-free |
| **M1.7** | Soak (4 h) + fault tests (unplug FLX4, quit rekordbox, unplug HDMI) | No crash, recovers on its own  — ✅ **done by the user 2026-11-21: no problems on a 1080p output** (the native-4K output path is not soak-tested on hardware; GPU cost measured offscreen only) |

M1.1 and M1.2 run in parallel (separate modules, shared contracts in `VisCore`).

## After M1 (2026-11-26 … 28)
M1 is closed; later work is tracked in `FEATURES.md` (*Progress & open items*, rows A7, L16, V1, V11, V14–V16):
rkbx_link master-deck tempo (trusted since 2026-11-28), tempo prior ~110–220, kick detection under a side-chained sub,
Face on Kick (with its operator panel), the Sacred Logo scene, the 3D logo shape in Sacred Geometry, Code Rain, the
logo in Idle. Photo cut-out tools: `Scripts/photo-tools/` (see CLAUDE.md, private photos).
