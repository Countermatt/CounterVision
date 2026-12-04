// S1 — App audio capture spike (Core Audio process tap).
// Captures one app's output (rekordbox / Ableton Live) without loopback drivers and shows per-channel
// levels, so we can prove we get the MASTER (FLX4 ch 1/2) and not the headphone CUE (ch 3/4).
//
//   spike-tap --perm                                  show/request the Microphone permission
//   spike-tap --list                                  running audio processes + output devices
//   spike-tap --selftest                              taps an `afplay` tone (checks permission + mechanism)
//   spike-tap --input FLX4 [--seconds 20]             meter a device's INPUT channels directly (no tap, needs Microphone permission)
//   spike-tap --global [--seconds 10]                 ALL system audio (permission check, independent of process targeting)
//   spike-tap --app rekordbox [--seconds 30]          stereo mixdown of the app (ALL its channels mixed)
//   spike-tap --app rekordbox --device FLX4 [--stream N]  per-device tap: keeps the device's channel layout
//
// Must run as an .app for the permission prompt: use Scripts/run-tap.sh (see Spikes/README.md).
import AppKit
import AVFoundation
import CoreAudio
import SpikeKit

// MARK: - Core Audio helpers
func prop<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ def: T,
              scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<T>.size)
    var v = def
    let err = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
    return err == noErr ? v : def
}
func propArray(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, &ids)
    return ids
}
func propString(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String {
    let cf: CFString? = prop(obj, sel, nil as CFString?)
    return (cf as String?) ?? ""
}
func outputChannels(_ dev: AudioObjectID) -> Int { channels(dev, kAudioObjectPropertyScopeOutput) }
func inputChannels(_ dev: AudioObjectID) -> Int { channels(dev, kAudioObjectPropertyScopeInput) }
func channels(_ dev: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                          mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16); defer { raw.deallocate() }
    AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, raw)
    let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
}
let system = AudioObjectID(kAudioObjectSystemObject)

struct Proc { let obj: AudioObjectID; let pid: pid_t; let bundle: String; let outputting: Bool }
func audioProcesses() -> [Proc] {
    propArray(system, kAudioHardwarePropertyProcessObjectList).map {
        Proc(obj: $0, pid: prop($0, kAudioProcessPropertyPID, pid_t(-1)),
             bundle: propString($0, kAudioProcessPropertyBundleID),
             outputting: prop($0, kAudioProcessPropertyIsRunningOutput, UInt32(0)) != 0)
    }
}
func appName(_ pid: pid_t) -> String {
    NSRunningApplication(processIdentifier: pid)?.localizedName ?? ProcessInfo.processInfo.processName(for: pid)
}
extension ProcessInfo {
    func processName(for pid: pid_t) -> String {
        var buf = [CChar](repeating: 0, count: 1024)
        return proc_name(pid, &buf, 1024) > 0 ? String(cString: buf) : "pid \(pid)"
    }
}
struct OutDev { let id: AudioObjectID; let name: String; let uid: String; let channels: Int }
func outputDevices() -> [OutDev] {
    propArray(system, kAudioHardwarePropertyDevices).compactMap {
        let ch = outputChannels($0)
        return ch > 0 ? OutDev(id: $0, name: propString($0, kAudioObjectPropertyName),
                               uid: propString($0, kAudioDevicePropertyDeviceUID), channels: ch) : nil
    }
}

// MARK: - Permission check
if Args.flag("--perm") {
    func describe(_ st: AVAuthorizationStatus) -> String {
        switch st {
        case .authorized: return "✅ authorized"
        case .denied: return "❌ DENIED (turn it on in System Settings › Privacy & Security › Microphone)"
        case .restricted: return "❌ restricted"
        case .notDetermined: return "❔ never asked"
        @unknown default: return "?"
        }
    }
    let host = Bundle.main.bundlePath.hasSuffix(".app") ? "SpikeTap.app" : "the app that launched this (Terminal)"
    say("Microphone permission for \(host): \(describe(AVCaptureDevice.authorizationStatus(for: .audio)))")
    if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
        say("Requesting it now. Answer the macOS prompt…")
        let sem = DispatchSemaphore(value: 0)
        AVCaptureDevice.requestAccess(for: .audio) { _ in sem.signal() }
        _ = sem.wait(timeout: .now() + 60)
        say("Microphone permission now: \(describe(AVCaptureDevice.authorizationStatus(for: .audio)))")
    }
    say("System Audio Recording (process taps) has no public status API. Check System Settings › Privacy & Security › Screen & System Audio Recording.")
    exit(0)
}

