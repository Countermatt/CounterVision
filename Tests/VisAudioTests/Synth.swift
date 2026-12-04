import Foundation
@testable import VisAudio
import VisCore

/// Deterministic test-signal generator (seeded LCG, no system randomness).
struct LCG {
    var state: UInt64
    init(seed: UInt64) { state = seed &* 6364136223846793005 &+ 1442695040888963407 }
    mutating func next() -> Float {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max)
    }
}

struct Synth {
    let sr: Double
    var buf: [Float]
    var rng = LCG(seed: 42)

    init(sampleRate: Double, seconds: Double) {
        sr = sampleRate
        buf = [Float](repeating: 0, count: Int(seconds * sampleRate))
    }

    var duration: Double { Double(buf.count) / sr }

    /// Distorted hardcore kick: sine sweep 150→50 Hz, tanh drive, short noise click.
    mutating func kick(at t0: Double, amp: Float = 0.9, drive: Float = 6, length: Double = 0.2) {
        let s0 = Int(t0 * sr), n = Int(length * sr)
        var phase = 0.0
        for i in 0..<n where s0 + i < buf.count {
            let t = Double(i) / sr
            let f = 50 + 100 * exp(-t / 0.03)
            phase += 2 * .pi * f / sr
            let env = Float(exp(-t / 0.07)) * min(1, Float(t / 0.001))
            let x = Float(sin(phase)) * env
            var y = tanhf(drive * x) / tanhf(drive)
            if t < 0.004 { y += 0.3 * rng.next() * Float(1 - t / 0.004) }
            buf[s0 + i] += amp * y * min(1, Float((length - t) / 0.01))
        }
    }

    /// Snare: 190 Hz body + broadband noise.
    mutating func snare(at t0: Double, amp: Float = 0.5) {
        let s0 = Int(t0 * sr), n = Int(0.15 * sr)
        var prev: Float = 0
        for i in 0..<n where s0 + i < buf.count {
            let t = Double(i) / sr
            let body = Float(sin(2 * .pi * 190 * t) * exp(-t / 0.04)) * 0.5
            let w = rng.next()
            let noise = (w - 0.5 * prev) * Float(exp(-t / 0.05))  // slight high-tilt
            prev = w
            buf[s0 + i] += amp * (body + 0.8 * noise)
        }
    }

    /// Closed hat: noise high-passed (2× RBJ HP @ 7 kHz), fast decay.
    mutating func hat(at t0: Double, amp: Float = 0.25) {
        let s0 = Int(t0 * sr), n = Int(0.05 * sr)
        var hp1 = Biquad.highpass(7000, q: 0.707, sr: sr), hp2 = Biquad.highpass(7000, q: 0.707, sr: sr)
        for i in 0..<n where s0 + i < buf.count {
            let t = Double(i) / sr
            let x = hp2.run(hp1.run(rng.next()))
            buf[s0 + i] += amp * x * Float(exp(-t / 0.012))
        }
    }

    /// 303-style line: saw through a resonant 24 dB/oct low-pass whose cutoff follows `cutoff(t)` (Hz).
    mutating func acid(from t0: Double, to t1: Double, stepSeconds: Double, notes: [Double], amp: Float = 0.3,
                       q: Double = 8, cutoff: (Double) -> Double) {
        let s0 = Int(t0 * sr), s1 = min(buf.count, Int(t1 * sr))
        var f1 = Biquad.lowpass(500, q: q, sr: sr), f2 = Biquad.lowpass(500, q: 0.7, sr: sr)
        var ph = 0.0
        for s in s0..<s1 {
            let t = Double(s) / sr
            let step = Int((t - t0) / stepSeconds)
            let tn = (t - t0) - Double(step) * stepSeconds
            let freq = notes[step % notes.count]
            ph += freq / sr; if ph >= 1 { ph -= 1 }
            let saw = Float(2 * ph - 1)
            if (s - s0) % 32 == 0 {
                let c = min(cutoff(t), sr * 0.4)
                f1.setLowpass(c, q: q, sr: sr); f2.setLowpass(c, q: 0.7, sr: sr)
            }
            // VCA: 2 ms attack, gate 85 % of the step, 3 ms release (a 303 VCA is fast but not a hard click).
            let off = stepSeconds * 0.85
            let gate = Float(tn < off ? min(1, tn / 0.002) : max(0, 1 - (tn - off) / 0.003))
            buf[s] += amp * f2.run(f1.run(saw)) * gate
        }
    }

