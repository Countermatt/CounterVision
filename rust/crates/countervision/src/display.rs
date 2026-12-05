//! macOS output-display glue (CLAUDE.md §3a / §1b, port of the Swift `OutputController` pixel rules).
//! Main thread only (AppKit / Core Animation). Nothing here runs per frame except `prepare_layer` after a
//! surface (re)configure, which only sets two layer properties and reads four back.
//!
//! - The output layer's mag/min filters are nearest: if Core Animation ever has to scale the drawable, it never
//!   blends texels (a blend can turn sub-threshold texels into a real flash after the limiter).
//! - The facts for the pure check (`cv_render::output_pixels`) are measured independently of what sized the
//!   drawable: the layer's own bounds × the window's backing scale, the screen in pixels, the display's current
//!   mode and its native mode.
//! - Fullscreen is a borderless window at screen-saver level framed to the screen, like the Swift app. Never
//!   winit's fullscreen: its "borderless" is a native fullscreen Space (animation, separate Space) and
//!   `Exclusive` switches the display mode, which is exactly what must not happen.

use cv_render::output_pixels::{DisplayModeFacts, NativeMode};
use objc2::msg_send;
use objc2::runtime::AnyObject;
use objc2_core_foundation::{CFArray, CFBoolean, CFDictionary, CFRetained, CFString};
use objc2_core_graphics::{
    CGDisplayCopyAllDisplayModes, CGDisplayCopyDisplayMode, CGDisplayIsBuiltin, CGDisplayIsInMirrorSet, CGDisplayMode,
    kCGDisplayShowDuplicateLowResolutionModes,
};
use objc2_foundation::NSRect;
use objc2_quartz_core::kCAFilterNearest;
use winit::monitor::MonitorHandle;
use winit::raw_window_handle::{HasWindowHandle, RawWindowHandle};
use winit::window::Window;

/// What the output layer really is, read back after setting it up.
#[derive(Clone, Debug, PartialEq)]
pub struct LayerFacts {
    pub drawable: (u32, u32),
    /// Layer bounds (points) × the window's backing scale: what the compositor shows, so what the drawable must be.
    pub expected: (u32, u32),
    pub contents_scale: f64,
    pub mag: String,
    pub min: String,
    /// `nextDrawable` gives up after 1 s instead of blocking forever.
    pub drawable_timeout: bool,
}

/// Sets the surface's `CAMetalLayer` filters to nearest, turns the `nextDrawable` timeout back on and reads the
/// layer back. wgpu turns that timeout off on every configure, so a display whose vsync stops (the M0 external
/// display that never fired) would block `get_current_texture` and the main thread for good, out of reach of
/// the frame watchdog. With it on, a stall costs ≤ 1 s per frame, counted as a skipped frame, and 30 in a row
/// rebuild the GPU side. Call after every
/// `create_surface` / `configure` (a recreated surface can come with a new layer with default linear filters).
/// None = not a Metal surface (never on macOS).
pub fn prepare_layer(surface: &wgpu::Surface<'_>, window_scale: f64) -> Option<LayerFacts> {
    // SAFETY: the hal surface is only used to reach its layer for property access on the main thread; nothing is
    // destroyed and the guard is dropped before returning.
    let hal = unsafe { surface.as_hal::<wgpu::hal::api::Metal>() }?;
    let layer = hal.render_layer().lock();
    // SAFETY: Core Animation constant, valid for the process lifetime.
    let nearest = unsafe { kCAFilterNearest };
    layer.setMagnificationFilter(nearest);
    layer.setMinificationFilter(nearest);
    layer.setAllowsNextDrawableTimeout(true);
    let d = layer.drawableSize();
    let b = layer.bounds().size;
    let s = if window_scale.is_finite() && window_scale > 0.0 { window_scale } else { 1.0 };
    let px = |v: f64| if v.is_finite() && v > 0.0 { v.round().min(1.0e6) as u32 } else { 0 };
    Some(LayerFacts {
        drawable: (px(d.width), px(d.height)),
        expected: (px(b.width * s), px(b.height * s)),
        contents_scale: layer.contentsScale(),
        mag: layer.magnificationFilter().to_string(),
        min: layer.minificationFilter().to_string(),
        drawable_timeout: layer.allowsNextDrawableTimeout(),
    })
}

/// The output display's facts, beyond the window.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct DisplayFacts {
    pub id: u32,
    /// Screen frame (points) × backing scale.
    pub screen_pixels: (u32, u32),
    /// The current mode's framebuffer.
    pub mode_pixels: Option<(u32, u32)>,
    pub mirrored: bool,
    /// macOS reports extended dynamic range on this screen (heuristic for "HDR on", as in Swift).
    pub edr: bool,
    pub builtin: bool,
}

pub fn display_facts(monitor: &MonitorHandle) -> DisplayFacts {
    use winit::platform::macos::MonitorHandleExtMacOS;
    let id = monitor.native_id();
    let size = monitor.size();
    let mode = CGDisplayCopyDisplayMode(id).map(|m| {
        (CGDisplayMode::pixel_width(Some(&m)) as u32, CGDisplayMode::pixel_height(Some(&m)) as u32)
    });
    let edr = monitor.ns_screen().is_some_and(|p| {
        // SAFETY: winit returns a live NSScreen pointer (autoreleased, main thread); a plain CGFloat getter.
        let screen: &AnyObject = unsafe { &*(p as *const AnyObject) };
        let v: f64 = unsafe { msg_send![screen, maximumPotentialExtendedDynamicRangeColorComponentValue] };
        v > 1.0
    });
    DisplayFacts {
        id,
        screen_pixels: (size.width, size.height),
        mode_pixels: mode.filter(|m| m.0 > 0 && m.1 > 0),
        mirrored: CGDisplayIsInMirrorSet(id),
        edr,
        builtin: CGDisplayIsBuiltin(id),
    }
}

