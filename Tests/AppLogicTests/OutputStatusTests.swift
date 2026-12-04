import Foundation
import Testing
@testable import Visualiser

/// M1 rt-review minors: limiter / resolution status lines, drawable mismatch, native-mode fallback, scaled-mode
/// severity, display checklist items.
@Suite struct OutputStatusTests {
    let hd = CGSize(width: 1920, height: 1080), k4 = CGSize(width: 3840, height: 2160)

    // MARK: Limiter / resolution status

    @Test func limiterLines() {
        #expect(StatusLogic.limiterLine(recovering: false) == nil)
        #expect(StatusLogic.limiterLine(recovering: true) == StatusLine(severity: .warn, text: "Flash limiter dimming (recovering)"))
        #expect(StatusLogic.scaleChangePendingLine(false) == nil)
        #expect(StatusLogic.scaleChangePendingLine(true)
                == StatusLine(severity: .info, text: "Resolution change waits for flashing to settle"))
    }

    @Test func shortRecoveryStaysVisibleAtLeastOneSecond() {
        var d = ReleaseDebouncer()
        // Status tick ~4 Hz; the recovery is seen in one publish only (0.3 s).
        d.update(true, now: 10.0); #expect(d.value)           // shown at once, no rise delay
        d.update(false, now: 10.3); #expect(d.value)
        d.update(false, now: 10.8); #expect(d.value)
        d.update(false, now: 11.2); #expect(d.value)           // 0.9 s low: still shown
        d.update(false, now: 11.31); #expect(!d.value)         // ≥ 1 s low: cleared
        d.update(false, now: 12); #expect(!d.value)
    }

    @Test func releaseDebouncerRestartsHoldAndIgnoresBadTime() {
        var d = ReleaseDebouncer()
        d.update(true, now: 1); d.update(false, now: 1.5)
        d.update(true, now: 2.2)                       // raised again: hold restarts
        d.update(false, now: 2.5); #expect(d.value)
        d.update(false, now: 3.4); #expect(d.value)
        d.update(false, now: 3.6); #expect(!d.value)
        d.update(false, now: .nan); #expect(!d.value)
        d.update(true, now: 5); d.update(false, now: 6)
        d.update(false, now: 4); #expect(d.value)               // time went back: hold restarts, still shown
        d.update(false, now: 5.1); #expect(!d.value)
    }

    @Test func renderDetailShowsRenderedSize() {
        #expect(StatusLogic.renderDetail(width: 1920, height: 1080, flaggedArea: 0, output: "BenQ") == "Render 1920×1080 · BenQ")
        #expect(StatusLogic.renderDetail(width: 1280, height: 720, flaggedArea: 0.123, output: "TV") == "Render 1280×720 · flash area 12 % · TV")
        #expect(StatusLogic.renderDetail(width: 0, height: 0, flaggedArea: .nan, output: "No output") == "Render — · No output")
        #expect(StatusLogic.renderDetail(width: 1920, height: 1080, flaggedArea: 0.005, output: "X") == "Render 1920×1080 · X")
    }

    // MARK: Drawable mismatch / scale

    private func facts(drawable: CGSize, window: CGSize, screen: CGSize, mode: CGSize? = nil,
                       native: NativeMode? = nil, fullscreen: Bool = true) -> OutputPixelFacts {
        OutputPixelFacts(drawable: drawable, windowPixels: window, screenPixels: screen, modePixels: mode,
                         native: native, fullscreen: fullscreen)
    }

    @Test func doubleSizeDrawableOn1xProjectorIsAMismatch() {
        // Old `?? 2` fallback during hot-plug: 1080p 1× projector got a 3840×2160 drawable.
        let i = OutputPixels.issue(facts(drawable: k4, window: hd, screen: hd, mode: hd,
                                         native: NativeMode(size: hd, flagged: true)))
        #expect(i == .drawableMismatch(drawable: k4, expected: hd))
        #expect(OutputPixels.line(i, audience: true) == StatusLine(severity: .warn, text: OutputPixels.mismatchText))
    }

    @Test func staleTwoXBackingOn1xProjectorIsCaughtByScreenPixels() {
        // Hot-plug: the window still carries the MacBook's 2× backing, so drawable and convertToBacking agree
        // (k4); only the fullscreen comparison with the 1× projector's pixels catches it.
        #expect(OutputPixels.issue(facts(drawable: k4, window: k4, screen: hd, mode: hd,
                                         native: NativeMode(size: hd, flagged: true)))
                == .drawableMismatch(drawable: k4, expected: hd))
    }

    @Test func fullscreenDrawableMustCoverTheScreen() {
        // Window backing agrees with the drawable, but the window doesn't cover the screen (stale frame).
        let small = CGSize(width: 1600, height: 900)
        #expect(OutputPixels.issue(facts(drawable: small, window: small, screen: hd, mode: hd)) == .drawableMismatch(drawable: small, expected: hd))
        // The test window is not compared with the screen.
        #expect(OutputPixels.issue(facts(drawable: small, window: small, screen: hd, mode: hd, fullscreen: false)) == nil)
    }

    @Test func scaleFallbackIsTheWindowsNotTwo() {
        #expect(OutputPixels.scale(1) == 1)
        #expect(OutputPixels.scale(2) == 2)
        #expect(OutputPixels.scale(nil) == 1)
        #expect(OutputPixels.scale(0) == 1)
        #expect(OutputPixels.scale(.nan) == 1)
    }

    // MARK: Native-mode fallback

    @Test func fallbackIgnoresHiDPIDuplicates() {
        // 1080p projector with no native flag: the "looks like 1920" HiDPI duplicate renders 3840×2160.
        let modes = [DisplayModeFacts(w: 1920, h: 1080, native: false),
                     DisplayModeFacts(w: 1280, h: 720, native: false),
                     DisplayModeFacts(w: 3840, h: 2160, pointWidth: 1920, native: false)]
        let n = OutputPixels.nativePixels(modes: modes)
        #expect(n == NativeMode(size: hd, flagged: false))
        // Running the native 1080p mode is clean (the old fallback reported it as scaled).
        #expect(OutputPixels.issue(facts(drawable: hd, window: hd, screen: hd, mode: hd, native: n)) == nil)
        // Only HiDPI modes: unknown.
        #expect(OutputPixels.nativePixels(modes: [DisplayModeFacts(w: 3840, h: 2160, pointWidth: 1920, native: false)]) == nil)
        // A flagged mode still wins, HiDPI or not.
        #expect(OutputPixels.nativePixels(modes: modes + [DisplayModeFacts(w: 1280, h: 720, native: true)])
                == NativeMode(size: CGSize(width: 1280, height: 720), flagged: true))
    }

    @Test func dciModeWithoutNativeFlagOnlyWarns() {
        // Many 4K TVs advertise 4096×2160 DCI as a 1× mode; without a native flag it's only a guess.
        let modes = [DisplayModeFacts(w: 3840, h: 2160, native: false), DisplayModeFacts(w: 4096, h: 2160, native: false)]
        let n = OutputPixels.nativePixels(modes: modes)
        let i = OutputPixels.issue(facts(drawable: k4, window: k4, screen: k4, mode: k4, native: n))
        #expect(i == .scaledMode(mode: k4, native: CGSize(width: 4096, height: 2160), certain: false))
        #expect(OutputPixels.line(i, audience: true) == StatusLine(severity: .warn, text: OutputPixels.uncertainText))
    }

    // MARK: Severity and messages

    @Test func scaledModeFailsOnAudienceOutput() {
        let i = OutputPixelIssue.scaledMode(mode: hd, native: k4, certain: true)
        #expect(OutputPixels.line(i, audience: true)?.severity == .fail)
        #expect(OutputPixels.line(i, audience: false)?.severity == .info)
        #expect(OutputPixels.line(.drawableMismatch(drawable: hd, expected: k4), audience: false)?.severity == .info)
    }

    @Test func messagesLogScaledModeAndItsClearing() {
        let scaled = OutputPixelIssue.scaledMode(mode: hd, native: k4, certain: true)
        let mismatch = OutputPixelIssue.drawableMismatch(drawable: hd, expected: k4)
        #expect(OutputPixels.message(old: nil, new: mismatch, audience: true) == nil)       // transient: status line only
        #expect(OutputPixels.message(old: mismatch, new: nil, audience: true) == nil)
        #expect(OutputPixels.message(old: nil, new: scaled, audience: true) == StatusLine(severity: .fail, text: OutputPixels.warningText))
        #expect(OutputPixels.message(old: scaled, new: scaled, audience: true) == nil)
        #expect(OutputPixels.message(old: scaled, new: nil, audience: true) == StatusLine(severity: .info, text: OutputPixels.clearedText))
        #expect(OutputPixels.message(old: scaled, new: mismatch, audience: true)?.text == OutputPixels.clearedText)
    }

    // MARK: Checklist display items

    private func ready() -> ChecklistInputs {
        var i = ChecklistInputs()
        i.audio.status = .running; i.audio.active = .tap
        i.maxTapLevelDBFS = -25; i.audio.levelDBFS = -25; i.audio.silent = false
        i.clock.source = .audio; i.clock.locked = true; i.clock.bpm = 175
        i.flx4MIDIPresent = true; i.rekordboxRunning = true
        i.output = .fullscreen(DisplayInfo(uuid: "P", name: "BenQ", isBuiltin: false, frame: .zero))
        i.onACPower = true; i.focusConfirmed = true
        i.displayMirroring = false; i.outputHDR = false
        i.manualConfirmed = Set(ManualCheck.allCases)
        return i
    }

    private func item(_ i: ChecklistInputs, _ id: ChecklistItem.ID) -> ChecklistItem? {
        Checklist.evaluate(i).first { $0.id == id }
    }

    @Test func displayItemsPresentAndGreen() {
        let items = Checklist.evaluate(ready())
        for id in [ChecklistItem.ID.outputNative, .mirroring, .tvJustScan, .keystone, .hdr] {
            #expect(items.first { $0.id == id }?.state == .ok)
        }
        #expect(item(ready(), .outputNative)?.title == "Output display at native resolution (no scaled mode)")
    }

    @Test func nativeResolutionItem() {
        var i = ready()
        i.outputPixelIssue = .scaledMode(mode: hd, native: k4, certain: true)
        #expect(item(i, .outputNative)?.state == .fail)
        #expect(item(i, .outputNative)?.action == .openDisplaysSettings)
        #expect(!Checklist.isReady(Checklist.evaluate(i)))
        i.outputPixelIssue = .scaledMode(mode: hd, native: k4, certain: false)
        #expect(item(i, .outputNative)?.state == .warn)
        #expect(Checklist.isReady(Checklist.evaluate(i)))
        i.outputPixelIssue = .drawableMismatch(drawable: hd, expected: k4)
        #expect(item(i, .outputNative)?.state == .warn)
        i.output = .none
        #expect(item(i, .outputNative)?.state == .info)
    }

    @Test func mirroringItem() {
        var i = ready()
        i.displayMirroring = true
        #expect(item(i, .mirroring)?.state == .fail)
        #expect(item(i, .mirroring)?.detail == Checklist.mirroringOnDetail)
        i.displayMirroring = nil
        #expect(item(i, .mirroring)?.state == .info)
    }

    @Test func manualDisplayChecks() {
        var i = ready(); i.manualConfirmed = []
        for (id, c) in [(ChecklistItem.ID.tvJustScan, ManualCheck.justScan), (.keystone, .keystoneOff), (.hdr, .hdrOff)] {
            #expect(item(i, id)?.state == .warn)
            #expect(item(i, id)?.action == .confirm(c))
        }
        #expect(Checklist.isReady(Checklist.evaluate(i)))   // reminders, like Focus: never block READY
        i.manualConfirmed = [.hdrOff]
        #expect(item(i, .hdr)?.state == .ok)
        // macOS-side HDR detection (heuristic) overrides the confirmation.
        i.outputHDR = true
        #expect(item(i, .hdr)?.state == .warn)
        #expect(item(i, .hdr)?.detail == Checklist.hdrDetectedDetail)
    }

    @Test func manualChecksResetOnAnotherDisplay() {
        var m = ManualChecks()
        m.outputChanged(uuid: "A")
        m.confirm(.justScan); m.confirm(.keystoneOff)
        m.outputChanged(uuid: nil)          // unplugged: kept
        m.outputChanged(uuid: "A")          // same display back: kept
        #expect(m.confirmed == [.justScan, .keystoneOff])
        m.outputChanged(uuid: "B")          // another TV / projector: check again
        #expect(m.confirmed.isEmpty)
        // Confirmed before any output was placed: kept for the first display.
        var n = ManualChecks(); n.confirm(.hdrOff); n.outputChanged(uuid: "A")
        #expect(n.confirmed == [.hdrOff])
    }
}
