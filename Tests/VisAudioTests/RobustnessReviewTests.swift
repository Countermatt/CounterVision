import Foundation
import Testing
import CoreAudio
@testable import VisAudio
import VisCore

private func allFinite(_ f: AudioFeatures) -> Bool {
    [f.sub, f.low, f.mid, f.high, f.air, f.rms, f.peak, f.inputLevelDBFS, f.agcGain, f.kick, f.snare, f.hat,
     f.acid, f.acidSweepRate, f.audioTempoConfidence].allSatisfy(\.isFinite) && f.audioBPM.isFinite
}

/// M1: a single NaN / +Inf / 1e20 sample must not kill the analysis.
@Suite struct BadSampleTests {
    static let cases: [(String, Float)] = [("NaN", .nan), ("+Inf", .infinity), ("-Inf", -.infinity), ("1e20", 1e20)]

    @Test(arguments: [0, 1, 2, 3])
    func analyzerSurvivesBadSample(caseIndex: Int) {
        let (name, bad) = Self.cases[caseIndex]
        var loop = Loop(bpm: 200, seconds: 12)
        let at = 6.0
        loop.synth.buf[Int(at * 44_100)] = bad
        let run = AnalysisRun(loop.synth.buf, sampleRate: 44_100)
        let finite = run.features.allSatisfy(allFinite)
        // Kicks after the bad sample: the first one must come within 1 s, and the rest keep matching.
        let truthAfter = loop.kicks.filter { $0 > at + 0.01 }
        let firstDetected = run.kicks.first { $0 > at + 0.01 } ?? 99
        let sc = OnsetScore(truth: loop.kicks, detected: run.kicks, range: (at + 1)...11.7)
        print(String(format: "bad sample %@: first kick after %.0f ms, P/R after +1 s %.2f/%.2f, BPM %.2f, finite %@",
                     name, (firstDetected - at) * 1000, sc.precision, sc.recall, run.features.last!.audioBPM, finite ? "yes" : "NO"))
        #expect(finite)
        #expect(firstDetected - (truthAfter.first ?? at) < 1.0)
        #expect(sc.precision >= 0.95 && sc.recall >= 0.95)
        #expect(abs(run.features.last!.audioBPM - 200) <= 1)
    }

    @Test func ioPathSanitisesBadSamples() {
        // NaN/Inf straight from the HAL buffer list: the router output must be finite and clamped.
        let abl = AudioBufferList.allocate(maximumBuffers: 1)
        let p = UnsafeMutablePointer<Float>.allocate(capacity: 8)
        let vals: [Float] = [.nan, .infinity, -.infinity, 1e20, -1e20, 0.5, 3.9, -5]
        for (i, v) in vals.enumerated() { p[i] = v }
        abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 32, mData: p)
        var out = [Float](repeating: 0, count: 8)
        _ = ChannelRouter.downmix(UnsafePointer(abl.unsafeMutablePointer), selection: .deviceInput(), into: &out, capacity: 8)
        #expect(out == [0, 0, 0, 4, -4, 0.5, 3.9, -4])
        p.deallocate(); free(abl.unsafeMutablePointer)
    }
}

@Suite struct CapturePolicyTests {
    let t0 = HostTime.host(seconds: 100)
    func at(_ s: Double) -> UInt64 { t0 + HostTime.host(seconds: s) }
    func health(start: Double, signal: Double?) -> CapturePolicy.Health {
        .init(startHost: at(start), lastSignalHost: signal.map { at($0) } ?? 0)
    }