    mutating func sine(_ hz: Double, amp: Float, from t0: Double = 0, to t1: Double? = nil) {
        let s1 = min(buf.count, Int((t1 ?? duration) * sr))
        for s in Int(t0 * sr)..<s1 { buf[s] += amp * Float(sin(2 * .pi * hz * Double(s) / sr)) }
    }

    func rmsDB() -> Float {
        let ms = buf.reduce(0) { $0 + Double($1 * $1) } / Double(max(buf.count, 1))
        return Float(10 * log10(max(ms, 1e-20)))
    }

    mutating func normalize(toDBFS target: Float) {
        let g = powf(10, (target - rmsDB()) / 20)
        for i in buf.indices { buf[i] *= g }
    }
}

struct Biquad {
    var b0 = 1.0, b1 = 0.0, b2 = 0.0, a1 = 0.0, a2 = 0.0
    var z1 = 0.0, z2 = 0.0
    static func highpass(_ f: Double, q: Double, sr: Double) -> Biquad {
        let w = 2 * Double.pi * f / sr, al = sin(w) / (2 * q), c = cos(w), a0 = 1 + al
        return Biquad(b0: (1 + c) / 2 / a0, b1: -(1 + c) / a0, b2: (1 + c) / 2 / a0, a1: -2 * c / a0, a2: (1 - al) / a0)
    }
    static func lowpass(_ f: Double, q: Double, sr: Double) -> Biquad {
        var b = Biquad(); b.setLowpass(f, q: q, sr: sr); return b
    }
    mutating func setLowpass(_ f: Double, q: Double, sr: Double) {
        let w = 2 * Double.pi * f / sr, al = sin(w) / (2 * q), c = cos(w), a0 = 1 + al
        b0 = (1 - c) / 2 / a0; b1 = (1 - c) / a0; b2 = b0; a1 = -2 * c / a0; a2 = (1 - al) / a0
    }
    mutating func run(_ x: Float) -> Float {
        let xd = Double(x)
        let y = b0 * xd + z1
        z1 = b1 * xd - a1 * y + z2
        z2 = b2 * xd - a2 * y
        return Float(y)
    }
}

/// Runs the analyzer over a buffer in 512-sample blocks (like the IO path) and records per-hop features
/// plus onset times (seconds from the start of the buffer).
struct AnalysisRun {
    var features: [AudioFeatures] = []
    var kicks: [Double] = []
    var snares: [Double] = []
    var hats: [Double] = []
    /// Visual kick hits (`kickHitCount` changes), at the analysis hop's time (not onset-refined).
    var kickHits: [Double] = []
    var hopSeconds: Double = 0

    static let baseHost: UInt64 = HostTime.host(seconds: 1000)

    static func seconds(_ host: UInt64) -> Double { HostTime.delta(host, baseHost) }

    init(_ samples: [Float], sampleRate: Double, beat: BeatTrackerConfiguration = .init(), keepFeatures: Bool = true) {
        let a = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: sampleRate, beat: beat))
        hopSeconds = Double(a.hop) / sampleRate
        var lastK: UInt32 = 0, lastS: UInt32 = 0, lastH: UInt32 = 0, lastKH: UInt32 = 0
        var fs: [AudioFeatures] = []
        var ks: [Double] = [], ss: [Double] = [], hs: [Double] = [], khs: [Double] = []
        samples.withUnsafeBufferPointer { buf in
            var i = 0
            while i < buf.count {
                let n = min(512, buf.count - i)
                let h = Self.baseHost + HostTime.host(seconds: Double(i) / sampleRate)
                a.process(buf.baseAddress! + i, count: n, firstSampleHostTime: h) { f in
                    if keepFeatures { fs.append(f) }
                    if f.kickCount != lastK { lastK = f.kickCount; ks.append(Self.seconds(f.lastKickHostTime)) }
                    if f.kickHitCount != lastKH { lastKH = f.kickHitCount; khs.append(Self.seconds(f.hostTime)) }
                    if f.snareCount != lastS { lastS = f.snareCount; ss.append(Self.seconds(a.lastSnareHostTime)) }
                    if f.hatCount != lastH { lastH = f.hatCount; hs.append(Self.seconds(a.lastHatHostTime)) }
                }
                i += n
            }
        }
        features = fs; kicks = ks; snares = ss; hats = hs; kickHits = khs
    }
}

