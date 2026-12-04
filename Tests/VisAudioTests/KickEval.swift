// Kick-detection evaluation harness (prompt.md task, 2026-11-30): synthetic tracks with exact kick times covering the
// genres / hard cases of the brief, run through every detector, scored with precision / recall / F1 / false
// positives / latency. Deterministic (seeded LCG), nothing read from disk.
//
// Detectors compared:
//   strict    — the analyzer's existing kick detector (`kickCount`, drives the beat clock)
//   visual    — the analyzer's visual kick hits (`kickHitCount`, drives Face / Invert on Kick, Code Rain until now)
//   amplitude / derivative / flux / combined — KickTransientDetector in each mode (prompt baselines 1–4)
//   prompt    — combined with the prompt's literal defaults (35–120 Hz band, 150 ms refractory)
//
// Matching: a detection matches a true kick when its REPORT time (end of the hop that decided it, i.e. when visuals
// can react) lies in [truth − early, truth + late]; one-to-one, greedy by time. Latency = report − truth.
import Foundation
@testable import VisAudio
import VisCore

struct KickCase {
    var name: String
    var category: String
    var samples: [Float]
    var truth: [Double]
    var sampleRate: Double = 44_100
}

enum KickDataset {
    /// Variant knobs (held-out set): sample rate, tempo scale, seed offset. Tests using them are serialized.
    nonisolated(unsafe) static var sr = 44_100.0
    nonisolated(unsafe) static var tempoScale = 1.0
    nonisolated(unsafe) static var seedOffset: UInt64 = 0

    /// Soft-clip mastering like SyntheticTrack, then level (dBFS RMS).
    static func master(_ s: inout Synth, drive: Float = 1.5, level: Float = -18) {
        var pk: Float = 0
        for x in s.buf { pk = max(pk, abs(x)) }
        if pk > 0, drive > 0 {
            let n = tanhf(drive)
            for i in s.buf.indices { s.buf[i] = tanhf(drive * s.buf[i] / pk) / n }
        }
        s.normalize(toDBFS: level)
    }

    /// Beat grid helper: calls `body(beatIndex, time, period)` for every beat in `0.05 ..< seconds − 0.4`.
    static func beats(bpm: Double, seconds: Double, _ body: (Int, Double, Double) -> Void) {
        let P = 60 / (bpm * tempoScale)
        var t = 0.05, i = 0
        while t < seconds - 0.4 { body(i, t, P); t += P; i += 1 }
    }

