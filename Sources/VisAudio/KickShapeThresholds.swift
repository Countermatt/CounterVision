// Kick-shape (pitch-drop) thresholds — ONE place to tune them (re-tune with real-track data; see
// `AudioFeatures.kickDropMedianDB` / `kickDropP10DB` / `kickDropShapedShare`, the rolling stats shown in the UI).
//
// History:
// - shaped 4.0 / strong 6.5 dB (2026-11-22, user option 3; synthetic: real kicks p10 7.6 / median 10.1 dB,
//   off-beat bass + hat hits ≥ 6.5 dB on 8 %, ≥ 4 dB on 28 %).
// - shaped 2.5 / strong 4.0 dB (2026-11-22, USER REQUEST after the real rig: real tracks with a clear kick showed
//   "Beat found but not confirmed" — their kicks failed the shape test). Accepted cost: the off-beat-lock safety
//   margin on masked kicks under a louder off-beat bass is reduced (see the known issues in OffBeatLockTests).

public enum KickShapeThresholds {
    /// Minimum pitch drop (dB) for a "kick-shaped" hit: may change the grid's identity, steer it, and counts for the
    /// "2 recent shaped kicks" part of `audioGridKickConfirmed`.
    public static let shapedDropDB: Float = 2.5
    /// Minimum pitch drop (dB) for a STRONGLY shaped hit: only these count for the shaped share (the ½ / ⅓ rule of
    /// both kick flags).
    public static let strongDropDB: Float = 4.0
}
