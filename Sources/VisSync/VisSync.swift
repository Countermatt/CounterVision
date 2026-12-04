// VisSync — owned by the live-sync agent (M1.2). See docs/M1-PLAN.md.
//
// Contents
//   LinkSession.swift    `LinkSource` protocol + `LinkSession` (Ableton Link via the `abl_link` C API)
//   ClockSettings.swift  `RigProfile` + tunables (slew, audio tempo filter, health timeouts) with rationale
//   ClockCommand.swift   UI → render thread commands (tap, nudge, settings) + `SPSCQueue`
//   TapTempo.swift       Tap tempo (L5)
//   ClockArbiter.swift   Per-frame clock (L3, L4): Ableton Link → audio → tap → internal; rekordbox audio → tap →
//                        internal (coasting). Audio tempo filter, phase slew, lock/coast state
//   RkbxOSC.swift        rkbx_link (optional rekordbox clock): `RkbxSnapshot`, allocation-free OSC reader, decoder,
//                        receiver-side timeline filter (`RkbxTimeline`)
//   RkbxReceiver.swift   UDP 127.0.0.1:4460 receiver thread → TripleBuffer (`RkbxSource` for the arbiter)
//   ClockRecorder.swift  Record / replay of clock inputs for deterministic tests (L12, dev)
//
// Threading: `ClockArbiter` is owned by the render thread. Other threads talk to it only via
// `ClockArbiter.commands` (single-producer queue). See each file's header for details.
import VisCore
