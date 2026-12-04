# Code review: Live Music Visualiser (2026-11-30)

**Scope:** all of `Sources/` (VisCore, VisAudio, VisSync, VisEngine incl. shaders and media), `App/`, `Tests/`, `Scripts/`, `Package.swift`, `Info.plist`, entitlements and `.gitignore`. That is about 23 k lines of source at `b69065f`, plus the uncommitted working tree. **Not reviewed:** `Spikes/`, `ThirdParty/` (vendored Ableton Link) and the private-photo folders (never opened, per §1b).
**Method:** six read-only reviews split along the CLAUDE.md §9 ownership lines:
- `rt-reviewer` ×3: audio, engine core, flash limiter and scenes
- `live-sync`: VisSync and the clock
- `show-control`: App
- `perf-reliability`: tests, packaging and scripts

The tech lead also ran exhaustive greps (trapping constructs, force-unwraps, `Date()`, `maximumDrawableCount`, doc numbers) and re-read the cited code for every finding marked important or above.
**Labels:** **Confirmed** means checked against the code at the cited line (by arithmetic or by reading the control flow). **Plausible** means the code path exists but the trigger needs hardware, timing or a broken external tool to show it.
**Tests run:** only `WCAGLimiterTests`, `CodeRainReverseTests` and `AreaFlashAndContractTests`, all passing. The stacked kick test printed: faces 0/700 frames dimmed with max 0.190; logo 0/700 with max 0.232 of 0.25; unapproved 0. Nothing else was built or run, and no GPU timing tests were run.

---

## 1. Verdict

**No gig-blocking defect was found in the code.** The code is in good shape for a live tool:
- There is no `fatalError`, `try!`, `precondition`, `as!` or force-unwrap anywhere in `Sources/` or `App/` (exhaustive grep).
- There is no `Date()` in the frame path. `maximumDrawableCount` is never set.
- No allocation, lock, ObjC call or log was found on the audio IO thread (except the possible KeyPath cost, A2).
- PSOs and textures are created only at init or prepare time.
- The SPSC rings and seqlocks are correct.
- The clock is monotonic and slewed on every source change.
- All nine flash-limiter invariants pass in code.