// MARK: - List
if Args.flag("--list") {
    say("Audio processes (▶︎ = currently outputting):")
    for p in audioProcesses() {
        say("  \(p.outputting ? "▶︎" : " ") pid \(p.pid)  \(appName(p.pid))  \(p.bundle)")
    }
    let defOut: AudioObjectID = prop(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
    say("\nOutput devices:")
    for d in outputDevices() { say("  \(d.id == defOut ? "*" : " ") \(d.name)  [\(d.channels) ch]  uid=\(d.uid)") }
    exit(0)
}

// MARK: - Mode: direct device input, or process tap
var ioDevice = AudioObjectID(kAudioObjectUnknown)
var tapID = AudioObjectID(kAudioObjectUnknown)
var aggID = AudioObjectID(kAudioObjectUnknown)
var tapChannels = 0
var helper: Process?
var err: OSStatus = noErr
let inputMatch = Args.value("--input")?.lowercased()
if let m = inputMatch {
    let devs = propArray(system, kAudioHardwarePropertyDevices).filter { inputChannels($0) > 0 }
    guard let d = devs.first(where: { propString($0, kAudioObjectPropertyName).lowercased().contains(m)
                                      || propString($0, kAudioDevicePropertyDeviceUID).lowercased().contains(m) }) else {
        say("No input device matching '\(m)'. Input devices:")
        for d in devs { say("  • \(propString(d, kAudioObjectPropertyName))  [\(inputChannels(d)) in]") }
        exit(1)
    }
    ioDevice = d
    let sr: Float64 = prop(d, kAudioDevicePropertyNominalSampleRate, 0)
    say("Direct input: \(propString(d, kAudioObjectPropertyName))  [\(inputChannels(d)) input ch, \(Int(sr)) Hz]. macOS may ask for Microphone access → Allow.")
} else {

// MARK: - Pick the target process
var targetPIDs: [pid_t] = []
if Args.flag("--selftest") {
    let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("spike-tap-tone.wav")
    let fmt = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    let file = try! AVAudioFile(forWriting: url, settings: fmt.settings)
    let n = AVAudioFrameCount(48_000 * 20)
    let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: n)!
    buf.frameLength = n
    for i in 0..<Int(n) {  // 440 Hz left, 880 Hz right, -12 dBFS → we can check channel separation
        buf.floatChannelData![0][i] = 0.25 * sin(2 * .pi * 440 * Float(i) / 48_000)
        buf.floatChannelData![1][i] = 0.25 * sin(2 * .pi * 880 * Float(i) / 48_000)
    }
    try! file.write(from: buf)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/afplay")
    p.arguments = [url.path]
    try! p.run()
    helper = p
    targetPIDs = [p.processIdentifier]
    // Wait until afplay is really outputting (a tap created before that may miss it).
    let waitStart = now()
    while now() - waitStart < 5, !audioProcesses().contains(where: { $0.pid == p.processIdentifier && $0.outputting }) {
        Thread.sleep(forTimeInterval: 0.05)
    }
    say(String(format: "afplay started outputting after %.2f s", now() - waitStart))
    Thread.sleep(forTimeInterval: 0.3)
    say("Self-test: playing a tone through afplay (pid \(p.processIdentifier)). Expected RMS ≈ 0.177 on both channels.")
} else if Args.flag("--global") {
    say("Global tap: capturing ALL system audio. Play something (Music, YouTube…) now.")
} else if let pidStr = Args.value("--pid"), let pid = pid_t(pidStr) {
    targetPIDs = [pid]
} else {
    let wanted = (Args.value("--app") ?? "rekordbox").lowercased()
    targetPIDs = NSWorkspace.shared.runningApplications
        .filter { ($0.localizedName ?? "").lowercased().contains(wanted) || ($0.bundleIdentifier ?? "").lowercased().contains(wanted) }
        .map(\.processIdentifier)
    // helper processes (if any) that output audio on behalf of the app
    for p in audioProcesses() where p.bundle.lowercased().contains(wanted) && !targetPIDs.contains(p.pid) { targetPIDs.append(p.pid) }
    if targetPIDs.isEmpty { say("No running app matching '\(wanted)'. Use --list."); exit(1) }
}

let procObjects: [AudioObjectID] = targetPIDs.compactMap { pid in
    var p = pid
    var obj = AudioObjectID(kAudioObjectUnknown)
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let err = AudioObjectGetPropertyData(system, &addr, UInt32(MemoryLayout<pid_t>.size), &p, &size, &obj)
    return (err == noErr && obj != kAudioObjectUnknown) ? obj : nil
}
if procObjects.isEmpty && !Args.flag("--global") { say("The app has no Core Audio process object yet. Start playback first, then retry."); exit(1) }
if !targetPIDs.isEmpty { say("Tapping: " + targetPIDs.map { "\(appName($0)) (pid \($0))" }.joined(separator: ", ")) }

// MARK: - Create the tap
let defaultOut: AudioObjectID = prop(system, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
let desc: CATapDescription
var mainDevUID = propString(defaultOut, kAudioDevicePropertyDeviceUID)
if let devMatch = Args.value("--device")?.lowercased() {
    guard let dev = outputDevices().first(where: { $0.name.lowercased().contains(devMatch) || $0.uid.lowercased().contains(devMatch) }) else {
        say("No output device matching '\(devMatch)'. Use --list."); exit(1)
    }
    mainDevUID = dev.uid
    let stream = Args.int("--stream", 0)
    desc = CATapDescription(__processes: procObjects.map { NSNumber(value: $0) }, andDeviceUID: dev.uid, withStream: stream)
    desc.isMixdown = false
    say("Per-device tap on \(dev.name) [\(dev.channels) ch], stream \(stream), no mixdown")
} else if Args.flag("--global") {
    desc = CATapDescription(__stereoGlobalTapButExcludeProcesses: [])
} else {
    desc = CATapDescription(__stereoMixdownOfProcesses: procObjects.map { NSNumber(value: $0) })
    say("Stereo mixdown tap (all of the app's channels mixed — includes headphone cue on DJ controllers)")
}
desc.name = "visualiser-spike-tap"
desc.isPrivate = true
desc.muteBehavior = .unmuted

err = AudioHardwareCreateProcessTap(desc, &tapID)
guard err == noErr else { say("AudioHardwareCreateProcessTap failed: \(err)"); exit(1) }

let fmt: AudioStreamBasicDescription = prop(tapID, kAudioTapPropertyFormat, AudioStreamBasicDescription())
say(String(format: "Tap format: %.0f Hz, %u ch, %@, %@", fmt.mSampleRate, fmt.mChannelsPerFrame,
           (fmt.mFormatFlags & kAudioFormatFlagIsFloat) != 0 ? "float" : "int",
           (fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0 ? "non-interleaved" : "interleaved"))

let aggDict: [String: Any] = [
    kAudioAggregateDeviceNameKey: "VisualiserSpikeTap",
    kAudioAggregateDeviceUIDKey: UUID().uuidString,
    kAudioAggregateDeviceMainSubDeviceKey: mainDevUID,
    kAudioAggregateDeviceIsPrivateKey: true,
    kAudioAggregateDeviceIsStackedKey: false,
    kAudioAggregateDeviceTapAutoStartKey: true,
    kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: mainDevUID]],
    kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true,
                                       kAudioSubTapUIDKey: desc.uuid.uuidString]],
]
err = AudioHardwareCreateAggregateDevice(aggDict as CFDictionary, &aggID)
guard err == noErr else { say("AudioHardwareCreateAggregateDevice failed: \(err)"); exit(1) }
ioDevice = aggID
tapChannels = Int(fmt.mChannelsPerFrame)
}  // end tap mode

