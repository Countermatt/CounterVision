// RT-SAFE
// Everything the CoreAudio IO thread touches lives in this file.
// Rules: no allocation, no locks, no ARC traffic, no ObjC, no logging, no syscalls.
// The IO proc is a C function; its context is passed as an unretained raw pointer and accessed with
// `_withUnsafeGuaranteedRef`. The context holds strong references (retained on the control thread) and
// uses `Unmanaged` copies of them on the IO thread, so the IO thread never retains or releases.
import CoreAudio
import Darwin
import Synchronization
import VisCore

/// Sample-clock ↔ host-clock mapping shared by the IO thread (writer) and the analysis thread (reader).
/// Survives capture-session re-creation (one instance per `AudioEngine`).
///
/// Ownership: exactly one IO context has `active == true` at a time. The control thread only activates a
/// context after the previous producer was deactivated *and* observed quiescent (`inFlight == 0`), which
/// keeps both this object and the `SPSCFloatRing` single-producer across session changes.
public final class CaptureTimeline: @unchecked Sendable {
    // Seqlock-protected anchor: after the callback that brought the total to `anchorFrames` samples,
    // the sample *after* the last written one corresponds to `anchorHost` (host time at end of block).
    private let seq = Atomic<UInt64>(0)
    private let anchorFrames = Atomic<UInt64>(0)
    private let anchorHost = Atomic<UInt64>(0)

    /// Total samples accepted into the ring (monotonic across sessions).
    public let framesWritten = Atomic<UInt64>(0)
    /// Samples dropped because the ring was full (analysis thread stalled).
    public let droppedFrames = Atomic<UInt64>(0)
    /// Bumped by the control thread whenever the producing session changes.
    public let generation = Atomic<UInt64>(0)
    /// Sample rate of the current session, as Double bit pattern.
    private let sampleRateBits = Atomic<UInt64>(Double(48_000).bitPattern)
    /// Latency compensation (host ticks) subtracted from feature timestamps for the current session.
    public let latencyTicks = Atomic<UInt64>(0)
    /// `framesWritten` when the current session began: samples before it belong to the old session.
    public let sessionStartFrames = Atomic<UInt64>(0)
    /// True when the new session continues the same source without a real gap (make-before-break of the
    /// same device/app): the analyzer keeps its beat phase. False = new source or a gap → reset.
    public let sessionContinuous = Atomic<Bool>(false)

    public init() {}

    public var sampleRate: Double { Double(bitPattern: sampleRateBits.load(ordering: .acquiring)) }

    /// Control thread, while no context is active.
    public func beginSession(sampleRate: Double, latencyTicks: UInt64, continuous: Bool = false) {
        sampleRateBits.store(sampleRate.bitPattern, ordering: .releasing)
        self.latencyTicks.store(latencyTicks, ordering: .releasing)
        sessionContinuous.store(continuous, ordering: .releasing)
        sessionStartFrames.store(framesWritten.load(ordering: .acquiring), ordering: .releasing)
        generation.wrappingAdd(1, ordering: .acquiringAndReleasing)
    }

    /// IO thread. RT-SAFE.
    @inline(__always)
    func publishAnchor(frames: UInt64, host: UInt64) {
        let s = seq.load(ordering: .relaxed)
        seq.store(s &+ 1, ordering: .relaxed)       // odd: write in progress
        atomicMemoryFence(ordering: .releasing)
        anchorFrames.store(frames, ordering: .relaxed)
        anchorHost.store(host, ordering: .relaxed)
        seq.store(s &+ 2, ordering: .releasing)      // even: stable
    }

    /// Reader (analysis thread). Returns nil if no anchor yet. Lock-free; retries while a write is in progress.
    public func anchor() -> (frames: UInt64, host: UInt64)? {
        for _ in 0..<64 {
            let s1 = seq.load(ordering: .acquiring)
            if s1 & 1 != 0 { continue }
            let f = anchorFrames.load(ordering: .relaxed)
            let h = anchorHost.load(ordering: .relaxed)
            atomicMemoryFence(ordering: .acquiring)
            let s2 = seq.load(ordering: .relaxed)
            if s1 == s2 { return s1 == 0 ? nil : (f, h) }
        }
        return nil
    }
}

/// Owns a scratch buffer; held strongly by every context that uses it, so the memory lives at least as
/// long as any context that a (late) IO callback could still run on.
final class ScratchBuffer: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<Float>
    let capacity: Int
    init(capacity: Int) {
        self.capacity = capacity
        pointer = .allocate(capacity: capacity)
        pointer.initialize(repeating: 0, count: capacity)
    }
    deinit { pointer.deallocate() }
}

/// Per-session IO context. Created on the control thread; freed only after its IO proc was destroyed and
/// `inFlight == 0` was observed (otherwise parked forever). Never retained or released on the IO thread.
final class IOContext: @unchecked Sendable {
    // Strong refs (retained here, on the control thread) keep the targets alive for the context's lifetime.
    private let ring: SPSCFloatRing
    private let timeline: CaptureTimeline
    private let scratchBuffer: ScratchBuffer
    // Unmanaged copies used on the IO thread: `_withUnsafeGuaranteedRef` emits no retain/release
    // (checked in the -O disassembly of `visAudioIOProc`).
    private let ringRef: Unmanaged<SPSCFloatRing>
    private let timelineRef: Unmanaged<CaptureTimeline>
    private let scratch: UnsafeMutablePointer<Float>
    private let scratchCapacity: Int
    let selection: ChannelSelection
    let ticksPerFrame: Double
    /// Host ticks per frame, 32.32 fixed point (IO thread uses integer math only).
    let ticksPerFrameQ32: UInt64