**It is not yet gig-ready**, because of things outside the code that no static review can clear:
1. The **on-hardware HDMI check** of the flash limiter (CLAUDE.md §1b) is still open.
2. The **audio clock has only been validated on synthetic tests**, plus the open "DJ mode finds fewer kicks" report. It needs real FLX4 recordings.
3. **Finding A3** (the tap aggregate may shrink rekordbox's audio buffer) must be checked on the rig, because it could cause dropouts in the DJ's own audio.
4. There is **no soak test, no pre-gig checklist document, and Hardened Runtime is off.**

The most valuable code fixes, in order:

| # | Fix | Why |
|---|---|---|
| 1 | **E1 / F1**: a frame the engine skips or fails to encode is still presented (black or stale), and the limiter never measured it; the stall alarm also stays quiet | Flash safety (displayed ≠ measured) plus a permanent black screen with a "healthy" status bar |
| 2 | **S3 = E3**: the idle clock and the render thread can both drive the clock arbiter at once | §3 single-consumer rule; an output replug with a slow frame is enough to trigger it |
| 3 | **A1**: the beat tracker's frame axis drifts after stall skips or discontinuities | Lock quality slowly degrades over a 4 h set with no visible cause |
| 4 | **S1**: a persistent rkbx tempo mismatch is forgotten on every hot cue, pause or tempo step | Trusted rkbx keeps flapping back in on bad data |
| 5 | **U1, U2, U3**: operator traps (a false "permission missing" FAIL at soundcheck; a MIDI pad on brightness gives a black screen; a bare `R` undoes PANIC) | Operator error on stage |
| 6 | **A3**: verify on hardware, and skip the 256-frame buffer request on tap sessions until then | Could hurt the DJ's audio, not just the visuals |

---

## 2. Findings by severity

### Important

#### Flash safety and render path
**F1 / E1. A skipped or unencoded frame is presented without being measured by the limiter.** Confirmed (code path) / Plausible (trigger: watchdog or restart race, or encoder failure).
- `Sources/VisEngine/RenderEngine.swift:512-521`: the foreign-thread or overlapping-call path clears the output to black and returns `skipped: true`. It never sets `limiterSkipped` (only set at `:767`), so the next frame's `prevBlack` (`:714`) stays 0.
- `Sources/VisEngine/DisplayRenderer.swift:408`: `cb.present(drawable)` runs whether or not the frame was skipped.
- `RenderEngine.swift:935`: `guard let enc = cb.makeRenderCommandEncoder(descriptor: finalPass) else { return false }`, while the final pass uses `loadAction = .dontCare` (`:376`). A recycled drawable showing a frame from 2–3 frames earlier is presented, but the limiter recorded the current frame.
- **Flash scenario:** a watchdog or link restart race while content is already at K = 4 transitions. One unmeasured black frame (one fall plus one rise) pushes those pixels above 3 flashes in 1.1 s. That is at most about one frame per restart, but it breaks the "displayed = measured" guarantee. The encoder-failure path at `:766-767` already does this correctly.
- **Reporting gap (also confirmed):** `DisplayRenderer.swift:410-412` (`committed.add`, `lastCommitBits.store`) runs for skipped frames too, so `stallAlarm` stays false. The skip path returns before `statsCollector.endFrame`, so the stats freeze at their last good values. `foreignFrames` is counted but not shown in the UI.
  - If a render thread wedges inside `encodeFrame` (Plausible), `insideThread` stays claimed. The watchdog starts a new thread, every one of its frames is rejected, and the audience sees black forever while the status bar looks healthy.
- **Fix:**
  - Don't present (or present a measured black frame) when `info.skipped || !info.outputWritten`, and set `limiterSkipped`.
  - Count `committed` and `lastCommitBits` only for real frames.
  - Surface `foreignFrames` in the stats, and raise "render thread wedged — relaunch" after N seconds.
- **Related:** `RenderEngine.swift:760`: `flashSet` flips on the CPU even when the GPU aborted the command buffer, so one frame of limiter history is lost per GPU error. Minor, Plausible.

**F4. Per-pixel counting vs "≥ 25 % of the screen, any region": needs a user decision.** Confirmed by reading the code.
- Pattern: four disjoint quarter-screen regions lit in rotation at 10 Hz.
- Each pixel sees 2.5 flashes/s, which is within budget, and the mean frame brightness is constant, so the full-field rule (`RenderEngine.swift:738`) never fires.
- Result: 10 quarter-screen flashes per second, never dimmed.
- This matches the documented per-pixel design (`FlashReviewTests.swift:20-21`), but CLAUDE.md §1b says "any region … capped at 3/s". A Harding-style analyser could count this as 10/s.
- **Either accept it explicitly as a residual in CLAUDE.md §1b or ask for an area-event counter.**

#### Clock and threads
**S3 = E3. The idle clock and the render thread can both run `arbiter.state` at the same time.** Plausible.
- `App/Runtime/OutputController.swift:101-108`: `renderer.stop()` is asynchronous and `didStopRenderer` is called immediately. `willStartRenderer?()` is followed by `renderer.start(in:)` with no check.
- `App/AppModel.swift:319-321`: `if !idleClock.stop() { post(.fail, …) }` only posts a message, and the renderer starts anyway.
- Exclusivity rests only on the 100 ms `IdleClockDriver.startDelay`, as its own header admits. The idle thread also bypasses `claimRenderThread`.
- **Effect:** races on the arbiter state, `SPSCQueue.tail` (commands lost or applied twice), the `clockOut` / diagnostics TripleBuffer writer index and the rkbx TripleBuffer reader. Phase or tempo could be corrupted (NaN is caught at `ClockArbiter.swift:781`; bad finite values are not).
- **Trigger:** an output replug while a frame is stalled for more than 100 ms, which is exactly the situation the M0 watchdog exists for.
- **Fix:** start the idle clock from the completion of `DisplayRenderer.stop(timeout:completion:)` (`DisplayRenderer.swift:202`, which already exists and is unused). Refuse or retry the renderer start while `idleClock.stop()` returns false.

**A1. The analyzer's sample axis drifts away from the BeatTracker's frame axis.** Confirmed by arithmetic.
- `Sources/VisAudio/AudioAnalyzer.swift:415-421`: `skip()` does `samplesIn += count` but only `advanceEmpty(frames: total / hop)`, so `total % hop` is lost from the frame axis.
- `resetShortState()` sets `hopFill = 0` (`:407`), which is also reached from `resetForDiscontinuity` (`:377`), while `samplesIn` keeps the partial hop.
- Each event shifts onsets 0–1 frame (≈ 5.8 ms) late against `frameIndex`, and the shift never resets. After a few frames the clamps in `BeatTracker.swift:338` and `:362` start to bite.
- **Scenario:** a 4 h set with a few analysis stalls over 100 ms and a few source changes. Presence and lock quality degrade with no visible cause.
- **Fix:** keep the remainder (`hopFill = total % hop` with a zero-filled `hopBuf`) or advance by `Int(samplesIn / hop) - frameIndex`. Add a test: N odd-sized skips must give the same grid phase as no skips.

**S1. rkbx tempo mismatch is cleared on every fit restart.** Confirmed.
- `Sources/VisSync/RkbxOSC.swift:403-411`: `restartFit` sets `snapshot.bpmMismatch = false` on every pause over 0.5 s, every hot cue or beat jump, and every reported-BPM step over 2 %. It also keeps the old (wrong) slope BPM.
- `ClockArbiter.swift:1009` only looks at the current flag.
- **Scenario:** after a rekordbox update the rkbx_link offsets are wrong (about 9 % slope error). Each cue brings trusted rkbx back for about 1.0–1.9 s on a wrong-rate timeline, and this repeats all set. The phase gets pulled each time (slewed, not jumped).
- **Fix:** latch the mismatch until `masterChanges` or a receiver restart.

**S2. The bad-data guard is silent until rkbx_link sends `/master/bpm/current`.** Plausible.
- `RkbxOSC.swift:460`: with `reportedBPM == 0` nothing cross-checks the slope, and rkbx_link only sends that message when the value changes.
- After an app relaunch or a profile switch, a smooth but wrong timeline drives the clock in trusted mode until a fader moves. This follows the trusted-mode decision, but the operator should know about it.
- **Possible mitigation (user decision):** if rkbx disagrees with a kick-confirmed audio grid for N beats and no reported BPM was ever received, treat it as bad data.

**S4. `MIDIInput` decodes only the first UMP word of each packet.** Plausible.
- `App/Runtime/MIDIInput.swift:50`: `guard let w = words.first, …`.
- Bundled bursts (several CCs or notes with one timestamp) lose every message after the first, so learned APC40/FLX4 triggers can be dropped.
- **Fix:** iterate over all words.

**S5. The CoreMIDI callback takes a Mutex shared with main, and allocates.** Confirmed.
- `MIDIInput.swift:46` (`shared.state.withLock`), `:47` (`var msgs: [MIDIMessage] = []`), and a dispatch at `:67`.
- The file header says allocation is fine here, which contradicts the live-sync brief. Timing is safe because packet host times are kept.
- **Decide:** accept this in CLAUDE.md, or move to a preallocated SPSC.

**S6. A large tempo step while rkbx is driving is only rate-limited.** Plausible (worked out by hand).
- `ClockArbiter.swift:693-696`: EMA plus 10 %/s slew. The entry path re-seeds when the jump is over 8 % (`:690-691`), but a master change while rkbx is already driving does not.
- 140 → 175 BPM gives about 0.4 beat (≈ 140 ms) of phase error and about 5 beats to converge. `masterSwitchTempoStepIsSlewed` only tests 175 → 180.
- **Fix:** re-seed on `masterChanges` or on a discontinuity with |Δ| > `maxRateDeviation`.

#### Audio capture
**A3. The tap aggregate requests a 256-frame IO buffer while the FLX4 is one of its sub-devices.** Plausible, **check on the rig**.
- `Sources/VisAudio/AudioCapture.swift:819`: `HAL.set(agg, kAudioDevicePropertyBufferFrameSize, cfg.preferredBufferFrames)`, default 256 (`:83`). The main sub-device is the FLX4 (`:801-805`).
- If the HAL runs the shared device at the smallest buffer any client asks for, starting the visualiser halves rekordbox's buffer (FLX4 default 512), which raises its CPU load and the risk of **audible dropouts for the DJ**.
- **Test:** read the FLX4's buffer frame size from a separate process before and after the tap starts. Until then, skip this call on tap sessions; it only saves about 6 ms.

**A2. A KeyPath inside the IO proc.** Plausible.
- `Sources/VisAudio/ChannelRouter.swift:130`: `MemoryLayout<AudioBufferList>.offset(of: \AudioBufferList.mBuffers)`.
- If it is not constant-folded, it calls `swift_getKeyPath` (allocation and once-lock on the first call, retain/release on every call) on the HAL thread. Debug and test builds certainly don't fold it, and `CaptureIO.swift:146` claims the -O disassembly was checked.
- **Fix:** compute the offset once in `IOContext.init` and store it in a `let` (not a `static let`, whose lazy `swift_once` would run on the IO thread), or use `UnsafeMutableAudioBufferListPointer`.

#### Media
**E2. The deck memory budget is at 1080p, against a documented 720p user decision.** Confirmed.
- `App/Runtime/EngineHost.swift:65`: `mcfg.maxRenderSize = cfg.maxInternalSize` (1920×1080) overrides `Sources/VisEngine/Media/MediaEngine.swift:25-28`, which reads "Default **720p** (user decision)".
- With 1 s heads in 3 GB, that is about 32 clips instead of about 75. Beyond that, heads get shorter, more shots need the streaming decoder, and cut misses become more likely.
- `MediaEngine.swift:138`: a reload still counts the old copy of the same deck, because `EngineHost.swift:269` unloads only after the new load. `:144` also gives each load up to 97 % of what remains.
- **Decide 720p vs 1080p**, make the comment and FEATURES.md match, and subtract the replaced deck's bytes during a reload.

#### Operator UI (App)
**U1. "Nothing playing yet" is reported as "permission missing" (FAIL), and the checklist pops up.** Confirmed.
- `App/Logic/Checklist.swift:124`: `health == .silent` gives `.fail`, "add Visualiser … then relaunch".
- `:374`: that FAIL auto-opens the checklist.
- At soundcheck, before any deck plays, the operator is told to change Privacy settings and relaunch for no reason.
- CLAUDE.md §3a calls for "a short global-tap level test", and no such probe exists.
- **Fix:** WARN "not verified — play a track" until a level is seen, or add the global-tap probe.

**U2. A MIDI note bound to a continuous target is on/off, so releasing a pad on Master brightness gives a black screen.** Confirmed.
- `App/Logic/MIDIMapping.swift:134-135`: `out.append(.set(b.target, m.value > 0 ? 1 : 0))`.
- Learn accepts notes (`:116`), and master brightness is allowed in Show Mode. The note path also bypasses soft takeover.
- **Fix:** refuse note bindings on continuous targets, or make them latch to 1 with no write on note-off.

**U3. A bare `R` works in Show Mode, resumes every aspect and re-enables auto-pilot, which undoes PANIC.** Confirmed.
- `App/Logic/ShowControlPolicy.swift:99` (`case "r": return .resumeAuto`); `.resumeAuto` is in `allowedInShowMode` (`:25-28`).
- `AppModel.swift:556-558` turns auto-pilot back on, while `panic()` says "auto-pilot off (so nothing comes back on its own)".
- **Fix:** require ⇧R or a hold, and don't re-enable auto-pilot after a panic.
- B, F, N, A and Space are also single keys.

**U4. Preset recall is not applied atomically at a beat (§4).** Confirmed.
- `AppModel.swift:420-428` → `EngineHost.swift:320-360` writes brightness, FX, effect parameters and palette immediately as separate atomics. Only the scene is quantised. The preset's FX land up to a beat before its scene, and a frame can mix old and new values.
- **Fix:** add an engine-side batched, quantised apply (`metal-render`), then an `rt-reviewer` pass.

**U5. A show file written by a newer version is overwritten about 1 s after launch, while the UI says "file kept".** Confirmed.
- `App/Logic/ShowStore.swift:53` copies it aside and returns defaults. The first slow tick then calls `scheduleSave` (`AppModel.swift:997-998`). If the copy failed, the data is lost.
- **Fix:** disable auto-save after `.newerVersion`.

**U6. An engine build failure has no retry, and the UI shows "Starting engine…" forever.** Confirmed.
- `AppModel.swift:210-211` posts the error once, `engineReady` stays false, and `OperatorView.swift:203` keeps showing "Starting engine…".
- **Fix:** add a sticky FAIL line and a Retry button.

#### Packaging and repo
**P1. Hardened Runtime is off.** Confirmed.
- `Scripts/make-app.sh:46` signs without `--options runtime`. This breaks §5: the audio-input entitlement is not enforced and the app can't be notarised.

**P2. Ad-hoc signing (`--sign -`): the System Audio Recording grant may not survive a rebuild.** Plausible.
- An ad-hoc identity is its cdhash, which changes on every build. A rebuild on gig day can lead to a silent tap.
- **Fix:** use a stable self-signed or Apple Development certificate, and put "no rebuild after soundcheck" on the checklist.

**P3. Scripts don't use the shared build folder (§7).** Confirmed.
- `Scripts/make-app.sh:13` (`.build-app`, 432 MB), `Scripts/test.sh:9` (`.build`) and `Scripts/run-tap.sh:7/11` (`.build`).

**P4. Unguarded timing assertions run in the default suite.** Confirmed unguarded; flakiness Plausible.
- `LimiterCostTests.swift:9`, `SceneContentTests.swift:268` (`perfTable1080p`), `EngineRenderTests.swift:279` (`offscreenPerf1080p`) and `LinkAndReplayTests.swift:31` (`arbiterCostWithRealLink`).
- Swift Testing runs different suites in parallel, so these fail even with the app closed.
- **Fix:** gate them with `.enabled(if: VIS_PERF == "1")`, as `ScenePerfTests` already does.

**P5. `.gitignore` gaps for private photos (§1b).** Confirmed.
- `face_photo_*/` needs an underscore, so a folder named `face_photos/` is not covered.
- `track_separator/` has no rule.
- No image extensions are ignored.
- `Scripts/photo-tools/*` write to any output folder the operator passes.
- **Fix:** use `face_photo*/`, add `track_separator/`, and consider ignoring `*.jpg` / `*.jpeg` / `*.heic` / `*.png` outside `logo/` and `Sources/VisEngine/Images/`.
- No private photo is tracked, in history or bundled today.

**P6. No pre-gig checklist document.** Confirmed.
- `docs/` has only `M1-PLAN.md`. The HDMI residuals, re-sign checks, FLX4 Hardware Unlock, permissions and display mirroring are scattered across CLAUDE.md.

### Minor

| ID | Where | Issue |
|---|---|---|
| A4 | `AudioCapture.swift:517-521`, `AudioEngine.swift:272` | A "continuous" session handover assumes zero gap, giving a phase step of ±1–2 IO buffers (6–12 ms) that the PLL then pulls back. Plausible |
| A5 | `AudioCapture.swift:594-596` | A tap adopted after a late start keeps its old `startHost`, so `silentFor` is immediate and can falsely flag no-permission, start the fallback or rebuild the tap. Confirmed |
| A6 | `AudioCapture.swift:805` | Listening rig: the aggregate includes the default output, so AirPods may switch to the HFP mic profile. Plausible, home use only |
| S7 | `RkbxOSC.swift:382` | If rkbx_link restarts with a smaller subdiv, beat packets are ignored for the rest of the run (status says "receiving" but the clock is stale). Fails safe. Confirmed |
| S8 | `ClockArbiter.swift:722, 756-774` | 1–2 beat loops in bar-aligned mode skip the bar counter, and a second jump drops rkbx as unstable |
| S10 | `RkbxOSC.swift:320` | `rejectedPackets` is never shown in the UI |
| E4 | `MediaEngine.swift:65` vs `:550` | The load-path `CVMetalTextureCache` is never flushed (§3a) |
| E5 | `MediaEngine.swift:586` | Idle decode threads poll at 1 kHz (`Thread.sleep(0.001)`), about 2000 wakeups/s for nothing. Battery and heat cost |
| E6 | `MediaEngine.swift:46-56, 475, 595` | The header says "one decode thread", but there is one thread per slot sharing one `NV12Uploader`, so one hung upload stalls both. The reader pool of 4 means little decoder reuse on big random decks; check `readersCreated` / `readersReused` in a soak |
| U7 | `ShowControlPolicy.swift:25-28` | Next scene is locked in Show Mode but advertised (help text, ⌃⌥⌘N). After a panic, the only ways out of Idle are a preset or `R` |
| U8 | `OperatorView.swift:145`, `AppModel.swift:996` | Only the last message is shown, so FAIL lines get hidden, and `store.lastError` is re-posted at 4 Hz |
| U9 | `AppModel.swift:837-850`, `AutoPilot.swift:279-282` | `applyAuto` never resyncs auto-pilot with what is live, and deferred FX survive a panic |
| U10 | `MIDIMapping.swift:190` | Learn binds the first CC from any source; the FLX4 jog during soundcheck can win |
| U11 | `AppModel.swift:469-474` | MIDI scene parameters create phantom MANUAL rows for parameters the scene doesn't have |
| U12 | `AudioAdapter.reconfigure` (`stopTimeout: 3`), `AppModel.swift:333` | A profile switch can exceed the 2 s target, and `setRig` is ignored silently in Show Mode |
| U13 | `GlobalHotKeys` | ANSI key codes, so the labels are wrong on AZERTY |
| T1 | `MediaFixtures.swift:10/18/22`, `RkbxTests.swift:834/854` | The shared temp cache uses only an in-process lock, and the fixed UDP ports collide across concurrent test runs |
| T2 | `EngineTests.swift:232/236`, `MediaLifecycleTests.swift:279` | Assertions after a fixed sleep; poll with a deadline instead |

### Nits
- `HostTime.host(seconds:)` (`Sources/VisCore/HostTime.swift:19`) traps on +inf or overflow. All current callers are safe; make it saturate (three reviewers flagged this).
- `ClockRecorder.swift:123`: `loadUnaligned` into enums and Bools is undefined behaviour on a corrupt file (dev only).
- `Scene.swift:122`, `RenderEngine.swift:514`: `MTLRenderPassDescriptor()` per encode or on the skip path. Cache them.
- `RenderEngine.swift:597`: `time` wraps every 3600 s, so time-driven scenes jump once an hour (known).
- `RenderEngine.swift:849`: `pendingRetire` can grow past 64 (bounded, counted).
- `Engine.metal:222/229`: the strobe bucket count saturates at 31, which only matters above ~141 Hz with strobe on.
- `Engine.metal:418, 512-518`: float footprint sums are exact only below 2^24 px (fine up to 5K).
- `CodeRainReverseTests` stacked test: 640×480 at 60 Hz only, and it omits Feedback Zoom, which sits in the app chain. Its temp folders are never removed.
- `AudioEngine.swift:126`: the ring is `* 2` for mono samples, so 5.9 s instead of the documented 2 s.
- `KickTransientDetector.swift:269/343`: `[BiquadFilter]` costs ARC per hop (analysis thread, acceptable).
- `Contracts.swift:205`: `ClockState.phase` is NaN when `quantum == 0`.
- `ShowControlPolicy.swift:75`: the PANIC help text mentions a "clock guard reset" that doesn't exist (`resetGuard` is a no-op at `ClockArbiter.swift:377`).
- `main.swift:88`: no Edit menu, so ⌘C/⌘V/⌘A don't work in the preset name fields.
- `Checklist.swift:191`: dead ternary (`"Configured" : "Configured"`).
- The save debounce restarts on every change, so a long knob turn postpones saving indefinitely. Add a 5 s max-latency flush.
- Blackout is not restored after a crash. Confirm this is intended.
- `test.sh:11` misses the `--scratch-path=` form. `run-tap.sh:7` fails silently. `clock-survey.sh:21` hard-codes `VIS_TRACK_BPM=150`. `kick-plot.py` crashes on an empty CSV. A relative `--out` in `make-app.sh` lands inside iCloud.
- Env-gated tests use `guard … else { return }`, so they report "passed" instead of "skipped" (`KickRealProxyTests.swift:108/114/128`, `KickEvalTests.swift:79`, `FaceOnKickTests.swift:211`, `SceneHarnessTests.swift:229`).
- `Support.swift:71`: `tempDir()` is never cleaned up. `EngineTests.swift:102` has a weak assertion.
- `Info.plist`: the capture usage string mentions only rekordbox, but the Listening rig taps browsers and Spotify too.

---

## 3. What is solid (checked, no action)
- **Crash safety:** no trapping constructs in runtime code. Integer conversions are clamped. Show files are written atomically, decoded leniently, migrated v0→v2, and corrupt files are moved aside.
- **Audio IO thread:** reached through `Unmanaged`, with no allocation, locks or logging. Samples are sanitised. Contexts are freed only after quiescence plus a 2 s graveyard. `AudioDeviceStart` runs off-thread with a timeout and a CAS (§3a). The tap is per-device and non-mixdown, the master is FLX4 ch 1/2, and the cue channels can't be selected. Listeners plus a poll rebuild the session on unplug or a 44.1↔48 k change.
- **Lock-free core:** `SPSCFloatRing`, `SPSCQueue`, `TripleBuffer`, `AtomicSnapshot` and the `CaptureTimeline` seqlock all use correct acquire/release ordering.
- **Clock:** the visual beat is monotonic, each source change is slewed at ±8 %, only whole-beat forward skips happen, and there is a non-finite guard. The OSC parser is fully bounds-checked and fuzz-tested. The rkbx socket is loopback-only with clean restart.
- **Doc numbers match the code:**
  - Tempo prior 120–220 (`.hardcore` 150–260); clock fold 110–220 (`rekordboxHardcore` 150–260); Listening 90–180 in both.
  - Kick shape 2.5 / 4.0 dB; `flashThreshold` clamped 0.02–0.1.
  - Bouncing Face speed ≤ 0.6, logo area ×0.6.
- **Render:** the display link attaches only after the window is visible and stable, with a watchdog. Nothing is allocated or compiled per frame. Waits are bounded. Scene swaps are quantised with caps. The degrade order is resolution → quality → post-FX. Output hot-plug is debounced, and the drawable uses the panel's native pixels with nearest filtering.
- **Flash limiter:** all 9 invariants pass:

  | # | Invariant |
  |---|---|
  | 1 | WCAG general and red flash on linear sRGB, with margins |
  | 2 | Per pixel over 1.1 s, footprint-weighted, 25 % area, 3/s |
  | 3 | Nearest-texel final pass is the only scaling (except F1 above) |
  | 4 | Output formats bgra8/rgba8 only |
  | 5 | A timed-out resolution wait only dims |
  | 6 | Threshold can only tighten |
  | 7 | Strobe allowed is never persisted and is off at launch and after a panic |
  | 8 | Every `kickHitSnaps` effect is in the stacked test (0.190 / 0.232 measured) |
  | 9 | Variable frame rate is handled on reading the code (no jitter test) |

  Shaders compile with `mathMode: .safe`, `vis_display_clamp` maps NaN to black, and divisors and reads are guarded.
- **Show Mode:** a single policy table, `.latencyCritical` plus `.idleDisplaySleepDisabled`, quit refused, cursor hidden on outputs, MIDI-learn disarmed. MIDI is truly read-only (input port only).
- **Privacy:** no private photo is tracked, in history or bundled. The only VisEngine resources are `Shaders/` and `Images/idle-logo.png`.
- **Package:** Swift 6 language mode (full strict concurrency) for every non-spike target.

---

## 4. Test coverage against CLAUDE.md §8

| Risk | Status |
|---|---|
| Offline determinism | Partial: run-to-run within one process only. **No stored golden frame hashes or feature vectors** |
| Link peer drop | Covered (arbiter level) |
| Audio device dies mid-stream | **No test** (every test `makeSource` returns nil; there is no source that dies mid-stream) |
| `AudioDeviceStart` permission hang | **No test** |
| MIDI clock stop | N/A (no MIDI-clock receiver; Ableton parked). `MIDIInput` has **no test** (see S4) |
| Sample rate 44.1↔48 k | Partial: triggered by hand; the HAL listener path is untested |
| Display hot-plug | Logic only; nothing drives `CAMetalDisplayLink` or NSScreen |
| rkbx dropout / bad data | Covered (~30 tests), but not S1 (mismatch across a fit restart) or S6 (large step while driving) |
| **4 h soak** | **No test** |
| GPU overload / degrade ladder | Covered |
| Thermal step-down | Measured only (VIS_PERF); no policy test |
| Relaunch < 3 s | Restore logic covered; **time not measured** |
| Instrumentation | **No `os_signpost` anywhere**, so §8's "Instruments data" can't yet be produced cleanly |

---

## 5. Could not be verified here (needs the rig)
1. **HDMI flash-limiter clearance** (CLAUDE.md §1b): the `log show … category == "output"` check for native drawable pixels and `mag/min nearest`, with no "scaled mode" warning. Plus the TV/projector residuals.
2. **A3:** whether the tap aggregate changes the FLX4's buffer size under rekordbox.
3. **Real-audio clock behaviour:** FLX4 master recordings through `Scripts/clock-survey.sh`. The off-beat-lock risk after lowering the kick thresholds. The open "DJ mode finds fewer kicks than Listening" report.
4. **P2:** whether the TCC grant survives an ad-hoc rebuild.
5. **A2:** whether the KeyPath is constant-folded in the release build (needs disassembly).
6. **Instruments data** for the frame budget and a 4 h soak (memory flat, maximum frame time).
7. **rkbx_link setup** after the rekordbox re-sign: login, Hardware Unlock, USB library and the process tap.

---

## 6. Doc ↔ code drift
- **Uncommitted working tree:** `MediaEngine.swift:46` and `SlideScene.swift:50` now cite "FEATURES.md §5.4", which exists only in the uncommitted FEATURES.md rewrite. **Commit them together.**
  - The rewrite marks C8 "Done – open items (HDMI check)" while CLAUDE.md still says "NOT yet cleared for audiences". Keep the wording consistent until the HDMI check is done.
- **Stale kick thresholds in comments** (the code is 2.5 / 4.0 dB): `BeatTracker.swift:77-79, 190-191, 222-224, 352, 357, 429`; `Contracts.swift:82, 96, 103, 146-147, 166` (still 6.5 / 4 dB).
- `Contracts.swift:15` says `audioBPM` is "40–300", while `:65` and the code say 60–260.
- `ClockSettings.swift:35` says rekordbox is "tuned for 150–260" (now 110–220).
- These comments still say rkbx must agree with audio, which is stale since `rkbxTrusted`: `ClockSettings.swift:188-189` and `ClockArbiter.swift:601`.
- `VisSync.swift:8-9`: the rekordbox chain omits rkbx.
- CLAUDE.md §2 says trusted rkbx "drives as soon as healthy". The code adds a 0.3 s health hold, and 1.0 s after an unhealthy drop.
- CLAUDE.md lists the Ableton chain as Link → MIDI clock → …, but there is no MIDI-clock input yet (parked).
- `MediaEngine.swift:25-28` says the 720p default is a user decision, but the app uses 1080p (E2).
- CLAUDE.md §1b says "the operator's flashThreshold": no UI, MIDI or show-file path sets it.
- `Controls.swift:94` says strobe raises only the full-field cap; it also raises the per-pixel budget.
- `PreviewOutput.swift:17-18` says the preview is "exactly what the audience sees" (it is a 480×270 downscale).
- `RenderEngine.swift:172` vs `:174`: limiter state "~29 MB" vs "33 MB".
- `IdleClockDriver.swift:9` mentions `stop(completion:)` as hypothetical, but it exists.
- `MIDIInput.swift:4-7` permits allocation in the CoreMIDI callback.
- `SystemProbe.swift:58-59`: the comment about display sleep is stale (the code is better than the comment).
- `make-app.sh` usage docs still mention `.build-app`.

---

## 7. Decisions needed from you
1. **F4:** accept "per-pixel counting" as the meaning of "any region ≥ 25 %" (write it into §1b as a residual), or add an area-event counter.
2. **E2:** slide decode size, 720p (more cached clips) or 1080p (sharper)?
3. **S2:** with trusted rkbx, should "no reported BPM ever + disagrees with kick-confirmed audio for N beats" count as bad data?
4. **S5:** accept a Mutex plus allocation in the CoreMIDI callback (document it), or require SPSC?
5. **U3 / U7:** which single keys stay live in Show Mode, and should Next scene be allowed?
6. **P1 / P2:** move to a stable signing identity with Hardened Runtime now, or before the first gig?
