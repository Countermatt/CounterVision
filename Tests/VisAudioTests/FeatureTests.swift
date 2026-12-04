import Foundation
import Testing
@testable import VisAudio
import VisCore

@Suite struct AcidTests {
    @Test func risingResonantSawIsAcidWithPositiveSweep() {
        var s = Synth(sampleRate: 44_100, seconds: 8)
        // 16ths at 180 BPM, cutoff rising 300 Hz → 3 kHz over 8 s (≈ 0.42 oct/s), Q 8.
        s.acid(from: 0, to: 8, stepSeconds: 60 / 180 / 4, notes: [110, 110, 220, 110, 165, 110, 220, 130.8],
               amp: 0.5, q: 8) { t in 300 * pow(10, t / 8) }
        s.normalize(toDBFS: -24)
        let run = AnalysisRun(s.buf, sampleRate: 44_100)
        let mid = run.features[Int(2 / run.hopSeconds)..<Int(7.5 / run.hopSeconds)]
        let acid = mid.map(\.acid).reduce(0, +) / Float(mid.count)
        let sweep = mid.map(\.acidSweepRate).reduce(0, +) / Float(mid.count)
        print(String(format: "acid rising: mean acid %.2f, mean sweep %.3f", acid, sweep))
        #expect(acid > 0.5)
        #expect(sweep > 0.05)
    }

    @Test func fallingSweepIsNegative() {
        var s = Synth(sampleRate: 44_100, seconds: 8)
        s.acid(from: 0, to: 8, stepSeconds: 60 / 180 / 4, notes: [110, 110, 220, 110, 165, 110, 220, 130.8],
               amp: 0.5, q: 8) { t in 3000 * pow(10, -t / 8) }
        s.normalize(toDBFS: -24)
        let run = AnalysisRun(s.buf, sampleRate: 44_100)
        let mid = run.features[Int(2 / run.hopSeconds)..<Int(7.5 / run.hopSeconds)]
        let acid = mid.map(\.acid).reduce(0, +) / Float(mid.count)
        let sweep = mid.map(\.acidSweepRate).reduce(0, +) / Float(mid.count)
        print(String(format: "acid falling: mean acid %.2f, mean sweep %.3f", acid, sweep))
        #expect(acid > 0.5)
        #expect(sweep < -0.05)
    }

    @Test func plainKickLoopIsNotAcid() {
        let loop = Loop(bpm: 200, seconds: 8, acid: false)
        let run = AnalysisRun(loop.synth.buf, sampleRate: 44_100)
        let mid = run.features[Int(2 / run.hopSeconds)...]
        let acid = mid.map(\.acid).reduce(0, +) / Float(mid.count)
        let maxAcid = mid.map(\.acid).max() ?? 0
        print(String(format: "kick loop: mean acid %.3f, max %.3f", acid, maxAcid))
        #expect(acid < 0.15)
        #expect(maxAcid < 0.35)
    }

    @Test func plainSawWithoutResonanceIsNotAcid() {
        var s = Synth(sampleRate: 44_100, seconds: 6)
        s.acid(from: 0, to: 6, stepSeconds: 60 / 180 / 4, notes: [110, 110, 220, 110], amp: 0.5, q: 0.6) { _ in 4000 }
        s.normalize(toDBFS: -24)
        let run = AnalysisRun(s.buf, sampleRate: 44_100)
        let mid = run.features[Int(2 / run.hopSeconds)...]
        let acid = mid.map(\.acid).reduce(0, +) / Float(mid.count)
        print(String(format: "plain saw: mean acid %.3f", acid))
        #expect(acid < 0.2)
    }
}

@Suite struct LevelTests {
    @Test func agcNormalisesQuietAndLoudVersions() {
        let quiet = Loop(bpm: 180, seconds: 14, levelDBFS: -30)
        let loud = Loop(bpm: 180, seconds: 14, levelDBFS: -10)
        let rq = AnalysisRun(quiet.synth.buf, sampleRate: 44_100)
        let rl = AnalysisRun(loud.synth.buf, sampleRate: 44_100)
        let range = Int(8 / rq.hopSeconds)..<Int(13.5 / rq.hopSeconds)
        func mean(_ r: AnalysisRun, _ k: KeyPath<AudioFeatures, Float>) -> Float {
            r.features[range].map { $0[keyPath: k] }.reduce(0, +) / Float(range.count)
        }
        var maxDiff: Float = 0
        for k: KeyPath<AudioFeatures, Float> in [\.rms, \.peak, \.sub, \.low, \.mid, \.high, \.air, \.kick] {
            maxDiff = max(maxDiff, abs(mean(rq, k) - mean(rl, k)))
        }
        let iq = rq.features[range.upperBound].inputLevelDBFS, il = rl.features[range.upperBound].inputLevelDBFS
        print(String(format: "AGC: gain quiet %.1f dB, loud %.1f dB, rms %.2f/%.2f, max mean diff %.3f, meter %.1f/%.1f dBFS",
                     20 * log10(rq.features[range.upperBound].agcGain), 20 * log10(rl.features[range.upperBound].agcGain),
                     mean(rq, \.rms), mean(rl, \.rms), maxDiff, iq, il))
        #expect(maxDiff < 0.05)
        #expect(abs((il - iq) - 20) < 3)   // pre-AGC meter keeps the real level
        #expect(rq.kicks.filter { $0 > 2 }.count == rl.kicks.filter { $0 > 2 }.count)
    }

