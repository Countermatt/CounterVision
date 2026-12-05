import Foundation
import Testing
@testable import VisAudio
import VisCore

/// Real-recording reference runs for the Rust port (analyser + beat tracker + clock arbiter). Decodes each file of
/// `$VIS_REAL_FILES` ("a|b|…", stereo downmixed to mono like the FLX4 master tap) and writes into `$VIS_REAL_GOLDEN`:
///   <case>.pcm   mono f32 samples        <case>.hops  per hop, the 31 fields of `TrackerGoldenTests.record`
///   <case>.arb   per 60 fps frame, the arbiter inputs and outputs (`ArbiterGoldenTests`, no scripted disturbances)
///   real-manifest.txt  "<case> <sampleRate> 31 <timebase numer> <timebase denom>"
/// `VIS_REAL_MAX_S` crops each file (seconds). Files are only read locally; the dumps are large: scratch folder only.
/// Then `CV_REAL_GOLDEN=<dir> rust/cargo.sh test --release -p cv-audio --test real_golden -- --nocapture`.
@Suite struct RealGoldenTests {
    /// Same order as `TrackerGoldenTests.record` (VisAudioTests) and rust/crates/cv-audio/tests/common/mod.rs.
    static func record(_ a: AudioAnalyzer, _ f: AudioFeatures, base: UInt64) -> [Double] {
        let t = a.beatTracker
        let sec = { (h: UInt64) -> Double in h == 0 ? -1 : HostTime.delta(h, base) }
        return [
            Double(t.frameIndex), t.bpm, t.lastBeatFrame ?? -1, Double(t.confidence),
            t.isLocked ? 1 : 0, t.coasting ? 1 : 0, Double(t.seedCount), t.kickConfirmed ? 1 : 0,
            t.kickShapedSinceSeed ? 1 : 0, Double(f.kickCount), Double(f.snareCount), Double(f.hatCount),
            Double(f.kickHitCount), Double(f.rms), Double(f.sub), Double(f.low),
            Double(f.mid), Double(f.high), Double(f.air), Double(f.acid),
            Double(f.agcGain), Double(f.inputLevelDBFS), f.silent ? 1 : 0, Double(f.lastKickCheck.sequence),
            Double(f.lastKickCheck.pitchDropDB), Double(f.peak), Double(f.kick), Double(f.acidSweepRate),
            Double(f.kickDropMedianDB), sec(f.lastKickHostTime), Double(f.kickPulse),
        ]
    }

    @Test func writeRealRuns() throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["VIS_REAL_GOLDEN"], let list = env["VIS_REAL_FILES"] else { return }
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let maxS = env["VIS_REAL_MAX_S"].flatMap(Double.init)
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        var manifest = ""
        for (k, path) in list.split(separator: "|").map(String.init).enumerated() {
            var (pcm, sr) = try decodeMono(path)
            if let m = maxS, Double(pcm.count) > m * sr { pcm = Array(pcm[0..<Int(m * sr)]) }
            let name = "real\(k)"
            let base = HostTime.host(seconds: 1000)
            let a = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: sr))
            var hops: [Double] = []
            hops.reserveCapacity(pcm.count / 512 * 31)
            pcm.withUnsafeBufferPointer { b in
                var i = 0
                while i < b.count, let p = b.baseAddress {
                    let n = min(512, b.count - i)
                    a.process(p + i, count: n, firstSampleHostTime: base + HostTime.host(seconds: Double(i) / sr)) {
                        hops += Self.record(a, $0, base: base)
                    }
                    i += n
                }
            }
            let arb = ArbiterGoldenTests.run(pcm, sampleRate: sr, name: name, disturb: false)
            try pcm.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: "\(dir)/\(name).pcm")) }
            try hops.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: "\(dir)/\(name).hops")) }
            try arb.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: "\(dir)/\(name).arb")) }
            manifest += "\(name) \(Int(sr)) 31 \(tb.numer) \(tb.denom)\n"
            print("\(name): \(String(format: "%.0f", Double(pcm.count) / sr)) s ← \((path as NSString).lastPathComponent)")
        }
        try manifest.write(toFile: "\(dir)/real-manifest.txt", atomically: true, encoding: .utf8)
    }
}