/// The panel's native mode (`kDisplayModeNativeFlag`, else the largest 1× mode). Copies every mode: call on
/// display or mode changes only.
pub fn native_mode(id: u32) -> Option<NativeMode> {
    // SAFETY: extern static CFString constant.
    let key: &CFString = unsafe { kCGDisplayShowDuplicateLowResolutionModes };
    let yes = unsafe { objc2_core_foundation::kCFBooleanTrue }?;
    let opts: CFRetained<CFDictionary<CFString, CFBoolean>> = CFDictionary::from_slices(&[key], &[yes]);
    // SAFETY: the options dictionary has the documented key / value types.
    let modes = unsafe { CGDisplayCopyAllDisplayModes(id, Some(opts.as_opaque())) }?;
    // SAFETY: CGDisplayCopyAllDisplayModes returns an array of CGDisplayMode.
    let modes: CFRetained<CFArray<CGDisplayMode>> = unsafe { CFRetained::cast_unchecked(modes) };
    let facts: Vec<DisplayModeFacts> = modes
        .iter()
        .map(|m| DisplayModeFacts {
            w: CGDisplayMode::pixel_width(Some(&m)) as u32,
            h: CGDisplayMode::pixel_height(Some(&m)) as u32,
            point_width: CGDisplayMode::width(Some(&m)) as u32,
            native: CGDisplayMode::io_flags(Some(&m)) & 0x0200_0000 != 0,
        })
        .collect();
    cv_render::output_pixels::native_pixels(&facts)
}

/// Monitors as `(index, name, facts)`, for `--list-devices`-style printing and `--output` matching.
pub fn describe(i: usize, m: &MonitorHandle) -> String {
    let f = display_facts(m);
    format!(
        "  [{i}] {} · {}×{} px{}{}",
        m.name().unwrap_or_else(|| "?".into()),
        f.screen_pixels.0,
        f.screen_pixels.1,
        if f.builtin { " · built-in" } else { "" },
        if f.mirrored { " · MIRRORED" } else { "" },
    )
}

/// `--output` spec → a monitor: `external` (first non-built-in), an index, or part of the name.
pub fn find_output(monitors: &[MonitorHandle], spec: &str) -> Option<MonitorHandle> {
    if spec.eq_ignore_ascii_case("external") {
        return monitors.iter().find(|m| !display_facts(m).builtin).cloned();
    }
    if let Ok(i) = spec.parse::<usize>() {
        return monitors.get(i).cloned();
    }
    let want = spec.to_lowercase();
    monitors.iter().find(|m| m.name().is_some_and(|n| n.to_lowercase().contains(&want))).cloned()
}

fn ns_window(window: &Window) -> Option<&AnyObject> {
    let RawWindowHandle::AppKit(h) = window.window_handle().ok()?.as_raw() else { return None };
    // SAFETY: winit's live NSView for this window (main thread); `window` is a plain getter.
    let view: &AnyObject = unsafe { h.ns_view.cast::<AnyObject>().as_ref() };
    let win: Option<&AnyObject> = unsafe { msg_send![view, window] };
    win
}

const SCREEN_SAVER_LEVEL: isize = 1000;
/// canJoinAllSpaces | stationary | ignoresCycle | fullScreenAuxiliary (Swift `OutputController`).
const FULLSCREEN_BEHAVIOR: usize = (1 << 0) | (1 << 4) | (1 << 6) | (1 << 8);
const WINDOWED_BEHAVIOR: usize = 1 << 8;

/// Borderless output covering `monitor` (its frame in points, above the menu bar and Dock), cursor hidden.
/// False if the window or the screen can't be reached.
pub fn place_fullscreen(window: &Window, monitor: &MonitorHandle) -> bool {
    use winit::platform::macos::MonitorHandleExtMacOS;
    let Some(screen) = monitor.ns_screen() else { return false };
    let Some(win) = ns_window(window) else { return false };
    window.set_decorations(false);
    // SAFETY: live NSScreen / NSWindow on the main thread; plain setters and a struct getter.
    unsafe {
        let screen: &AnyObject = &*(screen as *const AnyObject);
        let frame: NSRect = msg_send![screen, frame];
        let _: () = msg_send![win, setLevel: SCREEN_SAVER_LEVEL];
        let _: () = msg_send![win, setCollectionBehavior: FULLSCREEN_BEHAVIOR];
        let _: () = msg_send![win, setFrame: frame, display: true];
    }
    window.set_cursor_visible(false);
    true
}

/// Back to a normal window on the operator's screen (output display gone).
pub fn place_windowed(window: &Window) {
    if let Some(win) = ns_window(window) {
        // SAFETY: live NSWindow on the main thread; plain setters.
        unsafe {
            let _: () = msg_send![win, setLevel: 0isize];
            let _: () = msg_send![win, setCollectionBehavior: WINDOWED_BEHAVIOR];
        }
    }
    window.set_decorations(true);
    let _ = window.request_inner_size(winit::dpi::LogicalSize::new(1280.0, 720.0));
    window.set_outer_position(winit::dpi::LogicalPosition::new(80.0, 80.0));
    window.set_cursor_visible(true);
}
