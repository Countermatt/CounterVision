// Thin, non-RT helpers around the CoreAudio HAL property API. Control thread only.
import CoreAudio
import Foundation

enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ sel: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ def: T,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T {
        var addr = address(sel, scope)
        var size = UInt32(MemoryLayout<T>.size)
        var v = def
        let err = withUnsafeMutablePointer(to: &v) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
        return err == noErr ? v : def
    }

    @discardableResult
    static func set<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector, _ value: T,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> OSStatus {
        var addr = address(sel, scope)
        var v = value
        return withUnsafePointer(to: &v) {
            AudioObjectSetPropertyData(obj, &addr, 0, nil, UInt32(MemoryLayout<T>.size), $0)
        }
    }

    static func ids(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                    scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var addr = address(sel, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var out = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        let err = out.withUnsafeMutableBufferPointer { buf -> OSStatus in
            guard let base = buf.baseAddress else { return -1 }
            return AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, base)
        }
        guard err == noErr else { return [] }
        return Array(out.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func string(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String {
        var addr = address(sel)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var ref: Unmanaged<CFString>? = nil
        let err = withUnsafeMutablePointer(to: &ref) { AudioObjectGetPropertyData(obj, &addr, 0, nil, &size, $0) }
        guard err == noErr, let ref else { return "" }
        return ref.takeRetainedValue() as String
    }

    static func channelCount(_ dev: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    /// True when every stream of `dev` in `scope` delivers 32-bit float PCM to IO procs.
    static func streamsAreFloat32(_ dev: AudioObjectID, scope: AudioObjectPropertyScope) -> Bool {
        let streams = ids(dev, kAudioDevicePropertyStreams, scope: scope)
        guard !streams.isEmpty else { return false }
        for s in streams {
            let f: AudioStreamBasicDescription = get(s, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription())
            guard f.mFormatID == kAudioFormatLinearPCM, f.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  f.mBitsPerChannel == 32 else { return false }
        }
        return true
    }

    /// Device latency + safety offset + first stream's latency, frames.
    static func latencyFrames(_ dev: AudioObjectID, scope: AudioObjectPropertyScope) -> UInt32 {
        let dl: UInt32 = get(dev, kAudioDevicePropertyLatency, 0, scope: scope)
        let so: UInt32 = get(dev, kAudioDevicePropertySafetyOffset, 0, scope: scope)
        let streams = ids(dev, kAudioDevicePropertyStreams, scope: scope)
        let sl: UInt32 = streams.first.map { get($0, kAudioStreamPropertyLatency, UInt32(0)) } ?? 0
        return dl &+ so &+ sl
    }

    static func isAlive(_ dev: AudioObjectID) -> Bool {
        get(dev, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) != 0
    }

    struct Process: Equatable {
        let object: AudioObjectID
        let pid: pid_t
        let bundleID: String
    }

    static func processes() -> [Process] {
        ids(system, kAudioHardwarePropertyProcessObjectList).map {
            Process(object: $0, pid: get($0, kAudioProcessPropertyPID, pid_t(-1)),
                    bundleID: string($0, kAudioProcessPropertyBundleID))
        }
    }

    struct Device: Equatable {
        let id: AudioObjectID
        let name: String
        let uid: String
    }

    static func devices(withChannelsIn scope: AudioObjectPropertyScope) -> [Device] {
        ids(system, kAudioHardwarePropertyDevices).compactMap { id in
            guard channelCount(id, scope: scope) > 0 else { return nil }
            return Device(id: id, name: string(id, kAudioObjectPropertyName), uid: string(id, kAudioDevicePropertyDeviceUID))
        }
    }

    /// All devices with input channels, with transport type (control thread / UI, never RT).
    static func inputDevices() -> [InputDeviceInfo] {
        ids(system, kAudioHardwarePropertyDevices).compactMap { id in
            let ch = channelCount(id, scope: kAudioObjectPropertyScopeInput)
            guard ch > 0 else { return nil }
            return InputDeviceInfo(id: id, name: string(id, kAudioObjectPropertyName),
                                   uid: string(id, kAudioDevicePropertyDeviceUID),
                                   transportType: get(id, kAudioDevicePropertyTransportType, UInt32(0)),
                                   inputChannels: ch)
        }
    }

    static func device(_ id: AudioObjectID) -> Device {
        Device(id: id, name: string(id, kAudioObjectPropertyName), uid: string(id, kAudioDevicePropertyDeviceUID))
    }
}

/// An input device as seen by the fallback picker.
public struct InputDeviceInfo: Sendable, Equatable {
    public var id: UInt32
    public var name: String
    public var uid: String
    /// `kAudioDevicePropertyTransportType` (e.g. kAudioDeviceTransportTypeUSB).
    public var transportType: UInt32
    public var inputChannels: Int
    public init(id: UInt32, name: String, uid: String, transportType: UInt32, inputChannels: Int) {
        self.id = id; self.name = name; self.uid = uid; self.transportType = transportType; self.inputChannels = inputChannels
    }
}

/// Pure matching helpers (unit-tested without touching the HAL).
public enum CaptureMatching {
    /// Process objects belonging to the target app: bundle id equal to or prefixed by `bundlePrefix`
    /// (rekordbox: `com.pioneerdj.rekordboxdj`, plus helper processes sharing the prefix). Sorted, unique.
    /// Processes whose bundle id starts with any of `bundlePrefixes` (case-insensitive), sorted, unique.
    public static func targetProcesses(_ list: [(object: UInt32, bundleID: String)], bundlePrefixes: [String]) -> [UInt32] {
        let ps = bundlePrefixes.map { $0.lowercased() }.filter { !$0.isEmpty }
        return Array(Set(list.filter { p in ps.contains { p.bundleID.lowercased().hasPrefix($0) } }.map(\.object))).sorted()
    }

    public static func targetProcesses(_ list: [(object: UInt32, bundleID: String)], bundlePrefix: String) -> [UInt32] {
        let p = bundlePrefix.lowercased()
        return Array(Set(list.filter { !p.isEmpty && $0.bundleID.lowercased().hasPrefix(p) }.map(\.object))).sorted()
    }

    /// Fallback input selection (rekordbox profile). The fallback is ONLY the device the user explicitly
    /// selected by UID, and only if it is eligible (see `isEligibleFallback`). There is no implicit
    /// default: no UID, a UID that is not present, or an ineligible device ⇒ nil (no fallback).
    public static func fallbackInput(selectedUID: String?, inputs: [InputDeviceInfo],
                                     controllerMatch: String) -> InputDeviceInfo? {
        guard let uid = selectedUID, !uid.isEmpty,
              let d = inputs.first(where: { $0.uid == uid }),
              isEligibleFallback(d, controllerMatch: controllerMatch) else { return nil }
        return d
    }

    /// Devices the UI may offer in the fallback picker (same rules as `fallbackInput`).
    public static func eligibleFallbackInputs(_ inputs: [InputDeviceInfo], controllerMatch: String) -> [InputDeviceInfo] {
        inputs.filter { isEligibleFallback($0, controllerMatch: controllerMatch) }
    }

    /// Never eligible: built-in devices (MacBook microphone), Continuity Camera / iPhone microphones,
    /// Bluetooth / Bluetooth LE devices (headset/AirPods microphones), devices without input channels,
    /// and the tapped controller itself (the DDJ-FLX4's USB inputs are silent; they don't carry the master).
    public static func isEligibleFallback(_ d: InputDeviceInfo, controllerMatch: String) -> Bool {
        let banned: Set<UInt32> = [kAudioDeviceTransportTypeBuiltIn,
                                   0x6363_6170,   // 'ccap' = kAudioDeviceTransportTypeContinuityCapture (deprecated name)
                                   kAudioDeviceTransportTypeContinuityCaptureWired,
                                   kAudioDeviceTransportTypeContinuityCaptureWireless,
                                   kAudioDeviceTransportTypeBluetooth,
                                   kAudioDeviceTransportTypeBluetoothLE]
        guard d.inputChannels > 0, !banned.contains(d.transportType) else { return false }
        let m = controllerMatch.lowercased()
        if !m.isEmpty && (d.name.lowercased().contains(m) || d.uid.lowercased().contains(m)) { return false }
        return true
    }

    /// First device whose name or UID contains `match` (case-insensitive). Exact UID match wins.
    public static func device(_ list: [(id: UInt32, name: String, uid: String)], match: String) -> UInt32? {
        let m = match.lowercased()
        guard !m.isEmpty else { return nil }
        if let exact = list.first(where: { $0.uid.lowercased() == m }) { return exact.id }
        return list.first(where: { $0.name.lowercased().contains(m) || $0.uid.lowercased().contains(m) })?.id
    }
}
