import Foundation
import Testing
@testable import VisAudio
import VisCore

/// Reference runs for the Rust/wgpu port's analyser + beat tracker (rust/crates/cv-audio). Renders synthetic tracks
/// (TrackerEval's `SyntheticTrack`, deterministic) and writes, per case, into `$VIS_TRACKER_GOLDEN`:
///   <case>.pcm    mono f32 little-endian samples (44.1 kHz)
///   <case>.hops   per analysis hop, `TrackerGoldenTests.fields` f64 values (see `record`)
///   <case>.beats  ground-truth beat times (s), one per line
///   manifest.txt  "<case> <sampleRate> <fields>" per line
/// Opt-in: `VIS_TRACKER_GOLDEN=<dir> swift test --skip-build --scratch-path .build-shared --filter TrackerGoldenTests`,
/// then `CV_TRACKER_GOLDEN=<dir> rust/cargo.sh test -p cv-audio --test tracker_golden -- --nocapture`.
/// The files are large: write them to a scratch folder, never into the repo.
@Suite struct TrackerGoldenTests {
    static let fields = 31

    static var cases: [(String, () -> SyntheticTrack)] {
        [
            ("steady-130", { SyntheticTrack([Section(beats: Int(130.0 / 60 * 20), bpm: 130)]) }),
            ("steady-175", { SyntheticTrack([Section(beats: Int(175.0 / 60 * 20), bpm: 175)]) }),
            ("steady-250", { SyntheticTrack([Section(beats: Int(250.0 / 60 * 20), bpm: 250)]) }),
            ("ramp-170-180", { SyntheticTrack([Section(beats: Int(170.0 / 60 * 30), bpm: 170, rampTo: 180, rampSeconds: 4, rampDelay: 12)]) }),
            ("breakdown-relock", {
                SyntheticTrack([Section(beats: 48, bpm: 180), Section(beats: 32, bpm: 180, pattern: .breakdown, acidAmp: 0),
                                Section(beats: 48, bpm: 180, leadGap: 0.3 * 60 / 180)])
            }),
            ("cut-half-beat", {
                SyntheticTrack([Section(beats: Int(190.0 / 60 * 15), bpm: 190), Section(beats: Int(190.0 / 60 * 15), bpm: 190, leadGap: 0.5 * 60 / 190)])
            }),
            ("cut-tempo", {
                SyntheticTrack([Section(beats: Int(160.0 / 60 * 15), bpm: 160), Section(beats: Int(200.0 / 60 * 20), bpm: 200, leadGap: 0.137)])
            }),
            ("dnb-174", { SyntheticTrack([Section(beats: Int(174.0 / 60 * 20), bpm: 174, pattern: .dnb)]) }),
            ("rolling-bass-145", { SyntheticTrack([Section(beats: Int(145.0 / 60 * 20), bpm: 145, pattern: .rollingBass)]) }),
            ("slow-100", { SyntheticTrack([Section(beats: Int(100.0 / 60 * 20), bpm: 100)]) }),
            ("offbeat-bass-breakdown", {
                SyntheticTrack([Section(beats: 48, bpm: 175), Section(beats: 48, bpm: 175, pattern: .breakdownOffbeatBass, acidAmp: 0),
                                Section(beats: 32, bpm: 175)])
            }),
        ]
    }

    /// One hop's values (order is the contract with rust/crates/cv-audio/tests/tracker_golden.rs).
    static func record(_ a: AudioAnalyzer, _ f: AudioFeatures) -> [Double] {
        let t = a.beatTracker
        let sec = { (h: UInt64) -> Double in h == 0 ? -1 : AnalysisRun.seconds(h) }
        let r: [Double] = [
            Double(t.frameIndex), t.bpm, t.lastBeatFrame ?? -1, Double(t.confidence),
            t.isLocked ? 1 : 0, t.coasting ? 1 : 0, Double(t.seedCount), t.kickConfirmed ? 1 : 0,
            t.kickShapedSinceSeed ? 1 : 0, Double(f.kickCount), Double(f.snareCount), Double(f.hatCount),
            Double(f.kickHitCount), Double(f.rms), Double(f.sub), Double(f.low),
            Double(f.mid), Double(f.high), Double(f.air), Double(f.acid),
            Double(f.agcGain), Double(f.inputLevelDBFS), f.silent ? 1 : 0, Double(f.lastKickCheck.sequence),
            Double(f.lastKickCheck.pitchDropDB), Double(f.peak), Double(f.kick), Double(f.acidSweepRate),
            Double(f.kickDropMedianDB), sec(f.lastKickHostTime), Double(f.kickPulse),
        ]
        return r
    }

    @Test func writeReferenceRuns() throws {
        guard let dir = ProcessInfo.processInfo.environment["VIS_TRACKER_GOLDEN"] else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let sr = 44_100.0
        var manifest = ""
        for (name, make) in Self.cases {
            let tr = make()
            let samples = tr.synth.buf
            let a = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: sr))
            var hops: [Double] = []
            samples.withUnsafeBufferPointer { buf in
                var i = 0
                while i < buf.count {
                    let n = min(512, buf.count - i)
                    let h = AnalysisRun.baseHost + HostTime.host(seconds: Double(i) / sr)
                    a.process(buf.baseAddress! + i, count: n, firstSampleHostTime: h) { f in hops += Self.record(a, f) }
                    i += n
                }
            }
            #expect(hops.count % Self.fields == 0)
            try samples.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: "\(dir)/\(name).pcm")) }
            try hops.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: "\(dir)/\(name).hops")) }
            try tr.beats.map { String(format: "%.6f", $0) }.joined(separator: "\n")
                .write(toFile: "\(dir)/\(name).beats", atomically: true, encoding: .utf8)
            manifest += "\(name) \(Int(sr)) \(Self.fields)\n"
        }
        try manifest.write(toFile: "\(dir)/manifest.txt", atomically: true, encoding: .utf8)
    }
}
