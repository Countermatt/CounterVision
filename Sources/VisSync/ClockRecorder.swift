import Foundation
import Synchronization
import VisCore

/// One recorded clock input, in the order `ClockArbiter` consumed it.
public struct ClockEvent: Sendable, Equatable, BitwiseCopyable {
    public enum Kind: UInt8, Sendable, BitwiseCopyable { case frame, command }
    public var kind: Kind
    /// Frame: presentation host time. Command: 0.
    public var hostTime: UInt64
    public var hasLink: Bool
    public var link: LinkSnapshot
    public var audio: AudioFeatures
    public var command: ClockCommand
    /// rkbx_link snapshot the frame saw (`hasRkbx` false = none: no receiver, or the profile doesn't use it).
    public var hasRkbx: Bool = false
    public var rkbx: RkbxSnapshot = RkbxSnapshot()

    public static func frame(hostTime: UInt64, link: LinkSnapshot?, audio: AudioFeatures, rkbx: RkbxSnapshot? = nil) -> ClockEvent {
        ClockEvent(kind: .frame, hostTime: hostTime, hasLink: link != nil, link: link ?? LinkSnapshot(),
                   audio: audio, command: .none, hasRkbx: rkbx != nil, rkbx: rkbx ?? RkbxSnapshot())
    }
    public static func command(_ c: ClockCommand) -> ClockEvent {
        ClockEvent(kind: .command, hostTime: 0, hasLink: false, link: LinkSnapshot(), audio: AudioFeatures(), command: c)
    }
}

/// A recorded session: start settings + events.
public struct ClockRecording: Sendable, Equatable {
    public var settings: ClockSettings
    public var events: [ClockEvent]
    public init(settings: ClockSettings, events: [ClockEvent]) { self.settings = settings; self.events = events }
}

public enum ClockRecordingError: Error, Sendable { case badHeader, layoutMismatch, truncated }

// RT-SAFE (record)
/// Dev recorder (L12), never attached in Show Mode. `record` runs on the render thread into a buffer preallocated in `init`
/// (no allocation, no I/O; drops when full). `recording()` / `save(to:)` run on another thread, any time.
///
/// File format (dev only, same build): raw memory layout of the structs, guarded by stride checks.
/// Changing `AudioFeatures`, `LinkSnapshot`, `ClockCommand` or `ClockSettings` invalidates old files.
public final class ClockRecorder: @unchecked Sendable {
    public let capacity: Int
    private let buffer: UnsafeMutablePointer<ClockEvent>
    private let count = Atomic<Int>(0)
    private let droppedCount = Atomic<Int>(0)
    /// Set by `ClockArbiter.attachRecorder` before the first frame.
    public internal(set) var initialSettings = ClockSettings()

    /// ~3 events per frame worst case; 60 fps × 10 min ≈ 36k frames. Each event is `MemoryLayout<ClockEvent>.stride`
    /// bytes (size = capacity × stride; check the stride rather than trusting a fixed number here).
    /// The whole buffer is written here (prefaulted), so `record` never takes a first-touch page fault on the
    /// render thread. Dev tool: never attach a recorder in Show Mode.
    public init(capacity: Int = 200_000) {
        self.capacity = max(1, capacity)
        buffer = .allocate(capacity: self.capacity)
        buffer.initialize(repeating: .command(.none), count: self.capacity)
    }
    deinit { buffer.deallocate() }

    public var recordedCount: Int { count.load(ordering: .acquiring) }
    public var dropped: Int { droppedCount.load(ordering: .relaxed) }

    /// Render thread only.
    public func record(_ e: ClockEvent) {
        let n = count.load(ordering: .relaxed)
        guard n < capacity else { droppedCount.add(1, ordering: .relaxed); return }
        buffer[n] = e
        count.store(n + 1, ordering: .releasing)
    }

    /// Any thread (non-RT): copy of everything recorded so far.
    public func recording() -> ClockRecording {
        let n = count.load(ordering: .acquiring)
        return ClockRecording(settings: initialSettings, events: Array(UnsafeBufferPointer(start: buffer, count: n)))
    }

    public func save(to url: URL) throws { try ClockRecorder.write(recording(), to: url) }

    // MARK: File I/O (non-RT)

    private static let magic: UInt32 = 0x4B4C_4356  // "VCLK"
    private static let version: UInt32 = 3  // 2: ClockSettings without the L11 guard, ClockState lock/coast fields;
                                            // 3: AudioFeatures kick-shaped flag / kick-check report (may fit in padding).
                                            // The rkbx snapshot / settings (2026-11-26) changed both strides: older
                                            // files are rejected by the stride check (`layoutMismatch`).

    public static func write(_ rec: ClockRecording, to url: URL) throws {
        var data = Data()
        func put<T: BitwiseCopyable>(_ v: T) { withUnsafeBytes(of: v) { data.append(contentsOf: $0) } }
        put(magic); put(version)
        put(UInt32(MemoryLayout<ClockEvent>.stride)); put(UInt32(MemoryLayout<ClockSettings>.stride))
        put(UInt64(rec.events.count))
        put(rec.settings)
        rec.events.withUnsafeBytes { data.append(contentsOf: $0) }
        try data.write(to: url, options: .atomic)
    }

    public static func load(from url: URL) throws -> ClockRecording {
        let data = try Data(contentsOf: url)
        return try data.withUnsafeBytes { raw -> ClockRecording in
            var off = 0
            func get<T: BitwiseCopyable>(_: T.Type) throws -> T {
                guard off + MemoryLayout<T>.size <= raw.count else { throw ClockRecordingError.truncated }
                let v = raw.loadUnaligned(fromByteOffset: off, as: T.self)
                off += MemoryLayout<T>.size
                return v
            }
            guard try get(UInt32.self) == magic, try get(UInt32.self) == version else { throw ClockRecordingError.badHeader }
            guard try get(UInt32.self) == UInt32(MemoryLayout<ClockEvent>.stride),
                  try get(UInt32.self) == UInt32(MemoryLayout<ClockSettings>.stride) else { throw ClockRecordingError.layoutMismatch }
            // Corrupt counts must throw, never trap: no unchecked UInt64 -> Int conversion or multiplication.
            guard let n = Int(exactly: try get(UInt64.self)) else { throw ClockRecordingError.truncated }
            let settings = try get(ClockSettings.self)
            let stride = MemoryLayout<ClockEvent>.stride
            let (bytes, overflow) = n.multipliedReportingOverflow(by: stride)
            guard !overflow, n <= (raw.count - off) / max(1, stride), bytes <= raw.count - off else {
                throw ClockRecordingError.truncated
            }
            var events: [ClockEvent] = []
            events.reserveCapacity(n)
            for i in 0..<n { events.append(raw.loadUnaligned(fromByteOffset: off + i * stride, as: ClockEvent.self)) }
            return ClockRecording(settings: settings, events: events)
        }
    }
}

/// Deterministic replay of a recording through a fresh `ClockArbiter` (no Link, no clock reads).
public enum ClockReplayer {
    /// Returns one `ClockState` per recorded frame.
    public static func replay(_ rec: ClockRecording) -> [ClockState] {
        let arbiter = ClockArbiter(link: nil, settings: rec.settings)
        var out: [ClockState] = []
        out.reserveCapacity(rec.events.count)
        for e in rec.events {
            switch e.kind {
            case .command: arbiter.apply(e.command)  // includes recorded handovers
            case .frame: out.append(arbiter.step(at: e.hostTime, link: e.hasLink ? e.link : nil, audio: e.audio,
                                                 rkbx: e.hasRkbx ? e.rkbx : nil))
            }
        }
        return out
    }
}