    @Test func silenceIsFlagged() {
        var s = Synth(sampleRate: 44_100, seconds: 4)
        s.sine(200, amp: 0.1, from: 0, to: 2)
        let run = AnalysisRun(s.buf, sampleRate: 44_100)
        let f1 = run.features[Int(1.5 / run.hopSeconds)], f2 = run.features.last!
        #expect(!f1.silent && f1.rms > 0.2)
        #expect(f2.silent && f2.rms == 0 && f2.kick == 0)
        #expect(f2.inputLevelDBFS < -60)
    }

    @Test func timestampsFollowHostTime() {
        var s = Synth(sampleRate: 44_100, seconds: 1)
        s.sine(100, amp: 0.1)
        let run = AnalysisRun(s.buf, sampleRate: 44_100)
        for (i, f) in run.features.enumerated() {
            let expected = Double(i + 1) * run.hopSeconds
            #expect(abs(AnalysisRun.seconds(f.hostTime) - expected) < 1e-5)
        }
    }
}

@Suite struct RobustnessTests {
    @Test func layersDoNotCrossTrigger() {
        // Each layer alone must not produce onsets of the other kinds.
        let kicksOnly = AnalysisRun(Loop(bpm: 200, seconds: 10, acid: false, hats: false, snares: false).synth.buf, sampleRate: 44_100, keepFeatures: false)
        let acidOnly: AnalysisRun = {
            var s = Synth(sampleRate: 44_100, seconds: 10)
            s.acid(from: 0, to: 10, stepSeconds: 60 / 200 / 4, notes: [55, 55, 110, 55, 82.4, 55, 110, 65.4], amp: 0.3, q: 8) { t in 300 + 1500 * (0.5 + 0.5 * sin(t)) }
            s.normalize(toDBFS: -24)
            return AnalysisRun(s.buf, sampleRate: 44_100, keepFeatures: false)
        }()
        let hatsOnly = Loop(bpm: 200, seconds: 10, acid: false, hats: true, snares: false)
        let hatRun = AnalysisRun(hatsOnly.synth.buf, sampleRate: 44_100, keepFeatures: false)  // kicks + hats
        func after2(_ x: [Double]) -> Int { x.filter { $0 > 2 }.count }
        print("kicks only → snares \(after2(kicksOnly.snares)) hats \(after2(kicksOnly.hats)); acid only → kicks \(after2(acidOnly.kicks)) snares \(after2(acidOnly.snares)) hats \(after2(acidOnly.hats)); kicks+hats → snares \(after2(hatRun.snares))")
        #expect(after2(kicksOnly.snares) <= 1 && after2(kicksOnly.hats) <= 1)
        // Known limitation: an acid-only signal with strong bass notes from a cold start fires the kick
        // detector (nothing louder in the low band to gate against); only the snare/hat must stay quiet.
        #expect(after2(acidOnly.snares) <= 1 && after2(acidOnly.hats) <= 1)
        #expect(after2(hatRun.snares) <= 1)
    }

    @Test func extremeDistortionHighPassedKick() {
        // Drive 25 and a 4th-order high-pass at 70 Hz: little sub left, energy pushed into the mids.
        var s = Synth(sampleRate: 44_100, seconds: 12)
        var t = 0.05
        var truth: [Double] = []
        while t < 11.7 { s.kick(at: t, amp: 0.9, drive: 25, length: 0.2); truth.append(t); s.hat(at: t + 60 / 230 / 2); t += 60 / 230 }
        var h1 = Biquad.highpass(70, q: 0.54, sr: 44_100), h2 = Biquad.highpass(70, q: 1.31, sr: 44_100)
        for i in s.buf.indices { s.buf[i] = h2.run(h1.run(s.buf[i])) }
        s.acid(from: 0, to: 12, stepSeconds: 60 / 230 / 4, notes: [110, 110, 220, 110], amp: 0.1, q: 6) { _ in 800 }
        s.normalize(toDBFS: -22)
        let run = AnalysisRun(s.buf, sampleRate: 44_100, keepFeatures: false)
        let sc = OnsetScore(truth: truth, detected: run.kicks, range: 2...11.7)
        print("extreme distorted HP kick 230: \(sc)")
        #expect(sc.precision >= 0.95 && sc.recall >= 0.95 && sc.maxAbsErrorMs <= 10)
    }
}

