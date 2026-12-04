import AppKit
import Metal
import QuartzCore

/// Fullscreen (or windowed) Metal output on a chosen screen, paced by CAMetalDisplayLink on a
/// dedicated render thread, with real presentation-time statistics. Spike scaffolding only.
public final class DisplayHarness: NSObject, CAMetalDisplayLinkDelegate {
    public let device: MTLDevice
    public let queue: MTLCommandQueue
    public let layer: CAMetalLayer
    public let screen: NSScreen
    public let refresh: Double
    public let window: NSWindow
    public let start = now()
    public let warmup = 1.0

    /// Called on the render thread once per frame: encode into `cb`, drawing to `drawable.texture`.
    public var encode: ((_ cb: MTLCommandBuffer, _ drawable: CAMetalDrawable, _ presentTime: Double) -> Void)?

    private var displayLink: CAMetalDisplayLink!
    private let inFlight = DispatchSemaphore(value: 3)
    private let lock = NSLock()
    public private(set) var presentIntervals = Stats()
    public private(set) var gpuTimes = Stats()
    public private(set) var cpuEncodeTimes = Stats()
    private var lastPresented = 0.0
    public private(set) var callbacks = 0
    public private(set) var hitches: [(at: Double, ms: Double)] = []
    public private(set) var completed = 0
    private var droppedDrawables = 0

    public init(windowed: Bool, preferExternal: Bool = true) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        screen = preferExternal ? (NSScreen.screens.first { $0 != NSScreen.main } ?? NSScreen.main!) : NSScreen.main!
        refresh = Double(screen.maximumFramesPerSecond)
        let frame = windowed ? NSRect(x: screen.frame.minX + 100, y: screen.frame.minY + 100, width: 960, height: 540) : screen.frame
        window = NSWindow(contentRect: frame, styleMask: windowed ? [.titled, .closable] : [.borderless],
                          backing: .buffered, defer: false, screen: screen)
        window.level = windowed ? .normal : .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.backgroundColor = .black
        device = MTLCreateSystemDefaultDevice()!
        queue = device.makeCommandQueue()!
        layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.contentsScale = screen.backingScaleFactor
        layer.drawableSize = CGSize(width: frame.width * screen.backingScaleFactor, height: frame.height * screen.backingScaleFactor)
        let view = NSView(frame: NSRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        view.layer = layer
        window.contentView = view
        super.init()
        say("Screen: \(screen.localizedName)  \(Int(screen.frame.width))×\(Int(screen.frame.height)) pt @ \(screen.backingScaleFactor)x, \(Int(refresh)) Hz")
        window.makeKeyAndOrderFront(nil)
        if !windowed { NSCursor.hide() }
        app.activate(ignoringOtherApps: true)
    }

    private var renderRunLoop: CFRunLoop?
    public private(set) var linkRestarts = 0

    /// (Re)creates the display link. Must run on the render thread.
    private func attachDisplayLink() {
        displayLink?.invalidate()
        displayLink = CAMetalDisplayLink(metalLayer: layer)
        let hz = Float(refresh)
        displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: hz, maximum: hz, preferred: hz)
        displayLink.preferredFrameLatency = 2
        displayLink.delegate = self
        displayLink.add(to: .current, forMode: .default)
    }

    public func run(seconds: Double, onFinish: @escaping () -> Void) -> Never {
        // Start the link only once the window is really on its screen (finding from S3: attaching
        // too early intermittently gave a display link that never fired on the external display).
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [self] in
            let t = Thread { [self] in
                renderRunLoop = CFRunLoopGetCurrent()
                attachDisplayLink()
                RunLoop.current.run()
            }
            t.name = "render"
            t.qualityOfService = .userInteractive
            t.start()
        }
        // Watchdog: if the display link stops calling us, recreate it instead of showing a frozen frame.
        var lastSeen = -1
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [self] _ in
            guard let rl = renderRunLoop else { return }
            if callbacks == lastSeen {
                linkRestarts += 1
                say("⚠️  display link stalled — recreating it (restart #\(linkRestarts))")
                CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [self] in attachDisplayLink() }
                CFRunLoopWakeUp(rl)
            }
            lastSeen = callbacks
        }
        let finish = { onFinish(); NSCursor.unhide(); exit(0) }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { e in if e.keyCode == 53 { finish() }; return e }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { finish() }
        say("Running for \(Int(seconds)) s… (Esc to stop)")
        NSApplication.shared.run()
        exit(0)
    }

    public func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        callbacks += 1
        inFlight.wait()
        let t0 = now()
        let measure = t0 - start > warmup
        guard let cb = queue.makeCommandBuffer() else { inFlight.signal(); return }
        encode?(cb, update.drawable, update.targetPresentationTimestamp)
        update.drawable.addPresentedHandler { [weak self] d in
            guard let self, measure else { return }
            self.lock.lock(); defer { self.lock.unlock() }
            if d.presentedTime == 0 { self.droppedDrawables += 1; return }
            if self.lastPresented > 0 {
                let ms = (d.presentedTime - self.lastPresented) * 1000
                self.presentIntervals.add(ms)
                if ms > 1500 / self.refresh, self.hitches.count < 20 { self.hitches.append((d.presentedTime - self.start, ms)) }
            }
            self.lastPresented = d.presentedTime
        }
        cb.addCompletedHandler { [weak self] cb in
            guard let self else { return }
            self.lock.lock(); self.completed += 1; self.lock.unlock()
            if measure { self.lock.lock(); self.gpuTimes.add((cb.gpuEndTime - cb.gpuStartTime) * 1000); self.lock.unlock() }
            self.inFlight.signal()
        }
        cb.present(update.drawable)
        cb.commit()
        if measure { lock.lock(); cpuEncodeTimes.add((now() - t0) * 1000); lock.unlock() }
    }

    /// Prints frame statistics and returns the missed-frame percentage.
    @discardableResult
    public func report(title: String) -> Double {
        lock.lock(); defer { lock.unlock() }
        let budget = 1000.0 / refresh
        let missed = presentIntervals.samples.filter { $0 > budget * 1.5 }.count
        let pct = presentIntervals.count > 0 ? 100.0 * Double(missed) / Double(presentIntervals.count) : 100
        say("\n— \(title) (\(Int(refresh)) Hz, budget \(String(format: "%.2f", budget)) ms, drawable \(Int(layer.drawableSize.width))×\(Int(layer.drawableSize.height))) —")
        say("Present interval: \(presentIntervals.summary())")
        say("GPU time/frame:   \(gpuTimes.summary())")
        say("CPU encode/frame: \(cpuEncodeTimes.summary())")
        say("Display-link callbacks: \(callbacks)   command buffers completed: \(completed)   link restarts: \(linkRestarts)")
        say("Missed frames: \(missed) (\(String(format: "%.3f", pct)) %)   dropped drawables: \(droppedDrawables)")
        if !hitches.isEmpty { say("Hitches (time since start → interval): " + hitches.map { String(format: "%.2fs→%.0fms", $0.at, $0.ms) }.joined(separator: "  ")) }
        verdict(pct <= 0.1, "≤ 0.1 % missed frames")
        verdict(gpuTimes.percentile(99) < budget * 0.7, "GPU p99 < 70 % of the frame budget")
        return pct
    }
}
