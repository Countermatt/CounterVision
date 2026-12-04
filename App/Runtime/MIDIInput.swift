// Read-only CoreMIDI listener (L9). Never creates an output port and never sends anything, so rekordbox
// keeps full control of the DDJ-FLX4 (S4: verified with rekordbox running).
//
// Threads: CoreMIDI calls the input block on its own thread (not the audio IO thread; allocation and the
// shared Mutex are accepted here: user decision 2026-12-04, review S5, CLAUDE.md §3). There we decode, drop messages nobody listens to (unbound controls, unless MIDI-learn is armed),
// coalesce CCs per (source, channel, number), and hop to the main actor ONCE per packet list. Taps keep
// the packet timestamp. The filter + endpoint names live behind a Mutex shared with main.
import CoreMIDI
import Foundation
import Synchronization

final class MIDIShared: Sendable {
    struct State: Sendable {
        var filter = MIDIFilter()
        var names: [UInt32: String] = [:]
    }
    let state = Mutex(State())
}

@MainActor
final class MIDIInput {
    private var client = MIDIClientRef()
    private var port = MIDIPortRef()
    private var connected: [MIDIEndpointRef] = []
    private let shared = MIDIShared()
    private(set) var sourceNames: [String] = []
    private(set) var lastError: String?
    var onMessages: (([MIDIMessage]) -> Void)?
    var onSourcesChanged: (([String]) -> Void)?

    /// Main: which messages should reach the app.
    func setFilter(_ f: MIDIFilter) { shared.state.withLock { $0.filter = f } }

    func start() {
        guard client == 0 else { return }
        // Both blocks run on CoreMIDI threads. They are @Sendable so they do NOT inherit this class's
        // @MainActor isolation (Swift 6 would trap with a queue assertion when CoreMIDI calls them).
        var st = MIDIClientCreateWithBlock("COUNTERVISION" as CFString, &client) { @Sendable [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.connectAll() } }
        }
        guard st == noErr else { lastError = "MIDI unavailable (\(st))"; return }
        let shared = self.shared
        st = MIDIInputPortCreateWithProtocol(client, "in" as CFString, ._1_0, &port) { @Sendable [weak self] list, srcRef in
            // CoreMIDI thread.
            let srcID = UInt32(truncatingIfNeeded: UInt(bitPattern: srcRef))
            let (filter, name) = shared.state.withLock { ($0.filter, $0.names[srcID] ?? "?") }
            var msgs: [MIDIMessage] = []
            for packet in list.unsafeSequence() {
                let ts = packet.pointee.timeStamp
                let host = ts != 0 ? ts : mach_absolute_time()
                // Every message of the packet (a burst shares one timestamp), not just the first (review S4).
                UMPDecoder.forEachChannelVoice(in: MIDIEventPacket.WordCollection(packet)) { m in
                    let kind: MIDIMessage.Kind, value: UInt8
                    switch m.status {
                    case 0x90: kind = .note; value = m.data2
                    case 0x80: kind = .note; value = 0
                    case 0xB0: kind = .cc; value = m.data2
                    default: return
                    }
                    guard filter.accepts(source: name, channel: m.channel, kind: kind, number: m.data1) else { return }
                    msgs.append(MIDIMessage(source: name, channel: m.channel, kind: kind, number: m.data1, value: value, hostTime: host))
                }
            }
            let out = MIDICoalescer.coalesce(msgs)
            guard !out.isEmpty else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onMessages?(out) } }
        }
        guard st == noErr else { lastError = "MIDI input port failed (\(st))"; return }
        connectAll()
    }

    private func connectAll() {
        for src in connected { MIDIPortDisconnectSource(port, src) }
        connected = []
        var names: [String] = []
        var table: [UInt32: String] = [:]
        for i in 0..<MIDIGetNumberOfSources() {
            let s = MIDIGetSource(i)
            guard s != 0 else { continue }
            let n = Self.name(of: s)
            names.append(n)
            table[s] = n
            // refCon = endpoint ref (non-zero), mapped back to its name through the shared table.
            if MIDIPortConnectSource(port, s, UnsafeMutableRawPointer(bitPattern: UInt(s))) == noErr { connected.append(s) }
        }
        shared.state.withLock { $0.names = table }
        sourceNames = names
        onSourcesChanged?(names)
    }

    var flx4Present: Bool { sourceNames.contains { $0.localizedCaseInsensitiveContains("FLX4") } }

    private static func name(of obj: MIDIObjectRef) -> String {
        var s: Unmanaged<CFString>?
        MIDIObjectGetStringProperty(obj, kMIDIPropertyDisplayName, &s)
        return (s?.takeRetainedValue() as String?) ?? "?"
    }
}