/// Precision/recall with one-to-one greedy matching inside ±`window` s; timing errors over matched pairs.
/// Only events (both truth and detections) inside `range` are scored.
struct OnsetScore: CustomStringConvertible {
    var precision: Double, recall: Double, meanAbsErrorMs: Double, maxAbsErrorMs: Double, meanErrorMs: Double
    var truth: Int, detected: Int, matched: Int

    init(truth allTruth: [Double], detected allDet: [Double], window: Double = 0.030, range: ClosedRange<Double>) {
        let t = allTruth.filter { range.contains($0) }
        let d = allDet.filter { range.contains($0) }
        var used = [Bool](repeating: false, count: d.count)
        var errs: [Double] = []
        for x in t {
            var best = -1, bestErr = Double.infinity
            for (j, y) in d.enumerated() where !used[j] && abs(y - x) <= window && abs(y - x) < abs(bestErr) {
                best = j; bestErr = y - x
            }
            if best >= 0 { used[best] = true; errs.append(bestErr) }
        }
        truth = t.count; detected = d.count; matched = errs.count
        precision = d.isEmpty ? 0 : Double(errs.count) / Double(d.count)
        recall = t.isEmpty ? 0 : Double(errs.count) / Double(t.count)
        meanAbsErrorMs = errs.isEmpty ? 0 : errs.map { abs($0) }.reduce(0, +) / Double(errs.count) * 1000
        maxAbsErrorMs = (errs.map { abs($0) }.max() ?? 0) * 1000
        meanErrorMs = errs.isEmpty ? 0 : errs.reduce(0, +) / Double(errs.count) * 1000
    }

    var description: String {
        String(format: "P=%.3f R=%.3f (truth %d, det %d, match %d) err mean %.2f ms, |mean| %.2f ms, max %.2f ms",
               precision, recall, truth, detected, matched, meanErrorMs, meanAbsErrorMs, maxAbsErrorMs)
    }
}

/// A techno/hardcore loop: kick every beat, hats on the off-beats, snare on the last 16th of every 2nd beat,
/// quiet acid 16ths underneath. Returns the synth and the ground truth onset times.
struct Loop {
    var synth: Synth
    var kicks: [Double] = [], snares: [Double] = [], hats: [Double] = []

    init(bpm: Double, seconds: Double, sampleRate: Double = 44_100, acid: Bool = true, hats withHats: Bool = true,
         snares withSnares: Bool = true, levelDBFS: Float = -24, tempoChange: (at: Double, bpm: Double)? = nil,
         seed: UInt64 = 42) {
        synth = Synth(sampleRate: sampleRate, seconds: seconds)
        synth.rng = LCG(seed: seed)
        var t = 0.05
        var beatN = 0
        var curBPM = bpm
        var beats: [(Double, Double)] = []
        while t < seconds - 0.25 {
            if let tc = tempoChange, t >= tc.at { curBPM = tc.bpm }
            let beat = 60 / curBPM
            beats.append((t, beat))
            synth.kick(at: t, length: min(0.2, beat * 0.9)); kicks.append(t)
            if withHats { synth.hat(at: t + beat / 2); hats.append(t + beat / 2) }
            if withSnares && beatN % 2 == 1 { synth.snare(at: t + beat * 0.75); snares.append(t + beat * 0.75) }
            t += beat
            beatN += 1
        }
        if acid, let first = beats.first {
            let step = first.1 / 4
            synth.acid(from: 0, to: seconds, stepSeconds: step, notes: [55, 55, 110, 55, 82.4, 55, 110, 65.4],
                       amp: 0.12, q: 5) { t in 400 + 300 * sin(2 * .pi * t / 4) }
        }
        synth.normalize(toDBFS: levelDBFS)
    }
}
