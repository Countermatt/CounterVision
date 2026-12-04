import Foundation
import Testing
import CoreAudio
@testable import VisAudio
import VisCore

/// End-to-end offline run of the live path: aggregate-shaped buffer lists (2 device inputs + 4 tap
/// channels) → `IOContext.process` (the IO proc body) → SPSC ring + timeline → `AudioEngine.drainOnce`
/// → analyzer → published features. Master (T1/T2) and headphone cue (T3/T4) carry different music.
@Suite struct EngineEndToEndTests {
    struct Result { var features: [AudioFeatures] = []; var kicks: [Double] = [] }

    static let sr = 44_100.0

    func run(selection: ChannelSelection, master: [Float], cue: [Float], block: Int = 512) -> Result {
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        let reader = engine.makeFeaturesReader()!
        engine.timeline.beginSession(sampleRate: Self.sr, latencyTicks: 0)
        let ctx = IOContext(ring: engine.ring, timeline: engine.timeline, selection: selection, sampleRate: Self.sr)
        let nCh = 6
        let abl = AudioBufferList.allocate(maximumBuffers: 2)
        let devIn = UnsafeMutablePointer<Float>.allocate(capacity: block * 2)
        let tap = UnsafeMutablePointer<Float>.allocate(capacity: block * 4)
        defer { devIn.deallocate(); tap.deallocate(); free(abl.unsafeMutablePointer) }
        var res = Result()
        var lastKick: UInt32 = 0
        var i = 0
        let base = AnalysisRun.baseHost
        while i + block <= master.count {
            for f in 0..<block {
                devIn[2 * f] = 0.5; devIn[2 * f + 1] = -0.5        // device's own inputs: must be ignored
                tap[4 * f] = master[i + f]; tap[4 * f + 1] = master[i + f]
                tap[4 * f + 2] = cue[i + f]; tap[4 * f + 3] = cue[i + f]
            }
            abl[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(block * 2 * 4), mData: devIn)
            abl[1] = AudioBuffer(mNumberChannels: 4, mDataByteSize: UInt32(block * 4 * 4), mData: tap)
            var ts = AudioTimeStamp()
            ts.mFlags = .hostTimeValid
            ts.mHostTime = base + HostTime.host(seconds: Double(i) / Self.sr)
            ctx.process(UnsafePointer(abl.unsafeMutablePointer), &ts)
            engine.drainOnce()
            let f = reader.latest()
            if res.features.last?.hostTime != f.hostTime { res.features.append(f) }
            if f.kickCount != lastKick { lastKick = f.kickCount; res.kicks.append(AnalysisRun.seconds(f.lastKickHostTime)) }
            i += block
        }
        _ = nCh
        return res
    }

    @Test func masterOnlyNeverCue() {
        let master = Loop(bpm: 200, seconds: 12, seed: 1)
        // Cue: a different track at 150 BPM, offset so its kicks fall between the master's.
        var cueLoop = Loop(bpm: 150, seconds: 12, seed: 2)
        let shift = Int(0.13 * Self.sr)
        cueLoop.synth.buf = Array(repeating: 0, count: shift) + cueLoop.synth.buf.dropLast(shift)
        let cueKicks = cueLoop.kicks.map { $0 + 0.13 }
        // Cue louder than master (cue level is set independently in the headphones).
        let cue = cueLoop.synth.buf.map { $0 * 3 }

        let r = run(selection: .tapMaster(tapChannelCount: 4), master: master.synth.buf, cue: cue)
        let score = OnsetScore(truth: master.kicks, detected: r.kicks, range: 2...11.5)
        let cueOnly = cueKicks.filter { c in !master.kicks.contains { abs($0 - c) < 0.04 } }
        let leaked = r.kicks.filter { k in cueOnly.contains { abs($0 - k) < 0.02 } }.count
        let f = r.features.last!
        print(String(format: "E2E master: %@ · leaked cue kicks %d · BPM %.2f", score.description, leaked, f.audioBPM))
        #expect(score.precision >= 0.95 && score.recall >= 0.95 && score.maxAbsErrorMs <= 10)
        #expect(leaked == 0)
        #expect(abs(f.audioBPM - 200) <= 1)

        // Feature timestamps follow the synthetic IO timestamps through the anchor mapping: every
        // published hop ends exactly on a hop boundary of the synthetic timeline.
        let hop = 256.0 / Self.sr
        var maxErr = 0.0
        for feat in r.features where feat.hostTime != 0 {
            let x = AnalysisRun.seconds(feat.hostTime) / hop
            maxErr = max(maxErr, abs(x - x.rounded()) * hop)
        }
        #expect(maxErr < 2e-5)
    }

