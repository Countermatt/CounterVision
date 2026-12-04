// S4 — Shared MIDI spike.
// Listens (read-only, never sends) to MIDI sources — DDJ-FLX4 while rekordbox runs, APC40 mk2 while
// Live runs — and prints decoded messages with their hardware timestamps.
//
//   spike-midi [--seconds 60] [--match FLX4,APC40]   (default: all sources)
//   spike-midi --list
import CoreMIDI
import Foundation
import SpikeKit

let seconds = Args.double("--seconds", 60)
let matches = (Args.value("--match") ?? "").split(separator: ",").map { $0.lowercased() }

func name(of obj: MIDIObjectRef) -> String {
    var s: Unmanaged<CFString>?
    MIDIObjectGetStringProperty(obj, kMIDIPropertyDisplayName, &s)
    return (s?.takeRetainedValue() as String?) ?? "?"
}

let sources = (0..<MIDIGetNumberOfSources()).map { MIDIGetSource($0) }
say("MIDI sources (\(sources.count)):")
for s in sources { say("  • \(name(of: s))") }
if Args.flag("--list") { exit(0) }

var client = MIDIClientRef()
MIDIClientCreateWithBlock("visualiser-spike" as CFString, &client) { _ in }

var timebase = mach_timebase_info_data_t()
mach_timebase_info(&timebase)
func hostSeconds(_ t: MIDITimeStamp) -> Double { Double(t) * Double(timebase.numer) / Double(timebase.denom) / 1e9 }

let lock = NSLock()
var counts: [String: Int] = [:]
var latencies = Stats()  // arrival − hardware timestamp, ms

let names = UnsafeMutablePointer<String>.allocate(capacity: max(sources.count, 1))
var port = MIDIPortRef()
MIDIInputPortCreateWithProtocol(client, "in" as CFString, ._1_0, &port) { listPtr, srcRef in
    let src = srcRef.map { names[Int(bitPattern: $0) - 1] } ?? "?"
    let arrival = hostSeconds(mach_absolute_time())
    for packet in listPtr.unsafeSequence() {
        let words = MIDIEventPacket.WordCollection(packet)
        guard let w = words.first else { continue }
        let type = (w >> 28) & 0xF
        guard type == 0x2 else { continue }  // MIDI 1.0 channel voice
        let status = (w >> 16) & 0xF0, ch = ((w >> 16) & 0x0F) + 1
        let d1 = (w >> 8) & 0x7F, d2 = w & 0x7F
        let kind: String
        switch status {
        case 0x90: kind = d2 > 0 ? "NOTE ON " : "NOTE OFF"
        case 0x80: kind = "NOTE OFF"
        case 0xB0: kind = "CC      "
        case 0xE0: kind = "PITCHBND"
        default:   kind = String(format: "0x%02X    ", status)
        }
        let ts = packet.pointee.timeStamp
        lock.lock()
        counts[src, default: 0] += 1
        if ts != 0 { latencies.add((arrival - hostSeconds(ts)) * 1000) }
        lock.unlock()
        say(String(format: "%-28@ ch%2d  %@  %3d  %3d", src as NSString, ch, kind, d1, d2))
    }
}

var connected = 0
for (i, s) in sources.enumerated() {
    let n = name(of: s)
    names.advanced(by: i).initialize(to: n)
    if matches.isEmpty || matches.contains(where: { n.lowercased().contains($0) }) {
        // refCon = index + 1 (never nil)
        MIDIPortConnectSource(port, s, UnsafeMutableRawPointer(bitPattern: i + 1))
        connected += 1
        say("Listening to: \(n)")
    }
}
if connected == 0 { say("No matching MIDI source. Plug in the FLX4 / APC40 and try --list.") }
say("Move faders, press pads, launch clips… (\(Int(seconds)) s). Check rekordbox/Live still respond normally.")

DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
    lock.lock()
    say("\n— S4 results —")
    for (src, c) in counts.sorted(by: { $0.key < $1.key }) { say("  \(src): \(c) messages") }
    say("Delivery latency (arrival − timestamp): \(latencies.summary())")
    verdict(!counts.isEmpty, "received MIDI while the other app owns the controller")
    if latencies.count > 0 { verdict(latencies.percentile(99) < 5, "delivery latency p99 < 5 ms") }
    say("Manual check: did rekordbox / Live keep full control of the controller (LEDs, jog, pads)? Note it in Spikes/RESULTS.md")
    lock.unlock()
    exit(0)
}
dispatchMain()
