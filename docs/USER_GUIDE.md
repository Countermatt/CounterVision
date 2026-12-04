# COUNTERVISION — Operator Manual

> **Name:** the app is called **COUNTERVISION** (since 2026-12-04). Inside the project it is still "Visualiser": the executable, the show-file folder (`~/Library/Application Support/Visualiser/`), the bundle ID (`dev.visualiser.app`) and the log subsystem (`"Visualiser"`). That is on purpose, so the saved show and the audio permission carry over.

For the performer / operator: home use, soundcheck and gigs.
Everything here describes what the app does **today**: branch `main` at `858b481` plus the 2026-12-04 interface update (COUNTERVISION name and icon, sidebar layout, colour themes), checked against the code on 2026-12-04. Where a feature is planned but not built, this manual says so.
Developers: see [`ARCHITECTURE.md`](ARCHITECTURE.md) for how the code is built.

---

## Contents
1. [What it is, and safety first](#1-what-it-is-and-safety-first)
2. [Install and first run](#2-install-and-first-run)
3. [Rigs (where the music and the beat come from)](#3-rigs-where-the-music-and-the-beat-come-from)
4. [The operator window](#4-the-operator-window)
5. [Output (projector / TV)](#5-output-projector--tv)
6. [Visuals: scenes, palettes, effects, slides, presets](#6-visuals-scenes-palettes-effects-slides-presets)
7. [Auto-pilot and manual override](#7-auto-pilot-and-manual-override)
8. [Live controls and shortcuts](#8-live-controls-and-shortcuts)
9. [MIDI-learn](#9-midi-learn)
10. [Show Mode](#10-show-mode)
11. [Saving and restore](#11-saving-and-restore)
12. [Pre-gig checklist](#12-pre-gig-checklist)
13. [Troubleshooting](#13-troubleshooting)
14. [Not available yet](#14-not-available-yet)
15. [Notes for maintainers](#15-notes-for-maintainers)
16. [Preparing face cut-outs](#16-preparing-face-cut-outs)
17. [Recording a set for clock diagnosis](#17-recording-a-set-for-clock-diagnosis)

---

## 1. What it is, and safety first

COUNTERVISION is a real-time visualiser for macOS that you run next to rekordbox. It listens to rekordbox's **master output** (or to a browser / Spotify at home), finds the beat, and drives geometric, psychedelic and glitchy scenes, post-effects and beat-cut video/image slides on one HDMI projector or TV. **Auto-pilot** runs the show by default. Touching any control takes over only that part, and you can hand it back at any time. You control it from the MacBook screen, from global hotkeys (they work while rekordbox is in front) and from MIDI-learned controller buttons.

### Flash safety (read this before showing it to an audience)
- **The flash limiter is always on.** If flashes cover **25 % or more of the screen** (any region, not only full-screen), they are limited to **3 per second**, even when the beat is faster. The limiter dims the over-budget parts of the picture. When it does, the status bar shows **"Flash limiter dimming (recovering)"**, and after the dimming ends the message line logs "Flash limiter dimmed the output briefly (recovery)".
- **What counts as a flash:** the WCAG 2.x definition. A flash is a pair of opposite brightness changes of 10 % or more of maximum, where the darker state is below 80 %. Saturated red flashes also count. Beat pulses, slide cuts and colour changes may still follow every beat. Above about 164 BPM, a full-screen pulse only passes if its brightness swing is very small.
- **Not WCAG-compliant on area.** WCAG limits flashes to about 2.8 % of a typical screen (a 10° field of view). This app uses 25 % of the output. **Never describe the app as WCAG-compliant.**
- **"Strobe allowed" switch** (PERFORM › Master): use it only when the venue has announced strobe. It raises the 3/s cap (the area rule stays on). It is **off at every launch** and is never saved. In Show Mode you can turn it **off** but not on.
- Your own slide clips go through the same limiter, so strobe-heavy clips get dimmed.

> ⚠️ **Not yet cleared for audiences.** The limiter is finished in code, but one hardware check on the gig HDMI output is still open. With the projector / TV connected and the app running, run this in Terminal:
> ```
> log show --last 10m --predicate 'subsystem == "Visualiser" AND category == "output"'
> ```
> The `output layer:` lines must show a **drawable equal to the panel's native pixels** and `mag`/`min` **nearest**, and the status bar must show **no scaled-mode warning**. Until this passes on the gig setup, the app is not cleared for audiences. Some risks are outside the app (TV processing, scaled modes, HDR, mirroring); see the [pre-gig checklist](#12-pre-gig-checklist).

---

## 2. Install and first run

### Build and install
1. Quit COUNTERVISION if it is running (a new build is only picked up after a relaunch).
2. In Terminal, from the project folder:
   ```
   Scripts/make-app.sh
   ```
   This builds a release version and writes **`~/Applications/COUNTERVISION.app`** (signed ad-hoc). The app lives outside the iCloud-synced project on purpose: iCloud adds file attributes that break the signature, and the **audio-capture permission is tied to that signature**.
3. Start it with `open ~/Applications/COUNTERVISION.app` (or from Finder). It shows in Finder and the Dock as **COUNTERVISION**, with the logo-over-neon-spectrum icon.

> **Coming from the old "Visualiser.app"?** The rename (2026-12-04) keeps your show, presets and settings (same show file). macOS may ask for the audio permission again: if the level meter stays still, remove any old "Visualiser" entry under Privacy & Security › Screen & System Audio Recording › System Audio Recording Only, add COUNTERVISION, and relaunch.

> Rebuilding re-signs the app. After every rebuild, check that the audio level meter moves (§2, step 3 of first run). **Don't rebuild after soundcheck.**

### Permissions

| Permission | Needed for | How |
|---|---|---|
| **System Audio Recording** | Hearing rekordbox (or the browser / Spotify). **Required.** | **macOS shows no prompt.** Open System Settings › Privacy & Security › **Screen & System Audio Recording**, then add COUNTERVISION under **"System Audio Recording Only"**. Relaunch the app. Play a track and check that the level meter moves. The **Open Settings** buttons in the CHECKLIST tab and the status bar take you there. |
| Microphone | Only for the optional **backup audio input** (an audio interface). | If the backup input stays silent, the status bar says "Backup input silent (Microphone permission?)". |
| Local Network | Only for Ableton Link (Ableton profile, **parked**). Not needed for rekordbox, rkbx_link or Listening. | — |

**Silence looks exactly like a missing permission.** Until real audio has passed through, the app cannot tell the difference. It shows a **warning**, not a failure: "No audio yet, permission not verified — play a track in rekordbox…". Play a track to prove the permission.

If macOS is actually blocking the start while it waits for a permission decision, the status bar says **"macOS is waiting for a permission answer — relaunch may be required"** (red). Add the app in Settings as above, then relaunch.

### First run
1. Launch. On the very first run, the **CHECKLIST** tab opens by itself about 6 s after launch.
2. Go to **SETUP › Rig** and pick **rekordbox + DDJ-FLX4** (gig) or **Listening (Spotify / browser)** (home).
3. Play music. The level bar at the top of CHECKLIST ("Live audio level…") must move. The "System Audio Recording" item turns green.
4. Connect the HDMI projector / TV. The output appears on it automatically (see §5).
5. Work through the checklist (§4.3) until the header reads **READY TO PLAY**.

---

## 3. Rigs (where the music and the beat come from)

Choose the rig in **SETUP › Rig**. It is saved in the show file and locked in Show Mode. Switching rigs re-targets the audio capture. The visuals keep running on the internal clock while it switches. Do this at soundcheck, not mid-song.

### rekordbox 7.2 + DDJ-FLX4 (gig rig)
- **Audio:** the app taps **rekordbox's output on the FLX4** directly (a Core Audio process tap). It uses **channels 1/2 = master** and ignores channels 3/4 (headphones / cue). No extra hardware or driver is needed, and rekordbox keeps using the FLX4 normally. The master level is low, so **auto-gain** brings it up.
- **Clock:** the BPM and beat come from the **master audio**. This follows tempo faders, pitch bends, nudges and decks without LINK. **rekordbox needs no Link setup.** In beatless passages (breakdowns, intros) the clock **coasts** on the last tempo and phase, then re-locks smoothly when the kick returns.
- **rekordbox must be in PERFORMANCE mode and play through the FLX4.** The FLX4 is a Hardware Unlock controller, so plug it in **before** launching rekordbox.
- **Backup audio input (optional):** SETUP › Backup audio input. This is an audio interface fed from the FLX4 **MASTER RCA** output (Y-splitter or the venue mixer's REC out). It is used **only when the rekordbox tap is silent**. Built-in, Bluetooth and iPhone mics are never used. Use **Rescan devices** after plugging in an interface. Changing it rebuilds the capture, and the clock keeps running meanwhile.

### rkbx_link (optional, rekordbox rig only)
rkbx_link is an **unofficial third-party tool**. It reads rekordbox's memory and sends the **master deck's** BPM and beat to the app (locally, port **4460**).
- **When it runs, it is trusted:** as soon as its packets are healthy it drives the clock (badge **RKBX**), using **exactly the BPM rekordbox shows** (never doubled or halved). It does not wait for the audio to agree.
- **Consequence:** a **wrong beatgrid in rekordbox now shows on screen**. If rekordbox's grid and the audio beat disagree, you get an info line, but rekordbox keeps driving: "rekordbox grid disagrees with the audio beat, following rekordbox (check the track's beatgrid)".
- **Exception right after launch:** rkbx_link only sends rekordbox's BPM when it changes, so until you move a tempo fader (or rkbx_link restarts) the app can't check rkbx_link's data on its own. During that time, if rekordbox and the kicks disagree for 4 beats, the data is treated as bad and the audio clock takes over (warning line "rekordbox grid disagrees with the music, following the audio"). rkbx_link comes back on the next track / master deck change, or once rekordbox and the audio beat agree again for 8 beats. A track gridded at exactly half or double tempo is not affected.
- **When it stops, goes stale or sends bad data,** the audio clock takes over without a visual jump. It is never required.
- **Setup risks (test at home first):**
  - On macOS rkbx_link needs **rekordbox re-signed** (notarization removed, ad-hoc signature with get-task-allow) and **runs as root**.
  - After re-signing, check with the network off: rekordbox login, FLX4 Hardware Unlock / PERFORMANCE mode, USB library access, and that COUNTERVISION still hears rekordbox.
  - **Any rekordbox update undoes the re-sign** and may break rkbx_link. Turn off rekordbox auto-update and keep the notarized rekordbox.app so you can go back to it.
  - It has not yet been tried with a real rkbx_link in this app.

### Listening rig (home)
- **SETUP › Rig › Listening (Spotify / browser).** Captures music from Chrome, Safari, Firefox, Edge, Brave, Arc, Opera, Vivaldi and the Spotify app. It follows whatever the Mac currently plays through (speakers, headphones, AirPods).
- Audio clock only (no rkbx_link), tempo range **90–180 BPM**. There are no FLX4 / rekordbox checks. It needs the same System Audio Recording permission.
- This is not a gig profile.

### Ableton Live 12 + APC40 mk2
**Parked.** It is not offered in the Rig selector. Link, MIDI clock, Max for Live / OSC and APC40 mappings are not available for now.

### Tempo range and the half-tempo trade-off
- In the rekordbox rig the audio clock expects about **110–220 BPM**. A 130 BPM house/techno track reads 130, not 260.
- **Accepted cost:** hardcore **above ~220 BPM can read at half tempo**. The visuals then land on every other kick. The phase is still right, so this is usually acceptable. Tap tempo does not override a locked audio clock (see §8.2).
- With rkbx_link running, the BPM is exactly rekordbox's, whatever the tempo.

---

## 4. The operator window

The window fills the MacBook screen.
- **Left sidebar**, from top to bottom: the COUNTERVISION name and the current rig; the three tabs **PERFORM**, **CHECKLIST**, **SETUP** (in Show Mode only PERFORM is available); the **status** cards **Clock**, **Audio** and **Output** (§4.1; called "the status bar" in this manual); the **ENTER SHOW MODE** button (bottom).
- **Main area:** the current tab. A red **OUTPUT STALLED** or white **BLACKOUT** badge appears across its top when active.
- The **message line** (bottom). It shows the latest message (green / blue / orange / red dot) and, on the right, the last MIDI message received from a mapped control.

Nothing pops up during a show. Errors and notices go to the status bar and the message line.

Status colours: **green** = OK, **blue** = info, **orange** = warning, **red** = fail. They are the same in every colour theme (§4.4). The theme only changes the surfaces and the accent colour of selected / active controls (magenta in Neon, light grey in Graphite, green in Matrix).

Active controls (the current scene, palette, FX that are on, BLACKOUT…) are shown with a coloured border, coloured text and a faint glow, never a large bright fill, so the screen stays dark in the booth.

### 4.1 Status bar (sidebar status cards)

**Clock card**
- A **source badge**, the **BPM** (`---.-` when no output is running) and a **phase meter** below them: four cells, the current beat lit (the downbeat in the bright highlight colour, other beats in the darker accent).

| Badge | Meaning |
|---|---|
| `AUDIO` | Following the beat found in the audio |
| `RKBX` | Following rekordbox's master deck through rkbx_link |
| `TEMPO` | Following the audio's **tempo only**: right speed, own phase. Tap to sync |
| `COAST` | No beat right now (breakdown, silence): carrying on at the last tempo |
| `TAP` | Following your tap tempo |
| `INTERNAL` | Internal clock, no live reference |
| `LINK` | Ableton Link (Ableton profile, parked) |

- **Clock line** (shown when it isn't plain "locked"):

| Text | Meaning / what to do |
|---|---|
| `AUDIO 174.0 BPM (locking)` / `(locking: tempo change \| double/half tempo \| new beat grid \| confirming kicks)` | Beat found, the clock is confirming it. Wait a few bars |
| `Following tempo 174.0 BPM (beat not confirmed) — tap to sync` | Tempo-only mode (soft or masked kicks). Tap along to set the phase |
| `Beat found but not confirmed — tap to sync` | Kick confirmation stuck for more than 8 s. Tap |
| `Coasting 12 s at 174 BPM` | Normal in breakdowns |
| `Coasting … — audio lost` | Coasting because the capture died, not because of a breakdown. Check the audio column |
| `Coasting … — no beat: music stopped or audio tap lost?` | Coasting for more than 60 s |
| `Coasting … — beat found, <reason> not confirmed: tap to sync` | Coasting for more than 60 s while a beat is there. Tap |
| `REKORDBOX 174.0 BPM (master deck, verified)` | rkbx_link drives and the audio agrees |
| `REKORDBOX 174.0 BPM (master deck, not confirmed by audio)` | rkbx_link drives with no kick-confirmed audio grid to check it against |
| `No audio for the beat tracker` | No usable audio |
| `Internal clock` | No source |
| `Clock paused (no output running)` | No output display; the clock shows as paused |

- **rkbx_link lines** (rekordbox rig; never shown just because rkbx_link isn't running):
  - `rkbx_link port 4460 in use`: another app holds the port. Quit it. The audio clock still works.
  - `rekordbox grid disagrees with the music, following the audio`
  - `rekordbox grid disagrees with the audio beat, following rekordbox (check the track's beatgrid)`
  - A grey diagnostics line while packets arrive, e.g. `rkbx: 155.0 BPM · 60 Hz · offset +12 ms · deck 1`.

**Audio card**
- Level meter: accent colour when the level is fine, amber when very low, red near clipping.
- Audio health line:

| Text | Severity | Meaning |
|---|---|---|
| `Audio OK` | OK | |
| `Starting audio capture…` | info | |
| `No audio yet, permission not verified — play a track in rekordbox (…)` | warn | Silence since launch: either nothing is playing or the permission is missing |
| `rekordbox silent (if music is playing: check System Audio Recording permission)` | warn | |
| `rekordbox not running (or not playing yet)` | warn | |
| `DDJ-FLX4 not found — check USB` | fail | |
| `macOS is waiting for a permission answer — relaunch may be required` | fail | See §2 |
| `On backup input (tap silent)` | warn | Using the audio interface |
| `Audio controller not responding` | fail | Capture wedged |
| `Audio capture failed (<code>)` | fail | |
| `Audio stopped` | warn | |
| `Audio features unavailable (reader slots full)` | fail | |

  The Listening rig uses matching wording ("Browser / Spotify silent…", "No browser / Spotify audio yet: press play", "No sound output device").
- Backup input lines: `Backup input enabled but no device chosen`, `Backup input device missing`, `Backup input silent (Microphone permission?)`.
- **Kick pitch drop** readout, e.g. `Kick pitch drop (all kick-band hits): median 8.4 dB · p10 6.1 dB · 94 % shaped (32) · thresholds 2.5 / 4.0 dB`. This is a tuning aid for the developers. Note the numbers when the clock struggles on a track.
- **Open System Settings** button when the permission may be missing (hidden in Show Mode).

**Output card** (render)
- `60 fps · frame p99 … ms · GPU p99 … ms · missed N`. Turns orange when GPU p99 is above 90 % of the frame budget, or frame p99 is above 1.5× the budget.
- `Render 1920×1080 · flash area 12 % · <display name>`: the size actually rendered, the area currently flagged by the flash limiter, and the output.
- `Output not running`: no output display.
- `OUTPUT STALLED — recovering` (plus a big red **OUTPUT STALLED** badge): frames stopped arriving. The watchdog restarts the display link.
- **`RENDER THREAD WEDGED — relaunch the app`** (red): every frame has been rejected for more than 2 s and the watchdog can't fix it. **Quit and relaunch** (exit Show Mode first, see §10).
- Output pixel lines:
  - `Output display is in a scaled mode — set native resolution (flash limiter accuracy)`: **red on the audience output.** Fix it before the show (§5).
  - `Output display may not be at native resolution — check System Settings › Displays (flash limiter accuracy)`: orange.
  - `Output drawable doesn't match the display's pixels — re-syncing (flash limiter accuracy)`: usually goes away by itself. If it stays, unplug and replug HDMI.
- `Flash limiter dimming (recovering)`: the limiter is dimming for up to ~1.1 s.
- `Resolution change waits for flashing to settle`: the automatic quality scaler is holding a resolution change.
- Thermal: `Thermal OK` / `Thermal fair` / `HOT: quality reduced` / `CRITICAL HEAT`. Power: `AC power` / **`ON BATTERY`** (red).
- A big **BLACKOUT** badge while blackout is on.

### 4.2 PERFORM tab
- **Top of the main area:** **Output preview** (shows what the output shows; "No output display: preview starts with the output" without a display) next to **Scene** (§6).
- **Below:** **Palette**, **Post-FX**, **Slides** (§6).
- **Right column:** **Master** (§8) pinned at the top, so blackout, freeze, panic and tap never scroll away; below it (scrolling) **Presets**, **Auto-pilot**, **<scene> parameters**, **Face on Kick**, **Bouncing Face**.
- Every auto-pilot-driven panel shows an **AUTO** (auto-pilot in charge) or **MANUAL** badge.

### 4.3 CHECKLIST tab
The header reads one of:
- **READY TO PLAY**: nothing blocks and audio has been proven.
- **READY — audio not verified: play a track** (Listening: "…play something"): nothing blocks, but no audio has passed through the tap yet, so the permission is unproven. Orange, never plain READY.
- **NOT READY YET**: at least one required item is red.

The checklist is information only: nothing (Show Mode included) is blocked by it. It opens by itself after launch only on the first run, or when the audio permission is positively failing.

| Item | Green when… | Notes |
|---|---|---|
| System Audio Recording | audio from rekordbox (or the browser) has been received | Orange while unproven, red when macOS is blocking the start |
| DDJ-FLX4 connected | MIDI port or audio device found | rekordbox rig only |
| rekordbox playing | master audio present | Red if rekordbox isn't running. Listening: "Music playing" |
| Beat locked | the clock follows the master (or rekordbox's master deck) | Orange "Following tempo only — tap to sync"; blue "Waiting for music" / "Locking onto the beat…" |
| rkbx_link (master-deck tempo, optional) | receiving and agreeing | Optional; never blocks READY |
| Output display | fullscreen on an external display | Orange = test window on the MacBook; red = none |
| Output display at native resolution (no scaled mode) | output pixels = panel pixels | Detected. **Open Displays** button |
| Display mirroring off | not mirrored | Detected |
| TV / projector: PC or Game mode, "Just Scan" | you pressed **Done, checked** | Manual |
| Projector keystone off | you pressed **Done, checked** | Manual |
| HDR off | you pressed **Done, checked** | Manual; turns orange by itself if macOS reports HDR on the output |
| Power adapter | on AC | Red on battery |
| Temperature | normal | |
| Focus / Do Not Disturb | you pressed **Done, it's on** | Reminder; resets every launch |
| Backup audio input (optional) | configured and working | Optional |

The manual confirmations reset at **every launch** and whenever the output moves to a **different display**. Replugging the same display keeps them.

### 4.4 SETUP tab (locked in Show Mode)
- **Colour theme**: **Neon** (magenta / deep purple, default), **Graphite** (black / grey) or **Matrix** (green on black, monospaced text). Operator window only; the audience output is not affected. Status colours (green OK, blue info, amber warning, red fail) are the same in every theme. Remembered on this Mac, not in the show file.
- **Rig** (§3)
- **Kick detection (visual triggers)** (§6.4)
- **Output display (remembered by display ID)** (§5)
- **Backup audio input (optional)** (§3)
- **Global hotkeys (work while rekordbox is in front)** (§8.3)
- **Keyboard (when COUNTERVISION is the frontmost app)**: the key table (§8.1)
- **Slide decks** (§6.5)
- **Face on Kick photos** (§6.4)
- **MIDI mapping** (§9)

---

## 5. Output (projector / TV)

### Choosing the display
SETUP › **Output display (remembered by display ID)**:
- Click a display to use it. The choice is remembered **by display ID**, so it comes back after unplug/replug and at the next venue with the same screen.
- **Automatic (first external display)**: use whichever external display is connected.
- **An external display always wins.** The full-screen output **never** goes on the MacBook screen. Clicking the MacBook screen (or ticking **"Test window on the MacBook screen while no external display is connected (this session only)"**) opens a normal 960×540 test window instead. The test window is not saved and goes away when an external display appears.
- If the output display is unplugged, the output is hidden immediately (it never jumps onto the MacBook screen over rekordbox). It comes back when you replug.
- The output window is borderless, above everything, on all Spaces, never takes keyboard focus (rekordbox and the operator window keep it), and **hides the mouse cursor** over it.
- Display sleep and App Nap are prevented while an output is running.

### Resolution
- The app renders at **up to 1080p internally**. On a 4K screen the 1080p picture is upscaled (nearest-neighbour) to the screen's **native pixels**, so the flash limiter sees exactly what is shown.
- Under heavy load the automatic quality scaler lowers the internal resolution rather than dropping frames. The render column shows the size actually rendered.

### Display settings to use
- **Native resolution** in System Settings › Displays. No "looks like" scaled modes; an exact 2× HiDPI mode is fine. A scaled mode is a red status line on the audience output.
- **Extended display**, not Mirror.
- **HDR off**, both in System Settings › Displays ("High Dynamic Range") and on the TV / projector.
- On the TV / projector:
  - picture mode **PC** or **Game**;
  - overscan off ("**Just Scan**", "Screen Fit", "1:1");
  - motion smoothing / interpolation off, dynamic contrast / local dimming off, sharpening off;
  - **keystone and digital zoom off**: move or tilt the projector instead. The app has no keystone / corner-pin yet.

---

## 6. Visuals: scenes, palettes, effects, slides, presets

All of this is on the **PERFORM** tab. In Show Mode these panels are locked; use **presets** (§6.6) or **Next scene** (N / →) to change the look.

### 6.1 Scenes
Click a scene to switch. A manual switch **cuts on the next beat**. Each button shows its energy rating, which the auto-pilot uses. **N** or **→** goes to the next scene in list order (also in Show Mode).

| Scene | Energy | Look | Parameters (sliders in "<scene> parameters") |
|---|---|---|---|
| Sacred Geometry | 55 | Wireframe polyhedra that fold, multiply and snap on the kick; includes the 3D COUNTERMATT logo shape | shape (7 steps, last = Auto), speed, fold, copies, kickSnap, glow, lattice, acidWarp, hue |
| Kaleido Fractal | 40 | Psychedelic kaleidoscope warped by the 303 acid line | segments, rotateSpeed, zoom, complexity, acidWarp, colourCycle, kickPunch, brightness, hue |
| Glitch | 90 | Pixel sorting, slices, datamosh smears on snares and fills. Uses the slides as input when slides are on | style, glitch, slice, sort, mosh, blockSize, calm, acidWarp, hue |
| Geometric Tunnel | 70 | Fly-through, speed locked to BPM | sides, speed, phraseBars, lineWidth, panels, acidTwist, kickPulse, fog, hue |
| Sacred Logo | 50 | The COUNTERMATT symbol as a glowing wireframe; the kick sends burst rings | kickSnap, glow, hue, logo size |
| Idle | silence | Slow background with the COUNTERMATT logo. Auto-pilot uses it after 6 s of silence; PANIC switches to it | brightness, drift, density, hue, logo, logo size |

Moving a parameter slider makes that parameter **MANUAL** (badge "M").

### 6.2 Palettes
**Acid neon**, **UV / black-light**, **Monochrome techno**, **High-contrast B/W**. Click to switch.

### 6.3 Post-FX
Toggle any combination: **Chroma Split**, **Slice Shift**, **VHS**, **Kaleido Mirror**, **Invert on Kick**, **Feedback Zoom**, **Code Rain**, **Face on Kick**, **Bouncing Face**.
Only Face on Kick and Bouncing Face have operator sliders (their own panels). The other effects use their built-in settings.

### 6.4 Kick effects

| Effect | What happens |
|---|---|
| **Invert on Kick** | Inverts a region on **every kick hit**, including double kicks and rolls (at least 0.11 s apart), each time away from the previous region |
| **Face on Kick** | Pops a face photo on every kick hit (same spacing). Visible about 0.5 s, then a fast fade; placed away from the previous one; a face only comes back after 20 others |
| **Code Rain** | Falling glyph columns locked to the beat. Random columns **reverse** (fall upward) for 3–10 kicks |
| **Bouncing Face** | One face (or your logo) glides diagonally and bounces off the edges, a different face at every bounce, and grows a little on each kick |

**Face on Kick panel** (PERFORM, right column):
- **Opacity**: independent of master Intensity.
- **Size**: 4–20 % of the screen, capped for flash safety.
- **Rotation**: Off / ±15° / 0–360°.
- Opacity and Size also apply to Bouncing Face.

**Bouncing Face panel:**
- **Speed**: 0.03–0.6 screen heights per second.
- **Use my logo (white)**: the COUNTERMATT logo instead of the faces.

**Face photos: SETUP › Face on Kick photos.**
- Click **Choose folder…** (or drop a folder on the panel). Use **Reload** after changing the folder's contents, and **Clear** to remove it.
- Formats: PNG (transparent cut-outs look best), JPG, HEIC, TIFF, WebP. Up to 200 photos. Files still in iCloud (not downloaded) are skipped. Skipped files are listed.
- Photos load last after a launch.
- With no folder chosen, Face on Kick shows nothing.
- To make transparent cut-outs from ordinary photos, see [§16](#16-preparing-face-cut-outs).
- **Privacy:** the effect reads **the folder you choose, at runtime**. The photos are never bundled into the app and never committed to git.

**Stacking and flash safety:** Invert on Kick + Face on Kick + Code Rain + Bouncing Face all together, at the fastest kick rate, stay under the flash limit, so they are never dimmed.
- **Exception:** in **logo mode**, Bouncing Face above 0.2 screen heights/s (roughly the first third of the Speed slider), with the whole stack running during rolls, makes the limiter **dim briefly**. This trade-off is accepted. On its own, the logo never needs the limiter.

**Kick detection (SETUP › Kick detection (visual triggers))** chooses which detector drives these visual kick hits. The beat clock always uses Classic.

| Option | Behaviour |
|---|---|
| **Classic** (default) | The beat clock's kick detector plus roll hits |
| **New** | New kick-transient detector: slightly more kicks on the beat; weaker on side-chained subs |
| **Classic + New** | Every Classic hit plus kicks only the new one found. Catches the most kicks (≈ 11 % more beats hit), but more hits off the beat |

Changing it rebuilds the audio engine (a moment of coasting). If rekordbox in DJ mode seems to miss kicks, try **Classic + New**.

### 6.5 Slides (beat-cut video / image decks)
**Add a deck: SETUP › Slide decks**
1. Click **Add folder…** (several folders at once are OK) or drop folders on the panel.
2. Each deck shows "N slides (M videos)", any skipped files, or an error.
3. Formats: video **mp4, mov, m4v**; images **jpg, jpeg, png, heic, heif**.
4. Tip: short **1–5 s** clips in **H.264 / HEVC / ProRes 1080p** cut fastest.
5. Use **Remove** to drop a deck.

**Play: PERFORM › Slides**
- **SLIDES ON / OFF**: needs at least one deck.
- **Deck buttons**: pick the live deck. A deck is clickable once it has loaded.
- **Cut**: `¼ beat`, `½ beat`, `beat`, `2 beats`, `4 beats`, `bar`, `phrase`. Fast cuts still go through the flash limiter.
- **Mix**: how the scene combines with the slides underneath. **Slides only**, **Screen** (default), **Add**, **Multiply**.
- `cut misses N` (orange) counts cuts that couldn't land on time.
- Slide order is **random without repeats**. There is no order picker in the UI.
- The auto-pilot never turns slides on. Once they are on, it picks **decks** and **cut modes**. Calm energy gets 4 beats / bar / 2 beats, medium gets 2 beats / beat, high gets beat. ½ beat is only used at the very top of energy and chaos.

### 6.6 Presets (saved looks)
A preset stores the **look**: scene, palette, enabled effects, all scene and effect parameters, and the slides setup. It never stores the live controls (master brightness / intensity / speed, blackout, freeze, strobe), and a recall doesn't change them.
- **Save:** type a name (optional; empty = "Preset N", max 40 characters), then **Save current look** (or press Return). Up to 64 presets.
- **Recall:** click its name. **This works in Show Mode too.** The scene cuts on the beat. A recall counts as a manual change: scene, palette, FX and the preset's parameters are held for the override time (§7).
- **Slots 1–8** (the number left of the name): recall with global hotkeys **⌃⌥⌘1…8** (also while rekordbox is in front) or a MIDI-learned **Preset 1…8**. Move a preset with **▲ / ▼** to change its slot.
- **Rename**, **Update** (overwrite with the current look) and **Delete** (asks for confirmation) are locked in Show Mode.
- Content that was renamed or removed since the save is skipped on recall.

---

## 7. Auto-pilot and manual override

The auto-pilot is **on by default**. It changes scenes, palettes, effects, scene parameters and (when slides are on) decks and cut modes:
- **On phrase lines.** The phrase is 16 bars at medium chaos, 32 at low chaos (≤ 0.25) and 8 at high chaos (≥ 0.75). Changes land on the bar line, as hard cuts, wipes or crossfades.
- **On drops** (energy back after a breakdown): a new look, cut on the beat.
- **In breakdowns**: drops the high-energy effects.
- **After 6 s of silence**: crossfades to **Idle**. When the music returns, a new look is cut on the beat.
- **If the audio capture dies** (not silence): it **holds** and shows "Auto-pilot holding: no audio capture (not silence)".

**Auto-pilot panel**

| Control | What it does |
|---|---|
| **AUTO-PILOT ON / OFF** (key **A**) | Master switch. When off, every badge shows MANUAL |
| **RESUME AUTO** (key **⇧R**) | Hands **everything** back to the auto-pilot **and turns it on** if it was off |
| **Energy** | Calm (0) … wild (1): which scenes, effects and palettes it picks. Nudged by the music's energy. Default 0.6 |
| **Chaos** | How often and how much it changes (phrase length, transition style, number of parameters moved). Default 0.4 |
| **Manual returns to auto after** | 8 / 16 / **32** (default) / 64 bars / never |
| **Auto-pilot may use…** | Tick boxes per scene, effect and palette. Unticked = auto-pilot never picks it (an unticked effect is dropped at its next FX change). You can still pick it by hand |
| **Aspect rows** | Scene, Palette, FX, Slides and any manual scene parameter, each with an AUTO / MANUAL badge, the **bars left** before auto takes it back, and a **Resume** button |

**What makes an aspect MANUAL**
- Picking a scene, N / →, a palette, toggling an effect, moving a scene-parameter slider (on screen or by MIDI), choosing a slide deck or cut mode, recalling a preset.
- Only that aspect is taken over. The rest stays on auto.
- Not tracked by the auto-pilot: slides on/off, slide mix, the master controls, and the Face on Kick / Bouncing Face sliders (the auto-pilot never changes them).

**PANIC and auto-pilot:** PANIC turns the auto-pilot **off** so nothing comes back by itself. **⇧R** (or RESUME AUTO) turns it back on. That is why resume needs Shift: a stray R must not undo a PANIC.

---

## 8. Live controls and shortcuts

### 8.1 Keyboard (COUNTERVISION is the frontmost app)

| Key | Action | Show Mode |
|---|---|---|
| **B** | Blackout on / off | ✅ |
| **F** | Freeze on / off (holds the current picture) | ✅ |
| **⇧P** | **PANIC**: blackout, Idle scene (immediate), all FX off, freeze off, strobe off, auto-pilot off | ✅ |
| **N** or **→** | Next scene (cuts on the beat) | ✅ |
| **Space** or **T** | Tap tempo | ✅ |
| **[** / **]** | Nudge the beat −10 / +10 ms | ✅ |
| **A** | Auto-pilot on / off | ❌ locked |
| **⇧R** | Resume auto (all aspects; turns auto-pilot back on). **Plain R does nothing.** | ✅ |
| **⌘⇧S** | Show Mode on / off | ✅ |
| **⌘Q** | Quit (refused in Show Mode) | — |
| **⌘1** | Window › Operator Window (bring it back) | — |

- **Esc is deliberately not panic** (it gets pressed by reflex). Plain **P** does nothing.
- Key auto-repeat is ignored. While you type in a text field (preset name), letters go to the field.

### 8.2 Master panel, tap and nudge
- **BLACKOUT / FREEZE / PANIC** buttons (same as the keys). After PANIC, turn blackout off (**B**) to see the Idle scene.
- **Brightness**: master brightness. If it was saved below 5 %, a warning appears at launch ("the output will look black").
- **Intensity**: 0.5 = neutral. Scales the reactive parameters (kick punch, glitch amount…) from ×0 (left) to ×2 (right).
- **Speed**: 0.5 = neutral. Scales speed / drift parameters the same way.
- **TAP** (Space / T):
  - Tap along with the kick. The tempo is the average over the current run of taps. A pause longer than 2 s starts a new run, and a tap more than 40 % off restarts it. Each tap also says "this is the beat".
  - **Tap only takes over when no live source is driving**, i.e. when the badge shows **TEMPO**, **COAST** or **INTERNAL**. The badge then shows TAP until the audio (or rkbx_link) locks again.
  - While the badge shows **AUDIO** or **RKBX**, tapping changes nothing. Use nudge instead.
- **◀ −10 ms / +10 ms ▶** ([ / ]): shift the visual beat earlier or later. The offset adds up (up to ±500 ms), applies to every clock source, and stays until you relaunch the app. Nothing resets it to zero except a relaunch or pressing the other way.
- **Strobe allowed (venue announced strobe)**: see §1.

### 8.3 Global hotkeys (work while rekordbox is in front)
These need no Accessibility permission. Configure them in SETUP › **Global hotkeys**: enable/disable each one, pick the modifier set (**⌃⌥⌘**, **⌃⌥**, **⌃⇧⌘** or **⌥⇧⌘**) and the key.

| Default | Action |
|---|---|
| ⌃⌥⌘B | Blackout |
| ⌃⌥⌘F | Freeze |
| ⌃⌥⌘P | PANIC |
| ⌃⌥⌘T | Tap tempo |
| ⌃⌥⌘N | Next scene (works in Show Mode) |
| ⌃⌥⌘A | Auto-pilot on/off (locked in Show Mode) |
| ⌃⌥⌘1 … ⌃⌥⌘8 | Recall preset 1…8 |

- A combo shown in red with "**unavailable**" is taken by another app or clashes with another binding. The message line also lists them ("Hotkeys not available: …").
- **Reset to defaults** restores the table above.
- There is no global hotkey for nudge, resume auto or Show Mode.

### 8.4 Freeze, blackout, PANIC: which one?
- **Freeze**: the picture stops; the music keeps going. Good for a dramatic hold.
- **Blackout**: black screen, everything keeps running behind it. Press again to come back exactly where you were.
- **PANIC**: something is wrong (bad look, too much flashing, a weird state). Black screen, safe Idle scene, effects / strobe / auto-pilot off. Recover with **B** (to see Idle), then pick a preset or press **⇧R** to give it back to the auto-pilot.

---

## 9. MIDI-learn

The app **only listens** to MIDI. It never sends anything to the controller, so rekordbox keeps full control of the FLX4. Map only controls you don't need in rekordbox, or controls whose double use is fine.

### Map a control (SETUP › MIDI mapping; not in Show Mode)
1. Click a target. The panel shows "Waiting for MIDI → <target>" (**Cancel** to stop).
2. Move the knob / fader, or press the pad / button on the controller.
3. The message line confirms "Mapped <control> → <target>". The binding appears next to the target (e.g. `DDJ-FLX4 ch1 CC 19`).

One control drives one target, and one target has one control: re-learning replaces the old binding.

**Targets:**
- Master brightness, Master intensity, Master speed
- Auto-pilot energy, Auto-pilot chaos
- Actions: Tap tempo, Blackout, Freeze, PANIC, Next scene, Next palette, Resume auto, Auto-pilot on/off, Preset 1…8
- `Scene · <parameter>`: acts on that parameter of **whichever scene is live** (e.g. `Scene · hue`)
- `FX · <effect>`: toggles an effect

### How controls behave
- **Knobs / faders (CC)** use **soft takeover**: the control only starts acting once it reaches the current value (within about 4 %) or passes through it. If the UI or the auto-pilot moved the value since, it picks up again the same way. No jumps.
- **Buttons sending CC** fire when the value crosses 64 upwards. **Pads / notes** fire on press.
- A pad mapped to a continuous target works as on/off (0 or full).
- **Master brightness refuses pads / buttons.** Releasing a pad would black out the screen. MIDI-learn shows "Pads/buttons can't drive Master brightness (releasing would black out the screen): use a knob/fader for brightness" and **stays armed** for a knob or fader.
  - A note-on-brightness binding from an older show file is kept but **ignored**: it shows "(ignored: use a knob/fader)" in orange and a warning at launch. Remove it with ✕.
- Bindings remember the controller by a short name (`DDJ-FLX4`, `APC40 mkII`, `APC40`), so they survive port renames.
- The right side of the message line shows the last MIDI message from a mapped control (or any message while learning).

### Remove a binding
Click **✕** next to it.

### In Show Mode
- **Still active:** master brightness / intensity / speed, `Scene · <parameter>`, Tap, Blackout, Freeze, PANIC, Next scene, Resume auto, Preset 1…8.
- **Ignored:** FX toggles, Next palette, Auto-pilot on/off, energy / chaos. MIDI-learn is off.

### Suggested FLX4 uses
Blackout and PANIC on free buttons ("Blackout / panic can also be MIDI-learned to a free FLX4 control"), Tap tempo on a pad, presets on pads. There are no ready-made FLX4 / APC40 maps yet.

---

## 10. Show Mode

**Enter:** the **ENTER SHOW MODE** button at the bottom of the sidebar, or **⌘⇧S**.
**Exit:** **press and hold** the red "SHOW MODE — hold to exit (or ⌘⇧S)" badge (in the same place, bottom of the sidebar) for **1.5 s**, or press **⌘⇧S**.

**What it does**
- Only the PERFORM tab is available (CHECKLIST and SETUP are dimmed in the sidebar). Scenes, palettes, effects, slides, parameters, auto-pilot switch and dials, presets editing, setup, MIDI-learn, rig, kick detection, output and hotkey settings are **locked**. A locked action posts "Locked in Show Mode".
- The operator window can't be minimised, closed, or quit (⌘Q is refused with "Show Mode: exit Show Mode (hold the red badge or ⌘⇧S) before quitting").
- Strobe allowed can be turned **off** but not on.
- macOS is asked for latency-critical scheduling, no App Nap and no display sleep.

**Still available**

| Control | How |
|---|---|
| Blackout, Freeze, PANIC | Buttons, keys, global hotkeys, MIDI |
| Brightness, Intensity, Speed | Sliders, MIDI |
| Tap, nudge | Buttons, keys, global hotkey (tap), MIDI (tap) |
| Resume auto (all) and per-aspect Resume | ⇧R, buttons, MIDI |
| **Preset recall** | Click, ⌃⌥⌘1…8, MIDI Preset 1…8. **This is how you change the look in Show Mode** |
| Next scene (cuts on the beat; the way out of Idle after a PANIC besides a preset) | N / →, ⌃⌥⌘N, MIDI |
| Scene parameters | MIDI only |

**Show Mode is saved.** If the app is relaunched during a show (crash, power), it comes back **in Show Mode**. To reach SETUP after a relaunch, exit Show Mode first.

---

## 11. Saving and restore

- **Show file:** `~/Library/Application Support/Visualiser/show.json`. It is auto-saved about 1 s after any change and saved immediately when you quit. If a save fails, the message line says "Auto-save failed: …".
- **Saved:** scene, palette, effects, scene and effect parameters, master brightness / intensity / speed, auto-pilot settings (incl. the pool), MIDI bindings, global hotkeys, slide decks and slides setup, Face on Kick folder, presets, rig, kick detection choice, backup input, output display choice, Show Mode.
- **Never restored (safe defaults every launch):** blackout (off), freeze (off), **strobe allowed (off)**, the MacBook test-window toggle, the Focus confirmation, the manual display checks, and the nudge offset (0).
- **Damaged or unexpected files:**
  - Unreadable / corrupt: the file is moved aside to `show.corrupt-<date-time>.json` (or `show.unreadable-…`) in the same folder, defaults are loaded, and the message line says "Show file unreadable — defaults loaded (backup: …)".
  - From a newer app version: a copy `show.v<N>-<date-time>.json` is made and defaults are used ("Show file is from a newer version (N) — defaults loaded; that file was copied to show.v<N>-….json"). The next auto-save overwrites `show.json`, so the copy is what you keep. If the copy fails, a FAIL line says "auto-save OFF (nothing will be saved)": `show.json` is never overwritten in that run, and nothing you change is saved. Move the file aside yourself and relaunch.
  - Older version: upgraded automatically ("Show file upgraded from version N").
  - Damaged single fields fall back to their defaults; the rest is still restored.
- Restoring a show after a relaunch is designed to take **under 3 s**. Face photos load last.

---

## 12. Pre-gig checklist

### At home, before the gig day
- [ ] App built with `Scripts/make-app.sh`; **no rebuild after this point** (the audio permission is tied to the signature).
- [ ] System Audio Recording granted (Privacy & Security › Screen & System Audio Recording › System Audio Recording Only), proven by the level meter with rekordbox playing.
- [ ] Presets saved for the looks you want in Show Mode; global hotkeys checked (none "unavailable").
- [ ] MIDI mappings tested (blackout / panic on free FLX4 controls if you want them).
- [ ] Face photo folder and slide decks load without errors; the files are on the Mac, not iCloud-only.
- [ ] If you use **rkbx_link**: after re-signing rekordbox, with the network **off**, check rekordbox login, FLX4 Hardware Unlock / PERFORMANCE mode, USB library access, and that COUNTERVISION's level meter moves. rekordbox auto-update **off**; keep the notarized rekordbox.app to revert to.
- [ ] (Ableton profile only, parked) Local Network permission tested on a clean user account.

### At the venue
- [ ] Power adapter connected (checklist "Power adapter" green; status bar "AC power").
- [ ] **DDJ-FLX4 plugged in before launching rekordbox** (Hardware Unlock for PERFORMANCE mode).
- [ ] rekordbox in **PERFORMANCE** mode, playing through the FLX4.
- [ ] HDMI connected; the output appears on it. Mac display settings: **native resolution** (no scaled "looks like" mode), **Extended** (mirroring off), **HDR off**.
- [ ] TV / projector: **PC or Game** mode, **Just Scan / 1:1** (overscan off), motion smoothing off, dynamic contrast / local dimming off, **keystone and digital zoom off**, HDR off.
- [ ] Do Not Disturb / Focus on.
- [ ] CHECKLIST tab: press **Done, checked** / **Done, it's on** for the manual items. The header reads **READY TO PLAY** (not "READY — audio not verified").
- [ ] Status bar: no "scaled mode" line, no OUTPUT STALLED, clock badge AUDIO (or RKBX) on a track with a clear kick.
- [ ] **HDMI flash-limiter check** (until it has passed on this setup), in Terminal:
  ```
  log show --last 10m --predicate 'subsystem == "Visualiser" AND category == "output"'
  ```
  The drawable must equal the panel's native pixels, with `mag`/`min` nearest.
- [ ] Strobe allowed: leave **off** unless the venue has announced strobe.
- [ ] Enter **Show Mode** (⌘⇧S).

---

## 13. Troubleshooting

| Symptom | What to check / do |
|---|---|
| **Level meter doesn't move, "No audio yet, permission not verified"** | Is a track actually playing in rekordbox, through the FLX4, in PERFORMANCE mode? If it is and the meter stays flat: Privacy & Security › Screen & System Audio Recording › add COUNTERVISION under **System Audio Recording Only**, then relaunch. After a rebuild, re-check this permission |
| **"macOS is waiting for a permission answer — relaunch may be required"** | Grant the permission as above, then quit and relaunch |
| **"DDJ-FLX4 not found — check USB"** | Replug the FLX4. The capture recovers by itself |
| **Tap silent, backup interface plugged in** | SETUP › Backup audio input: enable it and pick the device. "Backup input silent (Microphone permission?)" → allow Microphone for COUNTERVISION |
| **Black output** | Is the **BLACKOUT** badge on? Press **B** (after PANIC too). Is master **Brightness** near zero? Is there an output display (the preview says "No output display…")? Watch for OUTPUT STALLED (the watchdog recovers it) or **RENDER THREAD WEDGED** (quit and relaunch; exit Show Mode first) |
| **Output on the wrong screen / not on the projector** | SETUP › Output display: click the projector, or **Automatic**. Make sure the Mac isn't mirroring |
| **"Output display is in a scaled mode"** (red) | System Settings › Displays › choose the display's native resolution (no "looks like" scaling) |
| **Tempo shows half (e.g. 115 for a 230 BPM track)** | Expected above ~220 BPM (§3). The phase is right; visuals land on every other kick. With rkbx_link running you get rekordbox's exact BPM |
| **Visuals are on the off-beat (½ beat late) while the badge shows AUDIO** | Known risk when kicks are masked by a louder off-beat bass. Tapping does **not** override a locked audio clock. Use **[ / ] nudge**: half a beat at 175 BPM ≈ 171 ms ≈ 17 presses. The nudge stays until relaunch, so nudge back after the track. A hard cut or breakdown can also make the clock re-lock |
| **"Following tempo … (beat not confirmed) — tap to sync"** / badge TEMPO | Soft, flat or masked kicks: the speed is right but the phase is the app's own. **Tap 4–8 times on the kick** (Space / T / ⌃⌥⌘T / MIDI) |
| **"Beat found but not confirmed — tap to sync"** | Same: tap along |
| **Badge COAST during a breakdown** | Normal. It re-locks when the kick returns. Coasting for more than 60 s while music plays → check the Audio card |
| **"rekordbox grid disagrees with the audio beat, following rekordbox (check the track's beatgrid)"** | rkbx_link is driving and rekordbox's beatgrid doesn't match the music. Fix the track's beatgrid in rekordbox, or quit rkbx_link to go back to the audio clock |
| **"rekordbox grid disagrees with the music, following the audio"** | rkbx_link's data was rejected; the audio clock drives. Check the beatgrid. Right after launch, before any tempo-fader move, this can also mean rkbx_link's data is wrong (e.g. after a rekordbox update), or that the audio clock is the one that is off (off-beat lock): if the visuals look off-beat, use [ / ] nudge (see the off-beat row above; it fixes the visuals but does not bring rkbx_link back). rkbx_link comes back on the next track or master deck change, or by itself once rekordbox and the audio beat agree again for 8 beats |
| **"rkbx_link port 4460 in use"** | Another app holds the port. Quit it (the audio clock still works) |
| **rkbx_link stopped working after a rekordbox update** | The update undid the re-sign or changed rekordbox's memory layout. The audio clock takes over automatically. Revert to your saved rekordbox.app, or play without rkbx_link |
| **Fewer kick effects in DJ mode than at home** | Known open issue (suspects: key lock, rekordbox auto gain / limiter / FX). Try SETUP › Kick detection › **Classic + New**. Record the track as described in [§17](#17-recording-a-set-for-clock-diagnosis) so the developers can reproduce it |
| **Face on Kick shows nothing** | Is a photo folder chosen (SETUP › Face on Kick photos) with photos loaded? Is the effect on? Is Opacity up? |
| **Limiter keeps dimming** | Too many full-contrast effects at once (or a strobe-heavy clip). Lower Bouncing Face speed in logo mode, remove an effect or the clip |
| **"Hotkeys not available: …"** | Another app uses that combo. SETUP › Global hotkeys: pick another key or modifier set |
| **A key or click does nothing, "Locked in Show Mode"** | Expected (§10). Use presets, or exit Show Mode |
| **Can't quit / close the window** | You're in Show Mode: hold the red badge 1.5 s or press ⌘⇧S first |
| **Operator window lost** | Window › Operator Window (⌘1), or click the Dock icon |
| **"Clock command queue full — command dropped"** | A tap / nudge / rig change was dropped; do it again |
| **"Previous idle clock thread did not exit — clock coasting (retrying)"** | The app retries by itself. If it persists with no output connected, relaunch between sets |
| **App restarted mid-show** | It comes back in Show Mode with the same scene, output and mappings; blackout / freeze / strobe are reset off |
| **"No output display — connect HDMI"** | Shown whenever the output has nowhere to go: at launch with no external display, or when the HDMI display is unplugged. Plug it in; the output comes back by itself (§5) |
| **"Render engine failed to start: …"** / **"Output failed: …"** (red) | Happens once, at launch: the renderer or the output window could not be created, so there is no output for this session. The preview says so in red instead of "Starting engine…". Replugging HDMI does not retry it. Quit and relaunch (exit Show Mode first). If it happens again, note the full message for the developers |
| **"Render thread did not stop in time — clock coasting (no idle clock), re-checking…"** | After unplugging the output, the renderer took too long to stop. The clock coasts meanwhile; the app re-checks every second. "Render thread stopped — clock running again" means it recovered |
| **"Render thread never stopped — clock frozen while no output is placed. Relaunch when safe"** (red) | The re-checks gave up (after about 30 s). While no output is connected, the clock display stays frozen. Plugging the output back in starts a fresh render thread. Relaunch between sets |
| **"Idle clock thread did not stop — output held back (retrying). Relaunch if it stays black"** (red) | The output waits for the background clock to hand over. It starts by itself when it can ("Idle clock stopped — output started"). If the output stays black, relaunch |
| **"Clock command queue full — rig profile not changed"** | Your rig switch was dropped; SETUP › Rig still shows the old rig. Pick the rig again |
| **"Clock command queue full — rig profile not applied"** | At launch, the saved rig could not be applied to the clock. Quit and relaunch |
| **"Preset limit reached (64): delete one first"** | Delete or update an existing preset (not possible in Show Mode) |
| **"No preset in slot N"** | The hotkey / MIDI slot is empty. Move a preset into that slot with ▲ / ▼ |

---

## 14. Not available yet

So you don't go looking for them:
- Projector **keystone / corner-pin**. Move the projector and keep its own keystone off.
- **Syphon** and **NDI** outputs, multiple outputs, recording.
- **Cue list** (presets are the way to store looks).
- **Ableton profile**: Link, MIDI clock, Max for Live / OSC, APC40 mappings, per-song cues.
- Ready-made FLX4 / APC40 mappings (use MIDI-learn).
- Slide **order** choice (always random without repeats), video speed / reverse options.
- Operator sliders for the effects other than Face on Kick and Bouncing Face.
- An operator flash-threshold control (the limiter uses the built-in setting).
- Previous-scene key (only next: N / →).

---

## 15. Notes for maintainers

Disagreements between the docs and the code found while writing this manual (re-checked 2026-12-04; all still open). **The manual follows the code.** The developer-side list is in [`ARCHITECTURE.md` §14](ARCHITECTURE.md#14-doc-drift).
- The `FEATURES.md` IDs below (M3, M6, M7, C10, V8, K1, K2) refer to `FEATURES.md` ("Product Requirements & Roadmap", committed in `858b481`).

1. **Tap to sync vs an off-beat audio lock.** CLAUDE.md (§2 rekordbox notes) and FEATURES.md K1/K2 say an off-beat audio lock is fixed by "tap to sync". In `ClockArbiter` the source order is Link → rkbx → audio → tap → internal. A tap only counts when tapped after the last frame a real source drove the clock (`tapUsable = … tap.anchorHostTime > lastRealSourceT`). So while audio (or rkbx) drives, tapping does nothing. Only the nudge offset (`offsetBeats`, ±10 ms steps, ±500 ms max) shifts an audio-locked phase. Tap does work in tempo-only / coasting / internal states, where the status lines ask for it.
2. **FEATURES.md M6** (½ and ¼ beat cut modes) is "Planned", but both are in `SlideCut` and the Slides panel. The auto-pilot may also pick ½ beat (`SlidePolicy.autoCuts`).
3. **FEATURES.md M7** (several decks, switched by auto-pilot or manually) is "Planned", but it is built (deck buttons; auto-pilot `.slideDeck`).
4. **FEATURES.md M3** (order modes) is "Done", but the order isn't exposed in the app. The engine default is random-no-repeat (`SlideScene` `order` default 2/3).
5. **FEATURES.md C10** (show file) is "Planned", but `ShowFile` / `ShowStore` implement it (versioned JSON, auto-save, backups).
6. **FEATURES.md V8** lists colour grading and strobe in the glitch pack. `FXContent.effectFactories` has no such effects. Bloom and block shift aren't separate effects either; block shift is part of Slice Shift.
7. **CHECKLIST level panel** (`ChecklistSetupViews.swift`) always says "Play a track in rekordbox: the bar must move." It says this in the Listening rig too.
8. **Hotkeys "Reset to defaults (⌃⌥⌘ + B F P T N A)"** button label leaves out the preset keys 1–8, which are reset too.
9. **`Scripts/make-app.sh`** defaults to `--scratch-path .build-app`. CLAUDE.md §7 says all agents share one build folder, `.build-shared`.
10. **`AppModel.rig` comment** says "the selector UI is parked with the Ableton work", but SETUP › Rig exists (rekordbox / Listening).
11. **Show Mode and "every critical action has a shortcut"** (agent brief). Auto-pilot on/off (A, ⌃⌥⌘A) is locked in Show Mode (`ShowModePolicy.allowedInShowMode`), and the keyboard help table in SETUP doesn't say so. Next scene works in Show Mode since 2026-12-04 (user decision, review U7).
12. **Cursor hiding** is described as a Show Mode feature (CLAUDE.md §4, H1). In code the cursor is hidden over the fullscreen output always, and display sleep is disabled whenever an output runs. Show Mode adds `.latencyCritical`.
13. **CLAUDE.md §1b "operator's flashThreshold (0.02–0.1)"** exists in `MasterControls` but has no UI. The operator cannot change it.
14. **Agent brief / CLAUDE.md** mention projector keystone / corner-pin (P1), Syphon, NDI and a cue list as show-control scope. None exist in the app (FEATURES lists them as Planned, which matches).
15. **CLAUDE.md §4** "relaunch restores … in under 3 s" is a design target. This manual does not claim it was measured.
16. **Settings deep links** (`SystemProbe.open`) use pane anchors that the code comments say can't be verified. If a button opens the wrong pane, navigate manually.

---

## 16. Preparing face cut-outs

Face on Kick and Bouncing Face look best with **transparent PNG cut-outs** (just the head, no background). The tools in `Scripts/photo-tools/` make them **on this Mac** (macOS Vision and Core Image). Nothing is uploaded.

**Privacy first.** These are photos of real people.
- Keep the originals and the results in **git-ignored folders** only: `face_photo/`, `face_photo_*/` (for example `face_photo_original/`), `face_to_do/`, `face_to_filter/`, `invert kick photo/`.
- Never commit them, never put them in the app bundle, and never send them to an online service (that includes an AI model) to judge quality. Check the results by eye on this Mac.

**1. Cut out the faces** (`extract-faces.swift`). It finds every face in each photo, crops the head with some margin for hair, and makes the background transparent with the person's outline (it fades out below the chin). It reads JPG, JPEG, PNG, HEIC, TIF and TIFF.
```
swiftc -O -o /tmp/extract-faces Scripts/photo-tools/extract-faces.swift
/tmp/extract-faces face_to_do face_to_filter            # add --heads to keep hats, caps, beanies and hoods
```

**2. Clean the edges** (`clean-edges.py`). It keeps the main piece, makes the edge crisp, removes a 1-pixel fringe and trims the margins. Write the result into `face_photo_original/`: this is your clean, un-enhanced set.
```
python3 -I Scripts/photo-tools/clean-edges.py face_to_filter face_photo_original
```
It needs `numpy` and `Pillow`. Because of `-I`, packages installed with `pip install --user` are not seen. If you get "No module named numpy", make a virtual environment once (`python3 -m venv ~/.venvs/photo && ~/.venvs/photo/bin/pip install numpy pillow`) and run the script with `~/.venvs/photo/bin/python3 -I …` instead.

**3. Optional: enhance** (`enhance-faces.swift`). It upscales small cut-outs (long side below 1024 px by default), then reduces noise, lifts shadows a little and sharpens. The transparency is kept **exactly**; only the colours change. **Always enhance from `face_photo_original/` into `face_photo/`**, never the other way round, so the originals are never overwritten and images are never enhanced twice:
```
swiftc -O -o /tmp/enhance-faces Scripts/photo-tools/enhance-faces.swift
/tmp/enhance-faces face_photo_original face_photo          # optional: --min-long 1024
```
If you skip this step, load `face_photo_original/` in the app instead.

**4. Load them in the app:** SETUP › Face on Kick photos › **Choose folder…** (or **Reload** if the folder was already chosen). Up to 200 photos are used; the app scales them to 768 px itself.

Run the commands from the project folder. Delete the bad cut-outs (back of heads, blurred faces, half faces) by hand before loading the folder.

---

## 17. Recording a set for clock diagnosis

The beat clock and the kick detection have only been tuned on synthetic tests and on original music files. Two open issues need **recordings of what rekordbox actually plays through the FLX4**:
- the clock locking half a beat off, or staying on **TEMPO** (tempo only) on some tracks;
- **fewer kick effects in DJ mode** than with the Listening rig on the same track.

**What to record**
1. In rekordbox (PERFORMANCE mode, playing through the FLX4), use rekordbox's own **recording** function to record the master output. Play the problem track the way you play it live (same key lock / Master Tempo, Auto Gain, EQ and FX settings).
2. Keep the **original file** of the same track too.
3. Write down for each recording: the track, its real BPM, the rekordbox settings above, and what went wrong on screen (badge, clock line, the time in the track).
4. While it plays, read the **Kick pitch drop** line in the status bar (§4.1) and note the numbers.

**Check it yourself (optional).** From the project folder, run the clock offline over the files:
```
Scripts/clock-survey.sh "/path/to/recording.wav" "/path/to/original.mp3"
```
- It accepts AIFF, WAV, MP3 and M4A. It builds the tests first (the first run takes a while).
- It prints, per file: the BPM the clock settles on, how much of the time it is phase-locked to the kicks ("on audio"), kick-confirmed, free (coasting / tempo-only), the tempo jumps and the median kick pitch drop. The first 20 s of each file are skipped.
- A recording that scores much lower than the original file points at what rekordbox does to the sound (key lock, gain, limiter, FX).
- Add `VIS_PROFILE=listening` in front of the command to see what the Listening rig would do with the same file.

**Hand over** the recordings, the original files and your notes to the developers. Recordings are large media: **don't commit them to git**.