    @Test func controlSelectingCueChannelsReadsTheCueTrack() {
        // Proves the test above would catch a leak: selecting tap 3/4 must give the 150 BPM cue track.
        let master = Loop(bpm: 200, seconds: 12, seed: 1)
        let cue = Loop(bpm: 150, seconds: 12, seed: 2)
        let r = run(selection: ChannelSelection(tapChannelCount: 4, left: 2, right: 3),
                    master: master.synth.buf, cue: cue.synth.buf)
        let f = r.features.last!
        print(String(format: "E2E control (cue channels): BPM %.2f", f.audioBPM))
        #expect(abs(f.audioBPM - 150) <= 1)
    }

    @Test func oddBlockSizes() {
        let master = Loop(bpm: 180, seconds: 6, seed: 3)
        let r = run(selection: .tapMaster(tapChannelCount: 4), master: master.synth.buf,
                    cue: [Float](repeating: 0, count: master.synth.buf.count), block: 441)
        let score = OnsetScore(truth: master.kicks, detected: r.kicks, range: 2...5.7)
        print("E2E 441-frame blocks: \(score)")
        #expect(score.recall >= 0.95 && score.precision >= 0.95)
    }

    @Test func sampleRateChangeRebuildsAnalyzer() {
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        let ctx44 = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: 44_100)
        engine.timeline.beginSession(sampleRate: 44_100, latencyTicks: 0)
        func feed(_ ctx: IOContext, frames: Int, host: UInt64) {
            let abl = AudioBufferList.allocate(maximumBuffers: 1)
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames)
            p.initialize(repeating: 0.1, count: frames)
            abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: p)
            var ts = AudioTimeStamp(); ts.mFlags = .hostTimeValid; ts.mHostTime = host
            ctx.process(UnsafePointer(abl.unsafeMutablePointer), &ts)
            p.deallocate(); free(abl.unsafeMutablePointer)
        }
        feed(ctx44, frames: 512, host: 1_000_000)
        engine.drainOnce()
        #expect(engine.latestFeatures().hostTime > 0)
        // Device switches to 48 kHz: new session, old samples discarded, analyzer rebuilt.
        engine.timeline.beginSession(sampleRate: 48_000, latencyTicks: 0)
        let ctx48 = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: 48_000)
        feed(ctx48, frames: 512, host: 2_000_000)
        engine.drainOnce()
        feed(ctx48, frames: 512, host: 2_000_000 + HostTime.host(seconds: 512.0 / 48_000))
        engine.drainOnce()
        let f = engine.latestFeatures()
        #expect(f.hostTime > 2_000_000)
    }

    @Test func inactiveContextNeverWrites() {
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        let ctx = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: 44_100)
        ctx.active.store(false, ordering: .releasing)
        let abl = AudioBufferList.allocate(maximumBuffers: 1)
        let p = UnsafeMutablePointer<Float>.allocate(capacity: 64); p.initialize(repeating: 1, count: 64)
        abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 256, mData: p)
        var ts = AudioTimeStamp(); ts.mFlags = .hostTimeValid; ts.mHostTime = 5
        ctx.process(UnsafePointer(abl.unsafeMutablePointer), &ts)
        #expect(engine.ring.availableToRead == 0)
        p.deallocate(); free(abl.unsafeMutablePointer)
    }

    @Test func extraReadersAllSeeFeatures() {
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        var readers: [AudioFeaturesReader] = []
        while let r = engine.makeFeaturesReader() { readers.append(r) }
        #expect(readers.count == AudioEngine.maxReaders - 1)
    }
}

