# COUNTERVISION ("Visualiser"): developer and architecture guide

> **Naming:** the user-facing app name is **COUNTERVISION** (`CFBundleName` / `CFBundleDisplayName`, the `.app` file name, window titles, menus, UI strings). Everything internal stays `Visualiser`: SwiftPM product / executable / module, `dev.visualiser.app`, the show-file folder, the `Logger` subsystem, `Visualiser.entitlements`, the private tap aggregate name. Don't rename those without a migration (show file, TCC grant, log commands).

Status: written 2026-11-30 against `aee4953`; updated 2026-12-04 at `858b481` (review fixes S2, S4, A2, A5, U5–U7, E2, P4, P5 merged into `main`) plus the uncommitted interface update of the same day (COUNTERVISION name, app icon, sidebar layout, colour themes, §10.1). Paths, type and test names were checked against the code on that date.

**Section numbers.** The `FEATURES.md` § references (§4.2, §5.5, §7.1, §8.2, Appendix B) follow the "Product Requirements & Roadmap" version of `FEATURES.md` (committed in `858b481`). Feature IDs (A7, L16, C8, K1…) are stable.

**Operator side.** What the app does from the performer's point of view is in [`USER_GUIDE.md`](USER_GUIDE.md).

**Who this is for.** A developer, or a Claude agent, picking up the code.

**Sources.** Every statement here comes from the code or from these documents: `CLAUDE.md`, `FEATURES.md`, `KICK_DETECTION.md`, `docs/M1-PLAN.md`, `Spikes/RESULTS.md` and `review.md`.
- Where a document and the code disagree, this guide follows the code and lists the difference in §14.
- Numbers (timeouts, thresholds) are the code defaults at the commit above. Re-check them before relying on them.

**How to use it.**
- Product priorities and user decisions live in `CLAUDE.md` and `FEATURES.md`. This file explains how the code is built.
- `FEATURES.md` is the agreed feature list. IDs such as A7, L16, V14 and C8 refer to it.

---

## 1. Overview and goals

The app is a real-time music visualiser for live DJ sets on macOS (Apple Silicon). The current focus is the **rekordbox 7.2 + Pioneer DDJ-FLX4** rig. The Ableton Live 12 work is parked (`CLAUDE.md` §1b; `FEATURES.md` M2).

It works in four steps:
1. It captures rekordbox's master output through a Core Audio process tap.
2. It analyses that audio into features and a beat clock.
3. Optionally, it follows the rekordbox beat grid through `rkbx_link`.
4. It renders Metal scenes and post-FX, through a flash limiter, to one HDMI output. An operator window on the MacBook screen shows a preview.

Product goals in priority order (`CLAUDE.md` §1). Every design choice below traces back to one of them.

| # | Goal | What it means in code |
|---|---|---|
| 1 | **Never fail on stage** | No traps in runtime paths. Every input can vanish (timeouts → fallbacks). Scene and preset errors keep the last good version. A display-link watchdog. An auto-saved show file |
| 2 | **Tight sync** | The clock is evaluated at each frame's *presentation* host time. Audio features are latency-compensated. Every source change slews the phase; it never jumps |
| 3 | **Smooth frames** | No allocation, locks or shader compiles per frame. Degrade (resolution → scene quality → post-FX) instead of dropping frames |
| 4 | **Playable** | Every control goes through lock-free engine controls or the clock's command queue, with no restart |

Audience safety is a hard constraint on top of these goals: the WCAG-based flash limiter (§7).

Reference machine: MacBook Pro, base M4 (10-core GPU), 24 GB, macOS 27. Rendering is 1080p internal, upscaled nearest-neighbour to the panel's native pixels (`CLAUDE.md` §1b, `FEATURES.md` D-2026-11-17b).

---

## 2. Module map

### 2.1 SwiftPM targets (`Package.swift`)

`swift-tools-version: 6.0`, `platforms: [.macOS(.v15)]`, C++17. Every non-spike target uses Swift 6 language mode (strict concurrency). The spikes use `.swiftLanguageMode(.v5)`.

| Target | Kind | Path | Depends on | Owner (§9 of CLAUDE.md) | Contents |
|---|---|---|---|---|---|
| `CLink` | C/C++ library | `ThirdParty/link/extensions/abl_link` | — | `live-sync` | Ableton Link 4.1.1 C API (`abl_link`), vendored. GPLv2+ or a commercial licence |
| `VisCore` | library | `Sources/VisCore` | — | lead | Shared contracts (`AudioFeatures`, `KickCheckReport`, `ClockState`, `ClockSource`, `ClockWarning`), `HostTime`, lock-free `SPSCFloatRing` / `TripleBuffer` / `SPSCQueue` |
| `VisAudio` | library | `Sources/VisAudio` | VisCore | `audio-dsp` | Capture (process tap / input), `AudioEngine`, `AudioAnalyzer`, `BeatTracker`, `KickTransientDetector`, DSP |
| `VisSync` | library | `Sources/VisSync` | VisCore, CLink | `live-sync` | `ClockArbiter`, `ClockSettings` / `RigProfile`, `LinkSession`, rkbx_link receiver, `TapTempo`, `ClockRecorder` |
| `VisEngine` | library + resources (`Shaders/`, `Images/` copied) | `Sources/VisEngine` | VisCore | `metal-render` + `visual-fx` | `RenderEngine`, `DisplayRenderer`, `QualityGovernor`, flash limiter, scenes / effects, media engine, `ShaderLibrary` |
| `Visualiser` | executable | `App` (excludes `Info.plist`, `Visualiser.entitlements`, `AppIcon.icns`) | VisCore, VisAudio, VisSync, VisEngine | `show-control` | AppKit / SwiftUI app: `AppModel`, runtime adapters, pure logic, UI |
| `SpikeKit`, `spike-tap`, `spike-link`, `spike-render`, `spike-midi`, `spike-video` | M0 spikes (throwaway) | `Spikes/…` | SpikeKit (+ CLink for link) | — | Risk spikes, results in `Spikes/RESULTS.md`. `spike-tap` and `spike-link` embed an Info.plist through linker flags |
| `VisCoreTests`, `VisAudioTests`, `VisSyncTests`, `ClockE2ETests`, `VisEngineTests`, `AppLogicTests` | test targets | `Tests/…` | see the manifest | — | Swift Testing suites (§11.3) |

Dependency graph (who may import whom):

```
            VisCore  (no dependencies)
          /    |     \
   VisAudio  VisSync  VisEngine
              |
            CLink
   \          |         /
        Visualiser (App)
```

- `VisAudio`, `VisSync` and `VisEngine` do **not** import each other. They only meet through the `VisCore` contracts.
- The app wires them together.
- Inside the app, `App/Runtime/AudioAdapter.swift` is the only file that touches VisAudio types for the UI, converting them into app-owned snapshots. `App/Runtime/RigKind+Profile.swift` maps app types onto VisSync types.
- Exception: `App/Logic/ShowFile.swift` imports `VisAudio` for `KickHitSource`.

### 2.2 Repository layout (actual)

```
App/                    Visualiser executable target
  main.swift            AppDelegate, menus, Show Mode window rules
  AppModel.swift        main-actor wiring + operator intents + 30 Hz tick
  Logic/                pure, unit-tested logic (AutoPilot, Checklist, StatusLogic, ShowFile/ShowStore,
                        MIDIMapping, HotKeys, ShowControlPolicy, RendererHandover, OutputPixels, Presets, …)
  Runtime/              side-effecting adapters (EngineHost, AudioAdapter, OutputController, IdleClockDriver,
                        MIDIInput, GlobalHotKeys, SystemProbe, RigKind+Profile)
  UI/                   SwiftUI views (§10.1): ModernLayout (window arrangement), OperatorView (panels + status
                        sections), ChecklistSetupViews, SlidesViews, Components (theme, Stage colours, shared controls)
  Info.plist, Visualiser.entitlements, AppIcon.icns (generated by Scripts/make-icon.swift)
Sources/
  VisCore/              Contracts.swift, HostTime.swift, LockFree.swift
  VisAudio/             AudioEngine, AudioCapture, CaptureIO, ChannelRouter, CoreAudioHAL, AudioAnalyzer,
                        OnsetDetector, BeatTracker, KickTransientDetector, KickShapeThresholds, DSP, AtomicSnapshot
  VisSync/              ClockArbiter, ClockSettings, ClockCommand, TapTempo, LinkSession, RkbxOSC, RkbxReceiver,
                        ClockRecorder
  VisEngine/            RenderEngine, DisplayRenderer, QualityGovernor, LayerTimeline, Scene, Controls,
                        FrameStats, PreviewOutput, ShaderLibrary, ShaderTypes, BuiltinContent
    Scenes/             scenes + post effects (visual-fx) + FXSupport / FXContent
    Media/              MediaEngine, MediaDeck, StreamSlot, SlideScene, SlideOrder
    Shaders/            *.metal (compiled at runtime)
    Images/idle-logo.png
Tests/                  six test targets (§11.3)
Scripts/                test.sh, make-app.sh, make-icon.swift (app icon), clock-survey.sh, kick-plot.py, run-tap.sh (M0 spike),
                        photo-tools/ (extract-faces.swift, clean-edges.py, enhance-faces.swift: on-device face cut-outs)
Spikes/                 M0 spikes + README.md + RESULTS.md
ThirdParty/link         Ableton Link 4.1.1 (vendored, do not edit)
docs/                   USER_GUIDE.md (operator manual), ARCHITECTURE.md (this file), M1-PLAN.md (historical M1 plan)
logo/                   COUNTERMATT logo source
```

Private photo folders (`face_photo*/`, `face_to_do/`, `face_to_filter/`, `invert kick photo/`) are git-ignored user content. Never open, commit or bundle them (`CLAUDE.md` §1b).

---

## 3. Threads and data flow

### 3.1 Thread map

```
 HAL IO thread (CoreAudio)                              rkbx receiver thread "vis.rkbx-osc"
   visAudioIOProc → IOContext.process   RT-SAFE           recv(127.0.0.1:4460, 200 ms timeout)
   downmix master L/R → mono                              decode OSC → RkbxTimeline filter
        │ SPSCFloatRing.write  (1 producer: the active IOContext)      │ TripleBuffer<RkbxSnapshot>.publish
        │ CaptureTimeline.publishAnchor (seqlock)                      │   (1 writer at a time: threadAlive)
        ▼                                                              ▼
 "VisAudio.analysis" thread (QoS userInteractive)          ┌──────────────────────────────────────────┐
   drainOnce every ≤ 2 ms → AudioAnalyzer.process          │ render thread "vis.render"               │
   (bands, AGC, onsets, BeatTracker, KickTransient)        │  CAMetalDisplayLink callback → frame()   │
        │ ReaderSlots.publish → TripleBuffer<AudioFeatures>│  RenderEngine.encodeFrame:               │
        │   per registered reader (up to 8)                │   audio() = RenderAudioTap.latest() ◀────┤
        ├──────────── render reader ──────────────────────▶│   clock() = ClockArbiter.state(at:audio:)│
        │                                                  │     pops SPSCQueue<ClockCommand>         │
        └──────────── UI reader (main) ──┐                 │     reads rkbx TripleBuffer, Link capture│
                                         │                 │     publishes TripleBuffer<ClockDiagn.>  │
 capture control queue (utility)         │                 │   publishes TripleBuffer<ClockSample>    │
   tap / aggregate create/destroy,       │                 │   reads MasterControls atomics,          │
   listeners, 1 s health poll            │                 │   Mailbox(scene/post/inputs) takes       │
   CaptureInfo → AtomicSnapshot          │                 │   RetireQueue (old objects out)          │
 start threads: AudioDeviceStart         │                 │   FrameStats → TripleBuffer (≈4 Hz)      │
   (timeout + CAS, may park)             │                 └──────────────────────────────────────────┘
                                         ▼                         ▲            ▲
 main actor (SwiftUI, AppModel)  30 Hz DispatchSourceTimer tick ───┘            │
   meters/clock: clockOut.latest(), diagnostics.latest(), uiReader.latest()     │
   every 8th tick: status, checklist, auto-save                                 │
   ClockArbiter.post/postTap/postNudge → SPSCQueue (single producer = main) ────┘
   EngineHost.apply → MasterControls / PreparedScene atomics, schedule → Mailbox
 CoreMIDI thread → decode → DispatchQueue.main (once per packet list)
 Carbon hot keys → main
 idle clock "vis.idle-clock" (20 Hz) — only while NO renderer runs; calls the same clock closure
 watchdog queue "vis.render.watchdog" — atomics only; recreates the link / respawns the render thread
 GPU completion / presented handlers → FrameSlots, CompletedFrameCounter, PreviewOutput.finish, inFlight.signal
 prepare queues (engine-owned + "vis.app.prepare") — scene / post-chain compile (ShaderLibrary)
 media: "vis.media.load" queue (decks), one "vis.media.decode" thread per StreamSlot, "vis.media.janitor"
 engine janitor (0.5 s) — RetireQueue.drain (frees retired objects off the render thread)
 ShowStore queue "vis.app.show-store" — debounced atomic JSON writes
 Link SDK threads (vendored, not described here)
```

