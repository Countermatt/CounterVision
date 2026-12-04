import Foundation
import Testing
@testable import VisAudio
import VisCore

@Suite struct BandTests {
    func bands(for hz: Double) -> [Float] {
        var s = Synth(sampleRate: 44_100, seconds: 3)
        s.sine(hz, amp: 0.05)
        let run = AnalysisRun(s.buf, sampleRate: 44_100)
        let f = run.features.last!
        return [f.sub, f.low, f.mid, f.high, f.air]
    }

    @Test(arguments: [(40.0, 0), (120.0, 1), (800.0, 2), (5000.0, 3), (12000.0, 4)])
    func sineLandsInItsBand(hz: Double, band: Int) {
        let b = bands(for: hz)
        let others = b.enumerated().filter { $0.offset != band }.map(\.element).max() ?? 0
        print("sine \(hz) Hz → bands \(b.map { String(format: "%.2f", $0) })")
        #expect(b[band] > 0.6)
        #expect(b[band] > others + 0.2)
    }
}

@Suite struct KickTests {
    @Test(arguments: [150.0, 180.0, 200.0, 230.0, 260.0])
    func distortedKicksAtTempo(bpm: Double) {
        let loop = Loop(bpm: bpm, seconds: 12)
        let run = AnalysisRun(loop.synth.buf, sampleRate: 44_100, keepFeatures: false)
        let score = OnsetScore(truth: loop.kicks, detected: run.kicks, range: 2...11.7)
        print("kick \(Int(bpm)) BPM: \(score)")
        #expect(score.precision >= 0.95)
        #expect(score.recall >= 0.95)
        #expect(score.maxAbsErrorMs <= 10)
    }
}

@Suite struct SnareHatTests {
    @Test(arguments: [150.0, 200.0, 260.0])
    func snaresAndHatsBetweenKicks(bpm: Double) {
        let loop = Loop(bpm: bpm, seconds: 12)
        let run = AnalysisRun(loop.synth.buf, sampleRate: 44_100, keepFeatures: false)
        let sn = OnsetScore(truth: loop.snares, detected: run.snares, range: 2...11.7)
        let hh = OnsetScore(truth: loop.hats, detected: run.hats, range: 2...11.7)
        print("snare \(Int(bpm)) BPM: \(sn)")
        print("hat   \(Int(bpm)) BPM: \(hh)")
        #expect(sn.precision >= 0.9 && sn.recall >= 0.9)
        #expect(hh.precision >= 0.9 && hh.recall >= 0.9)
    }
}

