import Foundation
import Testing
import VisCore
@testable import VisSync

@Suite(.serialized) struct LinkSessionTests {
    /// Link's clock and HostTime.micros must be the same clock (presentation-time conversion relies on it).
    @Test func linkClockMatchesHostTime() {
        let link = LinkSession(initialBPM: 175, enabled: false)
        var worst: Int64 = 0
        for _ in 0..<100 {
            let a = HostTime.micros(HostTime.now())
            let l = link.clockMicros()
            let b = HostTime.micros(HostTime.now())
            worst = max(worst, max(a - l, l - b))  // l must lie within [a, b] (±rounding)
        }
        #expect(worst <= 2)
    }

    @Test func captureWithoutPeers() {
        let link = LinkSession(initialBPM: 175, enabled: false)
        let now = HostTime.now()
        let a = link.capture(atHostTime: now, quantum: 4)
        let b = link.capture(atHostTime: now + HostTime.host(seconds: 60.0 / 175), quantum: 4)
        #expect(a.peers == 0 && !a.enabled)
        #expect(abs(a.bpm - 175) < 1e-9)
        #expect(abs((b.beat - a.beat) - 1) < 1e-3)  // one beat later at the session tempo
    }

    /// Render-thread cost with a real (disabled, so no network) Link session: p99 < 20 µs over 10k calls.
    /// Timing: opt-in (VIS_PERF=1); parallel suites make the p99 flaky (review P4).
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VIS_PERF"] == "1")) func arbiterCostWithRealLink() {
        let link = LinkSession(initialBPM: 175, enabled: false)
        let arb = ClockArbiter(link: link, settings: .ableton)  // Ableton: Link is captured every frame
        var f = AudioFeatures()
        f.silent = false; f.audioBPM = 175; f.audioTempoConfidence = 0.8
        let t0 = HostTime.now()
        let frame = HostTime.host(seconds: 1.0 / 60)
        var costs = [Double](repeating: 0, count: 10_000)
        var sink = 0.0
        for i in 0..<10_500 {
            let tPresent = t0 + UInt64(i) * frame
            f.hostTime = tPresent &- HostTime.host(seconds: 0.03)
            f.audioBeatHostTime = f.hostTime
            f.kickCount &+= 1; f.lastKickHostTime = f.hostTime
            let a = HostTime.now()
            let s = arb.state(at: tPresent, audio: f)
            let b = HostTime.now()
            sink += s.beat
            if i >= 500 { costs[i - 500] = HostTime.delta(b, a) * 1e6 }
        }
        costs.sort()
        let p50 = costs[costs.count / 2], p99 = costs[costs.count * 99 / 100], mx = costs.last!
        print(String(format: "ClockArbiter.state(at:) with LinkSession: p50 %.2f µs, p99 %.2f µs, max %.2f µs", p50, p99, mx))
        #expect(sink > 0)
        #expect(p99 < 20)
    }
}

@Suite struct RecordReplayTests {
    @Test @MainActor func roundTripIsIdentical() throws {
        // A busy scenario (Ableton chain): steady Link, music tempo change, taps, nudges, quantum change, peer drop.
        let linkTL = SimTimeline(bpm: 175)
        let music = SimTimeline(bpm: 175)
        let link = FakeLink(linkTL)
        let audio = FakeAudio(music)
        audio.kickJitterMs = 3; audio.bpmJitter = 0.3
        let arb = ClockArbiter(link: link, settings: settings())
        let rec = ClockRecorder(capacity: 10_000)
        arb.attachRecorder(rec)
        var did = Set<Int>()
        func once(_ k: Int, _ cond: Bool, _ body: () -> Void) { if cond && !did.contains(k) { did.insert(k); body() } }
        let live = runFrames(arb, audio: audio, from: 2, to: 40) { t in
            once(0, t >= 5) { arb.postNudge(ms: 15) }
            once(1, t >= 8) { music.setTempo(180, at: t) }
            once(2, t >= 12) { arb.postTap(at: host(t)) }
            once(3, t >= 12.35) { arb.postTap(at: host(t)) }
            once(4, t >= 20) { arb.post(.setQuantum(8)) }
            once(5, t >= 25) { link.peers = 0 }
            once(6, t >= 30) { link.peers = 1; music.align(to: linkTL, at: t) }
        }.map(\.state)

        #expect(rec.dropped == 0)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clock-\(UUID().uuidString).vclk")
        defer { try? FileManager.default.removeItem(at: url) }
        try rec.save(to: url)
        let loaded = try ClockRecorder.load(from: url)
        #expect(loaded == rec.recording())
        #expect(loaded.events.filter { $0.kind == .command }.count == 4)

        let replayed = ClockReplayer.replay(loaded)
        #expect(replayed.count == live.count)
        #expect(replayed == live)
        // The scenario actually exercised the interesting paths.
        #expect(live.contains { $0.source == .audio })
        #expect(live.contains { $0.warning == .noLinkPeers })
    }

    @Test func rejectsGarbage() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clock-\(UUID().uuidString).vclk")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data([1, 2, 3, 4, 5, 6, 7, 8, 9]).write(to: url)
        #expect(throws: ClockRecordingError.self) { try ClockRecorder.load(from: url) }
    }

    /// Header as written by `ClockRecorder.write`, with chosen version and record count, plus `extra` trailing bytes.
    private func header(version: UInt32 = 3, count: UInt64, extra: Int = 0) -> Data {
        var d = Data()
        func put<T: BitwiseCopyable>(_ v: T) { withUnsafeBytes(of: v) { d.append(contentsOf: $0) } }
        put(UInt32(0x4B4C_4356)); put(version)
        put(UInt32(MemoryLayout<ClockEvent>.stride)); put(UInt32(MemoryLayout<ClockSettings>.stride))
        put(count)
        put(ClockSettings())
        d.append(Data(count: extra))
        return d
    }

    private func loadBytes(_ d: Data) throws -> ClockRecording {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("clock-\(UUID().uuidString).vclk")
        defer { try? FileManager.default.removeItem(at: url) }
        try d.write(to: url)
        return try ClockRecorder.load(from: url)
    }

    @Test func validHeaderWithZeroEventsLoads() throws {
        #expect(try loadBytes(header(count: 0)).events.isEmpty)
    }

    @Test func rejectsOldVersion() {
        #expect(throws: ClockRecordingError.badHeader) { try loadBytes(header(version: 2, count: 0)) }
    }

    @Test func rejectsHugeCount() {
        // > Int.max: Int(exactly:) must fail instead of trapping.
        #expect(throws: ClockRecordingError.self) { try loadBytes(header(count: UInt64.max)) }
        // Fits in Int and doesn't overflow, but far more than the data holds.
        #expect(throws: ClockRecordingError.self) { try loadBytes(header(count: 1_000_000, extra: 64)) }
    }

    @Test func rejectsOverflowingCountTimesStride() {
        let n = UInt64(Int.max / MemoryLayout<ClockEvent>.stride + 1)  // n * stride overflows Int
        #expect(throws: ClockRecordingError.self) { try loadBytes(header(count: n)) }
    }
}
