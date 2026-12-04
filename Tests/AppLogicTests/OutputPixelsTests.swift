import Foundation
import Testing
@testable import Visualiser

@Suite struct OutputPixelsTests {
    private func facts(drawable: CGSize, window: CGSize, screen: CGSize, mode: CGSize?, native: CGSize?,
                       flagged: Bool = true, fullscreen: Bool = false) -> OutputPixelFacts {
        OutputPixelFacts(drawable: drawable, windowPixels: window, screenPixels: screen, modePixels: mode,
                         native: native.map { NativeMode(size: $0, flagged: flagged) }, fullscreen: fullscreen)
    }

    @Test func drawableIsNativePixelsUncapped() {
        // 4K TV in "looks like 1080p" HiDPI: 1920×1080 pt × 2 → 3840×2160 px (the old code capped this at 1920).
        #expect(OutputPixels.drawableSize(bounds: CGSize(width: 1920, height: 1080), scale: 2) == CGSize(width: 3840, height: 2160))
        #expect(OutputPixels.drawableSize(bounds: CGSize(width: 3840, height: 2160), scale: 1) == CGSize(width: 3840, height: 2160))
        #expect(OutputPixels.drawableSize(bounds: CGSize(width: 1920, height: 1080), scale: 1) == CGSize(width: 1920, height: 1080))
        #expect(OutputPixels.drawableSize(bounds: .zero, scale: .nan) == CGSize(width: 16, height: 16))
    }

    @Test func native4KIsClean() {
        let k4 = CGSize(width: 3840, height: 2160)
        #expect(OutputPixels.issue(facts(drawable: k4, window: k4, screen: k4, mode: k4, native: k4)) == nil)
        #expect(OutputPixels.line(nil, audience: true) == nil)
    }

    @Test func looksLike1440OnA4KPanelIsScaled() {
        // Everything macOS reports agrees at 5120×2880; only the native-mode comparison catches the downsample.
        let k5 = CGSize(width: 5120, height: 2880), k4 = CGSize(width: 3840, height: 2160)
        let i = OutputPixels.issue(facts(drawable: k5, window: k5, screen: k5, mode: k5, native: k4))
        #expect(i == .scaledMode(mode: k5, native: k4, certain: true))
        #expect(OutputPixels.line(i, audience: true) == StatusLine(severity: .fail, text: OutputPixels.warningText))
        #expect(OutputPixels.line(i, audience: false)?.severity == .info)
    }

    @Test func nonHiDPI1080OnA4KPanelIsScaled() {
        let hd = CGSize(width: 1920, height: 1080), k4 = CGSize(width: 3840, height: 2160)
        #expect(OutputPixels.issue(facts(drawable: hd, window: hd, screen: hd, mode: hd, native: k4)) == .scaledMode(mode: hd, native: k4, certain: true))
    }

    @Test func cappedDrawableIsAMismatch() {
        // The pre-fix behaviour (drawable 1920 on a 3840 backing) must be flagged.
        let hd = CGSize(width: 1920, height: 1080), k4 = CGSize(width: 3840, height: 2160)
        #expect(OutputPixels.issue(facts(drawable: hd, window: k4, screen: k4, mode: k4, native: k4))
                == .drawableMismatch(drawable: hd, expected: k4))
    }

    @Test func backingDifferentFromModeIsScaled() {
        let k4 = CGSize(width: 3840, height: 2160), odd = CGSize(width: 3000, height: 1688)
        #expect(OutputPixels.issue(facts(drawable: odd, window: odd, screen: odd, mode: k4, native: nil)) != nil)
    }

    @Test func nativeModePicking() {
        let m = { (w: Int, h: Int, n: Bool) in DisplayModeFacts(w: w, h: h, native: n) }
        #expect(OutputPixels.nativePixels(modes: [m(1920, 1080, false), m(3840, 2160, true), m(4096, 2160, false)])
                == NativeMode(size: CGSize(width: 3840, height: 2160), flagged: true))
        #expect(OutputPixels.nativePixels(modes: [m(1920, 1080, false), m(3840, 2160, false)])
                == NativeMode(size: CGSize(width: 3840, height: 2160), flagged: false))
        #expect(OutputPixels.nativePixels(modes: []) == nil)
    }
}