    static func all(level: Float = -18) -> [KickCase] {
        var out: [KickCase] = []
        func add(_ name: String, _ cat: String, seconds: Double = 20, seed: UInt64 = 11, drive: Float = 1.5,
                 _ build: (inout Synth, inout [Double]) -> Void) {
            var s = Synth(sampleRate: sr, seconds: seconds)
            s.rng = LCG(seed: seed &+ seedOffset)
            var truth: [Double] = []
            build(&s, &truth)
            master(&s, drive: drive, level: level)
            out.append(KickCase(name: name, category: cat, samples: s.buf, truth: truth.sorted(), sampleRate: sr))
        }
        // 1. Psytrance: kick + rolling pluck bass on the 2nd–4th 16th (KBBB), hats. The classic hard case.
        add("psy-rolling-pluck", "psytrance") { s, tr in
            beats(bpm: 145, seconds: 20) { _, t, P in
                s.hardKick(at: t, amp: 0.9, drive: 4, length: min(0.3, P * 0.8), decay: 0.09, sweep: 140); tr.append(t)
                for k in 1...3 { s.pluckBass(at: t + Double(k) * P / 4, hz: 46, length: P / 4 * 0.85, amp: 0.55) }
                s.hat(at: t + P / 2, amp: 0.2)
            }
        }
        // 2. Psytrance with a tight sine bass (gated notes at kick-band level).
        add("psy-rolling-sine", "psytrance") { s, tr in
            beats(bpm: 145, seconds: 20) { _, t, P in
                s.hardKick(at: t, amp: 0.9, drive: 4, length: min(0.3, P * 0.8), decay: 0.08, sweep: 140); tr.append(t)
                for k in 1...3 { s.bassNote(at: t + Double(k) * P / 4, hz: 49, length: P / 4 * 0.8, amp: 0.6) }
                s.hat(at: t + P / 2, amp: 0.2)
            }
        }
        // 3. Mentalcore: 190 BPM distorted long kicks, off-beat hats, acid line.
        add("mentalcore-190", "mentalcore") { s, tr in
            var steps: [Double] = []
            beats(bpm: 190, seconds: 20) { i, t, P in
                s.hardKick(at: t, amp: 0.9, drive: 25, length: min(0.35, P * 0.85), decay: 0.16); tr.append(t)
                s.hat(at: t + P / 2, amp: 0.22)
                if i % 2 == 1 { s.snare(at: t + P * 0.75, amp: 0.3) }
                for k in 0..<4 { steps.append(t + Double(k) * P / 4) }
            }
            s.acidSteps(steps, notes: [55, 55, 110, 55, 82.4, 55, 110, 65.4], amp: 0.4, q: 12, accentEvery: 3) { t in
                900 * pow(2, 1.6 * sin(2 * .pi * t / 3.1)) }
        }
        // 4. Hard techno: 150 BPM, rumble (continuous low sine bed, ducked after each kick).
        add("hardtechno-rumble", "hard techno") { s, tr in
            let P = 60 / (150.0 * tempoScale)
            beats(bpm: 150, seconds: 20) { _, t, P in
                s.hardKick(at: t, amp: 0.9, drive: 12, length: min(0.3, P * 0.8), decay: 0.12, sweep: 120); tr.append(t)
                s.hat(at: t + P / 2, amp: 0.2)
            }
            for i in s.buf.indices {
                let x = Double(i) / sr
                let since = (x - 0.05).truncatingRemainder(dividingBy: P)
                let duck = since < 0 ? 1.0 : min(1, max(0.15, (since - 0.04) / 0.15))
                s.buf[i] += Float(0.45 * duck * (sin(2 * .pi * 52 * x) + 0.4 * sin(2 * .pi * 104.5 * x)))
            }
        }
        // 5. Tekno: 180 BPM, kicks + loud distorted saw 303 on 16ths.
        add("tekno-303", "tekno") { s, tr in
            beats(bpm: 180, seconds: 20) { _, t, P in
                s.hardKick(at: t, amp: 0.9, drive: 18, length: min(0.3, P * 0.8), decay: 0.12); tr.append(t)
                for k in 1...3 { s.sawBass(at: t + Double(k) * P / 4, hz: [55, 65.4, 82.4][k - 1], length: P / 4 * 0.9, amp: 0.4) }
                s.hat(at: t + P / 2, amp: 0.2)
            }
        }
        // 6. Sustained sub-bass (not side-chained) under the kicks.
        add("sustained-sub", "sustained sub") { s, tr in
            beats(bpm: 160, seconds: 20) { _, t, P in
                s.hardKick(at: t, amp: 0.9, drive: 10, length: min(0.3, P * 0.8), decay: 0.12); tr.append(t)
                s.hat(at: t + P / 2, amp: 0.2)
            }
            s.sine(41, amp: 0.5)
        }
        // 7. Side-chained sub ("Lobotomie"-like): loud 45 Hz, −20 dB duck on each kick.
        add("sidechain-sub", "sustained sub") { s, tr in
            let P = 60 / (155.0 * tempoScale)
            beats(bpm: 155, seconds: 20) { _, t, _ in s.kick(at: t, amp: 0.6, drive: 6, length: 0.36); s.hat(at: t, amp: 0.2); tr.append(t) }
            for i in s.buf.indices {
                let x = Double(i) / sr
                let since = (x - 0.05).truncatingRemainder(dividingBy: P)
                let duck = since < 0 ? 1.0 : pow(10, (-20 + 20 * min(1, max(0, since - 0.02) / 0.25)) / 20)
                s.buf[i] += Float(1.4 * duck * sin(2 * .pi * 45 * x))
            }
        }
        // 8. Syncopated bass (dotted-8th / off-16th notes at near-kick level).
        add("syncopated-bass", "syncopated bass") { s, tr in
            beats(bpm: 150, seconds: 20) { i, t, P in
                s.hardKick(at: t, amp: 0.85, drive: 10, length: min(0.25, P * 0.6), decay: 0.07); tr.append(t)
                let offs: [Double] = i % 2 == 0 ? [0.75] : [0.5, 0.75]
                for o in offs { s.bassNote(at: t + o * P, hz: 55, length: P * 0.22, amp: 0.7) }
                s.hat(at: t + P / 2, amp: 0.2)
            }
        }
        // 9. Heavily distorted kicks into a hard master clip.
        add("distorted-clipped", "kick distortion", drive: 6) { s, tr in
            beats(bpm: 200, seconds: 20) { _, t, P in
                s.hardKick(at: t, amp: 1, drive: 40, length: min(0.3, P * 0.9), decay: 0.2); tr.append(t)
                s.hat(at: t + P / 2, amp: 0.25)
            }
        }
        // 10. Layered kicks: a sub kick + a top kick 4 ms later (one kick).
        add("layered", "layered kicks") { s, tr in
            beats(bpm: 165, seconds: 20) { _, t, P in
                s.hardKick(at: t, amp: 0.6, drive: 3, length: min(0.3, P * 0.8), decay: 0.15, sweep: 60)
                s.kick(at: t + 0.004, amp: 0.5, drive: 10, length: 0.12); tr.append(t)
                s.hat(at: t + P / 2, amp: 0.2)
            }
        }
        // 11. Quiet kicks under a loud mix (pad + rolling bass 4 dB louder than the kick).
        add("quiet-kicks", "quiet kicks") { s, tr in
            beats(bpm: 140, seconds: 20) { _, t, P in
                s.hardKick(at: t, amp: 0.3, drive: 4, length: min(0.25, P * 0.7), decay: 0.08); tr.append(t)
                for k in 1...3 { s.bassNote(at: t + Double(k) * P / 4, hz: 52, length: P / 4 * 0.8, amp: 0.45) }
                s.pad(from: t, to: t + P, amp: 0.2)
                s.hat(at: t + P / 2, amp: 0.15)
            }
        }
        // 12. Strong bass, no kick at all (every detection is a false positive).
        add("bass-no-kick", "bass, no kick") { s, _ in
            beats(bpm: 145, seconds: 20) { _, t, P in
                for k in 0...3 { s.pluckBass(at: t + Double(k) * P / 4, hz: 46, length: P / 4 * 0.85, amp: 0.6) }
                s.hat(at: t + P / 2, amp: 0.2)
            }
        }
        add("offbeat-sine-no-kick", "bass, no kick") { s, _ in
            beats(bpm: 150, seconds: 20) { _, t, P in
                s.bassNote(at: t + P / 2, hz: 55, length: P * 0.45, amp: 0.8)
                s.pad(from: t, to: t + P, amp: 0.12)
            }
        }
        // 13. Breakdown and transition: 16 kicks, 16 beats of pad + off-beat bass, 16 kicks.
        add("breakdown", "breakdowns", seconds: 21) { s, tr in
            beats(bpm: 150, seconds: 21) { i, t, P in
                if i < 16 || i >= 32 {
                    s.hardKick(at: t, amp: 0.9, drive: 12, length: min(0.3, P * 0.8), decay: 0.12); tr.append(t)
                    s.hat(at: t + P / 2, amp: 0.2)
                } else {
                    s.pad(from: t, to: t + P, amp: 0.15)
                    s.bassNote(at: t + P / 2, hz: 55, length: P * 0.4, amp: 0.55)
                    if i >= 28 { for k in 0..<4 { s.snare(at: t + Double(k) * P / 4, amp: 0.25) } }
                }
            }
        }
        // 14. Irregular kick pattern: skipped beats, off-beat kicks, 16th rolls (deterministic).
        add("irregular-rolls", "irregular") { s, tr in
            var r = LCG(seed: 99 &+ seedOffset)
            beats(bpm: 160, seconds: 20) { i, t, P in
                let bar = i / 4, beat = i % 4
                if bar % 4 == 3 && beat >= 2 {   // roll: 16ths over the last 2 beats of every 4th bar
                    for k in 0..<4 { let x = t + Double(k) * P / 4; s.hardKick(at: x, amp: 0.7, drive: 10, length: P / 4 * 0.9, decay: 0.05); tr.append(x) }
                    return
                }
                if r.next() > -0.6 { s.hardKick(at: t, amp: 0.9, drive: 10, length: min(0.3, P * 0.8), decay: 0.1); tr.append(t) }
                if r.next() > 0.5 { let x = t + P * 0.75; s.hardKick(at: x, amp: 0.8, drive: 10, length: P * 0.24, decay: 0.05); tr.append(x) }
                s.hat(at: t + P / 2, amp: 0.2)
            }
        }
        // 15. Kick rolls at 175 BPM (16ths, 86 ms apart) between normal bars.
        add("roll-175", "irregular") { s, tr in
            beats(bpm: 175, seconds: 20) { i, t, P in
                if (i / 4) % 2 == 1 {
                    for k in 0..<4 { let x = t + Double(k) * P / 4; s.hardKick(at: x, amp: 0.75, drive: 12, length: P / 4 * 0.9, decay: 0.04); tr.append(x) }
                } else {
                    s.hardKick(at: t, amp: 0.9, drive: 12, length: min(0.3, P * 0.8), decay: 0.12); tr.append(t)
                    s.hat(at: t + P / 2, amp: 0.2)
                }
            }
        }
        // 17. Snares, claps and hats over a bass line, no kick (click-band transients without kick-band rise).
        add("snare-clap-no-kick", "bass, no kick") { s, _ in
            beats(bpm: 150, seconds: 20) { i, t, P in
                s.bassNote(at: t + P / 2, hz: 55, length: P * 0.4, amp: 0.5)
                if i % 2 == 1 { s.clap(at: t, amp: 0.5); s.snare(at: t, amp: 0.5) }
                if i % 8 >= 6 { for k in 1..<4 { s.snare(at: t + Double(k) * P / 4, amp: 0.4) } }
                s.hat(at: t + P / 2, amp: 0.25); s.hat(at: t + P / 4, amp: 0.15)
            }
        }
        // 18. Groove with claps on 2 & 4 and snare fills between the kicks.
        add("groove-claps", "hard techno") { s, tr in
            beats(bpm: 150, seconds: 20) { i, t, P in
                s.hardKick(at: t, amp: 0.9, drive: 12, length: min(0.3, P * 0.8), decay: 0.1); tr.append(t)
                if i % 2 == 1 { s.clap(at: t + P / 2, amp: 0.5) }
                if i % 8 == 7 { for k in 1..<4 { s.snare(at: t + Double(k) * P / 4, amp: 0.45) } }
                s.hat(at: t + P / 2, amp: 0.22)
            }
        }
        // 16. Hardcore 240 BPM (a kick every 250 ms).
        add("hardcore-240", "hardcore") { s, tr in
            beats(bpm: 240, seconds: 20) { _, t, P in
                s.hardKick(at: t, amp: 0.9, drive: 30, length: min(0.3, P * 0.9), decay: 0.12); tr.append(t)
                s.hat(at: t + P / 2, amp: 0.22)
            }
        }
        return out
    }
}

