// Visualiser app entry point (M1.6, show-control). AppKit lifecycle + SwiftUI operator window.
// `@testable import Visualiser` has no side effects: nothing is created until `main` runs this file.
import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var model: AppModel?
    private var window: NSWindow?
    private var showModeSink: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = AppModel()
        self.model = model
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 860),
                         styleMask: [.titled, .resizable, .miniaturizable, .closable], backing: .buffered, defer: false)
        w.title = "COUNTERVISION"
        w.appearance = NSAppearance(named: .darkAqua)
        w.backgroundColor = Stage.nsBackground
        w.contentView = NSHostingView(rootView: OperatorView(model: model))
        w.isReleasedWhenClosed = false
        w.delegate = self
        // Operator window on the MacBook screen (the built-in display).
        if let builtin = NSScreen.screens.first(where: { s in
            (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDisplayIsBuiltin($0.uint32Value) != 0 } ?? false
        }) {
            w.setFrame(builtin.visibleFrame, display: false)
        } else {
            w.center()
        }
        w.makeKeyAndOrderFront(nil)
        window = w
        NSApp.activate()
        // Show Mode: the operator window can't be minimised (it could get lost mid-set).
        showModeSink = model.$showMode.sink { [weak self] on in
            MainActor.assumeIsolated { self?.applyShowMode(on) }
        }
        model.start()
    }

    private func applyShowMode(_ on: Bool) {
        guard let w = window else { return }
        if on {
            if w.isMiniaturized { w.deminiaturize(nil) }
            w.styleMask.remove(.miniaturizable)
        } else {
            w.styleMask.insert(.miniaturizable)
        }
    }

    /// Dock click / Window menu: always bring the operator window back.
    @objc func showOperatorWindow(_ sender: Any?) {
        guard let w = window else { return }
        if w.isMiniaturized { w.deminiaturize(nil) }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showOperatorWindow(nil)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) { model?.shutdown() }

    /// Never quit by accident during a show: closing the operator window only hides it in Show Mode.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if model?.showMode == true { model?.post(.warn, "Show Mode: exit Show Mode before closing"); return false }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model?.showMode == true {
            model?.post(.warn, "Show Mode: exit Show Mode (hold the red badge or ⌘⇧S) before quitting")
            return .terminateCancel
        }
        return .terminateNow
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.regular)

// Minimal main menu (Quit + standard edit items so ⌘Q works and text fields behave).
let mainMenu = NSMenu()
let appItem = NSMenuItem()
mainMenu.addItem(appItem)
let appMenu = NSMenu()
appMenu.addItem(withTitle: "Quit COUNTERVISION", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
appItem.submenu = appMenu
let windowItem = NSMenuItem()
mainMenu.addItem(windowItem)
let windowMenu = NSMenu(title: "Window")
let operatorItem = NSMenuItem(title: "Operator Window", action: #selector(AppDelegate.showOperatorWindow(_:)), keyEquivalent: "1")
operatorItem.target = delegate
windowMenu.addItem(operatorItem)
windowItem.submenu = windowMenu
app.windowsMenu = windowMenu
app.mainMenu = mainMenu
app.run()
