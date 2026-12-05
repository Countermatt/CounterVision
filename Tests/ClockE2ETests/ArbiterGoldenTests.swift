import Foundation
import Testing
import VisAudio
import VisCore
@testable import VisSync

/// Reference runs for the Rust port's clock arbiter (rust/crates/cv-core/src/arbiter.rs). Reads the PCM files that
/// `TrackerGoldenTests` wrote into `$VIS_TRACKER_GOLDEN`, runs the Swift analyser, then the Swift `ClockArbiter` at
/// 60 fps (each frame sees the newest features published ≥ 20 ms before it, like the E2E tests), with a scripted set
/// of disturbances: taps during the cold start, a nudge, a 1.2 s feature freeze (stale audio), NaN confidence frames
/// and, for some cases, a profile switch. Writes `<case>.arb` (`fields` f64 per frame: the exact inputs the arbiter
/// saw, then its outputs) and `arbiter-manifest.txt` ("<case> <fields> <timebase numer> <timebase denom>").
/// Host times are written as raw ticks (exact in f64 below 2^53), so the Rust side reproduces every gate exactly.
/// Run after `TrackerGoldenTests`:
/// `VIS_TRACKER_GOLDEN=<dir> swift test --skip-build --scratch-path .build-shared --filter ArbiterGoldenTests`,
/// then `CV_TRACKER_GOLDEN=<dir> rust/cargo.sh test -p cv-core --test arbiter_golden -- --nocapture`.
@Suite struct ArbiterGoldenTests {
    static let fields = 28

    /// Profile codes shared with the Rust test: 0 rekordbox, 1 listening, 2 rekordboxHardcore.
    static func settings(_ code: Int) -> ClockSettings {
        switch code {
        case 1: .listening
        case 2: .rekordboxHardcore
        default: .rekordbox
        }
    }

    /// Per-case profile switch (time s, profile code).
    static let switches: [String: (Double, Int)] = ["cut-tempo": (14, 1), "steady-250": (5, 2), "slow-100": (12, 1)]

    @Test func writeArbiterRuns() throws {
        guard let dir = ProcessInfo.processInfo.environment["VIS_TRACKER_GOLDEN"] else { return }
        let manifest = try String(contentsOfFile: "\(dir)/manifest.txt", encoding: .utf8)
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        var out = ""
        for line in manifest.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count >= 2, let sr = Double(parts[1]) else { continue }
            let name = String(parts[0])
            let data = try Data(contentsOf: URL(fileURLWithPath: "\(dir)/\(name).pcm"))
            let pcm: [Float] = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            let rows = Self.run(pcm, sampleRate: sr, name: name)
            try rows.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: "\(dir)/\(name).arb")) }
            out += "\(name) \(Self.fields) \(tb.numer) \(tb.denom)\n"
        }
        try out.write(toFile: "\(dir)/arbiter-manifest.txt", atomically: true, encoding: .utf8)
    }

    /// `disturb`: apply the scripted taps / nudge / freeze / NaN / profile switch (off for real recordings).
    static func run(_ pcm: [Float], sampleRate sr: Double, name: String, disturb: Bool = true) -> [Double] {
        let base = HostTime.host(seconds: 1000)
        let analyzer = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: sr))
        var feats: [AudioFeatures] = []
        pcm.withUnsafeBufferPointer { b in
            var i = 0
            while i < b.count, let p = b.baseAddress {
                let n = min(512, b.count - i)
                analyzer.process(p + i, count: n, firstSampleHostTime: base + HostTime.host(seconds: Double(i) / sr)) {
                    feats.append($0)
                }
                i += n
            }
        }
        let arb = ClockArbiter(link: nil, settings: .rekordbox)
        let fps = 60.0, lead = 0.02
        let frames = Int(Double(pcm.count) / sr * fps) - 2
        let taps: [Double] = disturb ? [1.0, 1.35, 1.70, 2.05] : []
        let sw = disturb ? switches[name] : nil
        var rows: [Double] = []
        rows.reserveCapacity(frames * fields)
        var k = 0
        var cur = AudioFeatures()
        for f in 1..<frames {
            let ts = Double(f) / fps
            let t = base + HostTime.host(seconds: ts)
            // Feature freeze 9.0–10.2 s: the arbiter keeps seeing the same (aging) snapshot.
            let frozen = disturb && ts >= 9.0 && ts < 10.2
            while !frozen, k < feats.count, HostTime.delta(feats[k].hostTime, base) <= ts - lead { cur = feats[k]; k += 1 }
            var a = cur
            if disturb && ts >= 11.0 && ts < 11.05 { a.audioTempoConfidence = .nan }
            // At most one command per frame (the dump has one slot).
            var cmdKind = 0.0, cmdValue = 0.0
            let prev = Double(f - 1) / fps
            if let tp = taps.first(where: { $0 > prev && $0 <= ts }) {
                let h = base + HostTime.host(seconds: tp)
                arb.apply(.tap(hostTime: h)); cmdKind = 1; cmdValue = Double(h)
            } else if disturb && 7.0 > prev && 7.0 <= ts {
                arb.apply(.nudge(ms: 15)); cmdKind = 2; cmdValue = 15
            } else if let (st, code) = sw, st > prev && st <= ts {
                arb.apply(.setSettings(settings(code))); cmdKind = 3; cmdValue = Double(code)
            }
            let s = arb.step(at: t, link: nil, audio: a, rkbx: nil)
            let d = arb.diagnostics
            let b = { (x: Bool) -> Double in x ? 1 : 0 }
            rows += [
                Double(t), Double(a.hostTime), a.audioBPM, Double(a.audioBeatHostTime), Double(a.audioTempoConfidence),
                b(a.audioBeatLocked), b(a.audioCoasting), Double(a.audioGridEpoch), b(a.audioGridKickConfirmed),
                b(a.audioGridKickShapedSinceSeed), Double(a.kickCount), b(a.silent), cmdKind, cmdValue,
                Double(s.source.rawValue), s.bpm, s.beat, Double(s.confidence), b(s.locked), b(s.coasting), s.coastingSeconds,
                b(d.audioHealthy), Double(d.audioTempoPending.rawValue), d.smoothedAudioBPM, b(d.audioTempoOnly),
                Double(d.audioEntryBlocked.rawValue), d.phaseErrorBeats, b(d.audioTrackerDouble),
            ]
        }
        return rows
    }
}
