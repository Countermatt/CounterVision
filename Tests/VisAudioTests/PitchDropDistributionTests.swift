import Foundation
import Testing
@testable import VisAudio
import VisCore

/// Measured distribution of the kick check's pitch drop (dB) on every synthetic kick style, split into real kicks
/// (check within ±15 ms of a true kick) and other kick-band hits. Only checks that pass the gated-note test and have
/// pitch evidence (the population the "shaped" rule sees). Basis for the strong-shape threshold (2026-11-22).
@Suite struct PitchDropDistributionTests {
    struct Dist { var kicks: [Float] = []; var others: [Float] = [] }

    static func measure(_ buf: [Float], truth: [Double]) -> Dist {
        let a = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: 44_100))
        var d = Dist(), lastSeq: UInt32 = 0
        var kickTimes: [UInt32: Double] = [:], lastCount: UInt32 = 0
        buf.withUnsafeBufferPointer { b in
            var i = 0
            while i < b.count {
                let n = min(512, b.count - i)
                a.process(b.baseAddress! + i, count: n, firstSampleHostTime: AnalysisRun.baseHost + HostTime.host(seconds: Double(i) / 44_100)) { f in
                    if f.kickCount != lastCount { lastCount = f.kickCount; kickTimes[f.kickCount] = AnalysisRun.seconds(f.lastKickHostTime) }
                    let r = f.lastKickCheck
                    guard r.sequence != lastSeq else { return }
                    lastSeq = r.sequence
                    guard r.notGatedNote && r.evidence, let t = kickTimes[r.kickCount] else { return }
                    let isKick = truth.contains { abs($0 - t) <= 0.015 }
                    if isKick { d.kicks.append(r.pitchDropDB) } else { d.others.append(r.pitchDropDB) }
                }
                i += n
            }
        }
        return d
    }

    static func pct(_ x: [Float], _ p: Double) -> Float {
        guard !x.isEmpty else { return .nan }
        let s = x.sorted(); return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
    }
    static func line(_ name: String, _ x: [Float]) -> String {
        String(format: "%@: n %d min %.1f p5 %.1f p10 %.1f median %.1f | <4 %d, 4–6.5 %d, ≥6.5 %d", name, x.count,
               x.min() ?? .nan, pct(x, 0.05), pct(x, 0.1), pct(x, 0.5),
               x.filter { $0 < 4 }.count, x.filter { $0 >= 4 && $0 < 6.5 }.count, x.filter { $0 >= 6.5 }.count)
    }

    @Test func distribution() {
        var all: [Float] = []
        func track(_ name: String, _ secs: [Section]) {
            let tr = SyntheticTrack(secs)
            let d = Self.measure(tr.synth.buf, truth: tr.kicks)
            all += d.kicks
            print("PITCHDROP " + Self.line(name + " kicks", d.kicks) + " || " + Self.line("others", d.others))
        }
        for bpm in [150.0, 175, 200, 230, 260] { track("hard d25 \(Int(bpm))", [Section(beats: 60, bpm: bpm)]) }
        for (tau, dr) in [(0.04, Float(1)), (0.05, 1.5), (0.06, 2), (0.04, 4), (0.08, 1)] {
            track(String(format: "clean τ%.2f d%.1f", tau, dr), [Section(beats: 60, bpm: 175, acidAmp: 0.25, kickDrive: dr, kickDecay: tau)])
        }
        for bpm in [150.0, 175, 200, 240] {
            track("rollingBass \(Int(bpm))", [Section(beats: 60, bpm: bpm, pattern: .rollingBass, acidAmp: 0.25, kickDrive: 2, kickDecay: 0.05)])
        }
        track("dnb 174", [Section(beats: 60, bpm: 174, pattern: .dnb)])
        track("halfTime 180", [Section(beats: 60, bpm: 180, pattern: .halfTime)])
        track("kickOnly 190 no acid", [Section(beats: 60, bpm: 190, pattern: .kickOnly, acidAmp: 0)])
        track("quiet 0.35 τ0.16", [Section(beats: 60, bpm: 175, kickDrive: 4, kickDecay: 0.16, kickGain: 0.35)])
        // E2E-generator kicks (sweep 100 Hz, drive 8), loud and quiet, with off-beat hats.
        for amp in [Float(0.9), 0.5] {
            let c = CutGen.cut(bpm1: 175, bpm2: 175, offset: 0, kickAmp: amp, beats2: 60, beats1: 48, bass: false)
            var truth: [Double] = []
            for b in 0..<48 { truth.append(0.5 + Double(b) * 60 / 175) }
            for b in 0..<60 { truth.append(c.t2 + Double(b) * c.p2) }
            let d = Self.measure(c.gen.buf, truth: truth)
            all += d.kicks
            print("PITCHDROP " + Self.line(String(format: "E2E gen kicks amp %.1f", amp), d.kicks) + " || " + Self.line("others", d.others))
        }
        // Masked case: off-beat bass + hats over quiet kicks (what the off-beat grid sees).
        let c = CutGen.cut(bpm1: 175, bpm2: 160, offset: 0.6, kickAmp: 0.5, beats2: 200)
        var truth: [Double] = []
        for b in 0..<48 { truth.append(0.5 + Double(b) * 60 / 175) }
        for b in 0..<200 { truth.append(c.t2 + Double(b) * c.p2) }
        let d = Self.measure(c.gen.buf, truth: truth)
        print("PITCHDROP " + Self.line("masked cut kicks", d.kicks) + " || " + Self.line("bass+hat (others)", d.others))
        print("PITCHDROP " + Self.line("ALL real kicks", all))
        // Regression floors (rt-review pass 16 m5) for the 6.5 dB strong-shape threshold (measured 97 % / 8 %).
        let strongKicks = Double(all.filter { $0 >= 6.5 }.count) / Double(max(1, all.count))
        let strongBass = Double(d.others.filter { $0 >= 6.5 }.count) / Double(max(1, d.others.count))
        #expect(strongKicks >= 0.90)
        #expect(strongBass <= 0.15)
    }
}