struct KickScore {
    var truth = 0, detected = 0, matched = 0
    var latencies: [Double] = []
    var precision: Double { detected == 0 ? (truth == 0 ? 1 : 0) : Double(matched) / Double(detected) }
    var recall: Double { truth == 0 ? 1 : Double(matched) / Double(truth) }
    var f1: Double { precision + recall == 0 ? 0 : 2 * precision * recall / (precision + recall) }
    var falsePositives: Int { detected - matched }
    var falseNegatives: Int { truth - matched }
    func pct(_ p: Double) -> Double {
        guard !latencies.isEmpty else { return .nan }
        let s = latencies.sorted()
        return s[min(s.count - 1, Int((p * Double(s.count - 1)).rounded()))] * 1000
    }
    static func + (a: KickScore, b: KickScore) -> KickScore {
        KickScore(truth: a.truth + b.truth, detected: a.detected + b.detected, matched: a.matched + b.matched,
                  latencies: a.latencies + b.latencies)
    }

    /// Scores detections (report times) against truth inside `range`.
    init(truth all: [Double], reports: [Double], range: ClosedRange<Double>, early: Double = 0.005, late: Double = 0.05) {
        let t = all.filter { range.contains($0) }
        let d = reports.filter { range.contains($0 - 0.02) }
        var used = [Bool](repeating: false, count: d.count)
        var lat: [Double] = []
        var j0 = 0
        for x in t {
            while j0 < d.count && d[j0] < x - early { j0 += 1 }
            var j = j0
            while j < d.count && d[j] <= x + late {
                if !used[j] { used[j] = true; lat.append(d[j] - x); break }
                j += 1
            }
        }
        truth = t.count; detected = d.count; matched = lat.count; latencies = lat
    }
    init(truth: Int = 0, detected: Int = 0, matched: Int = 0, latencies: [Double] = []) {
        self.truth = truth; self.detected = detected; self.matched = matched; self.latencies = latencies
    }
}

