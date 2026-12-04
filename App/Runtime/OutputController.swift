// Output window (O1): borderless fullscreen on the chosen external display, remembered by display UUID,
// survives HDMI unplug/replug. Main actor only.
//
// - Screen-change notifications arrive in bursts: debounced (0.4 s), then the placement is recomputed.
// - Chosen display gone → orderOut + renderer.stop() (the window is never left for macOS to drop onto the
//   MacBook screen over the operator UI). Back → setFrame on that screen, drawableSize/contentsScale,
//   orderFront, renderer.start(in:) (attaches once the window is on screen; watchdog covers the rest).
// - Same display, new mode/frame → setFrame + drawableSize + renderer.displayDidChange(window:).
//   A mode change that keeps the frame in points (1080p ↔ "looks like 1080p" HiDPI) leaves the placement
//   equal, so every reevaluate() and backing-property change also re-syncs the drawable to native pixels.
// - Drawable = native pixels (bounds × backingScaleFactor), never capped: the engine renders ≤ 1080p
//   internally and its nearest-texel final pass is the ONLY upscale, so the flash limiter's per-pixel
//   guarantees hold on the panel. Layer filters are .nearest as a safeguard. A scaled display mode is
//   reported through `pixelLine` (status bar) and logged; checked on screen changes only, never per frame.
//   Expected size = window.convertToBacking(contentView.bounds) and, fullscreen, the screen's pixels; the
//   scale comes from the target screen when placing, else the window's own backingScaleFactor (no 2× fallback).
// - Window: .screenSaver level, joins all Spaces as a stationary auxiliary (no fight with Mission Control),
//   never becomes key (rekordbox / the operator window keep focus), cursor hidden over it.
import AppKit
import CoreGraphics
import os
import QuartzCore
import VisEngine

/// Borderless windows can't become key by default; keep it that way explicitly.
final class OutputWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Hosts the CAMetalLayer and hides the cursor while it is over the output.
final class OutputView: NSView {
    let metalLayer: CAMetalLayer
    private static let blankCursor: NSCursor = {
        let img = NSImage(size: NSSize(width: 8, height: 8))
        return NSCursor(image: img, hotSpot: .zero)
    }()
    var hideCursor = true

    init(layer: CAMetalLayer) {
        metalLayer = layer
        super.init(frame: .zero)
        wantsLayer = true
        self.layer = layer
        layer.backgroundColor = NSColor.black.cgColor
    }
    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for t in trackingAreas { removeTrackingArea(t) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved, .cursorUpdate],
                                       owner: self, userInfo: nil))
    }
    override func cursorUpdate(with event: NSEvent) { applyCursor() }
    override func mouseEntered(with event: NSEvent) { applyCursor() }
    override func mouseMoved(with event: NSEvent) { applyCursor() }
    override func mouseExited(with event: NSEvent) { NSCursor.arrow.set() }
    override func resetCursorRects() {
        if hideCursor { addCursorRect(bounds, cursor: Self.blankCursor) }
    }
    private func applyCursor() { (hideCursor ? Self.blankCursor : NSCursor.arrow).set() }
}

@MainActor
final class OutputController {
    private let renderer: DisplayRenderer
    private let window: OutputWindow
    private let view: OutputView
    private(set) var placement: OutputPlacement = .none
    private var debounce: DispatchWorkItem?
    private var observer: NSObjectProtocol?
    private var resizeObserver: NSObjectProtocol?
    private var backingObserver: NSObjectProtocol?
    private static let log = Logger(subsystem: "Visualiser", category: "output")
    /// Last pixel-exactness check (main actor; recomputed on placement / screen / backing changes only).
    private(set) var pixelIssue: OutputPixelIssue?
    /// Status-bar line for `pixelIssue` (nil = drawable is the panel's native pixels).
    var pixelLine: StatusLine? {
        guard placement != .none else { return nil }
        if case .fullscreen = placement { return OutputPixels.line(pixelIssue, audience: true) }
        return OutputPixels.line(pixelIssue, audience: false)
    }
    /// Old and new issue (main actor, on changes only).
    var onPixelIssueChange: ((_ old: OutputPixelIssue?, _ new: OutputPixelIssue?) -> Void)?
    /// macOS reports extended dynamic range on the output screen (fullscreen only; heuristic for "HDR on":
    /// `maximumPotentialExtendedDynamicRangeColorComponentValue` > 1). nil = unknown / no fullscreen output.
    private(set) var outputHDR: Bool?
    /// True while `configureWindow` runs: its `setFrame` fires didResize synchronously, and a resync there would
    /// use a possibly stale backing scale and re-attach the link mid mode change (the caller re-attaches once).
    private var configuring = false