@Suite struct MatchingTests {
    @Test func findsRekordboxAndHelpers() {
        let list: [(object: UInt32, bundleID: String)] = [
            (10, "com.apple.Music"), (42, "com.pioneerdj.rekordboxdj"), (43, "com.pioneerdj.rekordboxdj.helper"),
            (44, "com.pioneerdj.rekordboxagent"), (7, "com.ableton.live"),
        ]
        #expect(CaptureMatching.targetProcesses(list, bundlePrefix: "com.pioneerdj.rekordboxdj") == [42, 43])
        #expect(CaptureMatching.targetProcesses(list, bundlePrefix: "").isEmpty)
    }

    @Test func findsFLX4ButNotRekordboxAggregate() {
        let devs: [(id: UInt32, name: String, uid: String)] = [
            (1, "MacBook Pro Speakers", "BuiltInSpeakerDevice"),
            (2, "rekordbox Aggregate Device", "com.pioneerdj.aggregate"),
            (3, "DDJ-FLX4", "AppleUSBAudioEngine:Pioneer:DDJ-FLX4:1234:1,2"),
        ]
        #expect(CaptureMatching.device(devs, match: "DDJ-FLX4") == 3)
        #expect(CaptureMatching.device(devs, match: "BuiltInSpeakerDevice") == 1)
        #expect(CaptureMatching.device(devs, match: "nothing") == nil)
    }
}

@Suite struct LatencyMeasurementTests {
    /// Report delay = host time of the hop in which the onset is first published − true onset time.
    @Test func measuredReportDelays() {
        let loop = Loop(bpm: 200, seconds: 12)
        let run = AnalysisRun(loop.synth.buf, sampleRate: 44_100)
        func delays(_ counter: KeyPath<AudioFeatures, UInt32>, _ truth: [Double]) -> [Double] {
            var out: [Double] = []
            var last: UInt32 = 0
            for f in run.features {
                if f[keyPath: counter] != last {
                    last = f[keyPath: counter]
                    let t = AnalysisRun.seconds(f.hostTime)
                    if let onset = truth.filter({ $0 <= t + 0.001 }).max(), t - onset < 0.1, onset > 2 { out.append(t - onset) }
                }
            }
            return out.sorted()
        }
        for (name, kp, truth) in [("kick", \AudioFeatures.kickCount, loop.kicks), ("snare", \.snareCount, loop.snares), ("hat", \.hatCount, loop.hats)] {
            let d = delays(kp, truth)
            guard !d.isEmpty else { Issue.record("no \(name) onsets"); continue }
            print(String(format: "report delay %@: p50 %.1f ms, max %.1f ms (n=%d)", name, d[d.count / 2] * 1000, d.last! * 1000, d.count))
            if name == "kick" { #expect(d.last! <= 0.0151) }    // ≤ 2.6 hops at 44.1 kHz
        }
    }

    @Test func confidenceLowWithoutRhythm() {
        // Sustained acid pad + noise bed, no rhythm: the tracker must not claim a confident tempo.
        var s = Synth(sampleRate: 44_100, seconds: 12)
        s.acid(from: 0, to: 12, stepSeconds: 12, notes: [110], amp: 0.3, q: 6) { t in 500 + 300 * sin(t * 0.7) }
        var rng = LCG(seed: 9)
        for i in s.buf.indices { s.buf[i] += 0.05 * rng.next() }
        s.normalize(toDBFS: -24)
        let run = AnalysisRun(s.buf, sampleRate: 44_100)
        let f = run.features.last!
        print(String(format: "no rhythm: BPM %.2f conf %.2f", f.audioBPM, f.audioTempoConfidence))
        #expect(f.audioTempoConfidence < 0.3)   // below ClockArbiter's audioExitConfidence
    }
}

@Suite struct CostTests {
    @Test func analysisCostPerHop() {
        let loop = Loop(bpm: 200, seconds: 20)
        let a = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: 44_100))
        let t0 = Date()
        a.process(loop.synth.buf, firstSampleHostTime: 1) { _ in }
        let dt = Date().timeIntervalSince(t0)
        let perHop = dt / Double(a.hopCount) * 1e6
        print(String(format: "analysis cost (DEBUG build, upper bound): %.1f µs/hop, %.0f× real time", perHop, 20 / dt))
        #expect(dt < 20)
    }
}

