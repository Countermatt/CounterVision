// VisAudio façade: owns the capture source, the SPSC ring, and the analysis thread that turns samples
// into `AudioFeatures`, published lock-free for any number of consumer threads (one reader per thread).
//
// Threads
//   HAL IO thread      → ring + timeline (CaptureIO.swift, RT-SAFE)
//   "VisAudio.analysis" (Thread, QoS userInteractive) → drains the ring every ≤ 2 ms, runs AudioAnalyzer,
//                        publishes to every registered TripleBuffer. Allocates only when the sample rate
//                        of the capture session changes (new analyzer).
//   capture control queue (AudioCapture) → device/tap management
//   consumers (render, clock, UI) → `latestFeatures()` / `AudioFeaturesReader.latest()`, wait-free
import Darwin
import Foundation
import Synchronization
import VisCore

/// Anything that feeds `ring` + `timeline` (live capture, or a test/offline feeder).
public protocol AudioSource: AnyObject, Sendable {
    func start()
    func stop(completion: (@Sendable () -> Void)?)
    /// Lock-free snapshot, any thread.
    var info: CaptureInfo { get }
    /// UI only (may lock).
    var deviceName: String { get }
}

extension AudioSource {
    public var deviceName: String { "" }
}

extension AudioCapture: AudioSource {}

/// Fixed pool of per-consumer triple buffers. Slot 0 is permanent (`AudioEngine.latestFeatures()`).
final class ReaderSlots: @unchecked Sendable {
    let buffers: [TripleBuffer<AudioFeatures>]
    /// Bit i set = slot i in use. Written by acquire/release (any thread), read by the publisher.
    let mask = Atomic<UInt64>(1)

    init(count: Int) { buffers = (0..<count).map { _ in TripleBuffer(AudioFeatures()) } }

    func acquire() -> Int? {
        while true {
            let m = mask.load(ordering: .acquiring)
            guard let i = (1..<buffers.count).first(where: { m & (1 << UInt64($0)) == 0 }) else { return nil }
            if mask.compareExchange(expected: m, desired: m | (1 << UInt64(i)), ordering: .acquiringAndReleasing).exchanged {
                return i
            }
        }
    }

    func release(_ i: Int) {
        guard i > 0 else { return }
        mask.bitwiseAnd(~(UInt64(1) << UInt64(i)), ordering: .acquiringAndReleasing)
    }

    func publish(_ f: AudioFeatures) {
        let m = mask.load(ordering: .acquiring)
        for i in 0..<buffers.count where m & (UInt64(1) << UInt64(i)) != 0 { buffers[i].publish(f) }
    }
}

/// A private, single-consumer view of the published features. Create one per consumer thread and use
/// it from that thread only (the underlying triple buffer has exactly one reader). Releasing the reader
/// (deinit) frees its slot for reuse.
public final class AudioFeaturesReader: @unchecked Sendable {
    private let slots: ReaderSlots
    private let index: Int
    fileprivate init(slots: ReaderSlots, index: Int) { self.slots = slots; self.index = index }
    deinit { slots.release(index) }
    /// Newest features. Wait-free. Call from ONE thread only.
    public func latest() -> AudioFeatures { slots.buffers[index].latest() }
}

public final class AudioEngine: @unchecked Sendable {
    public struct Configuration: Sendable, Equatable {
        public var capture = CaptureConfiguration()
        public var beat = BeatTrackerConfiguration()
        /// Source of the visual kick hits (`kickHitCount`).
        public var kickHits: KickHitSource = .classic
        /// Ring capacity in seconds at 48 kHz (absorbs analysis-thread stalls).
        public var ringSeconds: Double = 2
        /// Publish a silent snapshot when no samples arrived for this long (capture lost).
        public var staleAfterSeconds: Double = 0.25
        /// After a stall, a ring backlog longer than this is skipped (only the newest ~20 ms are analysed).
        public var maxBacklogSeconds: Double = 0.1
        public init() {}
    }

    public static let maxReaders = 8

    public let configuration: Configuration
    public let ring: SPSCFloatRing
    public let timeline: CaptureTimeline
    public private(set) var source: AudioSource?