    /// Current preference (UUID + test-window flag), supplied by the model.
    var preferredUUID: String?
    var builtinTestWindow = false
    var onPlacementChange: ((OutputPlacement) -> Void)?
    /// Idle clock hand-over (review S3/E3, see `RendererHandover`): called before each renderer start attempt
    /// (`firstAttempt` may wait briefly; retries must not block). Must stop the idle clock and return true only
    /// once its thread has exited. False = the renderer is NOT started; retried shortly (bounded fast phase).
    var prepareRendererStart: ((_ firstAttempt: Bool) -> Bool)?
    /// Called only once every render thread has left its loop (`DisplayRenderer.stop(timeout:completion:)`
    /// clean) and no start was requested since: the idle clock may drive the arbiter now.
    var didStopRenderer: (() -> Void)?
    /// Hand-over problems / recoveries for the status bar.
    var onStatus: ((StatusLine) -> Void)?
    private var handover = RendererHandover()
    /// Seconds `DisplayRenderer.stop(timeout:completion:)` may take before reporting unclean.
    private let stopTimeout = 2.0

    private func stopRenderer() {
        let e = handover.newRequest()
        requestStop(epoch: e, attempt: 1)
    }

    private func requestStop(epoch e: UInt64, attempt: Int) {
        renderer.stop(timeout: stopTimeout) { [weak self] clean in
            self?.stopFinished(epoch: e, clean: clean, attempt: attempt)
        }
    }