    /// true: this context is THE producer (writes ring + timeline). false: monitor only (health stats).
    /// Only the control thread changes it, and only to true after the previous producer is quiescent.
    let active: Atomic<Bool>
    /// Number of IO callbacks currently executing `process` (incremented before `active` is read).
    let inFlight = Atomic<Int>(0)
    /// Health stats of this session (whether or not it is the producer).
    let lastCallbackHost = Atomic<UInt64>(0)
    /// Last callback with any non-zero sample (permission check: a tap without permission is all zeros).
    let lastNonZeroHost = Atomic<UInt64>(0)
    /// Last callback whose block peak exceeded `signalThreshold` (≈ −60 dBFS): "has real signal".
    let lastSignalHost = Atomic<UInt64>(0)
    static let signalThreshold: Float = 0.001

    init(ring: SPSCFloatRing, timeline: CaptureTimeline, selection: ChannelSelection, sampleRate: Double,
         active: Bool = true) {
        self.ring = ring
        self.timeline = timeline
        let sb = ScratchBuffer(capacity: 16_384)   // private to this context
        scratchBuffer = sb
        ringRef = .passUnretained(ring)
        timelineRef = .passUnretained(timeline)
        self.scratch = sb.pointer
        scratchCapacity = sb.capacity
        self.selection = selection
        let tpf = Double(HostTime.host(seconds: 1000)) / 1000 / max(sampleRate, 1)
        ticksPerFrame = tpf.isFinite && tpf > 0 ? tpf : 0
        let q = ticksPerFrame * 4_294_967_296
        ticksPerFrameQ32 = q.isFinite && q > 0 && q < 1e15 ? UInt64(q) : 0
        self.active = Atomic(active)
    }

    /// Control thread: true once no callback is inside `process`.
    var isQuiescent: Bool { inFlight.load(ordering: .sequentiallyConsistent) == 0 }

    /// IO thread. RT-SAFE. Wrapping arithmetic only: no trap sites (checked in the -O disassembly).
    @inline(__always)
    func process(_ input: UnsafePointer<AudioBufferList>, _ inputTime: UnsafePointer<AudioTimeStamp>) {
        // Dekker-style handshake with the control thread (both sides sequentially consistent):
        // control stores active=false then reads inFlight; we increment inFlight then read active.
        inFlight.wrappingAdd(1, ordering: .sequentiallyConsistent)
        defer { inFlight.wrappingSubtract(1, ordering: .sequentiallyConsistent) }
        let isProducer = active.load(ordering: .sequentiallyConsistent)

        let host: UInt64 = (inputTime.pointee.mFlags.contains(.hostTimeValid))
            ? inputTime.pointee.mHostTime : mach_absolute_time()
        lastCallbackHost.store(host, ordering: .relaxed)
        let frames = ChannelRouter.downmix(input, selection: selection, into: scratch, capacity: scratchCapacity)
        guard frames > 0 else { return }

        let scratch = self.scratch
        var peak: Float = 0
        var i = 0
        while i < frames { let a = abs(scratch[i]); if a > peak { peak = a }; i = i &+ 1 }
        if peak > 0 { lastNonZeroHost.store(host, ordering: .relaxed) }
        if peak > Self.signalThreshold { lastSignalHost.store(host, ordering: .relaxed) }
        guard isProducer else { return }

        let tpfQ32 = ticksPerFrameQ32
        timelineRef._withUnsafeGuaranteedRef { timeline in
            let written = ringRef._withUnsafeGuaranteedRef { $0.write(scratch, count: frames) }
            if written < frames {
                timeline.droppedFrames.wrappingAdd(UInt64(truncatingIfNeeded: frames &- written), ordering: .relaxed)
            }
            let w = UInt64(truncatingIfNeeded: written)
            let total = timeline.framesWritten.wrappingAdd(w, ordering: .relaxed).newValue
            // Host time just after the last *written* sample, in 32.32 fixed point (no float→int trap).
            let endHost = host &+ ((w &* tpfQ32) >> 32)
            timeline.publishAnchor(frames: total, host: endHost)
        }
    }
}

/// The HAL IO proc (C calling convention). RT-SAFE.
func visAudioIOProc(_ device: AudioObjectID,
                    _ now: UnsafePointer<AudioTimeStamp>,
                    _ inputData: UnsafePointer<AudioBufferList>,
                    _ inputTime: UnsafePointer<AudioTimeStamp>,
                    _ outputData: UnsafeMutablePointer<AudioBufferList>,
                    _ outputTime: UnsafePointer<AudioTimeStamp>,
                    _ clientData: UnsafeMutableRawPointer?) -> OSStatus {
    guard let clientData else { return noErr }
    Unmanaged<IOContext>.fromOpaque(clientData)._withUnsafeGuaranteedRef { ctx in
        ctx.process(inputData, inputTime)
    }
    return noErr
}
