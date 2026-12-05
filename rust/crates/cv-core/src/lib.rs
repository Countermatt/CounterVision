//! COUNTERVISION core (Rust port): pure, allocation-free types shared by audio, render and app.
//! Mirrors the Swift `VisCore` / `VisEngine` contracts. No I/O, no threads, no logging.

pub mod arbiter;
pub mod clock;
pub mod features;
pub mod music;
pub mod params;
pub mod tunnel;
pub mod uniforms;

/// Positive modulo for wrapped musical values (Swift `fxMod`): result in `[0, m)`.
#[inline]
pub fn fx_mod(x: f64, m: f64) -> f64 {
    let r = x - (x / m).floor() * m;
    if r < 0.0 { r + m } else { r }
}

/// Rounded, clamped integer index from a mapped parameter value (Swift `fxIndex`, rounding).
#[inline]
pub fn fx_index(v: f32, lo: i32, hi: i32) -> i32 {
    if !v.is_finite() {
        return lo;
    }
    v.round().clamp(lo as f32, hi as f32) as i32
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fx_mod_is_positive() {
        assert!((fx_mod(-0.25, 1.0) - 0.75).abs() < 1e-12);
        assert!((fx_mod(5.5, 2.0) - 1.5).abs() < 1e-12);
        assert_eq!(fx_mod(64.0, 64.0), 0.0);
    }

    #[test]
    fn fx_index_clamps_and_rejects_nan() {
        assert_eq!(fx_index(2.6, 0, 3), 3);
        assert_eq!(fx_index(9.0, 0, 3), 3);
        assert_eq!(fx_index(f32::NAN, 1, 3), 1);
    }
}
