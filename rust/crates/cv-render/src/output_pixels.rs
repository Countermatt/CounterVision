//! Output pixel-exactness check: a port of the Swift `OutputPixels` (App/Logic/OutputPixels.swift, rt-review 6).
//! The flash limiter's guarantees hold only if every drawable pixel is one panel pixel: the limiter's nearest final
//! pass must be the ONLY scaling between the limiter and the photons. Any later resample (Core Animation scaling the
//! layer, a macOS "looks like" scaled mode that renders a larger backing store and downsamples it, a non-native
//! signal the TV upscales) can blend sub-threshold texels into real flashes on screen. Pure, sizes in pixels.

/// What we know about the output, all in pixels.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct OutputPixelFacts {
    /// Drawable size we configured (the surface).
    pub drawable: (u32, u32),
    /// What it must be: the layer's bounds × contentsScale, measured independently of what sized the drawable.
    pub window_pixels: (u32, u32),
    /// The screen in pixels (frame in points × backing scale).
    pub screen_pixels: (u32, u32),
    /// Current display mode's pixel size (the framebuffer macOS composes into).
    pub mode_pixels: Option<(u32, u32)>,
    /// The panel's native mode; None = unknown.
    pub native: Option<NativeMode>,
    /// Borderless fullscreen output: the drawable must also cover the whole screen.
    pub fullscreen: bool,
}

/// The panel's native mode and how it was found.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NativeMode {
    pub size: (u32, u32),
    /// true = the display flagged it native (kDisplayModeNativeFlag); false = a guess (largest 1× mode).
    pub flagged: bool,
}