    private func stopFinished(epoch e: UInt64, clean: Bool, attempt: Int) {
        switch handover.stopFinished(epoch: e, clean: clean, attempt: attempt) {
        case .ignore:
            return
        case .startIdle(let line):
            if let line { onStatus?(line) }
            didStopRenderer?()
        case .retry(let delay, let line):
            if let line { onStatus?(line) }
            Self.log.warning("render stop not confirmed (attempt \(attempt, privacy: .public)): idle clock held back")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.handover.isCurrent(e) else { return }
                    self.requestStop(epoch: e, attempt: attempt + 1)
                }
            }
        case .giveUp(let line):
            Self.log.error("render stop never confirmed: idle clock stays off")
            onStatus?(line)
        }
    }

    private func startRenderer() {
        let e = handover.newRequest()
        attemptStart(epoch: e, attempt: 1)
    }

    private func attemptStart(epoch e: UInt64, attempt: Int) {
        let idleStopped = prepareRendererStart?(attempt == 1) ?? true
        switch handover.idleStopResult(epoch: e, stopped: idleStopped, attempt: attempt) {
        case .ignore:
            return
        case .start(let line):
            if let line { onStatus?(line) }
            renderer.start(in: window)
        case .retry(let delay, let line):
            if let line {
                Self.log.error("idle clock thread did not exit: renderer start held back")
                onStatus?(line)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.handover.isCurrent(e) else { return }
                    self.attemptStart(epoch: e, attempt: attempt + 1)
                }
            }
        }
    }

    init(engine: RenderEngine) throws {
        let layer = CAMetalLayer()
        layer.isOpaque = true
        // Safeguard (flash limiter): if Core Animation ever has to scale this layer, never blend texels.
        layer.magnificationFilter = .nearest
        layer.minificationFilter = .nearest
        renderer = try DisplayRenderer(engine: engine, layer: layer)
        view = OutputView(layer: layer)
        window = OutputWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 540), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = view
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.acceptsMouseMovedEvents = true
        window.title = "COUNTERVISION Output"
        observer = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                          object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
        resizeObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification,
                                                                object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.windowDidResize() }
        }
        backingObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeBackingPropertiesNotification,
                                                                 object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.resyncDrawable() }
        }
    }

    var stats: FrameStatsSnapshot { renderer.stats }
    var isRunning: Bool { renderer.isRunning }
    var refreshRate: Double { renderer.refreshRate }

    // MARK: Displays

    static func displays() -> [DisplayInfo] {
        NSScreen.screens.compactMap { s in
            guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
            let id = CGDirectDisplayID(n.uint32Value)
            guard let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
                  let str = CFUUIDCreateString(nil, u) as String? else { return nil }
            return DisplayInfo(uuid: str, name: s.localizedName, isBuiltin: CGDisplayIsBuiltin(id) != 0, frame: s.frame)
        }
    }

    private static func screen(uuid: String) -> NSScreen? {
        NSScreen.screens.first { s in
            guard let n = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let u = CGDisplayCreateUUIDFromDisplayID(CGDirectDisplayID(n.uint32Value))?.takeRetainedValue() else { return false }
            return (CFUUIDCreateString(nil, u) as String?) == uuid
        }
    }

    /// Screen-change handler. Hides at once if our display vanished (no debounce); re-show is debounced.
    private func screensChanged() {
        if DisplaySelection.mustHideNow(placed: placement, currentUUIDs: Self.displays().map(\.uuid)) {
            stopRenderer()
            window.orderOut(nil)
            placement = .none
            onPlacementChange?(.none)
        }
        scheduleReevaluate()
    }

    func scheduleReevaluate(delay: Double = 0.4) {
        debounce?.cancel()
        let w = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.reevaluate() } }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
    }

    func reevaluate() {
        let new = DisplaySelection.choose(preferredUUID: preferredUUID, builtinTestWindow: builtinTestWindow,
                                          displays: Self.displays())
        let old = placement
        placement = new
        switch DisplaySelection.transition(from: old, to: new) {
        case .nothing:
            // Same placement (frame in points unchanged) but the mode / scale may have changed.
            resyncDrawable()
            return
        case .hide:
            stopRenderer()
            window.orderOut(nil)
        case .show, .move:
            // No idle hand-over in between: straight to the new start (the renderer's generations keep one live
            // render loop; startRenderer() bumps the hand-over epoch, so no pending stop starts the idle clock).
            if old != .none { renderer.stop() }
            configureWindow(for: new)
            window.orderFrontRegardless()
            startRenderer()
        case .reattach:
            configureWindow(for: new)
            renderer.displayDidChange(window: window)
        }
        onPlacementChange?(new)
    }

    private func configureWindow(for p: OutputPlacement) {
        guard let d = p.display else { return }
        configuring = true
        defer { configuring = false }
        let screen = Self.screen(uuid: d.uuid)
        let frame = screen?.frame ?? d.frame
        switch p {
        case .fullscreen:
            window.styleMask = [.borderless]
            window.level = .screenSaver
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            window.setFrame(frame, display: true)
            view.hideCursor = true
        case .testWindow:
            window.styleMask = [.titled, .resizable, .miniaturizable]
            window.level = .normal
            window.collectionBehavior = [.fullScreenAuxiliary]
            let size = NSSize(width: 960, height: 540)
            window.setFrame(NSRect(x: frame.maxX - size.width - 40, y: frame.minY + 60, width: size.width, height: size.height), display: true)
            view.hideCursor = false
        case .none:
            break
        }
        window.invalidateCursorRects(for: view)
        // Target screen's scale (an ordered-out window may still carry the old screen's backing during hot-plug),
        // else the window's own; never a hard-coded 2. If the window's backing lags, the check flags a mismatch
        // and didChangeBackingProperties re-syncs.
        updateDrawableSize(scale: OutputPixels.scale(screen?.backingScaleFactor ?? window.backingScaleFactor))
    }

    /// Native pixels, NOT capped (rt-review 6): the drawable must be the panel's pixels so nothing resamples
    /// after the flash limiter. The engine still renders ≤ `maxInternalSize` (1080p) and its nearest final pass
    /// upscales (RenderEngine.renderRect: 3840×2160 → 1920×1080).
    /// Never touches `maximumDrawableCount` (throws once a CAMetalDisplayLink uses the layer).
    @discardableResult
    private func updateDrawableSize(scale: CGFloat) -> (scaleChanged: Bool, sizeChanged: Bool) {
        let b = window.contentView?.bounds.size ?? window.frame.size
        let size = OutputPixels.drawableSize(bounds: b, scale: scale)
        var scaleChanged = false, sizeChanged = false
        if view.metalLayer.contentsScale != scale { view.metalLayer.contentsScale = scale; scaleChanged = true }
        if view.metalLayer.drawableSize != size { view.metalLayer.drawableSize = size; sizeChanged = true }
        checkPixels(drawableChanged: scaleChanged || sizeChanged)
        return (scaleChanged, sizeChanged)
    }

    /// Re-syncs the drawable with the window's backing (mode / scale change without a placement change, or a
    /// resize). Re-attaches the display link only for a running renderer and only when the scale changed or
    /// the fullscreen output changed size (mode change: refresh rate may differ); a test-window drag doesn't.
    private func resyncDrawable() {
        guard placement != .none, window.isVisible else { return }
        let r = updateDrawableSize(scale: OutputPixels.scale(window.backingScaleFactor))
        var fullscreen = false
        if case .fullscreen = placement { fullscreen = true }
        if renderer.isRunning, r.scaleChanged || (r.sizeChanged && fullscreen) { renderer.displayDidChange(window: window) }
    }

    /// Window resized (test window by the user, fullscreen by a mode change or AppKit): re-sync at once.
    func windowDidResize() {
        guard !configuring else { return }   // configureWindow sizes the drawable itself
        resyncDrawable()
    }

    // MARK: Pixel exactness (main actor, on changes only)

    private func checkPixels(drawableChanged: Bool) {
        let content = window.contentView?.bounds ?? NSRect(origin: .zero, size: window.frame.size)
        let screen = placement.display.flatMap { Self.screen(uuid: $0.uuid) } ?? window.screen
        let screenFrame = screen?.frame.size ?? .zero
        let s = OutputPixels.scale(screen?.backingScaleFactor ?? window.backingScaleFactor)
        var fullscreen = false
        if case .fullscreen = placement { fullscreen = true }
        var facts = OutputPixelFacts(drawable: view.metalLayer.drawableSize,
                                     windowPixels: window.convertToBacking(content).size,
                                     screenPixels: CGSize(width: screenFrame.width * s, height: screenFrame.height * s),
                                     modePixels: nil, native: nil, fullscreen: fullscreen)
        if let n = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            let id = CGDirectDisplayID(n.uint32Value)
            if let m = CGDisplayCopyDisplayMode(id) { facts.modePixels = CGSize(width: m.pixelWidth, height: m.pixelHeight) }
            facts.native = Self.nativePixels(id)
        }
        outputHDR = fullscreen ? screen.map { $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.0 } : nil
        let issue = OutputPixels.issue(facts)
        let issueChanged = issue != pixelIssue
        guard issueChanged || drawableChanged else { return }
        let oldIssue = pixelIssue
        pixelIssue = issue
        // Logged on changes only (main actor, never the frame path); .notice so it persists for `log show`.
        let l = view.metalLayer
        let native = facts.native.map(\.size).map { "\(Int($0.width))×\(Int($0.height))" } ?? "unknown"
        Self.log.notice("""
            output layer: drawable \(Int(l.drawableSize.width))×\(Int(l.drawableSize.height), privacy: .public) \
            contentsScale \(Double(l.contentsScale), privacy: .public) native \(native, privacy: .public) \
            mag \(l.magnificationFilter.rawValue, privacy: .public) min \(l.minificationFilter.rawValue, privacy: .public)
            """)
        if let i = issue {
            Self.log.warning("output not pixel-exact: \(OutputPixels.describe(i), privacy: .public)")
        }
        if issueChanged { onPixelIssueChange?(oldIssue, issue) }
    }

    /// Panel native mode: kDisplayModeNativeFlag (IOKit 0x0200_0000), else the largest 1× mode.
    private static func nativePixels(_ id: CGDirectDisplayID) -> NativeMode? {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode] else { return nil }
        return OutputPixels.nativePixels(modes: modes.map { m in
            DisplayModeFacts(w: m.pixelWidth, h: m.pixelHeight, pointWidth: m.width, native: m.ioFlags & 0x0200_0000 != 0)
        })
    }

    func stop() {
        stopRenderer()
        window.orderOut(nil)
        placement = .none
    }
}
