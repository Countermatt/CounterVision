import Foundation
import Testing
@testable import VisAudio
import VisCore

/// Kick-detection comparison (prompt.md, 2026-11-30): prints the per-case / per-detector table. Set KICK_TRACE_DIR to
/// also write the combined detector's per-hop trace CSVs (plot them with Scripts/kick-plot.py).
@Suite(.serialized) struct KickEvalTests {
    @Test func compareDetectors() {
        let trace = ProcessInfo.processInfo.environment["KICK_TRACE_DIR"].map { URL(fileURLWithPath: $0) }
        let (table, _) = KickEval.report(KickDataset.all(), traceDir: trace)
        print("[kick-eval] -18 dBFS\n" + table)
    }

    /// Held-out variant (weights were chosen on the set above): other tempos (×1.08), seeds, a quiet FLX4-like level
    /// (−30 dBFS) and 48 kHz.
    @Test func heldOutVariant() {
        KickDataset.sr = 48_000; KickDataset.tempoScale = 1.08; KickDataset.seedOffset = 1000
        defer { KickDataset.sr = 44_100; KickDataset.tempoScale = 1; KickDataset.seedOffset = 0 }
        let trace = ProcessInfo.processInfo.environment["KICK_TRACE_DIR"].map { URL(fileURLWithPath: $0 + "-heldout") }
        let (table, _) = KickEval.report(KickDataset.all(level: -30), names: ["strict", "visual", "vis-new", "vis-both", "derivative", "flux", "combined", "prompt"],
                                         traceDir: trace)
        print("[kick-eval] held-out: 48 kHz, tempo ×1.08, other seeds, -30 dBFS\n" + table)
    }

    /// Visual-hit sources (Setup › Kick detection): classic = clock kicks + rolls; transient = the new detector only;
    /// both = classic plus transient hits ≥ 70 ms away. Each finds the kicks of a plain groove and never counts one kick
    /// twice; `kickPulse` follows the hits; the clock's `kickCount` is identical in every mode.
    @Test(arguments: KickHitSource.allCases)
    func hitSourcesCountEachKickOnce(src: KickHitSource) {
        let sr = 44_100.0, P = 60 / 150.0
        var s = Synth(sampleRate: sr, seconds: 12)
        var truth: [Double] = []
        var t = 0.05
        while t < 11.6 { s.hardKick(at: t, amp: 0.9, drive: 12, length: 0.3, decay: 0.12); s.hat(at: t + P / 2, amp: 0.2); truth.append(t); t += P }
        KickDataset.master(&s, level: -20)
        var cfg = AnalyzerConfiguration(sampleRate: sr); cfg.kickHitSource = src
        let a = AudioAnalyzer(configuration: cfg)
        var hits: [Double] = [], kicks: UInt32 = 0, last: UInt32 = 0, maxPulse: Float = 0
        s.buf.withUnsafeBufferPointer { buf in
            var i = 0
            while i < buf.count {
                let n = min(512, buf.count - i)
                a.process(buf.baseAddress! + i, count: n, firstSampleHostTime: AnalysisRun.baseHost + HostTime.host(seconds: Double(i) / sr)) { f in
                    if f.kickHitCount != last { last = f.kickHitCount; hits.append(AnalysisRun.seconds(f.hostTime)) }
                    kicks = f.kickCount; maxPulse = max(maxPulse, f.kickPulse)
                }
                i += n
            }
        }
        let sc = KickScore(truth: truth, reports: hits, range: 2...11.5)
        print(String(format: "[kick-src] %@: P %.3f R %.3f hits %d clock kicks %d", src.rawValue, sc.precision, sc.recall, hits.count, kicks))
        #expect(sc.recall >= 0.95 && sc.precision >= 0.95, "\(src): P \(sc.precision) R \(sc.recall)")
        #expect(maxPulse > 0.99)
        // the clock's detector is unaffected by the visual-hit source
        let ref = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: sr))
        var refKicks: UInt32 = 0
        ref.process(s.buf, firstSampleHostTime: AnalysisRun.baseHost) { refKicks = $0.kickCount }
        #expect(kicks == refKicks)
    }

    /// CPU cost of the detector per hop (debug build here; release is several times faster). Budget: one hop of audio
    /// is 5.8 ms; the whole analyzer must stay far below that on the analysis thread.
    @Test func detectorCost() {
        let sr = 44_100.0
        let cases = KickDataset.all()
        let x = cases[2].samples   // mentalcore, 20 s
        let d = KickTransientDetector(configuration: KickDetectorConfiguration(), sampleRate: sr, hop: 256)
        let hops = x.count / 256
        let t0 = DispatchTime.now().uptimeNanoseconds
        x.withUnsafeBufferPointer { buf in for h in 0..<hops { d.process(buf.baseAddress! + h * 256, hopEnd: Int64((h + 1) * 256)) } }
        let us = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1000 / Double(hops)
        print(String(format: "[kick-cost] %.1f µs per hop (debug build), %.2f %% of the 5.8 ms hop", us, us / 5805 * 100))
        #expect(us < 1000)
    }

    /// Candidate weightings (env KICK_SWEEP=1): training and held-out tables for each.
    @Test func sweepCandidates() {
        guard ProcessInfo.processInfo.environment["KICK_SWEEP"] != nil else { return }
        func cfg(_ d: Float, _ h: Float, _ l: Float, _ c: Float, _ t: Float) -> KickDetectorConfiguration {
            var k = KickDetectorConfiguration()
            k.weightDerivative = d; k.weightFlux = 0; k.weightFluxHigh = h; k.weightFluxLow = l; k.weightClick = c
            k.weightAmplitude = 0; k.thresholdFloor = t
            return k
        }
        let cands: [String: KickDetectorConfiguration] = [
            "J": cfg(1, 0, -0.5, 1.5, 44), "M": cfg(1, 0.5, -0.5, 1.5, 48), "N": cfg(1, 0.3, -0.5, 1.5, 44),
            "O": cfg(1, 0.5, -0.5, 1.5, 44), "P": cfg(1, 0, -0.5, 1.5, 40), "Q": cfg(1, 0.5, -0.5, 1.2, 40),
        ]
        let names = ["strict", "J", "M", "N", "O", "P", "Q"]
        let (t1, _) = KickEval.report(KickDataset.all(), names: names, configs: cands)
        print("[kick-sweep] training\n" + t1)
        KickDataset.sr = 48_000; KickDataset.tempoScale = 1.08; KickDataset.seedOffset = 1000
        defer { KickDataset.sr = 44_100; KickDataset.tempoScale = 1; KickDataset.seedOffset = 0 }
        let (t2, _) = KickEval.report(KickDataset.all(level: -30), names: names, configs: cands)
        print("[kick-sweep] held-out\n" + t2)
    }
}