// MARK: - IO proc: per-channel sum of squares, never blocks (trylock; skips a buffer if contended)
let maxCh = 32
let sumSq = UnsafeMutablePointer<Double>.allocate(capacity: maxCh); sumSq.initialize(repeating: 0, count: maxCh)
let peak = UnsafeMutablePointer<Float>.allocate(capacity: maxCh); peak.initialize(repeating: 0, count: maxCh)
var frames = 0, callbacks = 0, chSeen = 0
var lock = os_unfair_lock()
let periods = Stats()
var lastCallback = 0.0

var ioProc: AudioDeviceIOProcID?
err = AudioDeviceCreateIOProcIDWithBlock(&ioProc, ioDevice, nil) { _, inData, _, _, _ in
    guard os_unfair_lock_trylock(&lock) else { return }
    let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
    var ch = 0, nFrames = 0
    for b in abl {
        guard let data = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
        let nc = Int(b.mNumberChannels)
        nFrames = Int(b.mDataByteSize) / (4 * max(nc, 1))
        for c in 0..<nc where ch + c < maxCh {
            var s = 0.0, pk: Float = 0
            var i = c
            while i < nFrames * nc { let v = data[i]; s += Double(v * v); pk = max(pk, abs(v)); i += nc }
            sumSq[ch + c] += s
            peak[ch + c] = max(peak[ch + c], pk)
        }
        ch += nc
    }
    chSeen = ch; frames += nFrames; callbacks += 1
    let t = now(); if lastCallback > 0 { periods.add((t - lastCallback) * 1000) }; lastCallback = t
    os_unfair_lock_unlock(&lock)
}
guard err == noErr, let ioProc else { say("IOProc create failed: \(err)"); exit(1) }
err = AudioDeviceStart(ioDevice, ioProc)
guard err == noErr else { say("AudioDeviceStart failed: \(err)"); exit(1) }