### 3.2 Hand-off primitives

| Primitive | File | Semantics | Instances (producer → consumer) |
|---|---|---|---|
| `SPSCFloatRing` | `Sources/VisCore/LockFree.swift` | Power-of-two ring of `Float`, acquire/release head/tail, wrapping arithmetic only (no trap sites). Drops samples when full | Audio: the active `IOContext` (HAL IO) → analysis thread. Capacity `ringSeconds·48000·2` rounded up (default 2 s) |
| `SPSCQueue<T: BitwiseCopyable>` | `LockFree.swift` | Bounded POD queue. `push` returns false when full | `ClockArbiter.commands` (capacity 256): main actor (`@MainActor post…`) → render thread (or the idle clock thread, never both, §3.4) |
| `TripleBuffer<T: BitwiseCopyable>` | `LockFree.swift` | One writer publishes the newest value, one reader always gets the newest complete value. Neither side blocks | `AudioFeatures` per reader slot (analysis → render / UI). `ClockDiagnostics` (render → main). `ClockSample` `clockOut` (render → main, `App/Runtime/EngineHost.swift`). `RkbxSnapshot` (receiver → render). `FrameStatsSnapshot` (render → UI) |
| `ReaderSlots` / `AudioFeaturesReader` | `Sources/VisAudio/AudioEngine.swift` | Up to 8 triple buffers. Slot 0 is permanent (`latestFeatures()`). Each `makeFeaturesReader()` claims a slot with a CAS on a bitmask; `deinit` frees it | The app uses **two** readers: `RenderAudioTap` (render thread) and `uiReader` (main). It never uses slot 0, so slot 0 can't be read from two threads |
| `AtomicSnapshot<T>` | `Sources/VisAudio/AtomicSnapshot.swift` | Two-slot seqlock over atomic 64-bit words. One writer, any number of readers, lock-free | `CaptureInfo` (capture control queue → any thread) |
| `CaptureTimeline` seqlock | `Sources/VisAudio/CaptureIO.swift` | Anchor (frames, host) under a sequence counter. Also session `generation`, `sessionStartFrames`, `sessionContinuous`, `latencyTicks`, `sampleRate` atomics | HAL IO → analysis thread. The control queue starts sessions only while no context is active |
| `Mailbox<T: AnyObject>` | `Sources/VisEngine/Controls.swift` | Single-slot atomic pointer swap. `post` returns the replaced object, so it is released on the posting thread | `RenderEngine.layerInbox[i]` (scene switch requests), `postInbox`, `inputsInbox` (any thread → render) |
| `RetireQueue<T>` | `Controls.swift` | Fixed set of mailboxes used as a graveyard. Render thread `retire`; a non-render thread `drain()`s (engine janitor every 0.5 s). Overflow is counted, and the render thread keeps a preallocated `pendingRetire` list | Old `PreparedScene`s, post chains, `FrameInputs` boxes, switch requests. The media engine has its own (capacity 64) |
| `AtomicFloatArray` / `AtomicU32Array`, `MasterControls` | `Controls.swift` | Per-element relaxed atomics. Any thread writes (last write wins); the render thread reads once per frame (`snapshot`). Cross-field tearing is accepted as harmless | Master brightness / flags / forced quality / flash threshold, layer opacity / blend / enable / input; `PreparedScene.values` (scene parameters) |
| `FrameSlots`, `CompletedFrameCounter` | `Sources/VisEngine/FrameStats.swift` | Per-frame values handed back from Metal callback threads, keyed by frame index. Atomic max for "completed frames" | GPU time and presented time → render thread. `FrameContext.completedFrames` (stream slice release) |
| `StreamRequest` (one packed atomic word) | `Sources/VisEngine/Media/StreamSlot.swift` | Render thread posts a request. The decode thread publishes frames (SPSC); ring slices are released only after every frame that sampled them has completed | `SlideScene` (render) ↔ `vis.media.decode` thread |
| `Mutex` (Synchronization) | various | Used **only off the frame path**: `ShaderLibrary` cache, `DisplayRenderer.threads` (thread start/exit/stop only, never per frame), `MediaEngine.owned`, `DecodeWorker` lists, MIDI filter (§13 S5) | — |

### 3.3 Real-time rules and how the code meets them

The rules are in `CLAUDE.md` §3. Files that follow them carry an `// RT-SAFE` header.

**Audio IO thread** (`CaptureIO.swift`, `ChannelRouter.swift`):
- `visAudioIOProc` is a C-convention function. Its context is an unretained pointer used through `_withUnsafeGuaranteedRef`, so there is no ARC traffic. The `IOContext` holds strong references that are retained on the control thread.
- The IO thread only does these things:
  - downmixes the selected channels into a preallocated scratch buffer (`ScratchBuffer`, 16 384 floats, owned by the context);
  - computes the block peak;
  - writes the ring;
  - publishes the anchor;
  - updates health atomics (`lastCallbackHost`, `lastNonZeroHost`, `lastSignalHost`).
- Samples are sanitised: NaN/Inf become 0, and values are clamped to ±4 (`ChannelRouter.sanitize`).
- A Dekker-style handshake (`inFlight` / `active`, sequentially consistent) lets the control thread prove a context is quiescent before it frees it. A context that is never observed quiescent is parked forever, never freed. Destroyed sessions are kept for at least `graveyardSeconds` (2 s).
- Open item A2 (§13): `ChannelRouter.withBuffers` uses a KeyPath `offset(of:)`.

**Analysis thread** (`AudioEngine.swift`, `AudioAnalyzer.swift`, `BeatTracker.swift`, `KickTransientDetector.swift`, `DSP.swift`, `OnsetDetector.swift`):
- All storage is allocated in `init`; `process` does not allocate.
- The analyzer is rebuilt (an allocation) only when the session's sample rate changes.

**Render thread** (`RenderEngine.swift`, `DisplayRenderer.swift`, `LayerTimeline.swift`, `QualityGovernor.swift`, `FrameStats.swift`, `ClockArbiter.swift`):
- Textures and buffers are allocated once at `init`, at the maximum internal size. Dynamic resolution renders into a sub-rect.
- PSOs are built at `init` (engine) or `prepare` (scenes); `ShaderLibrary` is never called from the render thread.
- Retired objects leave through `RetireQueue`. Inbound objects arrive through `Mailbox`.
- No locks are shared with main. `DisplayRenderer.threads` is a `Mutex` used only at thread start/exit and in stop/control calls.
- `ClockArbiter.state` drains the command queue and does no allocation or locking.
- `encodeFrame` rejects any non-owner thread and any overlapping call (`ownerThread` / `insideThread` atomics, M9). A rejected frame is cleared to black and never presented (§6.2).

**Cross-thread state:**
- Every type above documents its single producer and single consumer.
- `ClockArbiter` is owned by exactly one consumer thread at a time (§3.4).

**Time:**
- Scheduling uses host time (`mach_absolute_time`, `VisCore/HostTime.swift`). The frame path never calls `Date()`.
- Musical time is in beats (`ClockState.beat`, Double).

**No trap constructs in runtime code.** No `fatalError`, `try!`, `precondition`, `as!` or force-unwrap (review.md §1, exhaustive grep at `b69065f`).
- Conversions are clamped (e.g. `FXSupport` "Float → Int that never traps").
- `ShaderLibrary` deliberately avoids `Bundle.module`, whose accessor calls `fatalError` when the bundle is missing.

### 3.4 Single consumer of the clock: render thread vs idle clock

The `ClockArbiter`, its command queue and the clock/diagnostics triple buffers have **one consumer at a time**.
- While an output is placed, that consumer is the render thread.
- While no output is placed (HDMI unplugged at soundcheck), it is the idle clock thread (`App/Runtime/IdleClockDriver.swift`, 20 Hz, `startDelay` 0.1 s). The idle thread calls the same clock closure so the checklist, tap/nudge and status keep working.

Exclusivity is enforced by a handshake, not by timing (review S3/E3, fixed in `aee4953`; logic in `App/Logic/RendererHandover.swift`, used by `OutputController`):
- **Idle clock start.** It starts only after `DisplayRenderer.stop(timeout:completion:)` reports `clean == true`.
  - On `clean == false`, the idle clock stays off and the stop is re-checked every 1 s, up to 10 attempts.
  - After that it gives up for good with a FAIL line: "clock frozen while no output is placed".
- **Renderer start.** It starts only once `IdleClockDriver.stop()` / `pollStopped()` confirms the idle thread has left its loop (`exited` flag).
  - Fast polls run every 0.1 s.
  - After 20 attempts the app posts a FAIL line and keeps polling every 1 s.
- **Restart.** `IdleClockDriver.start` refuses while an earlier idle thread has not exited.
- **Stale requests.** Every start/stop request bumps an epoch, so completions from older requests are ignored.

---

## 4. Audio

### 4.1 Capture (`Sources/VisAudio/AudioCapture.swift`, `CaptureIO.swift`, `ChannelRouter.swift`, `CoreAudioHAL.swift`)

**Primary path: a per-device, non-mixdown process tap** (`createTapSession`):
- `CATapDescription(__processes: <rekordbox PIDs>, andDeviceUID: <FLX4 UID>, withStream: tapStreamIndex)` (stream 0) with `isMixdown = false`, `isPrivate = true`, `muteBehavior = .unmuted`.
- It feeds a private aggregate device ("Visualiser Master Tap"): main sub-device = the tap's output device, tap auto-start, drift compensation on.
- Streams must be Float32.
- The aggregate exposes the sub-device's own inputs first, so the **tap channels are the last N channels** (`ChannelSelection.tapMaster`).
- FLX4 channel map: tap ch 0/1 = MASTER (used), 2/3 = headphone cue (never used). This is `CaptureConfiguration.masterLeft/Right` = 0/1.
- Process targets are matched by bundle-ID prefix (`targetBundlePrefix` `com.pioneerdj.rekordboxdj`, or `targetBundlePrefixes` for the Listening rig). The tap device is matched by name/UID substring (`tapDeviceMatch` "DDJ-FLX4"); an empty match means the system default output, followed when it changes.
- The aggregate requests `preferredBufferFrames` = 256 (see A3 in §13).

**Fallback input** (`fallbackToInputDevice`, off by default):
- Uses only a device the user explicitly selected that passes `CaptureMatching.isEligibleFallback`. Built-in, Continuity/iPhone and Bluetooth mics are excluded, as are the controller's own inputs and any implicit default.
- `CapturePolicy.producer` is pure and unit-tested. The tap wins whenever it has signal. The fallback is used while it has signal and the tap has been silent for ≥ `silenceTimeout` (4 s).

**Starting and permissions (CLAUDE.md §3a).** `AudioDeviceStart` can block indefinitely while macOS waits for a permission decision.
- `startWithTimeout` runs it on a detached thread and waits `startTimeout` (3 s).
- One CAS on a `StartAttempt` state decides whether the attempt completed or was abandoned. An abandoned start that later returns `noErr` is adopted if it still matches what is wanted (the permission was probably just granted); otherwise it is retired.
- A start blocked for 3 × timeout is *parked*, and a fresh attempt is allowed, up to `maxParkedStarts` (2) per kind.
- Status values the UI maps:
  - `.startBlocked`
  - `.silentNoPermission`: callbacks arrive but there is no non-zero sample for ≥ `silenceTimeout`. A tap without permission delivers zeros, and macOS shows no prompt (M0).
  - `.targetNotRunning`, `.deviceMissing`, `.notConfigured`, `.failed(OSStatus)`.

**Session changes are make-before-break:**
1. The new session starts inactive.
2. The old producer is deactivated and observed quiescent (bounded wait `quiesceTimeout` 0.2 s).
3. `CaptureTimeline.beginSession(sampleRate:latencyTicks:continuous:)` bumps `generation`.
4. The new context is activated.
5. The old one is destroyed.

**Recovery.**
- HAL listeners watch the process list, device list, default input, and each session device's `IsAlive` / `NominalSampleRate`. These plus a 1 s poll call `reevaluate()`.
- Tap retries back off from 2 s up to 32 s.
- `CaptureInfo.controlHeartbeatHost` lets the UI detect a wedged control queue.
- `graveyardCount` is reported, with a warning above 32.

**Latency.** `LatencyReport`:
- Device input: input latency + safety offset + stream latency are subtracted from feature timestamps.
- Tap: the timestamps already mark when rekordbox rendered the audio. `outputLatencyFrames` (FLX4 output latency + buffer) is reported as an **unverified** assumption (comment: "to be calibrated in M1.3").