    @Test func tapWithSignalWins() {
        let now = at(10)
        #expect(CapturePolicy.producer(tap: health(start: 0, signal: 9.9), input: health(start: 0, signal: 9.9),
                                       current: .deviceInput, now: now, silenceTimeout: 4) == .processTap)
    }

    @Test func silentTapFallsBackToInputWithSignal() {
        let now = at(10)
        let tap = health(start: 0, signal: 5)        // silent for 5 s (paused / no permission)
        let input = health(start: 6, signal: 9.9)
        #expect(CapturePolicy.wantsFallback(tap: tap, now: now, silenceTimeout: 4))
        #expect(CapturePolicy.producer(tap: tap, input: input, current: .processTap, now: now, silenceTimeout: 4) == .deviceInput)
    }

    @Test func briefTapGapDoesNotSwitch() {
        let now = at(10)
        let tap = health(start: 0, signal: 8)        // 2 s gap < timeout
        #expect(!CapturePolicy.wantsFallback(tap: tap, now: now, silenceTimeout: 4))
        #expect(CapturePolicy.producer(tap: tap, input: health(start: 0, signal: 9.9), current: .processTap,
                                       now: now, silenceTimeout: 4) == .processTap)
    }

    @Test func staysOnInputWhileItHasSignalUntilTapReturns() {
        var now = at(20)
        let tap = health(start: 0, signal: 5)
        #expect(CapturePolicy.producer(tap: tap, input: health(start: 6, signal: 19.9), current: .deviceInput,
                                       now: now, silenceTimeout: 4) == .deviceInput)
        now = at(21)
        #expect(CapturePolicy.producer(tap: health(start: 0, signal: 20.9), input: health(start: 6, signal: 20.9),
                                       current: .deviceInput, now: now, silenceTimeout: 4) == .processTap)
    }

    @Test func noTapNoSignalUsesWhateverExists() {
        let now = at(10)
        #expect(CapturePolicy.producer(tap: nil, input: health(start: 0, signal: nil), current: .none,
                                       now: now, silenceTimeout: 4) == .deviceInput)
        #expect(CapturePolicy.producer(tap: nil, input: nil, current: .none, now: now, silenceTimeout: 4) == .none)
        #expect(CapturePolicy.producer(tap: health(start: 0, signal: nil), input: nil, current: .none,
                                       now: now, silenceTimeout: 4) == .processTap)
    }
}

@Suite struct SnapshotAndReaderTests {
    @Test func atomicSnapshotMultiReaderNeverTorn() async {
        var a = CaptureInfo(); a.sampleRate = 44_100; a.tapChannelCount = 4; a.controlHeartbeatHost = 1
        var b = CaptureInfo(); b.sampleRate = 48_000; b.tapChannelCount = 2; b.controlHeartbeatHost = 2
        b.status = .failed(-50); b.activeSource = .deviceInput
        let snap = AtomicSnapshot(a)
        let (av, bv) = (a, b)
        await withTaskGroup(of: Int.self) { g in
            g.addTask {
                for i in 0..<20_000 { snap.publish(i & 1 == 0 ? av : bv) }
                return 0
            }
            for _ in 0..<3 {
                g.addTask {
                    var torn = 0
                    for _ in 0..<20_000 { let v = snap.load(); if v != av && v != bv { torn += 1 } }
                    return torn
                }
            }
            var torn = 0
            for await t in g { torn += t }
            #expect(torn == 0)
        }
    }

    @Test func readerSlotsAreReleased() {
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        var readers: [AudioFeaturesReader] = []
        while let r = engine.makeFeaturesReader() { readers.append(r) }
        #expect(readers.count == AudioEngine.maxReaders - 1)
        #expect(engine.makeFeaturesReader() == nil)
        readers.removeLast(2)
        let r1 = engine.makeFeaturesReader(), r2 = engine.makeFeaturesReader()
        #expect(r1 != nil && r2 != nil)
        #expect(engine.makeFeaturesReader() == nil)
    }
}

