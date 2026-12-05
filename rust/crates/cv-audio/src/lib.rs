//! COUNTERVISION audio (Rust port).
//!
//! Thread model (CLAUDE.md §3, same as the Swift app):
//! `[cpal / CoreAudio IO thread] --rtrb SPSC ring (mono f32)--> [analysis thread] --rtrb SPSC ring
//! (AudioFeatures)--> [render loop]`.
//! The IO callback only downmixes and pushes into a preallocated ring: no allocation, no locks, no logging.
//!
//! Sources: a Core Audio process tap on rekordbox (or the Listening-rig apps), like the Swift app, or a
//! regular input device (audio interface, loopback). The analysis is a port of the Swift analyser and beat
//! tracker (`classic`), checked against the Swift code by `tests/tracker_golden.rs`. Not ported: the visual-only
//! `KickTransientDetector`.

pub mod analysis;
pub mod classic;
pub mod capture;
#[cfg(target_os = "macos")]
pub mod supervisor;
#[cfg(target_os = "macos")]
pub mod tap;

pub use analysis::{AnalyzerHandle, AudioSession, spawn_analyzer};
pub use capture::{AudioError, Capture, CaptureInfo, Source, list_input_devices, start, start_capture};