    private let slots = ReaderSlots(count: AudioEngine.maxReaders)
    private let running = Atomic<Bool>(false)
    /// Each `start()` gets a new epoch; a loop exits as soon as its epoch is stale, so stop→start never
    /// leaves two analysis threads (the ring has exactly one consumer).
    private let loopEpoch = Atomic<UInt64>(0)
    /// Mutual exclusion between an exiting loop and its successor (the new loop waits for it).
    private let loopAlive = Atomic<Bool>(false)
    /// Diagnostics: number of analysis loops currently inside their drain loop (must be ≤ 1).
    let activeLoops = Atomic<Int>(0)
    let maxActiveLoops = Atomic<Int>(0)

    // Analysis-thread state (only touched by the analysis thread, or by tests calling `drainOnce` while
    // the thread is not running).
    private var analyzer: AudioAnalyzer?
    private var analyzerRate: Double = 0
    private var seenGeneration: UInt64 = 0
    private var framesRead: UInt64 = 0
    private let scratch: UnsafeMutablePointer<Float>
    private let scratchCapacity = 4096
    private var lastDataHost: UInt64 = 0
    private var staleSent = false
    /// Diagnostics: samples skipped by stall recovery.
    private(set) var skippedFrames: UInt64 = 0
    private let ticksPerSecond: Double

    /// - Parameter makeSource: builds the capture source on the engine's ring/timeline. Default: live
    ///   `AudioCapture`. Pass `{ _, _ in nil }` for offline use (feed the ring yourself).
    public init(configuration: Configuration = .init(),
                makeSource: ((SPSCFloatRing, CaptureTimeline, Configuration) -> AudioSource?)? = nil,
                onCaptureChange: (@Sendable (CaptureInfo) -> Void)? = nil) {
        self.configuration = configuration
        ring = SPSCFloatRing(minimumCapacity: Int(configuration.ringSeconds * 48_000 * 2))
        timeline = CaptureTimeline()
        scratch = .allocate(capacity: scratchCapacity)
        scratch.initialize(repeating: 0, count: scratchCapacity)
        ticksPerSecond = Double(HostTime.host(seconds: 1000)) / 1000
        if let makeSource {
            source = makeSource(ring, timeline, configuration)
        } else {
            source = AudioCapture(ring: ring, timeline: timeline, configuration: configuration.capture,
                                  onChange: onCaptureChange)
        }
    }

    deinit { scratch.deallocate() }

    // MARK: - Consumers

    /// Newest features via reader slot 0. Wait-free. Call from ONE thread only (e.g. the render thread);
    /// other threads must use their own `makeFeaturesReader()`.
    public func latestFeatures() -> AudioFeatures { slots.buffers[0].latest() }

    /// Registers an additional single-thread reader (up to `maxReaders - 1` alive at once). Returns nil
    /// when all slots are taken; dropping a reader frees its slot.
    public func makeFeaturesReader() -> AudioFeaturesReader? {
        slots.acquire().map { AudioFeaturesReader(slots: slots, index: $0) }
    }

    /// Lock-free capture snapshot (safe from any thread, including render).
    public var captureInfo: CaptureInfo { source?.info ?? CaptureInfo() }
    /// Producing device name, for the UI (may lock; never from the render/audio threads).
    public var captureDeviceName: String { source?.deviceName ?? "" }

    // MARK: - Lifecycle

    /// Starts capture and the analysis thread. Non-blocking; safe to call from the main thread.
    public func start() {
        guard !running.exchange(true, ordering: .acquiringAndReleasing) else { return }
        let epoch = loopEpoch.add(1, ordering: .acquiringAndReleasing).newValue
        let t = Thread { [self] in
            // Wait for a previous loop (stop → start) to finish its last drain.
            while !loopAlive.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged {
                if loopEpoch.load(ordering: .acquiring) != epoch { return }
                usleep(500)
            }
            let n = activeLoops.add(1, ordering: .acquiringAndReleasing).newValue
            var m = maxActiveLoops.load(ordering: .relaxed)
            while n > m, !maxActiveLoops.compareExchange(expected: m, desired: n, ordering: .relaxed).exchanged {
                m = maxActiveLoops.load(ordering: .relaxed)
            }
            while running.load(ordering: .acquiring) && loopEpoch.load(ordering: .acquiring) == epoch {
                if drainOnce() == 0 {
                    publishStaleIfNeeded()
                    usleep(2000)
                }
            }
            activeLoops.subtract(1, ordering: .acquiringAndReleasing)
            loopAlive.store(false, ordering: .releasing)
        }
        t.name = "VisAudio.analysis"
        t.qualityOfService = .userInteractive
        t.start()
        source?.start()
    }