### 4.2 AudioEngine: sessions and the analysis loop (`Sources/VisAudio/AudioEngine.swift`)

`AudioEngine` is the façade. It owns the `AudioSource` (live `AudioCapture`, or nil plus a manual feeder in tests), the ring, the `CaptureTimeline`, the reader slots and the analysis thread.

**`start()`** spawns "VisAudio.analysis" with a new `loopEpoch`.
- A previous loop must clear `loopAlive` first, so the ring never has two consumers (diagnostics `activeLoops` / `maxActiveLoops`).
- The loop calls `drainOnce()`. When it reads nothing, it publishes a stale snapshot if needed and sleeps 2 ms.

**`drainOnce()`:**
- On a new `generation` it calls `beginNewSession`:
  - A **continuous** handover (same rate, no gap) analyses the old session's unread tail instead of dropping it (review A1).
  - A rate change rebuilds the analyzer (counters carried over).
  - A non-continuous session at the same rate calls `resetForDiscontinuity()`.
- It reads only samples covered by the current session's anchor, then stamps the first sample:
  `host = anchor.host + (first − anchor.frames)/rate·ticks − latencyTicks`.
- **Stall recovery:** a backlog over `maxBacklogSeconds` (0.1 s, capped at 0.9 × the ring length) is skipped to the newest ~20 ms. `analyzer.skip(samples:)` keeps the axes aligned.
- **Stale feed:** no data for `staleAfterSeconds` (0.25 s) publishes one silent snapshot. `audioCoasting` is true only if a tempo exists (contract in `Contracts.swift`).

**Axis invariant (review A1, fixed in `9f2eddf`).** `samplesIn == beatTracker.frameIndex · hop + hopFill` must hold through skips, discontinuities and handovers.
- `AudioAnalyzer.skip` advances the tracker by whole hops and keeps the remainder in `hopFill`.
- `resetShortState` zeroes `hopBuf` but keeps `hopFill`.
- Guarded by `Tests/VisAudioTests/AxisInvariantTests.swift` (the `debugAxis` hook).

### 4.3 AudioAnalyzer (`Sources/VisAudio/AudioAnalyzer.swift`)

Deterministic and offline-capable: the only inputs are mono blocks and the host time of the first sample.

**Hop size** (`AnalyzerConfiguration.defaultHopSize`): 256 samples at ≤ 48 kHz, 512 at 88.2/96 kHz, 1024 above. That is ≈ 5.3–5.8 ms at every rate.

Per-hop signal flow (from the file header):

```
raw hop ─┬─ level meter (pre-AGC dBFS) ─ AGC gain (slow, slow-release limiter)
         ├─ LP 180 Hz (4th order)  ─ kick gate ─┐
         ├─ BP 1.5–6 kHz           ─ snare gate ┼─ coincidence rules ─ kick / snare / hat
         ├─ HP 7 kHz               ─ hat gate  ─┘
         ├─ short FFT 512 (Hann): mid-band flux (distorted kicks), broadband flux (tempo ODF)
         └─ long FFT 2048 (Hann): bands sub…air, acid (resonant peak + sweep)
                        BeatTracker ◀ onset impulses + flux ◀ kick checks (pitch drop, ≈ 95 ms later)
         └─ KickTransientDetector (raw pre-AGC hop) → kickHitCount when selected
```

- **Bands** `sub/low/mid/high/air` are 0–1 after AGC (attack 10 ms, release 150 ms).
- **AGC:** target RMS 0.25 (≈ −12 dBFS), max gain 50 dB (the FLX4 tap sits at −30…−19 dBFS), frozen while silent. Silence = below −65 dBFS for 250 ms.
- **Onsets** (`OnsetDetector.swift`, `BandOnsetDetector`). A trigger needs:
  - rise ≥ riseDB over the minimum of the previous 3 hops;
  - "above recent" (louder than hops k−7…k−2);
  - a level within a window of a decaying peak-hold reference.
  The onset is refined to ~1 ms from the band envelope.
- **Clock kick checks** (`KickCheckReport`, 50–95 ms after each kick-band onset):
  - not a gated note (dip-and-return rule);
  - pitch drop (`pitchDropDB`);
  - click ratio.
- **Kick-shape thresholds** are in one place, `Sources/VisAudio/KickShapeThresholds.swift`:
  - `shapedDropDB = 2.5`: a "kick-shaped" hit may steer the grid.
  - `strongDropDB = 4.0`: only strongly shaped hits count for the shaped *share*.
  - These were lowered from 4.0 / 6.5 at the user's request (2026-11-22). That re-opened risk K1 (off-beat lock, §13).
  - The operator window shows rolling stats (`kickDropMedianDB`, `kickDropP10DB`, `kickDropShapedShare`) for re-tuning.
- **Side-chained sub path** ("Lobotomie"): a 60–180 Hz second detector, active only while the full band found ≤ 1 kick in 2 s under a loud sub (`FEATURES.md` Appendix B).
- **Visual kick hits** (`kickHitCount`, `lastKickHitHostTime`, `kickPulse`; visuals only, never the clock):
  - Source chosen by `KickHitSource`: `.classic` (default) / `.transient` / `.both`. Set in Setup › Kick detection and saved in the show file (`AudioSettings.kickHits`).
  - `.classic` = strict kicks plus loose roll hits while the strict detector is quiet.
  - `.both` adds transient hits more than 70 ms after the last counted hit.
- **Acid** (`acid`, `acidSweepRate`) comes from the long-FFT resonant-peak tracker.

### 4.4 BeatTracker (`Sources/VisAudio/BeatTracker.swift`)

It has two layers (file header):
1. **Tempo estimator.**
   - ODF autocorrelation with a fractional-lag comb score over a 0.1 BPM grid in `[minBPM, maxBPM]` = 60–260.
   - Runs every `updateInterval` 0.25 s over `historySeconds` 6 s, after `warmupSeconds` 2 s.
   - A half/double prior picks between octaves: candidates inside `preferredRange` get weight 1, outside get `outOfRangeWeight` 0.8. An explicit double-tempo check follows.
2. **Beat-grid PLL.**
   - Corrected by confirmed kicks within ±`gateFraction` (0.15) of a beat.
   - α (`phaseGain`) 0.5, β (`periodGain`) 0.05.
   - Ramp mode fits the kick period by least squares over `rampFitKicks` (5).
   - Three consecutive off-grid kicks with the same offset trigger a phase jump.
   - Low presence while kicks keep arriving means the grid is lost and re-acquired.
   - No onsets means it **coasts** (tempo and phase unchanged, confidence decays).

**Tempo prior** (user decision 2026-11-28):
- `BeatTrackerConfiguration.preferredRange = 120...220` (default).
- `.hardcore` keeps the old 150–260 prior.
- The Listening rig sets `cfg.beat.preferredRange = 90...180` in `App/Runtime/AudioAdapter.makeEngine`. It is not a named preset.

**Published fields** (contract in `VisCore/Contracts.swift`):
- `audioBPM`, `audioBeatHostTime`, `audioTempoConfidence`, `audioBeatLocked`, `audioCoasting`;
- `audioGridEpoch` (bumps on every seed / re-seed / phase jump);
- `audioGridKickConfirmed`, `audioGridKickShapedSinceSeed`.
The last two encode "this grid is backed by real kicks", with the ½ / ⅓ shaped-share rules described in `Contracts.swift`.

### 4.5 KickTransientDetector (`Sources/VisAudio/KickTransientDetector.swift`, `KICK_DETECTION.md`)

A separate detector for visual triggers only. The clock keeps the classic detector.

Per hop, on the raw (pre-AGC) mono signal:
- a Butterworth band-pass 45–180 Hz energy, 3-hop power smoothing;
- a derivative against the minimum of 4 hops, with a level-aware floor;
- a 5-band IIR filterbank flux over 35–200 Hz (upper / lower halves);
- an optional click band;
- a weighted onset function: defaults wD = 1, wH = 0.5;
- an adaptive threshold: median + k·MAD over 1.5 s with a floor;
- a level gate with a ≤ 2-hop wait;
- 70 ms refractory plus re-arm hysteresis.

Outputs: `KickEvent`, a per-hop `trace`, and `pulse` (τ 90 ms). No allocation after `init`. Measured ≈ 45 µs per hop in debug.

Tune it on real files (`KickRealProxyTests`), not only on synthetic tracks (`CLAUDE.md` §1b).

---

## 5. Clock (`Sources/VisSync`)

### 5.1 ClockArbiter

`ClockArbiter` (`ClockArbiter.swift`, `// RT-SAFE`) is created **once for the app's lifetime** (`EngineBuild.build`).
- It is called once per frame with the frame's **presentation** host time: `state(at:audio:)`.
- `state(at:audio:)` drains `commands`, captures Link (only if `linkDrivesClock`), reads the rkbx snapshot (only if `rkbxEnabled`), records to the optional `ClockRecorder`, and calls the pure, deterministic core `step(at:link:audio:rkbx:)`.
- Rig changes never replace the arbiter. They send `ClockCommand.setSettings(profile.clockSettings)` and enable/disable the `LinkSession` (`EngineHost.setRig`).
- `ClockCommand` values: `tap(hostTime:)`, `resetTap`, `nudge(ms:)`, `resetNudge`, `setQuantum`, `setSettings`, `resetGuard` (a no-op kept for compatibility), and `handover(ClockState, hostTime:)`.
- Settings that arrive over the queue are passed through `ClockSettings.sanitized(fallback:)`, so NaN or out-of-range values are never trusted.

**Sources in priority order** (`ClockArbiter` doc comment, `ClockSource`):

| Profile | Chain |
|---|---|
| rekordbox | `rkbx` (optional `RkbxSource`) → `audio` (master-channel beat tracker) → `tap` → `freeRun` (coasting) |
| listening | `audio` → `tap` → `freeRun` (no rkbx, no Link) |
| ableton (parked) | `link` → `audio` → `tap` → `freeRun` |

**Phase-continuous output:**
- The visual `beat` is never set from a source. Each frame it advances at the source tempo plus a phase correction clamped to ±`maxRateDeviation` (8 %).
- So it is monotonic, and every source change, Link join, nudge or tap is slewed.
- Inside the linear region the loop is exponential with `slewTimeConstantBeats` 0.5.
- Convergence takes about |error| / 0.08 beats (a 0.5-beat error takes ≈ 6.25 beats).
- Audio and tap phase are aligned modulo 1 beat. Link and rkbx (`rkbxAlignBars`) align modulo the bar: whole beats are applied as forward-only skips at a beat boundary (`ClockDiagnostics.skippedBeats`), and the audio chain never skips.
- After a render gap longer than `relockAfterGapSeconds` (1 s) it re-locks directly, still forward only.
- A non-finite guard restores the clock and counts `nonFiniteRecoveries`.
- `RenderEngine.sanitize` additionally replaces a non-finite or backwards beat (counted as `clockErrors`).

**Audio entry and health** (`ClockSettings` "Source health", with the rationale next to each field):
- Fresh features: `audioStaleSeconds` 0.5.
- Confidence hysteresis: enter 0.5 (peak-held over `audioConfidenceWindowSeconds`), exit 0.3.
- The grid must have stood `audioEnterGridBeats` (2) without a re-seed (an epoch change or a > 3 % BPM jump).
- Kick confirmation (`audioRequireKickConfirmed`) must be held `audioEnterConfirmBeats` (1), then `audioHoldSeconds` (0.5 s).
- An unconfirmed-grid safety valve opens after `audioEnterUnconfirmedBeats` (8), but only with `audioGridKickShapedSinceSeed`.
- A re-seed with no kick backing drops audio at once (`audioReseedDrops`).
- `AudioEntryBlock` tells the UI why audio isn't driving (`stale`, `coasting`, `notLocked`, `step`, `octave`, `grid`, `kick`).

**Tempo-only mode** (`audioTempoOnly`, user decision 2026-11-20):
- When the tracker is locked on a grid the kick gate won't accept, the internal clock adopts the tracker's filtered tempo (slew ≤ 8 %/s) but keeps its own phase.
- UI: "Following tempo (beat not confirmed) — tap to sync" (`ClockDiagnostics.audioTempoOnly`).

**Audio tempo filter:**
- Small changes: EMA with `audioTempoSmoothingSeconds` (0.5 s rekordbox, 1 s Ableton).
- Steps over 4 %: held `audioTempoStepHoldSeconds` (0.6 s) with ≥ 2 agreeing updates, then taken directly. A step that keeps moving is taken anyway after `audioStepGiveUpSeconds` 3 s.
- Octave flips (×2 / ×½ within 6 %): folded back unless they hold 4 s and ≥ 3 updates. A ×2 flip pending for 8 s (`audioOctaveGiveUpSeconds`) is accepted as "tracker double", and its anchors are followed modulo ½ beat.
- **Clock fold range** `audioPreferredMinBPM...MaxBPM` = 110–220 (rekordbox):
  - A tracker tempo below the range whose double lies inside it is read as half-time.
  - Staying below the range for `audioOutOfRangeHoldSeconds` (32 s) is needed before it is taken as is.
  - `rekordboxHardcore` uses 150–260. `listening` uses 90–180 (start 120). `ableton` uses min 0 (off).