/// One display mode: pixel size, width in points, native flag.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DisplayModeFacts {
    pub w: u32,
    pub h: u32,
    /// Width in points: `== w` for a 1× mode, less for a HiDPI duplicate.
    pub point_width: u32,
    pub native: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OutputPixelIssue {
    /// Drawable ≠ the window's backing pixels (or, fullscreen, the screen's): Core Animation would resample it.
    DrawableMismatch { drawable: (u32, u32), expected: (u32, u32) },
    /// The display runs a scaled / non-native mode: macOS or the TV resamples the whole framebuffer.
    /// `certain` = false when the native size is only a guess.
    ScaledMode { mode: (u32, u32), native: (u32, u32), certain: bool },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Severity {
    Info,
    Warn,
    Fail,
}

pub const WARNING_TEXT: &str = "Output display is in a scaled mode — set native resolution (flash limiter accuracy)";
pub const UNCERTAIN_TEXT: &str =
    "Output display may not be at native resolution — check System Settings › Displays (flash limiter accuracy)";
pub const MISMATCH_TEXT: &str = "Output drawable doesn't match the display's pixels — re-syncing (flash limiter accuracy)";

/// Native pixel size for a drawable: bounds (points) × backing scale, rounded, never below 16 px.
pub fn drawable_size(bounds: (f64, f64), scale: f64) -> (u32, u32) {
    let s = if scale.is_finite() && scale > 0.0 { scale } else { 1.0 };
    let f = |v: f64| if v.is_finite() { (v * s).round().clamp(16.0, 1.0e6) as u32 } else { 16 };
    (f(bounds.0), f(bounds.1))
}

/// Picks the panel's native mode: a flagged mode (largest if several), else the largest 1× mode as a guess
/// (HiDPI duplicates render a larger backing store than the panel). No candidate = unknown.
pub fn native_pixels(modes: &[DisplayModeFacts]) -> Option<NativeMode> {
    let valid = modes.iter().filter(|m| m.w > 0 && m.h > 0);
    let flagged = valid.clone().any(|m| m.native);
    valid
        .filter(|m| if flagged { m.native } else { m.point_width == m.w })
        .max_by_key(|m| u64::from(m.w) * u64::from(m.h))
        .map(|m| NativeMode { size: (m.w, m.h), flagged })
}

fn px(size: (u32, u32)) -> (u32, u32) {
    (size.0.max(16), size.1.max(16))
}

pub fn issue(f: &OutputPixelFacts) -> Option<OutputPixelIssue> {
    let expected = px(f.window_pixels);
    if f.drawable != expected {
        return Some(OutputPixelIssue::DrawableMismatch { drawable: f.drawable, expected });
    }
    if f.fullscreen && f.screen_pixels.0 > 0 && f.screen_pixels.1 > 0 {
        let screen = px(f.screen_pixels);
        if f.drawable != screen {
            return Some(OutputPixelIssue::DrawableMismatch { drawable: f.drawable, expected: screen });
        }
    }
    if let (Some(mode), Some(native)) = (f.mode_pixels, f.native)
        && mode != native.size
    {
        return Some(OutputPixelIssue::ScaledMode { mode, native: native.size, certain: native.flagged });
    }
    if let Some(mode) = f.mode_pixels
        && mode.0 > 0
        && f.screen_pixels.0 > 0
        && mode != px(f.screen_pixels)
    {
        // Screen backing store ≠ mode framebuffer (odd scale factor): macOS resamples for sure.
        return Some(OutputPixelIssue::ScaledMode { mode, native: f.native.map_or(mode, |n| n.size), certain: true });
    }
    None
}

/// Operator status line. Fullscreen (audience): a certain scaled mode = fail; a guessed one or a drawable
/// mismatch (transient, re-synced) = warn. A test window is not audience output (info).
pub fn line(issue: Option<OutputPixelIssue>, audience: bool) -> Option<(Severity, &'static str)> {
    let sev = |hard: bool| match (audience, hard) {
        (false, _) => Severity::Info,
        (true, true) => Severity::Fail,
        (true, false) => Severity::Warn,
    };
    match issue? {
        OutputPixelIssue::ScaledMode { certain: false, .. } => Some((sev(false), UNCERTAIN_TEXT)),
        OutputPixelIssue::ScaledMode { .. } => Some((sev(true), WARNING_TEXT)),
        OutputPixelIssue::DrawableMismatch { .. } => Some((sev(false), MISMATCH_TEXT)),
    }
}

pub fn describe(i: &OutputPixelIssue) -> String {
    let s = |c: (u32, u32)| format!("{}×{}", c.0, c.1);
    match i {
        OutputPixelIssue::DrawableMismatch { drawable, expected } => {
            format!("drawable {} ≠ native backing {}", s(*drawable), s(*expected))
        }
        OutputPixelIssue::ScaledMode { mode, native, certain } => {
            format!("display mode {} px, panel native {} px{}", s(*mode), s(*native), if *certain { "" } else { " (guessed)" })
        }
    }
}

/// Same cases as the Swift `OutputPixelsTests`.
#[cfg(test)]
mod tests {
    use super::*;

    fn facts(drawable: (u32, u32), window: (u32, u32), screen: (u32, u32), mode: Option<(u32, u32)>, native: Option<(u32, u32)>) -> OutputPixelFacts {
        OutputPixelFacts {
            drawable,
            window_pixels: window,
            screen_pixels: screen,
            mode_pixels: mode,
            native: native.map(|n| NativeMode { size: n, flagged: true }),
            fullscreen: false,
        }
    }

    const K4: (u32, u32) = (3840, 2160);
    const K5: (u32, u32) = (5120, 2880);
    const HD: (u32, u32) = (1920, 1080);

    #[test]
    fn drawable_is_native_pixels_uncapped() {
        assert_eq!(drawable_size((1920.0, 1080.0), 2.0), K4);
        assert_eq!(drawable_size((3840.0, 2160.0), 1.0), K4);
        assert_eq!(drawable_size((1920.0, 1080.0), 1.0), HD);
        assert_eq!(drawable_size((0.0, 0.0), f64::NAN), (16, 16));
    }

    #[test]
    fn native_4k_is_clean() {
        assert_eq!(issue(&facts(K4, K4, K4, Some(K4), Some(K4))), None);
        assert_eq!(line(None, true), None);
    }

    #[test]
    fn looks_like_1440_on_a_4k_panel_is_scaled() {
        let i = issue(&facts(K5, K5, K5, Some(K5), Some(K4)));
        assert_eq!(i, Some(OutputPixelIssue::ScaledMode { mode: K5, native: K4, certain: true }));
        assert_eq!(line(i, true), Some((Severity::Fail, WARNING_TEXT)));
        assert_eq!(line(i, false).map(|l| l.0), Some(Severity::Info));
    }

    #[test]
    fn non_hidpi_1080_on_a_4k_panel_is_scaled() {
        assert_eq!(
            issue(&facts(HD, HD, HD, Some(HD), Some(K4))),
            Some(OutputPixelIssue::ScaledMode { mode: HD, native: K4, certain: true })
        );
    }

    #[test]
    fn capped_drawable_is_a_mismatch() {
        assert_eq!(
            issue(&facts(HD, K4, K4, Some(K4), Some(K4))),
            Some(OutputPixelIssue::DrawableMismatch { drawable: HD, expected: K4 })
        );
    }

    #[test]
    fn backing_different_from_mode_is_scaled() {
        let odd = (3000, 1688);
        assert!(issue(&facts(odd, odd, odd, Some(K4), None)).is_some());
    }

    #[test]
    fn fullscreen_must_cover_the_screen() {
        let f = OutputPixelFacts { fullscreen: true, ..facts(HD, HD, K4, Some(K4), Some(K4)) };
        assert_eq!(issue(&f), Some(OutputPixelIssue::DrawableMismatch { drawable: HD, expected: K4 }));
        let guessed = OutputPixelFacts {
            native: Some(NativeMode { size: K4, flagged: false }),
            ..facts(K5, K5, K5, Some(K5), None)
        };
        assert_eq!(line(issue(&guessed), true), Some((Severity::Warn, UNCERTAIN_TEXT)));
    }

    #[test]
    fn native_mode_picking() {
        let m = |w, h, n| DisplayModeFacts { w, h, point_width: w, native: n };
        assert_eq!(
            native_pixels(&[m(1920, 1080, false), m(3840, 2160, true), m(4096, 2160, false)]),
            Some(NativeMode { size: K4, flagged: true })
        );
        assert_eq!(native_pixels(&[m(1920, 1080, false), m(3840, 2160, false)]), Some(NativeMode { size: K4, flagged: false }));
        assert_eq!(native_pixels(&[]), None);
        // A HiDPI duplicate (5120 px rendered for 2560 pt) is not a native candidate without a flag.
        let hidpi = DisplayModeFacts { w: 5120, h: 2880, point_width: 2560, native: false };
        assert_eq!(native_pixels(&[hidpi, m(3840, 2160, false)]), Some(NativeMode { size: K4, flagged: false }));
    }
}
