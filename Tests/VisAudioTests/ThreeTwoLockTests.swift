import Foundation
import Testing
@testable import VisAudio
import VisCore

// Regression for the real-rig bug of 2026-11-26 ("Lobotomie", Neurotribe, 155 BPM, read 232.5 = 3:2 for 4.5 min).
// Pattern found offline (Tests/ClockE2ETests/RealTrackTests.swift): a noisy intro seeded the grid at 3:2 of the tempo
// within its first 4 s; then 4 min with NO detected kick-band onsets (a sustained distorted sub fills the low band), only
// hats on the beat and snares on the beat and the "and". The estimator read the true tempo all along, but every path that
// can replace a grid needed kick (or click) evidence, so the 3:2 grid — never kick-backed — was kept until the kicks entered.
// Here the 3:2 seed is forced through the test hook; the material is synthetic (the real file is never in the repo).
@Suite struct ThreeTwoLockTests {
    /// Kickless section: sustained sub (45 Hz + 2nd harmonic), hats on every beat, snares on the beat and the "and".
    static func kicklessSection(bpm: Double, seconds: Double, sr: Double = 44_100) -> [Float] {
        var s = Synth(sampleRate: sr, seconds: seconds)
        s.rng = LCG(seed: 11)
        s.sine(45, amp: 0.5)
        s.sine(90, amp: 0.15)
        let P = 60 / bpm
        var t = 0.2
        while t < seconds - 0.3 {
            s.hat(at: t, amp: 0.25)
            s.snare(at: t, amp: 0.35)
            s.snare(at: t + P / 2, amp: 0.3)
            t += P
        }
        s.normalize(toDBFS: -18)
        return s.buf
    }

    /// Runs the analyzer; after `seedAt` s, forces the grid to `seedBPM` (an unbacked seed, like the intro's).
    static func run(_ buf: [Float], sr: Double = 44_100, seedAt: Double, seedBPM: Double)
        -> [(t: Double, bpm: Double, epoch: UInt32)] {
        let base = HostTime.host(seconds: 1000)
        let a = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: sr))
        var out: [(Double, Double, UInt32)] = []
        var seeded = false
        var i = 0
        buf.withUnsafeBufferPointer { b in
            while i < b.count {
                let n = min(512, b.count - i)
                a.process(b.baseAddress! + i, count: n, firstSampleHostTime: base + HostTime.host(seconds: Double(i) / sr)) { f in
                    out.append((HostTime.delta(f.hostTime, base), f.audioBPM, f.audioGridEpoch))
                }
                i += n
                if !seeded && Double(i) / sr >= seedAt {
                    seeded = true
                    let tr = a.beatTracker
                    tr.testHookSeed(bpm: seedBPM, beatFrame: Double(tr.frameIndex) - 1)
                }
            }
        }
        return out.map { (t: $0.0, bpm: $0.1, epoch: $0.2) }
    }

    /// A 3:2 grid seeded on the intro is replaced by the true tempo within a few seconds, and stays there.
    @Test(arguments: [155.0, 170.0])
    func threeTwoSeedInKicklessSectionReseeds(bpm: Double) {
        let buf = Self.kicklessSection(bpm: bpm, seconds: 40)
        let seedAt = 4.0
        let rows = Self.run(buf, seedAt: seedAt, seedBPM: 1.5 * bpm)
        let ok = { (b: Double) in abs(b / bpm - 1) < 0.02 }
        // Time from which the reading stays within 2 %.
        let lastBad = rows.last { $0.t > seedAt && !ok($0.bpm) }?.t ?? seedAt
        let reseed = lastBad - seedAt
        let atSeed = rows.first { $0.t > seedAt + 0.05 }?.bpm ?? 0
        print(String(format: "TRACKER-EVAL 3:2 seed %.1f on a kickless %.0f-BPM section: read %.1f after the seed, correct (±2 %%) after %.2f s",
                     1.5 * bpm, bpm, atSeed, reseed))
        #expect(abs(atSeed / (1.5 * bpm) - 1) < 0.01)   // the hook really seeded 3:2
        #expect(reseed <= 6)
    }

    /// Negative: the same material seeded at the right tempo is never re-seeded (no flapping on the new path).
    @Test(arguments: [155.0, 170.0])
    func correctSeedInKicklessSectionStays(bpm: Double) {
        let buf = Self.kicklessSection(bpm: bpm, seconds: 40)
        let rows = Self.run(buf, seedAt: 4, seedBPM: bpm)
        let after = rows.filter { $0.t > 4.1 }
        let epochs = Set(after.map(\.epoch))
        let bad = after.filter { abs($0.bpm / bpm - 1) >= 0.02 }.count
        print("TRACKER-EVAL correct seed \(Int(bpm)) on a kickless section: epochs after the seed \(epochs.sorted()), off-tempo hops \(bad)")
        #expect(epochs.count == 1)
        #expect(bad == 0)
    }
}