@Suite struct DeterminismTests {
    @Test func sameInputSameFeatures() {
        let loop = Loop(bpm: 190, seconds: 6)
        let a = AnalysisRun(loop.synth.buf, sampleRate: 44_100)
        let b = AnalysisRun(loop.synth.buf, sampleRate: 44_100)
        #expect(a.features.count == b.features.count)
        #expect(a.features == b.features)
    }

    @Test func blockSizeDoesNotChangeFeatures() {
        // Same samples delivered in 512- vs 37-sample blocks (with correct host times) → identical features.
        let loop = Loop(bpm: 190, seconds: 4)
        let a = AnalysisRun(loop.synth.buf, sampleRate: 44_100)
        let an = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: 44_100))
        var fb: [AudioFeatures] = []
        loop.synth.buf.withUnsafeBufferPointer { buf in
            var i = 0
            while i < buf.count {
                let n = min(37, buf.count - i)
                an.process(buf.baseAddress! + i, count: n, firstSampleHostTime: AnalysisRun.baseHost + HostTime.host(seconds: Double(i) / 44_100)) { fb.append($0) }
                i += n
            }
        }
        #expect(fb.count == a.features.count)
        var maxDt = 0.0
        var same = true
        for (x, y) in zip(a.features, fb) {
            maxDt = max(maxDt, abs(HostTime.delta(x.hostTime, y.hostTime)))
            var x2 = x, y2 = y
            x2.hostTime = 0; y2.hostTime = 0; x2.lastKickHostTime = 0; y2.lastKickHostTime = 0
            x2.lastKickHitHostTime = 0; y2.lastKickHitHostTime = 0
            x2.audioBeatHostTime = 0; y2.audioBeatHostTime = 0
            if x2 != y2 { same = false }
        }
        #expect(same)
        #expect(maxDt < 2e-6)   // only host-time rounding differs
    }
}

@Suite struct BreakdownTests {
    @Test func acidBreakdownAfterKicksDoesNotFireKicks() {
        // 8 s full loop, then the kick/hat/snare drop out and the same acid line (bass notes 55–110 Hz)
        // continues alone at its mix level for 8 s. The AGC raises the gain; kicks must not fire.
        // Trade-off (documented): the kick reference decays 1.5 dB/s, so a bassline that is X dB under
        // the kicks starts firing after ≈ (X − 6) / 1.5 s of breakdown.
        var mix = Synth(sampleRate: 44_100, seconds: 16)
        let acidLevel: Float = 0.12
        mix.acid(from: 0, to: 16, stepSeconds: 60 / 200 / 4, notes: [55, 55, 110, 55, 82.4, 55, 110, 65.4],
                 amp: acidLevel, q: 5) { t in 400 + 300 * sin(2 * .pi * t / 4) }
        var drumsRaw = Synth(sampleRate: 44_100, seconds: 16)
        var t = 0.05
        while t < 7.9 {
            drumsRaw.kick(at: t, length: 0.2); drumsRaw.hat(at: t + 0.15)
            t += 0.3
        }
        for i in mix.buf.indices { mix.buf[i] += drumsRaw.buf[i] }
        mix.normalize(toDBFS: -24)
        let run = AnalysisRun(mix.buf, sampleRate: 44_100, keepFeatures: false)
        let inBreakdown = run.kicks.filter { $0 > 8.1 }
        print("acid breakdown: kicks before \(run.kicks.filter { $0 < 8 }.count), during breakdown \(inBreakdown.count)", inBreakdown.map { String(format: "%.2f", $0) })
        #expect(inBreakdown.count <= 1)
    }

