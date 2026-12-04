// VisAudio — owned by the audio-dsp agent (M1.1). See docs/M1-PLAN.md.
//
//   AudioEngine      façade: capture source + SPSC ring + analysis thread → AudioFeatures readers
//   AudioCapture     rekordbox per-device process tap on the DDJ-FLX4 (master 1/2 only) / input device
//   CaptureIO        RT-SAFE: IO proc, IOContext, CaptureTimeline (sample ↔ host time anchor)
//   ChannelRouter    RT-SAFE: channel selection + downmix (tap channels are the LAST N of the aggregate)
//   AudioAnalyzer    bands, AGC, kick/snare/hat, acid; deterministic, offline-capable
//   BandOnsetDetector time-domain band gate + sample-accurate onset refinement
//   BeatTracker      60–260 BPM tempo + beat phase (rekordbox main clock: kick-driven grid PLL, coasting)
import VisCore
