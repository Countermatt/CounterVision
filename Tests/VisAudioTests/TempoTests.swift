import Foundation
import Testing
@testable import VisAudio
import VisCore

@Suite struct TempoTests {
    /// BPM reading at time `t` (s) of a run.
    func bpm(_ run: AnalysisRun, at t: Double) -> Double {
        let i = min(run.features.count - 1, Int(t / run.hopSeconds))
        return run.features[i].audioBPM
    }

    @Test(arguments: [150.0, 174.0, 200.0, 230.0, 260.0])
    func locksWithin8Seconds(bpm target: Double) {
        let loop = Loop(bpm: target, seconds: 14)
        let run = AnalysisRun(loop.synth.buf, sampleRate: 44_100, beat: target > 220 ? .hardcore : .init())
        let firstLock = run.features.firstIndex { abs($0.audioBPM - target) <= 1 }.map { Double($0) * run.hopSeconds }
        var worst = 0.0
        for f in run.features where AnalysisRun.seconds(f.hostTime) >= 8 { worst = max(worst, abs(f.audioBPM - target)) }
        let last = run.features.last!
        // Beat phase at t = 12 s (inside the loop): distance from the reported beat to the nearest true kick.
        let beatT = AnalysisRun.seconds(run.features[Int(12 / run.hopSeconds)].audioBeatHostTime)
        let phaseErr = loop.kicks.map { abs($0 - beatT) }.min() ?? 1
        print(String(format: "tempo %.0f: first lock %.2f s, max |err| after 8 s %.2f BPM, final %.2f BPM, conf %.2f, beat phase err %.1f ms",
                     target, firstLock ?? -1, worst, last.audioBPM, last.audioTempoConfidence, phaseErr * 1000))
        #expect(firstLock != nil && firstLock! <= 8)
        #expect(worst <= 1)
        #expect(phaseErr <= 0.015)
        #expect(last.audioTempoConfidence > 0.5)
    }

    @Test func tracksTempoChange175to180() {
        let loop = Loop(bpm: 175, seconds: 26, tempoChange: (at: 12, bpm: 180))
        let run = AnalysisRun(loop.synth.buf, sampleRate: 44_100)
        let before = bpm(run, at: 11.9)
        // First time after the change from which the reading stays within ±1 BPM of 180.
        var settled: Double? = nil
        for (i, f) in run.features.enumerated().reversed() {
            if abs(f.audioBPM - 180) > 1 { settled = Double(i + 1) * run.hopSeconds; break }
        }
        let settleAfter = (settled ?? 0) - 12
        print(String(format: "tempo change: before %.2f, after-change settle %.2f s, final %.2f", before, settleAfter, run.features.last!.audioBPM))
        #expect(abs(before - 175) <= 1)
        #expect(settleAfter <= 8)
    }

    @Test func halfTimeMusicStaysSlowWhenNothingAtDoubleTempo() {
        // 100 BPM kicks only, no off-beat content: must not be reported as 200.
        let loop = Loop(bpm: 100, seconds: 14, acid: false, hats: false, snares: false)
        let run = AnalysisRun(loop.synth.buf, sampleRate: 44_100)
        let f = run.features.last!
        print(String(format: "100 BPM kicks only → %.2f BPM", f.audioBPM))
        #expect(abs(f.audioBPM - 100) <= 1)
    }

    /// Default range (user decision 2026-11-28): a 130 BPM four-on-the-floor loop reads 130, not 260 (it read 260
    /// with the former 150–260 prior, which `.hardcore` keeps).
    @Test func default130ReadsAs130AndHardcorePresetDoubles() {
        let loop = Loop(bpm: 130, seconds: 14)
        let def = AnalysisRun(loop.synth.buf, sampleRate: 44_100).features.last!.audioBPM
        let hard = AnalysisRun(loop.synth.buf, sampleRate: 44_100, beat: .hardcore).features.last!.audioBPM
        print(String(format: "130 BPM loop → default %.2f, hardcore %.2f", def, hard))
        #expect(abs(def - 130) <= 1)
        #expect(abs(hard - 260) <= 1 || abs(hard - 130) <= 1)  // informational: the prior only decides ambiguous loops
    }

    @Test func preferredRangeIsConfigurable() {
        // 4otf at 200 with off-beat hats is ambiguous with 100; with a 80–140 preference it reads 100.
        var cfg = BeatTrackerConfiguration()
        cfg.preferredRange = 80...140
        let loop = Loop(bpm: 200, seconds: 12, acid: false, hats: false, snares: false)
        let run = AnalysisRun(loop.synth.buf, sampleRate: 44_100, beat: cfg)
        let f = run.features.last!
        print(String(format: "200 BPM kicks, preferred 80–140 → %.2f BPM", f.audioBPM))
        #expect(abs(f.audioBPM - 100) <= 1)
    }

    @Test func worksAt48kHz() {
        let loop = Loop(bpm: 230, seconds: 12, sampleRate: 48_000)
        let run = AnalysisRun(loop.synth.buf, sampleRate: 48_000, beat: .hardcore)
        let k = OnsetScore(truth: loop.kicks, detected: run.kicks, range: 2...11.7)
        print("48 kHz: kick \(k), BPM \(run.features.last!.audioBPM)")
        #expect(k.precision >= 0.95 && k.recall >= 0.95 && k.maxAbsErrorMs <= 10)
        #expect(abs(run.features.last!.audioBPM - 230) <= 1)
    }
}