**Coasting:**
- When no source is usable, the internal clock continues at the last tempo (`ClockState.coasting`, `coastingSeconds`).
- If the tempo was steady, it uses a 4 s average (`coastTempoAveragingSeconds`).
- When the beat returns, the audio grid is slewed in.
- Taps count only if made after the last frame a real source drove the clock.

**Manual control:**
- `TapTempo`: the tempo is the average interval over the current run. A run resets after a 2 s gap; a tap more than 40 % off restarts the run. Each tap re-anchors the phase. BPM is clamped to 40–300.
- Nudge: accumulates, clamped to ±`maxNudgeMs` (500 ms), slewed like any phase change.

### 5.2 rkbx_link (`RkbxOSC.swift`, `RkbxReceiver.swift`; FEATURES.md L16)

**Receiver.**
- UDP on **127.0.0.1:4460 only**. A loopback bind needs no Local Network permission.
- Thread "vis.rkbx-osc": `recv` with a 200 ms timeout, an allocation-free OSC decoder (bounds-checked and fuzz-tested per review.md), a receiver-side `RkbxTimeline` filter, then `TripleBuffer<RkbxSnapshot>`.
- A failed bind reports `.bindFailed` and retries every 1 s.
- Started only when the profile uses rkbx (`RigProfile.usesRkbx`).

**What rkbx_link sends.**
- `/master/beat/subdiv/<P>`: the bar phase when P = 4, ~60 Hz while playing, nothing while paused.
- `/master/bpm/current` and `/master/bpm/original`: sent only when they change.
- `/master/track/title` on master/track changes.
- There is no play-state message, so "playing" means "beat packets keep arriving".

**`RkbxTimeline`:**
- Least-squares slope over ~1 s.
- Discontinuities over 0.15 beat restart the fit. So do gaps over 0.5 s and period changes.
- **Mismatch latch** (review S1, fixed in `8a0e278`):
  - `bpmMismatch` latches after 1.5 s of fitted time where the reported BPM and the slope disagree by more than 3 %.
  - A pause, hot cue, beat jump or fit restart does **not** clear it.
  - Only a master deck/track change, a receiver restart, or 0.5 s of agreeing fitted time clears it.
  - While latched, a fit restart uses the reported BPM, not the wrong slope.

**Trusted semantics** (`ClockSettings.rkbxTrusted = true`, user decision 2026-11-28):
- rkbx drives whenever it is healthy: fresh (`rkbxStaleSeconds` 0.25), sane data (BPM 40–300, period 1/2/4), no `bpmMismatch`, and not unstable (≥ 2 discontinuities within 2 s).
- Health holds:
  - it must be healthy for `rkbxHealthHoldSeconds` (0.3 s) before it can start driving;
  - after being dropped while driving it needs `rkbxReentryHoldSeconds` (1 s) to come back.