    /// Stops capture and the analysis thread (asynchronous; returns immediately; the thread exits within
    /// ~2 ms). A following `start()` creates a new loop that waits for the old one to exit first.
    public func stop() {
        running.store(false, ordering: .releasing)
        source?.stop(completion: nil)
    }

    // MARK: - Analysis (analysis thread)

    /// Drains whatever is in the ring through the analyzer and publishes each hop. Returns samples read.
    @discardableResult
    func drainOnce() -> Int {
        let gen = timeline.generation.load(ordering: .acquiring)
        if gen != seenGeneration { beginNewSession(gen) }
        // Only read samples covered by an anchor of the *current* session, so every sample is stamped
        // from the right timeline (never from the previous session's anchor).
        guard let anchor = timeline.anchor(),
              anchor.frames > timeline.sessionStartFrames.load(ordering: .acquiring),
              anchor.frames > framesRead else { return 0 }
        // Read the session's latency BEFORE the re-check, so it is known to belong to this generation.
        let latencyTicks = timeline.latencyTicks.load(ordering: .acquiring)
        // A new session may have begun between the generation check and `anchor()`: bail, next pass
        // handles it.
        guard timeline.generation.load(ordering: .acquiring) == seenGeneration else { return 0 }
        guard let analyzer, analyzerRate > 0 else { return 0 }

        // Stall recovery: if the backlog exceeds `maxBacklogSeconds`, skip to the most recent audio
        // (features are for *now*, not 2 s ago). Tempo is kept; short-memory state is reset.
        let backlog = anchor.frames &- framesRead          // > 0 (guarded above)
        let maxBacklog = maxBacklogFrames(rate: analyzerRate)
        let keep = min(backlog, UInt64(0.02 * analyzerRate))
        if backlog > maxBacklog {
            var toSkip = Int(clamping: backlog - keep)
            var skipped = 0
            while toSkip > 0 {
                let n = ring.read(into: scratch, count: min(scratchCapacity, toSkip))
                if n == 0 { break }
                skipped += n; toSkip -= n
            }
            framesRead &+= UInt64(skipped)
            analyzer.skip(samples: skipped)
            skippedFrames &+= UInt64(skipped)
        }

        let n = ring.read(into: scratch, count: min(scratchCapacity, Int(anchor.frames &- framesRead)))
        guard n > 0 else { return 0 }
        let first = framesRead
        framesRead &+= UInt64(n)

        // Host time of scratch[0]: anchor maps "sample index anchor.frames" ↔ anchor.host.
        let offsetFrames = Double(Int64(bitPattern: first &- anchor.frames))
        let latency = Double(latencyTicks)
        let h = Double(anchor.host) + offsetFrames / analyzerRate * ticksPerSecond - latency
        let firstHost = h.isFinite && h > 0 ? UInt64(min(h, 1.8e19)) : 0
        analyzer.process(scratch, count: n, firstSampleHostTime: firstHost) { publish($0) }
        lastDataHost = HostTime.now()
        staleSent = false
        return n
    }

