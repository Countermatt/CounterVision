//! Scene parameters: normalised 0–1 at the control layer, mapped to ranges in the scene (Swift
//! `SceneParameter`).

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Curve {
    Linear,
    /// Exponential; the range must be > 0.
    Exponential,
    /// Snaps to `n` evenly spaced values across the range.
    Stepped(u32),
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct SceneParameter {
    pub name: &'static str,
    pub default: f32,
    pub lo: f32,
    pub hi: f32,
    pub curve: Curve,
}

impl SceneParameter {
    pub const fn new(name: &'static str, default: f32, lo: f32, hi: f32, curve: Curve) -> Self {
        Self { name, default, lo, hi, curve }
    }

    /// Unit range, linear.
    pub const fn unit(name: &'static str, default: f32) -> Self {
        Self::new(name, default, 0.0, 1.0, Curve::Linear)
    }

    pub fn map(&self, n: f32) -> f32 {
        let x = if n.is_finite() { n.clamp(0.0, 1.0) } else { self.default.clamp(0.0, 1.0) };
        let (lo, hi) = (self.lo, self.hi);
        match self.curve {
            Curve::Linear => lo + (hi - lo) * x,
            Curve::Exponential => {
                if lo > 0.0 && hi > 0.0 { lo * (hi / lo).powf(x) } else { lo + (hi - lo) * x }
            }
            Curve::Stepped(steps) => {
                let s = steps.max(2) as f32;
                let k = (x * (s - 1.0)).round();
                lo + (hi - lo) * k / (s - 1.0)
            }
        }
    }
}

/// The 4 palettes (V9): 0 acid neon, 1 UV / black-light, 2 monochrome techno, 3 high-contrast B/W.
pub const PALETTE_PARAM: SceneParameter = SceneParameter::new("palette", 0.0, 0.0, 3.0, Curve::Stepped(4));

/// Normalised value that selects palette `idx`.
pub fn palette_normalized(idx: u32) -> f32 {
    idx.min(3) as f32 / 3.0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mapping_matches_swift() {
        let sides = SceneParameter::new("sides", 0.6, 3.0, 8.0, Curve::Stepped(6));
        assert_eq!(sides.map(0.6), 6.0);
        let fog = SceneParameter::new("fog", 0.5, 0.5, 2.0, Curve::Exponential);
        assert!((fog.map(0.5) - 1.0).abs() < 1e-6);
        assert_eq!(SceneParameter::unit("x", 0.0).map(2.0), 1.0);
        assert_eq!(PALETTE_PARAM.map(palette_normalized(2)), 2.0);
    }
}