@Suite struct EngineRecoveryTests {
    func feed(_ engine: AudioEngine, _ ctx: IOContext, _ samples: ArraySlice<Float>, startHost: UInt64, sr: Double, drain: Bool = true) {
        let abl = AudioBufferList.allocate(maximumBuffers: 1)
        let p = UnsafeMutablePointer<Float>.allocate(capacity: 512)
        defer { p.deallocate(); free(abl.unsafeMutablePointer) }
        var i = samples.startIndex
        while i + 512 <= samples.endIndex {
            for f in 0..<512 { p[f] = samples[i + f] }
            abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 2048, mData: p)
            var ts = AudioTimeStamp(); ts.mFlags = .hostTimeValid
            ts.mHostTime = startHost + HostTime.host(seconds: Double(i - samples.startIndex) / sr)
            ctx.process(UnsafePointer(abl.unsafeMutablePointer), &ts)
            if drain { engine.drainOnce() }
            i += 512
        }
    }

    @Test func countersOnlyIncreaseAcrossRateChange() {
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        let l44 = Loop(bpm: 200, seconds: 5)
        engine.timeline.beginSession(sampleRate: 44_100, latencyTicks: 0)
        let c44 = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: 44_100)
        feed(engine, c44, l44.synth.buf[...], startHost: AnalysisRun.baseHost, sr: 44_100)
        let before = engine.latestFeatures()
        c44.active.store(false, ordering: .sequentiallyConsistent)
        let l48 = Loop(bpm: 200, seconds: 3, sampleRate: 48_000)
        engine.timeline.beginSession(sampleRate: 48_000, latencyTicks: 0)
        let c48 = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: 48_000)
        feed(engine, c48, l48.synth.buf[...], startHost: AnalysisRun.baseHost + HostTime.host(seconds: 6), sr: 48_000)
        let after = engine.latestFeatures()
        print("counters: kick \(before.kickCount) → \(after.kickCount), hat \(before.hatCount) → \(after.hatCount)")
        #expect(before.kickCount > 10)
        #expect(after.kickCount > before.kickCount)
        #expect(after.hatCount >= before.hatCount && after.snareCount >= before.snareCount)
        #expect(after.lastKickHostTime > before.lastKickHostTime)
    }

    @Test func continuousSessionKeepsTempo() {
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        let loop = Loop(bpm: 200, seconds: 12)
        let sr = 44_100.0
        engine.timeline.beginSession(sampleRate: sr, latencyTicks: 0)
        let c1 = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: sr)
        let half = 6 * 44_100 / 512 * 512
        feed(engine, c1, loop.synth.buf[0..<half], startHost: AnalysisRun.baseHost, sr: sr)
        #expect(abs(engine.latestFeatures().audioBPM - 200) <= 1)
        // Make-before-break handover on the same device: continuous → tempo survives.
        c1.active.store(false, ordering: .sequentiallyConsistent)
        engine.timeline.beginSession(sampleRate: sr, latencyTicks: 0, continuous: true)
        let c2 = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: sr)
        feed(engine, c2, loop.synth.buf[half..<(half + 512 * 20)],
             startHost: AnalysisRun.baseHost + HostTime.host(seconds: Double(half) / sr), sr: sr)
        let f = engine.latestFeatures()
        print(String(format: "continuous handover: BPM %.2f conf %.2f", f.audioBPM, f.audioTempoConfidence))
        #expect(abs(f.audioBPM - 200) <= 1 && f.audioTempoConfidence > 0.5)
    }

    @Test func backlogAfterStallIsSkipped() {
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        let loop = Loop(bpm: 200, seconds: 12)
        let sr = 44_100.0
        engine.timeline.beginSession(sampleRate: sr, latencyTicks: 0)
        let ctx = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: sr)
        let a = 6 * 44_100 / 512 * 512, b = a + 512 * 86   // ≈ 1 s stall
        feed(engine, ctx, loop.synth.buf[0..<a], startHost: AnalysisRun.baseHost, sr: sr)
        // Analysis thread stalls ~1 s: the IO keeps writing.
        feed(engine, ctx, loop.synth.buf[a..<b], startHost: AnalysisRun.baseHost + HostTime.host(seconds: Double(a) / sr), sr: sr, drain: false)
        engine.drainOnce()
        let f = engine.latestFeatures()
        let lag = Double(b) / sr - AnalysisRun.seconds(f.hostTime)
        print(String(format: "stall: skipped %.0f ms, newest feature %.1f ms behind the IO, BPM %.2f", Double(engine.skippedFrames) / sr * 1000, lag * 1000, f.audioBPM))
        #expect(engine.skippedFrames > UInt64(0.8 * sr))
        #expect(lag < 0.03)
        #expect(abs(f.audioBPM - 200) <= 1)
        // Keeps working and detecting kicks afterwards (2 s at 200 BPM ≈ 6.7 kicks).
        let k0 = f.kickCount
        feed(engine, ctx, loop.synth.buf[b..<(b + 512 * 172)], startHost: AnalysisRun.baseHost + HostTime.host(seconds: Double(b) / sr), sr: sr)
        #expect(engine.latestFeatures().kickCount >= k0 + 6)
    }

    @Test func monitorContextUpdatesHealthButNeverWrites() {
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        let ctx = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: 44_100, active: false)
        let abl = AudioBufferList.allocate(maximumBuffers: 1)
        let p = UnsafeMutablePointer<Float>.allocate(capacity: 64); p.initialize(repeating: 0.5, count: 64)
        abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 256, mData: p)
        var ts = AudioTimeStamp(); ts.mFlags = .hostTimeValid; ts.mHostTime = 12345
        ctx.process(UnsafePointer(abl.unsafeMutablePointer), &ts)
        #expect(engine.ring.availableToRead == 0)
        #expect(ctx.lastSignalHost.load(ordering: .relaxed) == 12345)
        #expect(ctx.lastNonZeroHost.load(ordering: .relaxed) == 12345)
        #expect(ctx.isQuiescent)
        p.deallocate(); free(abl.unsafeMutablePointer)
    }
}