    /// New producing session: drop samples from before it; rebuild the analyzer on a rate change
    /// (carrying the monotonic counters over); reset the beat state only when there was a real gap.
    /// Continuous handover (same source, same rate, no gap): the old session's unread tail is real, contiguous
    /// audio, so it is analysed (stamped by extrapolating the analyzer's own timeline) instead of dropped —
    /// dropping it would leave the analyzer's sample axis short by the tail and land the published beat grid
    /// late by tail / sr until the PLL pulls it back (review A1). Short state is kept (no `skip` reset).
    private func beginNewSession(_ gen: UInt64) {
        seenGeneration = gen
        let start = timeline.sessionStartFrames.load(ordering: .acquiring)
        let sr = timeline.sampleRate
        let sameRate = sr.isFinite && sr > 0 && abs(sr - analyzerRate) <= 0.5
        if let analyzer, sameRate, timeline.sessionContinuous.load(ordering: .acquiring),
           framesRead < start, analyzer.nextSampleHostTime != 0 {
            // Bound the tail like the stall path: older than `maxBacklog` is skipped (axes advance, short reset).
            let tail = start &- framesRead
            let maxBacklog = maxBacklogFrames(rate: sr)
            if tail > maxBacklog {
                var toSkip = Int(clamping: tail - maxBacklog)
                var skipped = 0
                while toSkip > 0 {
                    let n = ring.read(into: scratch, count: min(scratchCapacity, toSkip))
                    if n == 0 { break }
                    skipped += n; toSkip -= n
                }
                framesRead &+= UInt64(skipped)
                analyzer.skip(samples: skipped)
                skippedFrames &+= UInt64(skipped)
            }
            while framesRead < start {
                let n = ring.read(into: scratch, count: min(scratchCapacity, Int(start - framesRead)))
                if n == 0 { break }
                framesRead &+= UInt64(n)
                analyzer.process(scratch, count: n, firstSampleHostTime: analyzer.nextSampleHostTime) { publish($0) }
            }
            return
        }
        while framesRead < start {
            let n = ring.read(into: scratch, count: min(scratchCapacity, Int(start - framesRead)))
            if n == 0 { break }
            framesRead &+= UInt64(n)
        }
        guard sr.isFinite, sr > 0 else { return }
        if analyzer == nil || !sameRate {
            var cfg = AnalyzerConfiguration(sampleRate: sr, beat: configuration.beat)
            cfg.kickHitSource = configuration.kickHits
            cfg.hopSize = AnalyzerConfiguration.defaultHopSize(sampleRate: sr)
            let new = AudioAnalyzer(configuration: cfg)
            if let old = analyzer { new.carryOver(from: old.features) }
            analyzer = new
            analyzerRate = sr
        } else if !timeline.sessionContinuous.load(ordering: .acquiring) {
            // Same rate, different source or a real-time gap (rekordbox relaunch, device switch):
            // beat phase and onset histories from before the gap must not mix with the new audio.
            analyzer?.resetForDiscontinuity()
        }
        // Continuous, same rate, but the tail could not be analysed (no timeline yet): both axes stay untouched,
        // so `samplesIn == frameIndex * hop + hopFill` still holds; the grid is off by the tail until the PLL
        // corrects it.
    }

    /// Largest backlog (samples) analysed before the stall path skips to the most recent audio.
    private func maxBacklogFrames(rate: Double) -> UInt64 {
        let ringSeconds = Double(ring.capacity) / rate
        let maxBacklogS = min(max(configuration.maxBacklogSeconds, 0.05), max(0.05, 0.9 * ringSeconds))
        return UInt64(maxBacklogS * rate)
    }

    private func publish(_ f: AudioFeatures) { slots.publish(f) }

    /// No samples for `staleAfterSeconds` (device unplugged, tap lost): publish one silent snapshot so
    /// consumers fall back to silence instead of freezing on the last kick.
    private func publishStaleIfNeeded() {
        guard !staleSent, lastDataHost != 0, let analyzer else { return }
        let now = HostTime.now()
        guard HostTime.delta(now, lastDataHost) >= configuration.staleAfterSeconds else { return }
        var f = analyzer.features
        f.hostTime = now
        f.sub = 0; f.low = 0; f.mid = 0; f.high = 0; f.air = 0
        f.rms = 0; f.peak = 0; f.kick = 0; f.snare = 0; f.hat = 0; f.acid = 0; f.acidSweepRate = 0
        f.inputLevelDBFS = -120
        f.silent = true
        f.audioTempoConfidence = 0
        f.audioBeatLocked = false
        // Stale feed: never "locked"; "coasting" iff a tempo/grid exists to coast on (see Contracts.swift).
        f.audioCoasting = f.audioBPM > 0
        f.audioGridKickConfirmed = false
        f.audioGridKickShapedSinceSeed = false
        publish(f)
        staleSent = true
    }
}