let seconds = Args.double("--seconds", Args.flag("--selftest") ? 6 : 30)
say("Capturing for \(Int(seconds)) s. On the FLX4: play a track on the master and CUE a different one in the headphones.\n")
var maxRMS = [Double](repeating: 0, count: maxCh)
var silentReports = 0, reports = 0
var tapOffset = 0
/// "T1".. = tap channels; "devIn1".. = the aggregate's sub-device inputs (not from the tap); "in1".. = direct input
func label(_ c: Int) -> String {
    if inputMatch != nil { return "in\(c + 1)" }
    return c >= tapOffset ? "T\(c - tapOffset + 1)" : "devIn\(c + 1)"
}
let start = now()
while now() - start < seconds {
    Thread.sleep(forTimeInterval: 0.5)
    os_unfair_lock_lock(&lock)
    let n = max(frames, 1), chans = chSeen
    tapOffset = inputMatch == nil ? max(0, chans - tapChannels) : 0
    var line = ""
    var allSilent = true
    for c in 0..<chans {
        let rms = sqrt(sumSq[c] / Double(n))
        maxRMS[c] = max(maxRMS[c], rms)
        if rms > 1e-5 && c >= tapOffset { allSilent = false }
        let bar = String(repeating: "▮", count: min(12, Int(rms * 40)))
        line += String(format: "%@ %.3f %-12@ ", label(c) as NSString, rms, bar as NSString)
        sumSq[c] = 0; peak[c] = 0
    }
    frames = 0
    os_unfair_lock_unlock(&lock)
    reports += 1; if allSilent { silentReports += 1 }
    say(chans == 0 ? "(no callbacks yet)" : line)
}

AudioDeviceStop(ioDevice, ioProc)
AudioDeviceDestroyIOProcID(ioDevice, ioProc)
if inputMatch == nil {
    AudioHardwareDestroyAggregateDevice(aggID)
    AudioHardwareDestroyProcessTap(tapID)
}
helper?.terminate()

say("\n— S1 results —")
say("Callbacks: \(callbacks)   callback period: \(periods.summary())")
say("Max RMS per channel: " + maxRMS.prefix(max(chSeen, 1)).enumerated().map { String(format: "%@=%.3f", label($0) as NSString, $1) }.joined(separator: "  "))
if inputMatch == nil { say("(T = tap channels\(tapOffset > 0 ? "; devIn = the output device's own inputs, ignore them" : ""))") }
verdict(callbacks > 0, "delivered audio callbacks")
verdict(silentReports < reports, "audio was not silent (all-silent ⇒ permission missing or app not playing)")
if silentReports == reports && callbacks > 0 && inputMatch == nil {
    let host = Bundle.main.bundleIdentifier == "dev.visualiser.spike-tap" && Bundle.main.bundlePath.hasSuffix(".app") ? "SpikeTap" : "your terminal app (e.g. Terminal)"
    say("→ Callbacks arrive but every sample is 0: macOS is withholding the audio. Allow \(host) in")
    say("  System Settings › Privacy & Security › Screen & System Audio Recording (\"System Audio Recording Only\" section), then retry.")
    say("  Check with: spike-tap --global (plays nothing itself, so start some music first).")
}
if Args.flag("--selftest") {
    verdict(abs(maxRMS[tapOffset] - 0.177) < 0.05 && abs(maxRMS[tapOffset + 1] - 0.177) < 0.05, "self-test tone level ≈ 0.177 on L and R")
}
if inputMatch != nil {
    say("Manual check: does in1/in2 follow rekordbox's MASTER (fader and master volume move it)? Does the headphone CUE stay out?")
}
if Args.value("--device") != nil {
    say("Manual check: master-only track should move T1/T2 only; the cued track should move T3/T4 only.")
}
