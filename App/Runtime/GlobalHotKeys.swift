// App-wide hotkeys via Carbon `RegisterEventHotKey`: delivered while rekordbox is frontmost, and needs no
// Accessibility / Input Monitoring permission (unlike a global NSEvent monitor). Main actor only: the
// handler is installed on the application event target, which Carbon dispatches on the main run loop.
import Carbon.HIToolbox
import Foundation

@MainActor
final class GlobalHotKeys {
    /// 'VISL'
    private static let signature: OSType = 0x5649_534C
    private var refs: [EventHotKeyRef] = []
    private var ids: [UInt32: HotKeyAction] = [:]
    private var handler: EventHandlerRef?
    /// (action, event host time). The time is the key-down time (GetEventTime = seconds since boot, the
    /// same clock as mach_absolute_time), so taps keep their timing.
    var onAction: ((HotKeyAction, Double) -> Void)?

    /// (Re)registers all enabled bindings. Returns the actions that could not be registered (combo taken by
    /// another app, or a conflict within the set).
    @discardableResult
    func register(_ settings: HotKeySettings) -> [HotKeyAction] {
        installHandlerIfNeeded()
        unregisterAll()
        var failed: [HotKeyAction] = []
        for (i, b) in settings.bindings.enumerated() where b.enabled {
            let id = UInt32(i + 1)
            var ref: EventHotKeyRef?
            let st = RegisterEventHotKey(b.keyCode, b.modifiers, EventHotKeyID(signature: Self.signature, id: id),
                                         GetApplicationEventTarget(), 0, &ref)
            if st == noErr, let ref {
                refs.append(ref)
                ids[id] = b.action
            } else {
                failed.append(b.action)
            }
        }
        return failed
    }

    func unregisterAll() {
        for r in refs { UnregisterEventHotKey(r) }
        refs = []
        ids = [:]
    }

    private func installHandlerIfNeeded() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hk = EventHotKeyID()
            let st = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                       nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            guard st == noErr, hk.signature == GlobalHotKeys.signature else { return OSStatus(eventNotHandledErr) }
            let time = GetEventTime(event)
            let id = hk.id
            let obj = Unmanaged<GlobalHotKeys>.fromOpaque(userData).takeUnretainedValue()
            MainActor.assumeIsolated { obj.fire(id: id, time: time) }
            return noErr
        }, 1, &spec, me, &handler)
    }

    private func fire(id: UInt32, time: Double) {
        guard let a = ids[id] else { return }
        onAction?(a, time)
    }
}
