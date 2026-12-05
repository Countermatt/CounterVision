//! Audio features handed from the analysis thread to the render thread (Swift `AudioFeatures`, subset).

/// One analysis snapshot. Plain `Copy` data: travels through a lock-free SPSC ring.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct AudioFeatures {
    /// Host time of the analysed hop (seconds on the app's monotonic clock).
    pub time: f64,
    pub sub: f32,
    pub low: f32,
    pub mid: f32,
    pub high: f32,
    pub air: f32,
    pub rms: f32,
    pub peak: f32,
    /// Onset strengths 0..1.
    pub kick: f32,
    pub snare: f32,
    pub hat: f32,
    /// Acid line amount 0..1 and sweep rate −1..1 (not detected yet in the Rust port: 0).
    pub acid: f32,
    pub acid_sweep_rate: f32,
    /// Event counters (wrap); a change = a new onset.
    pub kick_count: u32,
    pub snare_count: u32,
    pub hat_count: u32,
    pub silent: bool,
    /// Beat tracker (port of the Swift `BeatTracker`): tempo, 0 = unknown.
    pub audio_bpm: f64,
    /// Time (same clock as `time`) of the most recent estimated beat; NaN when unknown.
    pub audio_beat_time: f64,
    pub audio_confidence: f32,
    /// The grid is seeded and following the music.
    pub audio_locked: bool,
    /// A grid exists but no onsets land on it (breakdown): tempo and phase coast.
    pub audio_coasting: bool,
    /// ≥ 2 recent kick-shaped kicks on the grid (Swift `audioGridKickConfirmed`): phase may be trusted.
    pub audio_kick_confirmed: bool,
    /// A kick-shaped hit (with a kick's pitch drop) landed on the grid since its seed (Swift
    /// `audioGridKickShapedSinceSeed`): arms the arbiter's safety valve for kicks the confirmation misses.
    pub audio_kick_shaped: bool,
    /// Increments on every (re)seed / phase jump of the grid.
    pub audio_grid_epoch: u32,
}
