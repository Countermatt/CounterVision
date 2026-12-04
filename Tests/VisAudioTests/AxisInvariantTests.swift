import Foundation
import Testing
import CoreAudio
@testable import VisAudio
import VisCore

/// review.md A1: onsets reach the beat tracker as `sample / hop`, so the analyzer's sample axis and the
/// tracker's frame axis must satisfy `samplesIn == frameIndex * hop + hopFill` after any stall skip,
/// discontinuity reset or partial hop. Before the fix every `skip` dropped `total % hop` samples from the
/// frame axis and every reset dropped the partial hop, shifting onsets late by 0–1 frame per event, forever.
@Suite struct AxisInvariantTests {
    struct Result {
        var invariantViolations = 0
        var resetsWithPartialHop = 0
        var resets = 0
        /// Circular mean of (published beat − truth kick grid), ms, over the measuring window.
        var phaseMs = 0.0
        var bpm = 0.0
        var samples = 0
        var finalDrift: Int64 = 0
    }

    /// Feeds `loop` in 300-sample blocks (not hop-aligned, so resets land mid-hop). `skips`: (time s, count) —
    /// those samples are removed from the input and the analyzer is told via `skip(samples:)`, host time keeps
    /// counting real time. `resets`: times at which `resetForDiscontinuity()` is called.
    static func run(_ loop: Loop, bpm: Double, skips: [(Double, Int)], resets: [Double],
                    measure: ClosedRange<Double>) -> Result {
        let sr = 44_100.0
        let a = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: sr))
        let hop = Int64(a.hop)
        var r = Result()
        func check() {
            let ax = a.debugAxis
            let d = ax.samplesIn - (Int64(a.beatTracker.frameIndex) * hop + Int64(ax.hopFill))
            if d != 0 { r.invariantViolations += 1 }
            r.finalDrift = d
        }
        let period = 60 / bpm
        let first = loop.kicks.first ?? 0
        var sumC = 0.0, sumS = 0.0
        var skipQ = skips.sorted { $0.0 < $1.0 }[...]
        var resetQ = resets.sorted()[...]
        let buf = loop.synth.buf
        var i = 0
        while i < buf.count {
            let t = Double(i) / sr
            if let s = skipQ.first, t >= s.0 {
                skipQ.removeFirst()
                let n = min(s.1, buf.count - i)
                a.skip(samples: n)
                i += n
                check()
                continue
            }
            if let rt = resetQ.first, t >= rt {
                resetQ.removeFirst()
                r.resets += 1
                if a.debugAxis.hopFill > 0 { r.resetsWithPartialHop += 1 }
                a.resetForDiscontinuity()
                check()
            }
            let n = min(300, buf.count - i)
            let h = AnalysisRun.baseHost + HostTime.host(seconds: Double(i) / sr)
            buf.withUnsafeBufferPointer { p in
                guard let base = p.baseAddress else { return }
                a.process(base + i, count: n, firstSampleHostTime: h) { f in
                    let ft = AnalysisRun.seconds(f.hostTime)
                    guard measure.contains(ft), f.audioBeatHostTime != 0, f.audioBPM > 0 else { return }
                    let x = (AnalysisRun.seconds(f.audioBeatHostTime) - first) / period
                    let ang = 2 * Double.pi * (x - x.rounded(.down))
                    sumC += cos(ang); sumS += sin(ang); r.samples += 1
                    r.bpm = f.audioBPM
                }
            }
            i += n
            check()
        }
        r.phaseMs = atan2(sumS, sumC) / (2 * .pi) * period * 1000
        return r
    }

    @Test func skipsAndResetsKeepTheFrameAxis() {
        let bpm = 175.0
        let loop = Loop(bpm: bpm, seconds: 75)
        // Odd skip sizes (several leave `total % hop` near hop − 1, the worst case for the old code), every ~1.5 s
        // from 4 s to 52 s, plus 3 discontinuity resets that land mid-hop.
        let sizes = [255, 1279, 4351, 509, 2047, 3327, 767, 1021, 4093, 253, 1789, 2557, 3071, 511, 1535, 2303]
        var skips: [(Double, Int)] = []
        var t = 4.0, k = 0
        while t < 52 {
            skips.append((t, sizes[k % sizes.count]))
            t += 1.5; k += 1
        }
        let resets = [14.2, 27.7, 41.3]
        let measure = 60.0...74.0
        let ref = Self.run(loop, bpm: bpm, skips: [], resets: [], measure: measure)
        let cut = Self.run(loop, bpm: bpm, skips: skips, resets: resets, measure: measure)
        var dPhase = cut.phaseMs - ref.phaseMs
        let pMs = 60 / bpm * 1000
        dPhase -= (dPhase / pMs).rounded() * pMs
        print(String(format: "A1 axis: %d skips, %d resets (%d mid-hop), violations %d (final drift %lld samples); "
                     + "phase ref %.2f ms (%d hops, %.2f BPM), skipped %.2f ms (%d hops, %.2f BPM), Δ %.2f ms",
                     skips.count, cut.resets, cut.resetsWithPartialHop, cut.invariantViolations, cut.finalDrift,
                     ref.phaseMs, ref.samples, ref.bpm, cut.phaseMs, cut.samples, cut.bpm, dPhase))
        #expect(ref.invariantViolations == 0)
        #expect(cut.invariantViolations == 0)
        #expect(cut.resets == resets.count)
        #expect(cut.resetsWithPartialHop == resets.count)   // the partial-hop path is really exercised
        #expect(abs(ref.bpm - bpm) <= 1 && abs(cut.bpm - bpm) <= 1)
        #expect(ref.samples > 1000 && cut.samples > 1000)
        #expect(abs(dPhase) <= 3)   // < 1 hop (5.8 ms): same grid as the un-skipped run
    }

    /// Many tiny skips (1 sample to hop − 1) and resets back to back: the invariant holds after each one.
    @Test func tinySkipsAndBackToBackResets() {
        let a = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: 48_000))
        let hop = Int64(a.hop)
        var lcg = LCG(seed: 7)
        let block = [Float](repeating: 0, count: 173).map { _ in lcg.next() * 0.1 }
        var violations = 0
        for step in 0..<400 {
            block.withUnsafeBufferPointer { p in
                guard let base = p.baseAddress else { return }
                a.process(base, count: 1 + step % 173, firstSampleHostTime: HostTime.host(seconds: 100)) { _ in }
            }
            if step % 3 == 0 { a.skip(samples: 1 + (step * 37) % Int(hop - 1)) }
            if step % 7 == 0 { a.resetForDiscontinuity(); a.resetForDiscontinuity() }
            if step % 11 == 0 { a.skip(samples: 0) }
            let ax = a.debugAxis
            if ax.samplesIn != Int64(a.beatTracker.frameIndex) * hop + Int64(ax.hopFill) { violations += 1 }
            if ax.hopFill < 0 || Int64(ax.hopFill) >= hop { violations += 1 }
        }
        #expect(violations == 0)
    }

    /// Continuous (make-before-break) handover through `AudioEngine`: the old session's unread tail is dropped
    /// by `beginNewSession`, but it is real time, so it must still advance the axes (the tracker keeps its phase).
    /// Returns the circular mean phase (ms) of the published beat against the truth grid over `measure`, and the
    /// largest per-hop |error| (ms, wrapped to ± ½ beat) over `transient` (the span with the handovers: without
    /// the fix every handover shifts the grid late by drained / sr until the PLL pulls it back).
    /// `newSessionOffset` (samples): the new session's first sample is that far after (> 0, gap) or before
    /// (< 0, overlap, duplicated audio) the old session's last one — a real handover is not always sample-exact.
    static func engineRun(_ loop: Loop, bpm: Double, handovers: [Double], tailBlocks: Int,
                          measure: ClosedRange<Double>, transient: ClosedRange<Double>, newSessionOffset: Int = 0)
        -> (phaseMs: Double, hops: Int, bpm: Double, transientMaxMs: Double, backwards: Int) {
        let sr = 44_100.0, block = 512
        let engine = AudioEngine(makeSource: { _, _, _ in nil })
        let reader = engine.makeFeaturesReader()
        engine.timeline.beginSession(sampleRate: sr, latencyTicks: 0)
        var ctx = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: sr)
        let abl = AudioBufferList.allocate(maximumBuffers: 1)
        let p = UnsafeMutablePointer<Float>.allocate(capacity: block)
        defer { p.deallocate(); free(abl.unsafeMutablePointer) }
        let period = 60 / bpm, first = loop.kicks.first ?? 0
        var sumC = 0.0, sumS = 0.0, hops = 0, lastBPM = 0.0, lastHost: UInt64 = 0, maxErr = 0.0, backwards = 0
        var hq = handovers.sorted()[...]
        var pendingTail = -1          // blocks still to write before the handover (-1 = none pending)
        var i = 0
        while i + block <= loop.synth.buf.count {
            let t = Double(i) / sr
            if pendingTail < 0, let h = hq.first, t >= h { hq.removeFirst(); pendingTail = tailBlocks }
            for f in 0..<block { p[f] = loop.synth.buf[i + f] }
            abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(block * 4), mData: p)
            var ts = AudioTimeStamp(); ts.mFlags = .hostTimeValid
            ts.mHostTime = AnalysisRun.baseHost + HostTime.host(seconds: t)
            ctx.process(UnsafePointer(abl.unsafeMutablePointer), &ts)
            i += block
            if pendingTail > 0 { pendingTail -= 1; continue }   // old session writes, analysis lags behind
            if pendingTail == 0 {
                // Same device, no gap: the new session continues where the old one stopped writing.
                engine.timeline.beginSession(sampleRate: sr, latencyTicks: 0, continuous: true)
                ctx = IOContext(ring: engine.ring, timeline: engine.timeline, selection: .deviceInput(), sampleRate: sr)
                pendingTail = -1
                i = max(0, i + newSessionOffset)
                continue
            }
            _ = engine.drainOnce()
            guard let f = reader?.latest(), f.hostTime != lastHost else { continue }
            if f.hostTime < lastHost { backwards += 1 }
            lastHost = f.hostTime
            let ft = AnalysisRun.seconds(f.hostTime)
            guard f.audioBeatHostTime != 0, f.audioBPM > 0 else { continue }
            let x = (AnalysisRun.seconds(f.audioBeatHostTime) - first) / period
            if transient.contains(ft) { maxErr = max(maxErr, abs(x - x.rounded()) * period * 1000) }
            guard measure.contains(ft) else { continue }
            let ang = 2 * Double.pi * (x - x.rounded(.down))
            sumC += cos(ang); sumS += sin(ang); hops += 1; lastBPM = f.audioBPM
        }
        return (atan2(sumS, sumC) / (2 * .pi) * period * 1000, hops, lastBPM, maxErr, backwards)
    }

    @Test func continuousHandoverKeepsTheGrid() {
        let bpm = 175.0
        let loop = Loop(bpm: bpm, seconds: 50)
        let measure = 38.0...49.0
        let handovers = stride(from: 6.0, through: 30.0, by: 3.0).map { $0 }
        let transient = 5.5...34.0
        let ref = Self.engineRun(loop, bpm: bpm, handovers: [], tailBlocks: 0, measure: measure, transient: transient)
        let cut = Self.engineRun(loop, bpm: bpm, handovers: handovers, tailBlocks: 3, measure: measure,
                                 transient: transient)
        let pMs = 60 / bpm * 1000
        var d = cut.phaseMs - ref.phaseMs
        d -= (d / pMs).rounded() * pMs
        print(String(format: "A1 continuous handover: %d handovers x 2048-sample tail; phase ref %.2f ms (%d, %.2f BPM), "
                     + "handover %.2f ms (%d, %.2f BPM), Δ %.2f ms; max |err| during handovers ref %.2f ms, handover %.2f ms",
                     handovers.count, ref.phaseMs, ref.hops, ref.bpm, cut.phaseMs, cut.hops, cut.bpm, d,
                     ref.transientMaxMs, cut.transientMaxMs))
        #expect(ref.hops > 500 && cut.hops > 500)
        #expect(abs(ref.bpm - bpm) <= 1 && abs(cut.bpm - bpm) <= 1)
        #expect(abs(d) <= 3)
        #expect(cut.transientMaxMs <= ref.transientMaxMs + 3)   // no grid jump at the handovers

        // Tail longer than `maxBacklogSeconds` (0.1 s): the excess is skipped (axes advance, short state reset),
        // the newest 0.1 s is analysed. Without axis accounting the grid would land ~150 ms late at each one.
        let long = Self.engineRun(loop, bpm: bpm, handovers: handovers, tailBlocks: 12, measure: measure,
                                  transient: transient)
        var d2 = long.phaseMs - ref.phaseMs
        d2 -= (d2 / pMs).rounded() * pMs
        print(String(format: "A1 continuous handover, 6656-sample tail: Δ settled %.2f ms, max |err| during handovers %.2f ms (%.2f BPM)",
                     d2, long.transientMaxMs, long.bpm))
        #expect(abs(d2) <= 3)
        #expect(abs(long.bpm - bpm) <= 1)
        #expect(long.transientMaxMs <= 20)
        #expect(ref.backwards == 0 && cut.backwards == 0 && long.backwards == 0)

        // Handover not sample-exact: one IO buffer (512) of overlap or gap. Settled grid unchanged; report the
        // transient and whether published timestamps ever step backwards.
        for off in [-512, 512] {
            let r = Self.engineRun(loop, bpm: bpm, handovers: handovers, tailBlocks: 3, measure: measure,
                                   transient: transient, newSessionOffset: off)
            var d3 = r.phaseMs - ref.phaseMs
            d3 -= (d3 / pMs).rounded() * pMs
            print(String(format: "A1 continuous handover, new session offset %+d: Δ settled %.2f ms, max |err| during "
                         + "handovers %.2f ms, backwards timestamps %d", off, d3, r.transientMaxMs, r.backwards))
            #expect(abs(d3) <= 3)
        }
    }
}