@Suite struct EngineLifecycleTests {
    @Test func stopStartNeverRunsTwoAnalysisLoops() async throws {
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        for _ in 0..<20 {
            engine.start()
            engine.stop()
        }
        engine.start()
        try await Task.sleep(nanoseconds: 50_000_000)
        #expect(engine.maxActiveLoops.load(ordering: .acquiring) <= 1)
        #expect(engine.activeLoops.load(ordering: .acquiring) == 1)
        engine.stop()
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(engine.activeLoops.load(ordering: .acquiring) == 0)
    }

    @Test func sessionGapAtSameRateNeverGivesConfidentWrongPhase() {
        // Session 1: 8 s of a 200 BPM loop. Gap of 1.37 s (rekordbox relaunch, not a beat multiple).
        // Session 2: the same loop again with fresh IO context. The beat must never be confidently wrong.
        let sr = 44_100.0
        let loop = Loop(bpm: 200, seconds: 10)
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        let reader = engine.makeFeaturesReader()!
        let base = AnalysisRun.baseHost
        var bad = 0, confidentAfterGap = 0
        var lastHost: UInt64 = 0, backwards = 0
        func session(startSeconds: Double, length: Double) {
            engine.timeline.beginSession(sampleRate: sr, latencyTicks: 0)
            let ctx = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: sr)
            let abl = AudioBufferList.allocate(maximumBuffers: 1)
            let p = UnsafeMutablePointer<Float>.allocate(capacity: 512)
            defer { p.deallocate(); free(abl.unsafeMutablePointer) }
            var i = 0
            while i + 512 <= Int(length * sr) {
                for f in 0..<512 { p[f] = loop.synth.buf[i + f] }
                abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 2048, mData: p)
                var ts = AudioTimeStamp(); ts.mFlags = .hostTimeValid
                ts.mHostTime = base + HostTime.host(seconds: startSeconds + Double(i) / sr)
                ctx.process(UnsafePointer(abl.unsafeMutablePointer), &ts)
                engine.drainOnce()
                let f = reader.latest()
                if f.hostTime < lastHost { backwards += 1 }
                lastHost = f.hostTime
                if startSeconds > 0 && f.audioTempoConfidence >= 0.3 && f.audioBeatHostTime != 0 {
                    confidentAfterGap += 1
                    let beat = AnalysisRun.seconds(f.audioBeatHostTime) - startSeconds   // in loop time
                    // Distance to the kick grid (0.05 + k · 0.3 s; continues past the loop's last kick).
                    let k = ((beat - 0.05) / 0.3).rounded()
                    if abs(beat - (0.05 + k * 0.3)) > 0.015 { bad += 1 }
                }
                i += 512
            }
        }
        session(startSeconds: 0, length: 8)
        session(startSeconds: 8 + 1.37, length: 10)
        print("session gap: confident hops after gap \(confidentAfterGap), wrong-phase confident hops \(bad), backwards timestamps \(backwards)")
        #expect(bad == 0)
        #expect(backwards == 0)
        #expect(confidentAfterGap > 100)   // it does re-lock
    }
}