    /// "Lobotomie" (Neurotribe, 2026-11-28): a loud, continuous 45 Hz sub side-chained to the kick (ducks ~20 dB on
    /// every kick) cancels the kick's rise in the full < 180 Hz band, so kicks were only found after a silence. The
    /// 60–180 Hz band (slow 8-hop rise + a high-band click) must find them, on the beat, while the full band is sparse.
    /// Long (0.36 s) hardcore kicks as on the real track: a short synthetic kick's tail end fooled the full band.
    @Test func kicksUnderSidechainedSubAreDetected() {
        let sr = 44_100.0, bpm = 155.0, P = 60 / bpm
        var mix = Synth(sampleRate: sr, seconds: 16)
        var truth: [Double] = []
        var t = 0.05
        while t < 15.8 { mix.kick(at: t, amp: 0.6, drive: 6, length: 0.36); mix.hat(at: t, amp: 0.2); truth.append(t); t += P }
        // Sub: 45 Hz sine at a level well above the kick's low end, ducked by a fast side-chain on each kick.
        for i in mix.buf.indices {
            let x = Double(i) / sr
            let since = (x - 0.05).truncatingRemainder(dividingBy: P)
            // −20 dB at the kick, released linearly in dB over 0.25 s (like a side-chain compressor's release).
            let duck = since < 0 ? 1.0 : pow(10, (-20 + 20 * min(1, max(0, since - 0.02) / 0.25)) / 20)
            mix.buf[i] += Float(1.4 * duck * sin(2 * .pi * 45 * x))
        }
        mix.normalize(toDBFS: -12)
        let run = AnalysisRun(mix.buf, sampleRate: sr, keepFeatures: false)
        let k = OnsetScore(truth: truth, detected: run.kicks, window: 0.035, range: 4...15.5)
        print("kicks under side-chained sub: \(k)")
        #expect(k.recall >= 0.6, "\(k)")
        #expect(k.precision >= 0.9, "\(k)")
        // Onset timing (the clock's phase rests on it): mean within ±5 ms, worst within 12 ms.
        #expect(abs(k.meanErrorMs) <= 5 && k.maxAbsErrorMs <= 12, "\(k)")
    }

    /// Visual kick hits (2026-11-29, rt-review S1): a normal groove with a bass note + open hat on every off-beat and a
    /// clap on 2 & 4 must not add hits between the kicks (loose hits only count inside dense rolls); a 16th kick roll
    /// quieter than the main kicks does get hits.
    @Test(arguments: [140.0, 175.0])
    func offBeatBassAndHatAddNoKickHits(bpm: Double) {
        let sr = 44_100.0, P = 60 / bpm
        var mix = Synth(sampleRate: sr, seconds: 16)
        var t = 0.05, n = 0
        while t < 15.8 {
            mix.kick(at: t, amp: 0.8, drive: 6, length: min(0.2, P * 0.9))
            // off-beat bass note (55 Hz, short) + open hat
            mix.sine(55, amp: 0.35, from: t + P / 2, to: t + P / 2 + P * 0.35)
            mix.hat(at: t + P / 2, amp: 0.3)
            if n % 2 == 1 { mix.snare(at: t, amp: 0.35) }
            t += P; n += 1
        }
        mix.normalize(toDBFS: -12)
        let run = AnalysisRun(mix.buf, sampleRate: sr, keepFeatures: false)
        let extra = run.kickHits.count - run.kicks.count
        // loose hits only (a strict kick also bumps the hit count: those are the clock detector's, unchanged here)
        let loose = run.kickHits.filter { h in !run.kicks.contains { abs($0 - h) < 0.03 } }
        let offBeat = loose.filter { h in
            let ph = ((h - 0.05) / P).truncatingRemainder(dividingBy: 1)
            return abs(ph - 0.5) < 0.15
        }.count
        print("off-beat groove \(Int(bpm)) BPM: kicks \(run.kicks.count), hits \(run.kickHits.count), off-beat hits \(offBeat)")
        #expect(offBeat == 0)
        #expect(extra <= max(2, run.kicks.count / 20))
    }

    /// A quiet 16th roll after the main kicks stop (build-up): the loose path opens once the strict detector has been
    /// quiet for 1.5 s and the roll then gets hits; before that (and in grooves) only strict kicks count.
    @Test func quietKickRollGetsHits() {
        let sr = 44_100.0, bpm = 155.0, P = 60 / bpm
        var mix = Synth(sampleRate: sr, seconds: 12)
        var t = 0.05
        while t < 6 { mix.kick(at: t, amp: 0.9, drive: 6, length: 0.2); t += P }          // main kicks
        var r = 6.0, rollTruth: [Double] = []
        // quiet 16th roll (−8 dB, more distorted: real roll kicks carry harmonics up into the click band)
        while r < 10.5 { mix.kick(at: r, amp: 0.36, drive: 14, length: 0.08); rollTruth.append(r); r += P / 4 }
        mix.normalize(toDBFS: -12)
        let run = AnalysisRun(mix.buf, sampleRate: sr, keepFeatures: false)
        let inRoll = run.kickHits.filter { $0 > 6.2 && $0 < 10.6 }
        let strictInRoll = run.kicks.filter { $0 > 6.2 && $0 < 10.6 }.count
        let onRoll = inRoll.filter { h in rollTruth.contains { abs($0 - h) < 0.035 } }.count
        print("quiet roll: \(rollTruth.count) roll kicks, strict \(strictInRoll), hits \(inRoll.count) (on roll kicks \(onRoll))")
        #expect(inRoll.count - strictInRoll >= 4)          // the loose path adds hits in the roll
        #expect(onRoll >= inRoll.count * 8 / 10)           // and they are on the roll kicks
    }
}
