//! Port of the Swift app's analysis chain (`Sources/VisAudio`): DSP primitives, band onset detectors, the
//! analyser (kick / snare / hat, kick check, bands, acid) and the beat tracker. Checked against the Swift code
//! with `tests/tracker_golden.rs` (reference runs written by `Tests/VisAudioTests/TrackerGoldenTests.swift`).
//! RT-SAFE for the analysis thread: all storage is allocated in the constructors; nothing allocates per hop.

// Line-for-line port: keep the Swift expression shapes so the two files diff side by side. `manual_clamp`: Swift's
// `min(1, max(0, x))` maps NaN to 0; `f32::clamp` would return NaN.
#![allow(clippy::int_plus_one, clippy::needless_range_loop, clippy::nonminimal_bool, clippy::manual_clamp)]

pub mod analyzer;
pub mod beat_tracker;
pub mod dsp;
pub mod onset;

pub use analyzer::{AnalyzerConfiguration, AudioAnalyzer, Features, KickCheckReport};
pub use beat_tracker::{BeatOnsetKind, BeatTracker, BeatTrackerConfiguration};