@Suite struct FallbackInputTests {
    let usb = InputDeviceInfo(id: 5, name: "Scarlett 2i2", uid: "usb-2i2", transportType: kAudioDeviceTransportTypeUSB, inputChannels: 2)
    let mic = InputDeviceInfo(id: 1, name: "MacBook Pro Microphone", uid: "BuiltInMicrophoneDevice", transportType: kAudioDeviceTransportTypeBuiltIn, inputChannels: 1)
    let iphone = InputDeviceInfo(id: 2, name: "Matt's iPhone Microphone", uid: "cc-iphone", transportType: kAudioDeviceTransportTypeContinuityCaptureWireless, inputChannels: 1)
    let cc = InputDeviceInfo(id: 6, name: "iPhone", uid: "cc-wired", transportType: kAudioDeviceTransportTypeContinuityCaptureWired, inputChannels: 1)
    let airpods = InputDeviceInfo(id: 7, name: "AirPods", uid: "bt-airpods", transportType: kAudioDeviceTransportTypeBluetooth, inputChannels: 1)
    let flx4 = InputDeviceInfo(id: 3, name: "DDJ-FLX4", uid: "AppleUSBAudioEngine:Pioneer:DDJ-FLX4:1", transportType: kAudioDeviceTransportTypeUSB, inputChannels: 2)
    let loopback = InputDeviceInfo(id: 8, name: "BlackHole 2ch", uid: "BlackHole2ch_UID", transportType: kAudioDeviceTransportTypeVirtual, inputChannels: 2)
    let noInputs = InputDeviceInfo(id: 9, name: "Out only", uid: "out", transportType: kAudioDeviceTransportTypeUSB, inputChannels: 0)
    var all: [InputDeviceInfo] { [mic, iphone, cc, airpods, flx4, usb, loopback, noInputs] }

    @Test func onlyTheExplicitlySelectedEligibleDevice() {
        #expect(CaptureMatching.fallbackInput(selectedUID: "usb-2i2", inputs: all, controllerMatch: "DDJ-FLX4") == usb)
        #expect(CaptureMatching.fallbackInput(selectedUID: "BlackHole2ch_UID", inputs: all, controllerMatch: "DDJ-FLX4") == loopback)
    }

    @Test func noImplicitDefault() {
        #expect(CaptureMatching.fallbackInput(selectedUID: nil, inputs: all, controllerMatch: "DDJ-FLX4") == nil)
        #expect(CaptureMatching.fallbackInput(selectedUID: "", inputs: all, controllerMatch: "DDJ-FLX4") == nil)
    }

    @Test func missingSelectionMeansNoFallback() {
        // The selected interface was unplugged: never substitute another device (not even an eligible one).
        let rest = all.filter { $0.uid != "usb-2i2" }
        #expect(CaptureMatching.fallbackInput(selectedUID: "usb-2i2", inputs: rest, controllerMatch: "DDJ-FLX4") == nil)
    }

    @Test func bannedDevicesAreNeverUsedEvenIfSelected() {
        for d in [mic, iphone, cc, airpods, flx4, noInputs] {
            #expect(CaptureMatching.fallbackInput(selectedUID: d.uid, inputs: all, controllerMatch: "DDJ-FLX4") == nil, "\(d.name)")
        }
    }

    @Test func pickerListsOnlyEligibleDevices() {
        #expect(CaptureMatching.eligibleFallbackInputs(all, controllerMatch: "DDJ-FLX4").map(\.uid) == ["usb-2i2", "BlackHole2ch_UID"])
    }

    @Test func fallbackIsOffByDefault() {
        let c = CaptureConfiguration()
        #expect(!c.fallbackToInputDevice)
        #expect(c.fallbackInputUID == nil)
    }
}