enum KickEval {
    static let detectorNames = ["strict", "visual", "vis-new", "vis-both", "amplitude", "derivative", "flux", "combined", "prompt"]

    /// Report times (s) of every detector on one case. `traceDir`: write the combined detector's per-hop trace CSV.
    static func run(_ c: KickCase, configs: [String: KickDetectorConfiguration]? = nil, traceDir: URL? = nil) -> [String: [Double]] {
        var out: [String: [Double]] = [:]
        // Analyzer (strict + visual): report time = the hop whose features first show the new count.
        let a = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: c.sampleRate))
        let hop = a.hop
        var lastK: UInt32 = 0, lastKH: UInt32 = 0
        var strict: [Double] = [], visual: [Double] = []
        c.samples.withUnsafeBufferPointer { buf in
            var i = 0
            while i < buf.count {
                let n = min(512, buf.count - i)
                let h = AnalysisRun.baseHost + HostTime.host(seconds: Double(i) / c.sampleRate)
                a.process(buf.baseAddress! + i, count: n, firstSampleHostTime: h) { f in
                    let t = AnalysisRun.seconds(f.hostTime)
                    if f.kickCount != lastK { lastK = f.kickCount; strict.append(t) }
                    if f.kickHitCount != lastKH { lastKH = f.kickHitCount; visual.append(t) }
                }
                i += n
            }
        }
        out["strict"] = strict; out["visual"] = visual
        // The analyzer's other visual-hit sources (Setup › Kick detection: New / Classic + New).
        for (name, src) in [("vis-new", KickHitSource.transient), ("vis-both", .both)] {
            var cfg = AnalyzerConfiguration(sampleRate: c.sampleRate); cfg.kickHitSource = src
            let an = AudioAnalyzer(configuration: cfg)
            var last: UInt32 = 0, hits: [Double] = []
            c.samples.withUnsafeBufferPointer { buf in
                var i = 0
                while i < buf.count {
                    let n = min(512, buf.count - i)
                    an.process(buf.baseAddress! + i, count: n, firstSampleHostTime: AnalysisRun.baseHost + HostTime.host(seconds: Double(i) / c.sampleRate)) { f in
                        if f.kickHitCount != last { last = f.kickHitCount; hits.append(AnalysisRun.seconds(f.hostTime)) }
                    }
                    i += n
                }
            }
            out[name] = hits
        }
        var cfgs = configs ?? [:]
        if configs == nil {
            for m in KickDetectorConfiguration.Mode.allCases { cfgs[m.rawValue] = .baseline(m) }
            cfgs["prompt"] = .promptDefaults
        }
        for (name, cfg) in cfgs {
            let d = KickTransientDetector(configuration: cfg, sampleRate: c.sampleRate, hop: hop)
            var rep: [Double] = []
            var rows: [String] = []
            let wantTrace = traceDir != nil && name == "combined"
            if wantTrace { rows.append("t,energy,derivative,flux,click,amplitude,onset,threshold,reference,armed,kick,truth,fluxlo,fluxhi") }
            var truthIdx = 0
            c.samples.withUnsafeBufferPointer { buf in
                var i = 0
                while i + hop <= buf.count {
                    let end = Int64(i + hop)
                    if d.process(buf.baseAddress! + i, hopEnd: end) { rep.append(Double(end) / c.sampleRate) }
                    if wantTrace {
                        let tr = d.trace, t = Double(end) / c.sampleRate
                        var isTruth = 0
                        while truthIdx < c.truth.count && c.truth[truthIdx] <= t { isTruth = 1; truthIdx += 1 }
                        rows.append(String(format: "%.5f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%d,%d,%d,%.2f,%.2f", t, tr.energyDB, tr.derivativeDB,
                                           tr.fluxDB, tr.clickDB, tr.amplitudeDB, tr.onset, tr.threshold, tr.reference,
                                           tr.armed ? 1 : 0, tr.kick ? 1 : 0, isTruth, tr.fluxLowDB, tr.fluxHighDB))
                    }
                    i += hop
                }
            }
            out[name] = rep
            if wantTrace, let dir = traceDir {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try? rows.joined(separator: "\n").write(to: dir.appendingPathComponent("\(c.name).csv"), atomically: true, encoding: .utf8)
                // raw audio decimated ×4 for the waveform panel
                var wav: [String] = ["t,x"]
                var j = 0
                while j < c.samples.count { wav.append(String(format: "%.5f,%.4f", Double(j) / c.sampleRate, c.samples[j])); j += 8 }
                try? wav.joined(separator: "\n").write(to: dir.appendingPathComponent("\(c.name).wave.csv"), atomically: true, encoding: .utf8)
            }
        }
        return out
    }

    /// Table: per case × detector F1 (and totals per detector). Scored after the first 2 s (adaptive warm-up).
    static func report(_ cases: [KickCase], names: [String] = detectorNames,
                       configs: [String: KickDetectorConfiguration]? = nil, traceDir: URL? = nil) -> (String, [String: KickScore]) {
        var lines: [String] = []
        var totals: [String: KickScore] = [:]
        var header = "case".padding(toLength: 22, withPad: " ", startingAt: 0)
        for n in names { header += n.padding(toLength: 11, withPad: " ", startingAt: 0) }
        lines.append(header + "   (F1, or false positives/min when the case has no kicks)")
        for c in cases {
            let det = run(c, configs: configs, traceDir: traceDir)
            let dur = Double(c.samples.count) / c.sampleRate
            let range = 2.0...(dur - 0.3)
            var line = c.name.padding(toLength: 22, withPad: " ", startingAt: 0)
            for n in names {
                let s = KickScore(truth: c.truth, reports: det[n] ?? [], range: range)
                totals[n] = (totals[n] ?? KickScore()) + s
                let cell = s.truth == 0 ? String(format: "%.0f FP/m", Double(s.falsePositives) / ((range.upperBound - range.lowerBound) / 60))
                                        : String(format: "%.3f", s.f1)
                line += cell.padding(toLength: 11, withPad: " ", startingAt: 0)
            }
            lines.append(line)
        }
        lines.append("")
        lines.append("detector     precision  recall   F1      FP    FN    latency p50 / p95 / max (ms)")
        for n in names {
            guard let s = totals[n] else { continue }
            lines.append(String(format: "%@ %.3f      %.3f    %.3f   %5d %5d   %.1f / %.1f / %.1f", n.padding(toLength: 12, withPad: " ", startingAt: 0),
                                s.precision, s.recall, s.f1, s.falsePositives, s.falseNegatives, s.pct(0.5), s.pct(0.95), s.pct(1)))
        }
        return (lines.joined(separator: "\n"), totals)
    }
}