@Suite struct ListenerQueueTests {
    /// A listener delivery whose control-queue work performs a (modelled) listener removal must not stall
    /// the control queue: deliveries run on the listener queue and only hop to the control queue, so the
    /// removal (which waits for in-flight deliveries) never waits on itself. No HAL objects are touched.
    @Test func listenerTriggeredRetireDoesNotStallHeartbeat() async throws {
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        let capture = AudioCapture(ring: engine.ring, timeline: engine.timeline)
        capture.listenerHook = { [unowned capture] in
            capture.modelListenerRemoval()   // what retire() → AudioObjectRemovePropertyListenerBlock does
            capture.stampHeartbeat()
        }
        #expect(capture.info.controlHeartbeatHost == 0)
        for _ in 0..<5 { capture.simulateListenerDelivery() }
        var waited = 0
        while capture.info.controlHeartbeatHost == 0 && waited < 100 {
            try await Task.sleep(nanoseconds: 10_000_000); waited += 1
        }
        print("listener → control hop: heartbeat after \(waited * 10) ms")
        #expect(capture.info.controlHeartbeatHost != 0)
        capture.listenerHook = nil
    }
}

@Suite struct BacklogConfigTests {
    @Test(arguments: [0.0, -1.0, 1000.0])
    func extremeBacklogSettingsAreClamped(seconds: Double) {
        var cfg = AudioEngine.Configuration()
        cfg.maxBacklogSeconds = seconds
        let engine = AudioEngine(configuration: cfg, makeSource: { _, _, _ in nil })
        let loop = Loop(bpm: 200, seconds: 4)
        engine.timeline.beginSession(sampleRate: 44_100, latencyTicks: 0)
        let ctx = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: 44_100)
        EngineRecoveryTests().feed(engine, ctx, loop.synth.buf[...], startHost: AnalysisRun.baseHost, sr: 44_100, drain: false)
        engine.drainOnce()   // one big backlog
        let f = engine.latestFeatures()
        #expect(f.hostTime > 0)
        #expect(f.hostTime >= AnalysisRun.baseHost)
    }
}
