// Output pixel-exactness check (rt-review 6 BLOCKER). Pure.
// The flash limiter's guarantees hold only if every drawable pixel is one panel pixel: the engine's nearest
// final pass is the ONLY scaling between the limiter and the photons. Any later resample (Core Animation
// layer scaling, a macOS "looks like" scaled mode that renders a larger backing store and downsamples it,
// or a non-native signal the TV upscales) can blend sub-threshold texels into real flashes on screen.
import CoreGraphics

struct OutputPixelFacts: Equatable, Sendable {
    /// Drawable we set on the output CAMetalLayer.
    var drawable: CGSize
    /// What the drawable must be: `window.convertToBacking(contentView.bounds)` (measured independently of the
    /// scale used to size the drawable, so a stale or wrong scale shows up as a mismatch).
    var windowPixels: CGSize
    /// Screen frame (points) × the screen's backing scale factor.
    var screenPixels: CGSize
    /// Current CGDisplayMode pixelWidth / pixelHeight (the framebuffer macOS composes into).
    var modePixels: CGSize?
    /// Panel native mode (see `nativePixels(modes:)`); nil = unknown.
    var native: NativeMode?
    /// Borderless fullscreen output: the drawable must also cover the whole screen in pixels.
    var fullscreen = false
}

/// Panel native mode and how it was found.
struct NativeMode: Equatable, Sendable {
    var size: CGSize
    /// true = the display flagged it native (kDisplayModeNativeFlag); false = best guess (largest 1× mode).
    var flagged: Bool
}

/// One `CGDisplayMode`: pixel size, width in points, native flag.
struct DisplayModeFacts: Equatable, Sendable {
    var w: Int, h: Int
    /// `CGDisplayMode.width` (points). `pointWidth == w` = a 1× mode; less = a HiDPI duplicate.
    var pointWidth: Int
    var native: Bool
    init(w: Int, h: Int, pointWidth: Int? = nil, native: Bool) {
        self.w = w; self.h = h; self.pointWidth = pointWidth ?? w; self.native = native
    }
}

enum OutputPixelIssue: Equatable, Sendable {
    /// Drawable ≠ the window's backing pixels (or, fullscreen, the screen's pixels): Core Animation would
    /// resample the output layer.
    case drawableMismatch(drawable: CGSize, expected: CGSize)
    /// The display runs a scaled / non-native mode: macOS or the TV resamples the whole framebuffer.
    /// `certain` = false when the native size is only a guess (no mode carries the native flag).
    case scaledMode(mode: CGSize, native: CGSize, certain: Bool)

    var isScaledMode: Bool { if case .scaledMode = self { true } else { false } }
}

enum OutputPixels {
    static let warningText = "Output display is in a scaled mode — set native resolution (flash limiter accuracy)"
    static let uncertainText = "Output display may not be at native resolution — check System Settings › Displays (flash limiter accuracy)"
    static let mismatchText = "Output drawable doesn't match the display's pixels — re-syncing (flash limiter accuracy)"
    static let clearedText = "Output display at native resolution"

    /// Native pixel size for a drawable: bounds (points) × backing scale, rounded, never below 16 px.
    static func drawableSize(bounds: CGSize, scale: CGFloat) -> CGSize {
        let s = scale.isFinite && scale > 0 ? scale : 1
        let w = bounds.width.isFinite ? bounds.width * s : 0
        let h = bounds.height.isFinite ? bounds.height * s : 0
        return CGSize(width: max(w.rounded(), 16), height: max(h.rounded(), 16))
    }

    /// A usable backing scale: the window's own factor if sane, else 1 (never a hard-coded 2: a 1× projector
    /// would get a double-size drawable during hot-plug).
    static func scale(_ s: CGFloat?) -> CGFloat {
        guard let s, s.isFinite, s > 0 else { return 1 }
        return s
    }

    /// Picks the panel's native mode. Prefers a flagged mode (largest if several). Without a flag, the
    /// largest **1×** mode (`pointWidth == w`) as a guess: HiDPI duplicates render a larger backing store than
    /// the panel and would make the native mode look scaled. No 1× mode = unknown.
    static func nativePixels(modes: [DisplayModeFacts]) -> NativeMode? {
        let valid = modes.filter { $0.w > 0 && $0.h > 0 }
        let flagged = valid.filter(\.native)
        let flaggedPick = !flagged.isEmpty
        let pool = flaggedPick ? flagged : valid.filter { $0.pointWidth == $0.w }
        guard let m = pool.max(by: { $0.w * $0.h < $1.w * $1.h }) else { return nil }
        return NativeMode(size: CGSize(width: m.w, height: m.h), flagged: flaggedPick)
    }

    static func issue(_ f: OutputPixelFacts) -> OutputPixelIssue? {
        let expected = drawableSize(bounds: f.windowPixels, scale: 1)
        if f.drawable != expected { return .drawableMismatch(drawable: f.drawable, expected: expected) }
        if f.fullscreen, f.screenPixels.width > 0, f.screenPixels.height > 0 {
            let screen = drawableSize(bounds: f.screenPixels, scale: 1)
            if f.drawable != screen { return .drawableMismatch(drawable: f.drawable, expected: screen) }
        }
        if let mode = f.modePixels, let native = f.native, mode != native.size {
            return .scaledMode(mode: mode, native: native.size, certain: native.flagged)
        }
        if let mode = f.modePixels, mode.width > 0, f.screenPixels.width > 0,
           mode != drawableSize(bounds: f.screenPixels, scale: 1) {
            // Screen backing store ≠ mode framebuffer (odd scale factor): macOS resamples for sure.
            return .scaledMode(mode: mode, native: f.native?.size ?? mode, certain: true)
        }
        return nil
    }

    /// Operator status line. Fullscreen (audience): a certain scaled mode = fail; a guessed one or a drawable
    /// mismatch (transient, re-synced) = warn. The MacBook test window is not audience output (info).
    static func line(_ issue: OutputPixelIssue?, audience: Bool) -> StatusLine? {
        guard let issue else { return nil }
        switch issue {
        case .scaledMode(_, _, let certain):
            if !certain { return StatusLine(severity: audience ? .warn : .info, text: uncertainText) }
            return StatusLine(severity: audience ? .fail : .info, text: warningText)
        case .drawableMismatch:
            return StatusLine(severity: audience ? .warn : .info, text: mismatchText)
        }
    }

    /// Message-log entry for an issue change (the status line is live; the log keeps what the operator must
    /// act on). Scaled modes are logged; a drawable mismatch isn't (transient, the status line shows it).
    /// Clearing a logged scaled mode logs that it cleared, so a stale red message doesn't stay on screen.
    static func message(old: OutputPixelIssue?, new: OutputPixelIssue?, audience: Bool) -> StatusLine? {
        if let n = new, n.isScaledMode, n != old { return line(n, audience: audience) }
        if new == nil || new?.isScaledMode == false, old?.isScaledMode == true {
            return StatusLine(severity: .info, text: clearedText)
        }
        return nil
    }

    static func describe(_ issue: OutputPixelIssue) -> String {
        func s(_ c: CGSize) -> String { "\(Int(c.width))×\(Int(c.height))" }
        switch issue {
        case .drawableMismatch(let d, let e): return "drawable \(s(d)) ≠ native backing \(s(e))"
        case .scaledMode(let m, let n, let c): return "display mode \(s(m)) px, panel native \(s(n)) px\(c ? "" : " (guessed)")"
        }
    }
}