- Its BPM is used exactly as rekordbox shows it: when `rkbxTrusted` the fold is latched to ×1 and never changes (`ClockArbiter.latchRkbxFold`). Only the untrusted mode folds the grid once to the audio's octave.
- It is smoothed (EMA 0.5 s, slew ≤ 10 %/s).
- Disagreement with a kick-confirmed audio grid is only *reported* (`rkbxDisagreesWithAudio`, an info line).
  - Exception (review S2, user decision 2026-12-04): while no `/master/bpm/current` has been received since the receiver started (`reportedBPM` 0, so `bpmMismatch` can't run), `rkbxDisagreeBeats` disagreeing anchors in a row reject it like the verified mode (`.disagreePhase` / `.disagreeTempo`, sticky, `rkbxDrops`, offset rollback). A clean ×2 / ×½ grid on the kicks doesn't count. A reported BPM arriving later stops new rejections but doesn't lift an existing one.
- The rkbx-vs-audio offset is learned slowly (5 % per anchor, clamped to ±25 ms).
- When rkbx is unhealthy the audio clock takes over, phase-continuously.
- `rkbxTrusted = false` restores the verified mode: rkbx must agree for `rkbxAgreeBeats` anchors and is rejected after `rkbxDisagreeBeats`.
- `RkbxBlock` tells the UI why rkbx isn't driving.

### 5.3 Link (`LinkSession.swift`)

- `LinkSession` wraps `abl_link`. It follows the session and never commits tempo or beat changes.
- It is created in every profile but enabled only where `RigProfile.usesLink` (Ableton). So the rekordbox and Listening rigs never join the network and never trigger the Local Network prompt.
- `capture(atHostTime:quantum:)` is called on the render thread (`LinkSource` protocol: must not block or allocate).
- Link start/stop is recorded but never gated on: rekordbox never sends it (M0).

### 5.4 ClockRecorder and replay (`ClockRecorder.swift`, FEATURES.md L12)

- A dev-only recorder, never attached in Show Mode.
- It records every frame's inputs (`ClockEvent.frame`: host time, Link snapshot, `AudioFeatures`, rkbx snapshot) and every command, into a buffer preallocated and prefaulted in `init`. It drops events when full.
- `save(to:)` writes raw struct memory guarded by stride checks. Changing `AudioFeatures`, `LinkSnapshot`, `ClockCommand` or `ClockSettings` invalidates old files.
- Replay feeds `step` / `apply` (`Tests/VisSyncTests/LinkAndReplayTests.swift`, `RecordReplayTests`).

---

## 6. Render

### 6.1 RenderEngine frame pipeline (`Sources/VisEngine/RenderEngine.swift`)

**Inputs.**
- `FrameInputs { audio(), clock(presentationHostTime, audio) }`, fetched once per frame: audio first, then clock.
- The app's closures (`EngineBuild.frameInputs`) call `RenderAudioTap.latest()` and `arbiter.state`, then publish `ClockSample` to `clockOut`.
- `setInputs` swaps them through `inputsInbox`; the old box is retired.

**Configuration** (`EngineConfiguration`):
- `maxInternalSize` 1920×1080.
- `layerCount` 2 in the app: layer 0 = slides, layer 1 = generative scene. Glitch can read layer 0 as `inputLayer`.
- `outputPixelFormats` `[.bgra8Unorm, .rgba8Unorm]`.
- `flashCap` 3 (clamped 1…3), `strobeFlashCap` 12 (clamped 3…14), `flashAreaFraction` 0.25 (clamped 0.01…0.25).
- Preview 480×270 every 2 frames.
- Internal format `.rgba16Float`.

`encodeFrame` → `encodeOwnedFrame` steps, as numbered in the code:

```
encodeFrame(cb, output, presentationHostTime, refreshInterval, signalOnCompletion)
 ├─ ownership: owner thread (claim by CAS if 0) AND insideThread CAS — else SKIP:
 │    clear output to black, set externalBlackPending, return FrameInfo(skipped: true)
 └─ encodeOwnedFrame
    1. feedback: drain gpuSlots (GPU ms → stats + QualityGovernor.add) and presentSlots (present intervals)
    2. inputs + controls once per frame: take inputsInbox; MasterControls.snapshot; governor/forced level;
       resolveStep (scale changes may be HELD while flashing is busy, §7.5); audio(); clock() → sanitize;
       beat/bar events (a forward skip of n beats = ONE event; skipped beats removed from the musical beat)
    3. render rect = output aspect fitted in maxInternalSize × step.resolutionScale; FrameUniforms
       (timeBeat, beatInfo, bands, bands2, perc, viewport, uvScale, misc) — time wraps hourly, beat every 4096
    4. layers: per layer take the SwitchRequest mailbox → LayerTimeline.advance (quantised start, transition)
       → encodeLayer (single scene or blend from/to); optional inputLayer routing        [skipped when frozen]
    5. composite layers (fixed-function blend per BlendMode) → accum                     [skipped when frozen]
    6. post chain: take postInbox; for each enabled effect (skippableUnderLoad ones dropped when
       !step.postFX) ping-pong scratchA/scratchB                                          [skipped when frozen]
    7. flash limiter: ONE compute encoder — vis_flash_measure → vis_limiter → vis_flash_update (indirect,
       0 threadgroups unless dimmed). Encoder unavailable → this frame is BLACK, limiterSkipped = true
    8. final pass: nearest-texel upscale + brightness + blackout + limiter gain (linear light) + non-finite → 0
       into `output`; returns written=false if no PSO for the format (then limiterSkipped = true)
    8b. preview: same final pass into a PreviewOutput slot every previewInterval frames (skipped if no free slot)
    9. one completion handler: CompletedFrameCounter, GPU ms → gpuSlots (−1 error, −2 frozen), preview finish,
       signalOnCompletion; stats endFrame
```

**Invariants** (comments in `RenderEngine` / `FrameContext`):
- All engine frames are committed **on one command queue, in frame order**. `completedFrames` and stream slice release depend on this.
- `prepare*` / `load*` compile shaders and run on any thread except the render thread.
- On failure, `load` keeps the current scene active and reports the error (live-safety rule).

**Freeze.** The previous post-chain output (`frozenSource`) is presented again. The limiter still runs every frame.

**Scene switching** (`LayerTimeline.swift`, render-thread state machine):
- States: waiting for the quantised start → transitioning → idle.
- The old scene keeps rendering until the new one has taken over, so a swap never produces an empty frame.
- Caps: `maxWaitSeconds` 8 for a quantised start, `maxTransitionSeconds` 16.
- `SceneTransition` kinds: `cut` / `crossfade` / `wipe`. Quantize: `immediate` / `beat` / `bar` / `beats(n)`. Presets `cutOnBeat`, `immediateCut`.

### 6.2 DisplayRenderer (`Sources/VisEngine/DisplayRenderer.swift`)

It drives the engine into a `CAMetalLayer` with `CAMetalDisplayLink` on a dedicated thread "vis.render" (QoS userInteractive).
- Layer: `pixelFormat = .bgra8Unorm`, `framebufferOnly = true`.
- The renderer never sets `maximumDrawableCount` (it throws once a display link uses the layer, §3a).
- The display link uses `preferredFrameLatency = 2` and a fixed `preferredFrameRateRange` at the screen's maximum FPS.

**Attach gate** (`DisplayAttachGate`, M0 finding):
- `start(in:)` polls every 50 ms on the main actor.
- It attaches once the window is visible, on a screen and not occluded, and has stayed so for 0.2 s.
- After 5 s it attaches anyway; the watchdog covers a dead link.

**Watchdog** (`DisplayLinkWatchdog`, pure; runs on the "vis.render.watchdog" serial queue, never main):
- No presented frame for `stallTimeout` 0.5 s → recreate the display link on the render thread (backoff 1 s).
- A render run-loop ping unanswered for 0.25 s, or ≥ 10 consecutive in-flight timeouts → start a new render thread generation (backoff 2 s).

**Thread lifecycle:**
- Each launch or restart gets a `generation`. A render thread runs only while its generation is current.
- `registerRenderThread` registers the thread and claims the engine under the `threads` lock, so a stale thread can never steal ownership.
- `frame()` re-checks the generation after the in-flight wait and before and after re-claiming.

**Frame pacing:**
- `inFlight` is a `DispatchSemaphore(3)`. Each frame waits at most 2 refresh intervals, and on timeout counts `inFlightTimeouts` and skips.
- Every successful wait is matched by exactly one signal.

**Frame disposition** (review E1/F1, fixed in `aee4953`; `FrameDisposition`):
- A frame is presented only if `!info.skipped && info.outputWritten`.
- Otherwise the drawable is not presented, so the screen keeps the last *measured* frame. A written-but-not-presented frame is reported as dropped. The command buffer is always committed (its completion signals `inFlight`).
- Only presented frames count as progress (`committed`, `lastCommitBits`), so the watchdog and `stallAlarm` see a wedged renderer.
- The engine additionally counts a black frame in the limiter after any skipped or unwritten frame (stricter only).
- `renderWedged` (`RenderWedgeRule`): stalled more than 2 s while frames keep being rejected (within 0.5 s). Only a relaunch fixes this; the UI shows it.

**`stop(timeout:completion:)`:**
- `completion` runs exactly once on the main actor.
- **`clean == true` guarantee:** every render thread registered before the call (current and watchdog-orphaned) has left its loop, **and** every command buffer it committed has completed. This is proven by an empty fence command buffer committed on the same queue after the last thread's last frame.
- No render thread can register after the call: `running` and `generation` flip under the same lock as the snapshot.
- If that is not proven within `timeout` (default 2 s), it runs with `clean == false`.
- If no render thread is alive, it runs once the queue is idle.
- `stop()` without a completion is fire-and-forget.

### 6.3 QualityGovernor (`Sources/VisEngine/QualityGovernor.swift`)

A value type owned by the render thread, fed the measured GPU time of each completed frame. Ladder (index = level):

| Level | Resolution scale | Scene quality | Post-FX |
|---|---|---|---|
| 0 | 1.0 | 2 | on |
| 1 | 0.85 | 2 | on |
| 2 | 0.7 | 2 | on |
| 3 | 0.7 | 1 | on |
| 4 | 0.7 | 0 | on |
| 5 | 0.7 | 0 | off |
| 6 (emergency) | 0.5 | 0 | off |

**Stepping down:**
- after 6 consecutive frames over 80 % of the budget;
- immediately after 2 consecutive frames over the full budget;
- in every state, when ≥ 3 of the last 60 counted frames were over budget.

**Stepping up:** after 180 frames under 50 %, with a 12-frame cooldown. An oscillation backoff doubles the up-dwell, capped at 1800 frames.

**Interaction with the limiter:**
- Resolution changes go through `RenderEngine.resolveStep`, which may *hold* a scale change while the flash history is busy (§7.5).
- `MasterControls.autoQuality` / `forcedQuality` let tests and the operator pin a level.

### 6.4 FrameStats, preview, shaders

- **`FrameStatsSnapshot`** (`FrameStats.swift`), published about 4 times per second through a `TripleBuffer`, single reader (UI). It holds:
  - present / GPU / CPU p50, p99 and max; missed frames; dropped drawables; in-flight timeouts; GPU errors;
  - link restarts and render-thread restarts; quality level; render size;
  - limiter clamped frames / flashes, `limiterRecovering`, flagged area, `scaleChangePending`;
  - foreign-thread frames, retire overflows;
  - `stallAlarm`, `renderWedged`. The renderer merges these in from atomics, live, even when the snapshot is frozen.
- **`PreviewOutput`** (`PreviewOutput.swift`): three IOSurface-backed BGRA8 slots at 480×270 for the operator UI (`acquireLatest()`).
  - It is rendered by the same `encodeFinal` (brightness, blackout, limiter gain included) every `previewInterval` frames.
  - The render thread never writes the most recently published slot, the slot the UI holds, or a slot still in flight.
  - The UI never calls `encodeFrame`.
- **`ShaderLibrary`** (`ShaderLibrary.swift`):
  - The toolchain is Command Line Tools only, so there is no offline `metal` compiler. `.metal` sources from the VisEngine resource bundle are compiled with `device.makeLibrary(source:)` at engine init or scene `prepare`, never per frame.
  - `VisCommon.metal` is prepended to every source.
  - Compiled libraries are cached under a `Mutex`.
  - The bundle is located without `Bundle.module`; `VIS_ENGINE_SHADER_DIR` overrides the location.
  - `Engine.metal` is compiled with `mathMode: .safe` so `isnan`/`isinf` work in the limiter.
- **Shared GPU/CPU types** (`ShaderTypes.swift`):
  - `FrameUniforms` (8 × `SIMD4<Float>`), `SceneParameterValues` (`SIMD32<Float>`), `BindPoint`.
  - Each has a byte-identical twin in `Shaders/VisCommon.metal`. Layout checks are in `Tests/VisEngineTests/ContractTests.swift`.
  - The limiter's `MeasureParams` / `LimiterParams` mirror `Engine.metal`.
  - `FXMusic` (96 B) mirrors `SceneCommon.metal`.
  - There is no C header (see §14).

---

## 7. The flash limiter in depth

Where it lives:
- Spec and policy: `CLAUDE.md` §1b and `FEATURES.md` C8 / D-2026-11-15b / D-2026-11-16.
- Code: `FlashDefinition` and step 7 of `encodeOwnedFrame` in `RenderEngine.swift`; header comment and kernels `vis_flash_measure`, `vis_limiter`, `vis_flash_update` in `Sources/VisEngine/Shaders/Engine.metal`.
- Status: closed in code, **not yet cleared for audiences** until the on-hardware HDMI check (§13).

### 7.1 What counts as a flash (WCAG 2.x)

Evaluated per pixel on the **displayed** values in linear light (sRGB EOTF applied unless the output stores linear values):
- **General transition:** relative luminance Y = 0.2126 R + 0.7152 G + 0.0722 B moves by ≥ ΔY (0.1) against its running extreme since the last transition, with the darker state < 0.8.
- **Red transition:** q = max(0, R − G − B) moves by ≥ 0.0625 (WCAG's (R−G−B)×320 ≥ 20), and either state is saturated red (R/(R+G+B) ≥ 0.8).
- A **flash** is a pair of opposing transitions. A frame's Y and red transitions of one pixel count as one.
- Running extremes (no hold window, no time-out) catch creeping swings.
- **Detection margins** for 8-bit output (`FlashDefinition.detection`): ΔY × 0.9 (0.09), darkMax 0.81, Δq × 0.8 (0.05), red ratio 0.78.

The operator `flashThreshold` (`MasterControls.flashThreshold`) can only make the rule **stricter**:
- It is clamped to 0.02…0.1 and NaN is ignored.
- The red threshold scales with it.
- No app path sets it today (§14).

### 7.2 Budget, per pixel, in output pixels

- K = transitions within `kBudgetWindow` (1.1 s) plus pending falls (one per channel whose last transition was a rise: a fall can't be prevented, so it is counted up front).
- A pixel is "in V" when K ≥ vLimit = 2·cap + 1 (7 at cap 3).
- Only rises can be prevented. A rise is allowed while K ≤ 2·cap − 2, which gives 3 flashes per 1.1–1.2 s ≈ 2.5–2.7 flashes/s.
- **Output pixels, footprint-weighted:**
  - The final pass shows every output pixel as exactly **one** internal texel (`vis_nearest_texel`), through the same clamp/EOTF as the measurement (`vis_display_clamp`). So displayed = measured, up to 8-bit rounding.
  - Each texel is weighted by the number of output pixels showing it (`vis_footprint`). V, N and the full-field mean are therefore in **output** pixels.
  - This is why the upscale must stay nearest-neighbour (the bilinear-upscale bypass found in rt-review pass 5).
- **Area rule, a hard invariant:** V < `flashAreaFraction` (25 %) of the output after every frame.
  - Joins (rises that would bring a pixel into V) are allowed only up to `areaFraction·N − V − 1`.
  - The frame gain is chosen from a 64-bin histogram of the gains each join needs.
  - Rises of pixels already in V pass (they don't grow V).
- **Recovery mode** (`LimiterState.recover`; UI `limiterRecovering`):
  - V can exceed the limit only when V is *re-based*: a render-rect change (history merged conservatively, `vis_prev_state`), an output-size change, "strobe allowed" switched off, or a stricter threshold.
  - Then every over-budget rise is dimmed until V < limit. This takes ≤ 1.1 s.
- **Full-field rule:** the frame's mean linear RGB goes through the same state machine and budget, with thresholds max(ΔY, 0.25) / max(Δq, 0.25). This catches finely interleaved flashing that no single pixel's budget sees. It is an extra, stricter-only safeguard, not a WCAG reading.
- **Gain policy:**
  - One gain per frame, applied in **linear light** in the final pass: out = OETF(g·EOTF(c)). Displayed Y and q scale exactly by g.
  - The gain is exactly 1 or ≤ `kGainDimmedMax`.
  - Pass 3 re-records the state with the displayed values only when dimmed. Any displayed rise the limiter didn't approve is counted in `LimiterState.unapproved`, which must stay 0 (a test invariant).
- **Per-pixel state:**
  - One `rgba32Uint` texel per internal pixel: extremes, 7 transition ages in 1/120 s units, flags, and 6 × 0.22 s strobe buckets.
  - Double-buffered (`flashRefs`, 33 MB each at 1080p per the `RenderEngine` comment).
  - Ages advance from a monotonic `limiterClock`. The Float time base is rebased hourly.

### 7.3 Strobe allowed

- `MasterControls.strobeAllowed` is a session flag. It is never persisted: `ShowFile` has no field for it. It is off at launch, and PANIC turns it off.
- When on, the cap becomes `strobeFlashCap` (12). This raises **both** the per-pixel budget (vLimit = 2·cap + 1, using the bucket counts since cap > 3) and the full-field budget (§14 notes the stale comment).
- The 25 % area rule stays on.

### 7.4 Black frames and skipped frames

Every frame the audience might see is counted:
- If the limiter's compute encoder can't be created, the frame is shown **black** (never unlimited) and `limiterSkipped` is set.
- If the final pass wasn't written, or another thread's frame was rejected (`externalBlackPending`), the next limited frame first steps every pixel through a black frame (`prevBlack`). This is stricter.
- `DisplayRenderer` never presents a skipped or unwritten frame (§6.2).
- Known residual (documented in code): a GPU error on a command buffer can lose one frame of history (counted in `gpuErrors`).

### 7.5 Resolution-change wait

A render-rect change re-bases the history and can push V over the limit (recovery).
- `RenderEngine.resolveStep` therefore defers governor and operator scale changes while flashing is "busy": flagged area ≥ areaFraction / `mergeGrowth`.
- The engine renders a held substitute meanwhile (`FrameInfo.scaleChangePending`; UI: "applies when flashing settles").
- When a wait times out, the limiter only **dims** (≤ 1.1 s). It never allows an unapproved rise.
- `mergeGrowth` is a smoothness heuristic, not a safety mechanism (`CLAUDE.md` §1b residual 5).

### 7.6 Output pixel exactness (App side)

`App/Runtime/OutputController.swift`:
- The drawable is set to the panel's **native pixels** (bounds × backing scale), never capped.
- Layer filters are `.nearest`.
- Scaled display modes are detected (`OutputPixels`, `pixelLine`) and logged on changes only, never per frame, at `.notice` to `Logger(subsystem: "Visualiser", category: "output")`. That is what the pre-gig `log show` check reads.

Residuals outside the app are listed in `CLAUDE.md` §1b:
- TV/projector processing;
- scaled "looks like" modes (warned, not prevented);
- panel transfer curve;
- mirroring off;
- the heuristic scale gate;
- the 25 % area rule is looser than WCAG's 10° field. **Never call the app WCAG-compliant on area.**

Accepted design point: review F4 (needs a user decision). Four disjoint quarter-screen regions lit in rotation at 10 Hz pass the per-pixel rule. See §13.

### 7.7 Kick effects and `stackedKickEffectsNeverDimmed`

- Invert on Kick, Face on Kick and Code Rain's reversed columns fire on `FXMusicTracker.kickHitSnaps`, every kick hit at ≥ 0.11 s spacing. The users are `FaceOnKickEffect.swift` and `GlitchPackEffects.swift`.
- These are full-contrast changes that rely on the limiter.
- `Tests/VisEngineTests/CodeRainReverseTests.swift` › `stackedKickEffectsNeverDimmed(bounceLogo:)` stacks all of them plus Bouncing Face (faces or white logo) at the fastest rate (16ths at 133 BPM, 4:3) and asserts they are never dimmed.
  - Latest figures: faces 0.190, logo 0.232 of 0.25 (`FEATURES.md` §8.2, review.md).
- **Rule:**
  - Any change to Bouncing Face's logo, its speed or the other kick effects must re-run this test.
  - **Any new full-contrast kick effect must be added to it** (`CLAUDE.md` §1b).

---

## 8. Scenes and effects

### 8.1 Contracts (`Sources/VisEngine/Scene.swift`)

**`VisualScene`** (`AnyObject, Sendable`): `name`, `parameters: [SceneParameter]` (≤ 32), `prepare(_ ScenePrepareContext)`, `encode(into:target:context:)`.

**`PostEffect`**: the same, plus `encode(into:source:destination:context:)` and `skippableUnderLoad` (default true; ladder level 5+ skips it).

**Threading contract:**
- `prepare` runs on a background thread. Compile PSOs and allocate textures there, at `maxRenderSize`.
- After `prepare`, only the render thread touches the scene's mutable state.

**`FrameContext`** gives:
- clock and audio;
- `time` (presentation-based), `sceneTime`, `dt`, `renderSize` / `outputSize`;
- `quality` (0–2, lowered by the ladder);
- normalised and mapped parameters;
- `uniforms`;
- `beatEvent` / `barEvent` (one event per frame even across a multi-beat skip; never count beats by floor deltas);
- `inputLayer`;
- `previousFrameSkipped` / `renderSizeChanged` (history-based effects must ignore history then);
- `completedFrames`.

`beginFullscreenPass` sets the render-rect viewport and scissor and binds `FrameUniforms` (buffer 0) and parameters (buffer 1).

**`SceneParameter`:** control values are normalised 0–1 and mapped through `.linear`, `.exponential` or `.stepped(n)` curves (`CLAUDE.md` §10).

**`PreparedScene`:** the UI's handle. `set(_:_:)` writes an `AtomicFloatArray` from any thread. `PreparedPostChain` adds per-effect `setEnabled` atomics.

### 8.2 Content catalog

| Name | Type | File | Shader |
|---|---|---|---|
| Sacred Geometry (V1, incl. 3D logo shape) | scene | `Scenes/SacredGeometryScene.swift` | `SceneSacred.metal` |
| Kaleido Fractal (V6) | scene | `Scenes/KaleidoFractalScene.swift` | `SceneKaleido.metal` |
| Glitch (V12, can read layer 0) | scene | `Scenes/GlitchScene.swift` | `SceneGlitch.metal` |
| Geometric Tunnel (V4) | scene | `Scenes/GeometricTunnelScene.swift` | `SceneTunnel.metal` |
| Sacred Logo (V15) | scene | `Scenes/SacredLogoScene.swift` | `SceneSacredLogo.metal` |
| Idle (V11, logo `Images/idle-logo.png`) | scene | `Scenes/IdleScene.swift` | `SceneIdle.metal` |
| Slides (M1–M5) | scene on layer 0 | `Media/SlideScene.swift` | `Media.metal` |
| Chroma Split, Slice Shift, VHS, Kaleido Mirror, Invert on Kick, Feedback Zoom, Code Rain (V8, V16) | post | `Scenes/GlitchPackEffects.swift` (`FXPostBase`) | `FXGlitchPack.metal` |
| Face on Kick (V14) | post | `Scenes/FaceOnKickEffect.swift` | — |
| Bouncing Face (V17, shares Face on Kick's photos) | post | `Scenes/BouncingFaceEffect.swift` | — |
| Pulse Geometry (test), RGB Split (test) | test only | `BuiltinContent.swift` | `TestPattern.metal`, `Engine.metal` |

Notes:
- `SceneCommon.metal` holds shared MSL helpers, including the WCAG layer caps.
- `Scenes/FXSupport.swift` provides `FXPalette` (four V9 palettes: Acid neon, UV / black-light, Monochrome techno, High-contrast B/W; the `palette` parameter is at index 0 on every visual-fx scene), `FXMusicTracker` (wrapped beat/bar/phrase positions, onset-count snaps such as `kickHitSnaps`, smoothed features; render-thread value type), and pipeline / shader helpers used only from `prepare`.
- `FXContent.makeEffects(facePhotoFolder:)` builds the app's post chain in `effectFactories` order. Face on Kick comes before Bouncing Face, so the photos are loaded once and shared.

### 8.3 How to add a scene or effect

1. **Write the class.** Conform to `VisualScene` / `PostEffect` (effects usually subclass `FXPostBase`) in `Sources/VisEngine/Scenes/`. Expose `palette` as parameter 0 (`FXPalette.parameter()`) so the auto-pilot and UI can drive it.
2. **Write the shader** in `Sources/VisEngine/Shaders/`. Compile it in `prepare` through `FXShaders` / `ShaderLibrary` (`SceneCommon.metal` and `VisCommon.metal` are prepended). Build every PSO and texture in `prepare`.
   - `encode` must not allocate, lock or compile.
   - Cover the full render rect.
   - Honour `quality` with a low-quality mode (`FEATURES.md` §5.5).
3. **Register it** in `FXContent.sceneFactories` / `effectFactories` (`Scenes/FXContent.swift`).
   - The app catalog is derived from it (`App/Logic/Catalog.fromFXContent`).
   - Add an energy rating in `Catalog.sceneEnergy` / `effectEnergy`; unknown names get 0.5.
   - The auto-pilot pool includes new content by default (it stores exclusion lists).
4. **Flash safety.** Content is capped in the shader (WCAG layer caps in `SceneCommon.metal`) and always limited by the engine. A generative scene that should never be dimmed belongs in `SceneDimmingTests.neverDimmed` (that suite iterates `FXContent.sceneFactories`). A new full-contrast kick effect must use `kickHitSnaps` **and** be added to `stackedKickEffectsNeverDimmed` (§7.7).
5. **Tests.**
   - `SceneDumpTests` (`Tests/VisEngineTests/SceneHarnessTests.swift`) iterates `FXContent.sceneFactories` / `effectFactories` automatically. Make a contact sheet with `FX_DUMP_DIR=/tmp/fx swift test --skip-build --scratch-path .build-shared --filter SceneDumpTests`. Shaders are copied into the build bundle, so rebuild after a `.metal` change.
   - `SceneEngineSmokeTests` / `MixDimmingTests` run all effects through the engine.
   - Add GPU cost to the perf tables (`ScenePerfTests`, `VIS_PERF=1`; `SceneContentTests.perfTable1080p`). Run them alone (§11.4).
6. **Review.** `visual-fx` writes content. `metal-render` integrates anything that needs new pipeline features. `rt-reviewer` reviews before done (`CLAUDE.md` §9).

---

## 9. Media engine (slides; `Sources/VisEngine/Media/`)

**`MediaEngine`** loads decks (folders of `mp4/mov/m4v` and `jpg/jpeg/png/heic/heif`) on the "vis.media.load" queue.
- Bad files are skipped and listed in `MediaDeck.skipped`, never fatal.
- Per-file timeouts: metadata 10 s, head decode 20 s, GPU upload 1 s.

**Cut-head GPU cache:**
- Every slide's first `headSeconds` are decoded to NV12 GPU textures when the deck loads, so the first frame of every cut is always resident.
- The head length per clip is the budget split evenly, capped at `maxHeadSeconds` (1 s), with at least `minHeadFrames` (2) frames.
- Shots shorter than the head never touch a decoder.

**Memory budget:**
- `MediaConfiguration.memoryBudget` 3 GB.
- `MediaMemory` tracks bytes actually resident (added on attach, freed in the owner's `deinit`).
- Decode size is `maxRenderSize`. The `MediaConfiguration` default is 1280×720, but **the app overrides it to 1920×1080** (`EngineBuild.build`: `mcfg.maxRenderSize = cfg.maxInternalSize`; user decision 2026-12-04, review E2).
- A reload of the same folder passes `replacing:` the old deck, whose bytes then don't count against the budget while the engine still owns it.

**Streaming** (`StreamSlot.swift`):
- Shots longer than their head use a streaming slot (2 per `SlideScene`, a preload ring).
- The render thread posts a packed `StreamRequest` (generation, deck, clip, start ms in one atomic word).
- A decode thread opens or re-aims an `AVAssetReader`, decodes ahead into a texture ring it owns, and publishes frames.
- Ring slices are released only after every engine frame that sampled them has completed (`completedFrames`; single-queue invariant).
- Drained readers are pooled per slide (`poolCapacity` 4) and re-aimed with `resetForReadingTimeRanges` instead of creating new decoders (M0 finding).
- A read slower than `streamReadTimeout` (2 s) marks that slot dead. Shots then play from heads until the read returns.

**Threads:**
- **One decode thread per `StreamSlot`** ("vis.media.decode", `DecodeWorker.add`), so a read stuck in AVFoundation blocks only that slot.
- The stream uploader (`NV12Uploader`, its own `CVMetalTextureCache` and queue) is shared by all slots of the worker. The load path has its own uploader.
- Retired decks go through the media `RetireQueue` and are drained by "vis.media.janitor" (0.5 s).

**`SlideScene`:**
- Parameters `cut` (¼ beat … phrase), `order` (sequence / random / random no-repeat / ping-pong, `SlideOrder.swift`, SplitMix64), `randomStart`, `bpmSync`, `reverse`, `fill`.
- At most one cut per frame, taken from `FrameContext` beat crossings.
- Counters `SlideStats`: `cuts`, `cutMisses`, `starvedFrames`, `streamedShots`, `randomStartFallbacks`.
- Slide cuts may follow every beat (user-approved). The engine limiter still applies, so strobe-heavy clips are dimmed.

---

## 10. App layer (`App/`)

**`main.swift`** (`AppDelegate`):
- Creates `AppModel` and the operator window ("COUNTERVISION", 1440×860), placed on the built-in display. `darkAqua`; the window background is the theme's `Stage.nsBackground`.
- In Show Mode: the window can't be minimised, and closing or quitting is refused with a status line.
- The menu has Quit COUNTERVISION and Window › Operator Window only (no Edit menu; review.md nit).

**`AppModel`** (main actor) owns:
- `AudioAdapter`, `EngineHost` (built off-main by `EngineBuild.build`), `OutputController`, `MIDIInput`, `AutoPilot`, `ShowStore`, `IdleClockDriver`, `GlobalHotKeys`.

**Intent flow:**
- Every control (UI, keyboard, MIDI, auto-pilot, panic) changes `live: LiveState` and goes through `commit()` → `EngineHost.apply`, the one apply step.
- Operator touches mark the matching auto-pilot aspect as manual.
- Tick: a main-queue `DispatchSourceTimer` at **30 Hz** updates meters and runs the auto-pilot. Every 8th tick (~4 Hz) it updates status, checklist and auto-save.

**`EngineHost`** (`Runtime/EngineHost.swift`) owns, for the app's lifetime, ONE `LinkSession`, ONE `RkbxReceiver`, ONE `ClockArbiter`, ONE `RenderEngine` and an optional `MediaEngine` (all in `EngineCore`).
- Prepared-scene cache and post chain. Layers: `slidesLayer = 0`, `sceneLayer = 1`.
- `apply` writes only *changes* to engine atomics and schedules scene switches quantised by the transition.
  - Open item U4 (§13): master / FX / parameters are written immediately; only the scene is quantised.
- `setRig` posts `.setSettings` and enables or disables Link.
- `rewireAudio` swaps `FrameInputs` (same arbiter) when the capture is rebuilt.

**`AudioAdapter`** (`Runtime/AudioAdapter.swift`):
- The only VisAudio-aware runtime file for the UI.
- Builds the `AudioEngine` for the rig (rekordbox: FLX4 tap plus an optional explicit backup input; Listening: browser/Spotify bundle prefixes on the default output, prior 90–180).
- Owns the render reader (`RenderAudioTap`) and the UI reader.
- `reconfigure` is break-before-make: it polls the old capture to `.stopped`, bounded by `stopTimeout` 3 s.

**`OutputController`** (`Runtime/OutputController.swift`):
- Borderless fullscreen window on the chosen external display, remembered by display UUID.
- Screen changes are debounced 0.4 s. When the display goes away: `orderOut` plus a renderer stop. When it comes back: re-place, then `renderer.start(in:)`.
- Window level `.screenSaver`; it never becomes key; the cursor is hidden over it.
- Native-pixel drawable (§7.6).
- It runs the `RendererHandover` with the idle clock (§3.4).

**`AutoPilot`** (`Logic/AutoPilot.swift`):
- A pure, seeded state machine fed at the main tick.
- Phrase changes are decided during the last beat of a phrase and scheduled with `.bar` quantisation. Drops cut on the next beat.
- Energy / chaos dials, an override timeout in bars, and pool exclusions (C6).
- PANIC turns auto-pilot off.

**`ShowModePolicy`, `KeyMap`** (`Logic/ShowControlPolicy.swift`; the file name differs from the type names):
- `ShowModePolicy.allowedInShowMode` is one table of what stays live in Show Mode: master brightness / intensity / speed, blackout, freeze, panic, tap, nudge, resume auto, next scene (user decision 2026-12-04, review U7), preset recall, Show Mode exit (⌘⇧S or a 1.5 s hold).
- Keyboard map:
  - B blackout, F freeze, ⇧P panic, N / → next scene, Space / T tap, `[`/`]` nudge ±10 ms, A auto-pilot.
  - **⇧R** resume (review U3, fixed in `aee4953`).
- Show Mode also holds `ProcessInfo` activity `.userInitiated + .latencyCritical + .idleDisplaySleepDisabled` (`ActivityHolder` in `Runtime/SystemProbe.swift`). While the output runs outside Show Mode it is `.userInitiated + .idleDisplaySleepDisabled`.

**MIDI** (`Logic/MIDIMapping.swift`, `Runtime/MIDIInput.swift`):
- Read-only CoreMIDI input port. It never sends anything, so rekordbox keeps the FLX4 (S4 in M0).
- MIDI-learn binds CC/notes to targets or actions (tap, blackout, freeze, panic, next scene/palette, resume, auto-pilot, Preset 1–8), with soft takeover.
- Note bindings on continuous targets such as master brightness are reported as inactive (review U2 fix, `mapper.inactiveBindings`).
- Taps use the packet host time.
- Every UMP message in a packet is decoded (`Logic/UMPDecoder.swift`, stepping by the message's word count), so a burst of CCs / notes sharing one timestamp is not cut to its first message (review S4).

**Hot keys** (`Logic/HotKeys.swift`, `Runtime/GlobalHotKeys.swift`): Carbon `RegisterEventHotKey` with a default ⌃⌥⌘ modifier. Works while rekordbox is frontmost. Remappable; includes Preset 1–8.

**Persistence** (`Logic/ShowFile.swift`, `Logic/ShowStore.swift`):
- Versioned JSON at `~/Library/Application Support/Visualiser/show.json`. `currentVersion = 2`.
- Every field decodes leniently.
- `ShowFileMigration`:
  - v0 → v1: renamed keys;
  - v1 → v2 (2026-11-28): Sacred Geometry `shape` steps.
- Corrupt files are moved aside (`show.<tag>-<date>.json`). A newer-version file is copied aside and defaults are loaded (see U5 in §13).
- Auto-save is debounced (1 s) and written atomically on a background queue. `saveNow` runs at quit.
- `strobeAllowed` and `builtinTestWindow` are never persisted.

**Checklist / status** (`Logic/Checklist.swift`, `Logic/StatusLogic.swift`; pure):
- Checklist items: audio permission, FLX4, rekordbox playing, beat locked, output, power, focus, thermal, backup input, output native, mirroring, TV just-scan / keystone / HDR (manual), Link / local network (Ableton), rkbx.
- A silent tap reads "Not verified yet — play a track" instead of FAIL (review U1 fix).
- `StatusLogic` turns snapshots into short severity lines. `RigKind` (`.rekordbox`, `.listening` selectable; `.ableton` parked) mirrors `RigProfile` (`Runtime/RigKind+Profile.swift`).

### 10.1 Operator UI (`App/UI/`)

SwiftUI inside the AppKit window from `main.swift`. Views only read `AppModel` and call its intents: no view holds logic, so a UI change never touches audio, MIDI, clock or render code.

**Window arrangement** (`ModernLayout.swift`, 2026-12-04; the earlier three-column layout and its status strip were removed):
- `OperatorView` (root): applies the theme (`.id(theme)`, `.fontDesign`, `.tint(Stage.accent)`, dark scheme) and hosts `ModernOperatorView`. In Show Mode the current tab is forced to PERFORM.
- `ModernSidebar` (272 pt): wordmark + rig, `ModernNavItem` ×3 (SF Symbols), three `ModernStatusCard`s wrapping `ClockStatusView`, `AudioStatusView`, `RenderStatusView`, and `ShowModeButton` at the bottom.
- Main area: `ModernAlertsBanner` (`StatusAlertsView`: OUTPUT STALLED / BLACKOUT, never scrolled away), the tab content, `MessageLine`.
- `ModernPerformView`: stage column (scroll) = `PreviewPanel` (370 pt, so `ScenePanel` keeps two columns) + `ScenePanel`, then `PalettePanel`, `EffectsPanel`, `SlidesPanel`; inspector column (380 pt) = `MasterPanel` **pinned** (blackout / freeze / panic / tap / nudge / strobe), then a scroll of `PresetsPanel`, `AutoPilotPanel`, `ParamsPanel`, `FaceOnKickPanel`, `BouncingFacePanel`.
- CHECKLIST and SETUP reuse `ChecklistView` / `SetupView` unchanged.

**Status sections** (`OperatorView.swift`): `ClockStatusView`, `AudioStatusView`, `RenderStatusView`, `StatusAlertsView`. Every line `StatusLogic` produces is shown by one of them; keep it that way when adding status (operators rely on seeing every warning).

**Theme** (`Components.swift`):
- `UITheme` (`.neon` default, `.graphite`, `.matrix`): a UI preference in UserDefaults (`ui.theme`), chosen in SETUP › Colour theme; not in the show file. `UITheme.current` reads UserDefaults (thread-safe), so `Stage` colours can be used in default arguments.
- `UITheme.Palette`: 15 colours (surfaces `bg`, `bg2`, `panel`, `elevated`, `input`; borders `border`, `borderSubtle`, `borderActive`; accents `accent`, `accent2`, `highlight`; text `text`, `dim`, `muted`; the AUTO badge `auto`). Neon is the "Neon Underground" palette (#080609 … #C52BD9 … #E5DDE9). Matrix also sets `fontDesign = .monospaced`.
- `Stage` exposes them as computed colours. **Status colours are constants, identical in every theme**: `ok` #3DCC74, `warn` #E8B23C, `fail` #F04A55, `info` #6FA6E8, `manual` #E8903A. Never theme them: their meaning is safety-relevant.
- Rule: views take colours only from `Stage` (no `Color(white:)` / `.white` / hex in views), except the audience-truth spots: the preview background is black and the BLACKOUT badge / preview border are white.
- Night use: no pure white surfaces, no animation, no flashing; active state = tint ≤ 16 % + coloured 1.5 pt border + coloured text + a 4 pt glow.

**Shared controls** (`Components.swift`): `Panel` (card: 14 pt padding, 10 pt radius, 1 pt `borderSubtle`, accent title marker, monospaced tracked title), `BigButton` (`activeColor` defaults to `Stage.accent`; pass a status colour only when the state has that meaning, e.g. PANIC / ENTER SHOW MODE = `fail`, FREEZE = `info`, TAP = `ok`, BLACKOUT = white, auto-pilot = `auto`), `LabeledSlider`, `AutoBadge`, `LevelMeter`, `PhaseMeter`, `PreviewView` (IOSurface preview, no Metal in the UI).

**How to…**
- *Add a panel:* write it in `OperatorView.swift` with `Panel`, then place it in `ModernPerformView` (stage or inspector). Gate controls with `!model.showMode` like its neighbours; the Show Mode rules themselves live in `ShowModePolicy`.
- *Add a theme:* add a case to `UITheme` with a `Palette` and a `title`; the SETUP picker lists `allCases`. Check contrast of `text` / `dim` on `panel`, and that the accent is distinct from the status colours.
- *Preview the window without launching the app:* a throwaway Swift Testing test can host `OperatorView(model: AppModel(store: ShowStore(url: <temp file>)))` in an `NSHostingView` (1440×860), set `UserDefaults` `ui.theme`, and write `cacheDisplay` to a PNG (the engine is not started, so the preview reads "Starting engine…"). Don't commit such a test.

**App icon** (`Scripts/make-icon.swift` → `App/AppIcon.icns`, copied by `make-app.sh`, `CFBundleIconFile = AppIcon`): the white `logo/logo_countermatt_transparent.png` over a 72-bar circular neon spectrum (mirrored left / right, fixed heights, so the output is reproducible) on a dark violet macOS rounded square (Apple 1024 grid: 824 pt body, 185 pt radius). Rebuild it after a logo change: `swift Scripts/make-icon.swift` (all sizes via `iconutil`), or `--png out.png` for a 1024 px preview.

---

## 11. Build, test, package

### 11.1 Commands (`CLAUDE.md` §7)

| Task | Command |
|---|---|
| Build everything | `swift build -c release` (open `Package.swift` in Xcode with File › Open if wanted) |
| Tests | `Scripts/test.sh --scratch-path .build-shared [--filter Suite]` (passes the Swift Testing macro plugin path; plain `swift test` can fail with "TestingMacros not found" on CLT) |
| Run already-built tests | `swift test --skip-build --scratch-path .build-shared --filter …` |
| App bundle | `Scripts/make-app.sh` → `~/Applications/COUNTERVISION.app` (release, outside the iCloud-synced project). Quit the running app before relaunching |
| Real track through analyser + clock | `VIS_TRACK_FILE="/path/track.mp3" VIS_TRACK_BPM=<bpm> swift test --skip-build --scratch-path .build-shared --filter RealTrackTests` |
| App icon | `swift Scripts/make-icon.swift` → `App/AppIcon.icns` (`--png out.png` for a preview) |
| Clock survey | `Scripts/clock-survey.sh <file>...` (`VIS_PROFILE=listening`, `VIS_PRIOR=lo-hi`, `VIS_CLOCK_RANGE=lo-hi`) |
| Kick eval (synthetic) | `Scripts/test.sh --scratch-path .build-shared --filter KickEvalTests` |
| Kick eval (real files) | `VIS_KICK_FILES="a|b" swift test --skip-build --scratch-path .build-shared --filter KickRealProxyTests/realFilesProxy` (also `realFilesTrace`, `realFilesSweep`); plot with `Scripts/kick-plot.py <dir> <case> [t0 t1]` |
| Scene / effect contact sheet | `FX_DUMP_DIR=/tmp/fx swift test --skip-build --scratch-path .build-shared --filter SceneDumpTests` |
| Perf harness | `VIS_PERF=1` enables `ScenePerfTests` / `GovernorLoadTests` (and other gated suites) |
| Face cut-outs (private photos, on-device) | `Scripts/photo-tools/extract-faces.swift` → `clean-edges.py` → optional `enhance-faces.swift`; steps in `USER_GUIDE.md` §16. Never open these photos through an external service (`CLAUDE.md` §1b) |
| Clock / kick diagnosis from a rekordbox recording | `Scripts/clock-survey.sh <recording> <original>`; procedure in `USER_GUIDE.md` §17 (open items K1–K5) |

**One shared build folder.** All agents use `--scratch-path .build-shared` (`CLAUDE.md` §7). Per-agent build folders filled the disk in M1.
- Note: `Scripts/test.sh` defaults to `.build` when no `--scratch-path` is given, and `make-app.sh` defaults to `.build-app` (§14).
- Clean with `rm -rf .build .build-*`.

**Test conventions.** Tests use Swift Testing. Put `import Foundation` before `import Testing`.

### 11.2 Signing and packaging state

`Scripts/make-app.sh`:
- Writes `~/Applications/COUNTERVISION.app` (the executable inside stays `Visualiser`). Copies the executable, `App/Info.plist`, `App/AppIcon.icns` and the `Visualiser_VisEngine.bundle` (shaders + idle logo).
- Clears xattrs, then signs **ad-hoc** inside-out: the resource bundle first, then the app with `App/Visualiser.entitlements` (`com.apple.security.device.audio-input`).
- **Hardened Runtime is off** (no `--options runtime`). Notarisation is planned (H8).

Info.plist usage strings: `NSAudioCaptureUsageDescription`, `NSMicrophoneUsageDescription`, `NSLocalNetworkUsageDescription`. `LSMinimumSystemVersion` 15.0.

Permissions:
- macOS showed **no prompt** for process taps. The user adds the app under Privacy & Security › Screen & System Audio Recording › System Audio Recording Only (M0).
- With ad-hoc signing the grant may not survive a rebuild (review P2).

### 11.3 Test suites map

| Target | Key suites / files | Covers |
|---|---|---|
| `VisCoreTests` | `LockFreeTests`, `SPSCQueueTests`, `HostTimeTests` | Ring / triple buffer / queue |
| `VisAudioTests` | `AxisInvariantTests`, `FeatureTests`, `DetectorTests`, `EngineTests` (lifecycle, recovery, policy), `RouterAndSpectrumTests`, `TempoTests`, `TrackerEvalTests` (+ `TrackerEval.swift`), `OffBeatLockTests`, `ThreeTwoLockTests`, `PitchDropDistributionTests`, `RobustnessReviewTests`, `IOProcLayoutTests`, `KickEvalTests` (+ `KickEval.swift`), `Synth.swift` | Analyzer, tracker, capture policy and timeline, kick detection |
| `VisSyncTests` | `ClockArbiterTests`, `RekordboxClockTests`, `TempoOnlyTests`, `ReseedKickGateTests`, `ValveKickShapeTests`, `RkbxTests` (OSC, timeline, clock), `RkbxMismatchLatchTests`, `LinkAndReplayTests`, `ReviewFixTests`, `Simulation.swift` | Arbiter behaviour, rkbx, Link, record/replay |
| `ClockE2ETests` | `ClockE2ETests`, `RealTrackTests` (env-gated), `KickRealProxyTests` (env-gated) | Real analyzer + tracker feeding the arbiter |
| `VisEngineTests` | `WCAGLimiterTests` (+ `WCAGSupport.swift`), `FlashPatternTests`, `FlashFrequencyTests`, `FlashReviewTests`, `AreaFlashAndContractTests`, `UpscaleFlashTests`, `SkippedFrameLimiterTests`, `MixDimmingTests`, `SceneDimmingTests`, `CodeRainReverseTests`, `InvertOnKickLimiterTests`, `FaceOnKickTests`, `BouncingFaceTests`, `IdleLogoTests`, `SacredLogoShapeTests`, `ColourLatchTests`, `EngineRenderTests`, `SceneContentTests`, `SceneHarnessTests` (incl. `SceneDumpTests`), `SceneEngineSmokeTests`, `ScenePerfTests` / `GovernorLoadTests` / `LimiterCostTests` (`VIS_PERF=1`), `MediaTests`, `MediaLifecycleTests`, `SliceReleaseTests` (+ `MediaFixtures.swift`), `ContractTests`, `AppHookTests`, `DisplayStopOrderingReviewFixTests`, `LogicTests`, `RobustnessTests`, `GPUHarness.swift` (shared GPU helpers) | Render pipeline, flash limiter, content, media, display driver logic |
| `AppLogicTests` | `AutoPilotTests`, `PolicyTests`, `PersistenceTests`, `PresetTests`, `MIDIMappingTests`, `HotKeyTests`, `OutputStatusTests`, `OutputPixelsTests`, `RkbxStatusTests`, `SlidesTests`, `ListeningModeTests`, `ReviewFixTests`, `ReviewFix2Tests`, `RTReviewFixTests`, `Support.swift` | Pure app logic |

### 11.4 GPU timing tests caveat

GPU timing tests fail when the app or another build uses the GPU at the same time (`CLAUDE.md` §7): `perfTable1080p` (`SceneContentTests`), `LimiterCostTests`, plus `offscreenPerf1080p` (`EngineRenderTests`) and `arbiterCostWithRealLink` (`LinkAndReplayTests`).
- They run only with `VIS_PERF=1` (review P4: Swift Testing runs suites in parallel, so they were flaky in the default suite).
- Run them alone, with the app closed: `VIS_PERF=1 swift test --skip-build --scratch-path .build-shared --filter LimiterCostTests`.

---

## 12. Conventions and review process

Ownership: each task has exactly one owning agent (`.claude/agents/`):
- `metal-render`: pipeline;
- `visual-fx`: content;
- `audio-dsp`: capture and analysis;
- `live-sync`: clock, Link, rkbx, MIDI/OSC;
- `show-control`: outputs, parameters, UI, Show Mode;
- `perf-reliability`: profiling, soak, packaging;
- `rt-reviewer`: read-only review.

Cross-cutting changes: the producing side defines the interface (e.g. a `VisCore` contract), and the consumer adapts (`CLAUDE.md` §9).

**Review gate:**
- Any change to the audio thread, render thread, clock arbitration or shared cross-thread state must be reviewed by `rt-reviewer`.
- `perf-reliability` must re-measure if the frame path changed.
- Agents report: files changed, how it was verified, open risks.

**Code conventions** (`CLAUDE.md` §10):
- Swift strict concurrency.
- RT code is in `// RT-SAFE` files or types, using structs, unsafe buffers and preallocated storage.
- Musical time is in **beats (Double)**. Scheduling uses **host time** (`mach_absolute_time`, Link micros via `HostTime.micros`). Never `Date()` in the frame path.
- Parameters are **normalised 0–1** at the control layer and mapped in the scene (`SceneParameter.map`).
- Small commits. No build output or large media in git.
- Cross-thread state carries an ownership note (see the headers of `AudioEngine`, `ClockArbiter`, `RenderEngine`, `DisplayRenderer`, `EngineHost`).

---

## 13. Known risks and open items

Sources: `review.md` (code review at `b69065f`), `FEATURES.md` §4.2 (gig-readiness gates) and §7.1 (risks K1–K10).

**Gig-readiness gates (open):**
1. The flash limiter must be verified on the gig HDMI output (C8: the `log show … category == "output"` check).
2. The beat clock must be re-tuned on real FLX4 recordings (A7; K1–K4).
3. The pre-gig checklist must be run on the venue setup (H6).

**Fixed since review.md** (verified in the code):

| Review ID | Fix | Commit |
|---|---|---|
| A1 analyzer/tracker axis drift | `skip` / `resetShortState` keep `hopFill`; continuous handover analyses the tail | `9f2eddf` |
| S1 rkbx mismatch cleared on fit restart | Latched in `RkbxTimeline` | `8a0e278` |
| F1 / E1 unmeasured frames presented | `FrameDisposition`, `externalBlackPending`, `RenderWedgeRule`, live `foreignThreadFrames` | `aee4953` |
| S3 / E3 idle clock vs render thread | `RendererHandover` + `IdleClockDriver` exit handshake + `stop(timeout:completion:)` | `aee4953` |
| U1 false "permission missing" | "Not verified yet — play a track" | `aee4953` |
| U2 MIDI note on brightness | Inactive bindings reported and ignored | `aee4953` |
| U3 bare R undoes PANIC | ⇧R only | `aee4953` |
| A2 KeyPath on the IO thread | `ChannelRouter.buffersOffset` from layout constants (`IOProcLayoutTests`) | `7439179` |
| A5 late-adopted tap flagged silent | `lateStartReturned` restarts `startHost` when it adopts the session | `7439179` |
| S4 MIDI bursts lost after the first message | `UMPDecoder` walks every UMP message by its word count (`UMPDecoderTests`) | `1573477` |
| U5 newer show file overwritten | Copy aside, or auto-save off for the run if the copy fails (`NewerShowFileTests`) | `1573477` |
| U6 "Starting engine…" forever | `engineFailure` shown in the preview; idle clock started after an output failure | `1573477` |
| P4 unguarded timing tests | The four timing tests need `VIS_PERF=1` | `75f9fdc` |
| P5 `.gitignore` gaps | `face_photo*/`, `track_separator/` | `75f9fdc` |
| E2 decode size | **1080p kept** (user decision 2026-12-04); comment fixed; a reload is budgeted without the copy it replaces (`MediaTests.reloadGetsTheFullBudget`) | `c58b8a8` |
| F4 per-pixel vs area | **Accepted** as a residual (user decision 2026-12-04), `CLAUDE.md` §1b item (7) | — |
| S5 CoreMIDI Mutex + allocation | **Accepted** (user decision 2026-12-04), `CLAUDE.md` §3 | — |
| A3 256-frame buffer on the tap aggregate | **No change** (user, 2026-12-04): the request is kept | — |
| U7 Next scene in Show Mode | **Allowed** (user decision 2026-12-04), `ShowModePolicy.allowedInShowMode` | `1573477` |
| S2 trusted rkbx unchecked until `/master/bpm/current` | User decision 2026-12-04: while no reported BPM was received, `rkbxDisagreeBeats` anchors disagreeing with a kick-confirmed audio grid (clean ×2 / ×½ grids excepted) reject trusted rkbx like the verified mode, back to audio phase-continuously (`RkbxUnconfirmedGuardTests`) | `31dea76` |

**Still open** (confirmed in the current code):

| ID | Item | Where |
|---|---|---|
| S6 | A large tempo step while rkbx drives is only rate-limited (10 %/s) | `ClockArbiter` rkbx tempo slew |
| E4 / E5 / E6 | Load-path texture cache flush; idle decode threads poll at 1 kHz (`Thread.sleep(0.001)`); one shared stream uploader across slot threads | `MediaEngine.swift` |
| U4 | Preset recall is not applied atomically at a beat | `EngineHost.apply` |
| P1 / P2 | Hardened Runtime off; ad-hoc identity | `make-app.sh` |
| P3 | Scripts don't default to `.build-shared` | `test.sh`, `make-app.sh` |
| — | No `os_signpost` anywhere, so `CLAUDE.md` §8 "Instruments data" can't be produced cleanly | — |
| — | No 4 h soak test, no stored golden frame hashes, no test for a device dying mid-stream or a permission hang (review §4) | `Tests/` |

**Product risks** (`FEATURES.md` §7.1):
- K1 off-beat lock (re-opened by the 2.5 / 4.0 dB thresholds); K2 same-tempo ½-beat cut; K3 old tempo kept after a flat-kick cut; K4 soft-kick tracks run tempo-only;
- K5 DJ mode finds fewer kicks than Listening (needs a rekordbox REC recording);
- K6 sRGB-space layer blending; K7 stacked kick-effect margin (0.232 / 0.25);
- K8 rkbx_link fragility (re-signed rekordbox, root); K9 native-4K path not soak-tested; K10 kickless intros.

---

## 14. Doc drift

Each item was verified against the code at the commit above. The code is authoritative.

**CLAUDE.md**
- §10 says shared GPU/CPU structs live in a C header `ShaderTypes.h`. No such header exists. They are Swift structs in `Sources/VisEngine/ShaderTypes.swift` with twins in `Shaders/VisCommon.metal` (a `TODO(M1, lead)` in that file).
- §6 repo layout (`Sources/Engine`, `Sources/Shaders`, `Sources/Audio`, `Sources/Sync`, `Sources/Output`, `Sources/Control`, `M4L/`, `Fixtures/`) doesn't match the tree. The real modules are `Sources/VisCore|VisAudio|VisSync|VisEngine` (shaders inside VisEngine), `App/`. There is no `M4L/` or `Fixtures/`.
- §7 says "Full Xcode is needed for M1 (app target, entitlements, precompiled shaders, signing)". M1 was built with SwiftPM + CLT, shaders are compiled at runtime, and the app is bundled and signed by `Scripts/make-app.sh` (as `docs/M1-PLAN.md` says).
- §7 says all agents share `--scratch-path .build-shared`. `Scripts/test.sh` defaults to `.build`, and `Scripts/make-app.sh` defaults to `.build-app` (its usage line mentions `.build-app` too).
- §3 thread diagram lists Syphon / NDI outputs. Only the fullscreen output and the operator preview exist (O3 / O5 planned).
- §4: shader hot-reload doesn't exist yet (R11 planned), so there is nothing to disable in Show Mode.
- §2 / §1b say trusted rkbx "drives as soon as its packets are healthy". The code adds `rkbxHealthHoldSeconds` 0.3 s, and `rkbxReentryHoldSeconds` 1.0 s after an unhealthy drop.
- §2 clock priority for Ableton is "Link → MIDI clock → audio → internal". There is no MIDI-clock receiver. The `ClockArbiter` chain is Link → audio → tap → internal. The `RigProfile.ableton` doc comment repeats "MIDI clock".
- §1b says "the operator's `flashThreshold`". `MasterControls.flashThreshold` exists, but no UI, MIDI or show-file path sets it.
- §8 asks for Instruments data for performance claims. There is no `os_signpost` / `OSSignposter` instrumentation in `Sources/` or `App/`.

**docs/M1-PLAN.md**
- It names the app module `VisualiserApp`. The target is `Visualiser` at path `App/`.
- It names `VisCore`'s ring `SPSCRing`. The types are `SPSCFloatRing` and `SPSCQueue` (plus `TripleBuffer`).
- It describes `ClockArbiter` as "Link → audio → internal … Link-vs-audio guard" and M1.2 tests for that guard. The guard was removed on 2026-11-17 (`ClockCommand.resetGuard` is a no-op; `ClockWarning.linkAudioMismatch` is never produced). The current rekordbox chain is rkbx → audio → tap → internal.
- The M1.1 target tempo range is "150–260 BPM". The default prior is now 120–220 (tracker) / 110–220 (clock fold).

**Code comments vs code**
- `Sources/VisEngine/ShaderTypes.swift` cites `Tests/VisEngineTests/ShaderTypesTests.swift`, which doesn't exist. The layout checks are in `ContractTests.swift`.
- `Sources/VisEngine/Controls.swift` says `strobeAllowed` "raises the full-field flash cap". In `encodeOwnedFrame` the strobe cap also sets the per-pixel `vLimit` (bucket mode).
- `Sources/VisEngine/Media/MediaEngine.swift`:
  - The `MediaEngine` header says "runs one decode thread". There is one thread per `StreamSlot` (`DecodeWorker.add`).
- `Sources/VisEngine/PreviewOutput.swift` says the operator sees "exactly what the audience sees". It uses the same final pass, but it is a 480×270 downscale.
- `Sources/VisEngine/RenderEngine.swift` says the per-pixel flash references are "~29 MB at 1080p" in one comment and "33 MB each at 1080p" in the next.
- `Sources/VisCore/Contracts.swift`:
  - The `audioGridKickConfirmed` / `audioGridKickShapedSinceSeed` / `KickCheckReport` comments still quote 6.5 dB (strong) and 4 dB (shaped). The code is 2.5 / 4.0 dB (`KickShapeThresholds`).
  - `audioBPM` is documented as "40–300" in one place and "60–260" in another (tracker range 60–260).
- `Sources/VisSync/ClockSettings.swift`:
  - The type doc says "the rekordbox values are tuned for 150–260 BPM". The fold is now 110–220.
  - The `rkbxEnabled` doc says rkbx must agree with the audio. That is stale since `rkbxTrusted` (default true).
- `Sources/VisSync/VisSync.swift` header lists the rekordbox chain as "audio → tap → internal", omitting rkbx.
- `App/AppModel.swift` (`rig` doc) says the rig "selector UI is parked with the Ableton work". A rig picker exists (Setup › Rig, `ChecklistSetupViews.rigPanel`) offering rekordbox and Listening (`RigKind.selectable`).

**review.md**
- Written at `b69065f`. Items A1, S1, F1/E1, S3/E3, U1, U2 and U3, the PANIC "clock guard reset" help text, and the `IdleClockDriver` "hypothetical `stop(completion:)`" comment are fixed in `9f2eddf` / `8a0e278` / `aee4953` (§13).
- Its line numbers have shifted since.
