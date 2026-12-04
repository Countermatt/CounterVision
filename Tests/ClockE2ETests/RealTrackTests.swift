import AVFoundation
import Foundation
import Testing
@testable import VisAudio
import VisCore
@testable import VisSync

// Opt-in offline analysis of a REAL track (the user's own files; never copied into the repo, read in place):
//
//   VIS_TRACK_FILE=/path/to/track.mp3 [VIS_TRACK_BPM=150] \
//     Scripts/test.sh --scratch-path .build-shared --filter RealTrackTests
//
// Decodes the file with AVAudioFile (mp3/wav/aiff/m4a…), downmixes it to mono master at its own sample rate and runs it
// through the real `AudioAnalyzer` / `BeatTracker` (same path as ClockE2E: 512-sample blocks), then through the
// `ClockArbiter` (rekordbox profile) at 60 fps. Prints a timeline every 2 s and the kick-onset pattern against the
// reference tempo grid. With `VIS_TRACK_BPM` set, the test also checks that the late reading is within 3 % of it.
// Skipped (passes, prints nothing) when `VIS_TRACK_FILE` is unset.

func decodeMono(_ path: String) throws -> (samples: [Float], sampleRate: Double) {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: file.processingFormat.sampleRate,
                            channels: file.processingFormat.channelCount, interleaved: false)
    guard let fmt, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 1 << 16) else {
        throw NSError(domain: "RealTrack", code: 1)
    }
    var out: [Float] = []
    out.reserveCapacity(Int(file.length))
    let ch = Int(fmt.channelCount)
    while file.framePosition < file.length {
        try file.read(into: buf, frameCount: buf.frameCapacity)
        let n = Int(buf.frameLength)
        guard n > 0, let d = buf.floatChannelData else { break }
        // Stereo master downmix (L+R)/2 — what the FLX4 tap's ch1/2 become after the router.
        for i in 0..<n {
            var s: Float = 0
            for c in 0..<ch { s += d[c][i] }
            out.append(s / Float(ch))
        }
    }
    return (out, fmt.sampleRate)
}

struct RealTrackHop {
    var t: Double
    var feat: AudioFeatures
    var cand: Double
    var candScore: Double = 0
    var gridScore: Double = 0
}

struct OffsetAnalysis { var hops: [RealTrackHop]; var kicks: [KickEvent]; var snares: [Double]; var hats: [Double] }

struct KickEvent { var t: Double; var drop: Float; var shaped: Bool; var notGated: Bool; var click: Bool; var level: Float }

/// Runs the analyzer over `samples` (512-sample blocks). Collects per-hop features, the estimator candidate and the
/// kick onsets with their kick-check verdicts.
func analyzeOffline(_ samples: [Float], sampleRate sr: Double, base: UInt64 = HostTime.host(seconds: 1000))
    -> OffsetAnalysis {
    // VIS_PROFILE=listening: the Listening rig's tracker prior (90–180); default = the rekordbox / DJ one.
    var beat = BeatTrackerConfiguration()
    if ProcessInfo.processInfo.environment["VIS_PROFILE"] == "listening" { beat.preferredRange = 90...180 }
    if let r = ProcessInfo.processInfo.environment["VIS_PRIOR"], case let p = r.split(separator: "-").compactMap({ Double($0) }), p.count == 2, p[0] < p[1] {
        beat.preferredRange = p[0]...p[1]
    }
    let analyzer = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: sr, beat: beat))
    var hops: [RealTrackHop] = []
    hops.reserveCapacity(samples.count / analyzer.hop + 4)
    var kickTimes: [UInt32: Double] = [:]
    var kicks: [KickEvent] = []
    var lastKC: UInt32 = 0, lastSeq: UInt32 = 0, lastSC: UInt32 = 0, lastHC: UInt32 = 0
    var snares: [Double] = [], hats: [Double] = []
    var i = 0
    samples.withUnsafeBufferPointer { b in
        while i < b.count {
            let n = min(512, b.count - i)
            analyzer.process(b.baseAddress! + i, count: n, firstSampleHostTime: base + HostTime.host(seconds: Double(i) / sr)) { f in
                let t = HostTime.delta(f.hostTime, base)
                if f.kickCount != lastKC { lastKC = f.kickCount; kickTimes[f.kickCount] = HostTime.delta(f.lastKickHostTime, base) }
                if f.snareCount != lastSC { lastSC = f.snareCount; snares.append(HostTime.delta(analyzer.lastSnareHostTime, base)) }
                if f.hatCount != lastHC { lastHC = f.hatCount; hats.append(HostTime.delta(analyzer.lastHatHostTime, base)) }
                let r = f.lastKickCheck
                if r.sequence != lastSeq {
                    lastSeq = r.sequence
                    if let kt = kickTimes[r.kickCount] {
                        kicks.append(KickEvent(t: kt, drop: r.evidence ? r.pitchDropDB : .nan, shaped: r.kickShaped,
                                               notGated: r.notGatedNote, click: r.hasClick, level: r.levelDB))
                    }
                }
                hops.append(RealTrackHop(t: t, feat: f, cand: analyzer.beatTracker.lastCandidateBPM,
                                         candScore: analyzer.beatTracker.lastCandScore, gridScore: analyzer.beatTracker.lastGridScore))
            }
            i += n
        }
    }
    return OffsetAnalysis(hops: hops, kicks: kicks, snares: snares, hats: hats)
}

/// Best grid (bpm, phase s) for `times` within `bpm ± span`: maximises the circular mean resultant of the onset phases.
func fitGrid(_ times: [Double], around bpm: Double, span: Double = 8) -> (bpm: Double, phase: Double, r: Double) {
    var best = (bpm: bpm, phase: 0.0, r: -1.0)
    guard !times.isEmpty else { return best }
    var b = bpm - span
    while b <= bpm + span {
        let P = 60 / b
        var c = 0.0, s = 0.0
        for t in times { let a = 2 * Double.pi * t / P; c += cos(a); s += sin(a) }
        let r = sqrt(c * c + s * s) / Double(times.count)
        if r > best.r {
            var ph = atan2(s, c) / (2 * .pi) * P; if ph < 0 { ph += P }
            best = (b, ph, r)
        }
        b += 0.01
    }
    return best
}

@Suite struct RealTrackTests {
    @Test(.enabled(if: !(ProcessInfo.processInfo.environment["VIS_TRACK_FILE"] ?? "").isEmpty))
    func realTrackFromEnvironment() throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["VIS_TRACK_FILE"], !path.isEmpty else { return }
        let refBPM = env["VIS_TRACK_BPM"].flatMap(Double.init)
        let (samples, sr) = try decodeMono(path)
        let dur = Double(samples.count) / sr
        print(String(format: "[track] %@  %.1f s  %.0f Hz", (path as NSString).lastPathComponent, dur, sr))
        let base = HostTime.host(seconds: 1000)
        let an = analyzeOffline(samples, sampleRate: sr, base: base)
        let hops = an.hops, kicks = an.kicks

        // Arbiter (rekordbox profile) at 60 fps, each frame seeing the newest features ≥ 20 ms old.
        var settings = ProcessInfo.processInfo.environment["VIS_PROFILE"] == "listening" ? ClockSettings.listening : ClockSettings.rekordbox
        if let r = ProcessInfo.processInfo.environment["VIS_CLOCK_RANGE"], case let p = r.split(separator: "-").compactMap({ Double($0) }), p.count == 2, p[0] < p[1] {
            settings.audioPreferredMinBPM = p[0]; settings.audioPreferredMaxBPM = p[1]
        }
        let arb = ClockArbiter(link: nil, settings: settings)
        var arbRows: [(t: Double, bpm: Double, src: ClockSource)] = []
        var k = 0
        var cur = AudioFeatures()
        for f in 1..<Int(dur * 60) - 2 {
            let t = Double(f) / 60
            while k < hops.count, hops[k].t <= t - 0.02 { cur = hops[k].feat; k += 1 }
            let s = arb.state(at: base + HostTime.host(seconds: t), audio: cur)
            arbRows.append((t, s.bpm, s.source))
        }

        print("    t   trkBPM  cand   conf lock coast kConf kShp epoch | drop med/p10 shp%  n | clock bpm src     | k/s/h per 2 s  sub  low  lvl")
        var next = 0.0, ai = 0
        var prevK: UInt32 = 0, prevS: UInt32 = 0, prevH: UInt32 = 0
        for h in hops where h.t >= next {
            next += 2
            while ai + 1 < arbRows.count && arbRows[ai + 1].t <= h.t { ai += 1 }
            let f = h.feat
            let a = arbRows.isEmpty ? (t: 0.0, bpm: 0.0, src: ClockSource.freeRun) : arbRows[ai]
            let row = String(format: " | sc %5.2f/%5.2f", h.candScore, h.gridScore) + String(format: " | %2u %2u %2u  %4.2f %4.2f %5.1f", f.kickCount &- prevK, f.snareCount &- prevS,
                             f.hatCount &- prevH, f.sub, f.low, f.inputLevelDBFS)
            prevK = f.kickCount; prevS = f.snareCount; prevH = f.hatCount
            print(String(format: "%5.1f %7.2f %6.1f %5.2f %4@ %5@ %5@ %4@ %5u | %6.1f %5.1f %4.0f %2u | %8.2f %-8@",
                         h.t, f.audioBPM, h.cand, f.audioTempoConfidence, f.audioBeatLocked ? "L" : "-",
                         f.audioCoasting ? "C" : "-", f.audioGridKickConfirmed ? "K" : "-",
                         f.audioGridKickShapedSinceSeed ? "S" : "-", f.audioGridEpoch,
                         f.kickDropMedianDB, f.kickDropP10DB, 100 * f.kickDropShapedShare, f.kickDropSamples,
                         a.bpm, String(describing: a.src)) + row)
        }

        // Kick-onset pattern against the reference grid (fitted near VIS_TRACK_BPM, or near the tracker's late reading).
        let ref = refBPM ?? hops.last?.feat.audioBPM ?? 150
        let kt = kicks.map(\.t)
        print(String(format: "[kicks] %d kick-band onsets, %d kick-shaped, %d clicked, median drop %.1f dB",
                     kicks.count, kicks.filter(\.shaped).count, kicks.filter(\.click).count,
                     RealTrackTests.median(kicks.compactMap { $0.drop.isNaN ? nil : Double($0.drop) })))
        // Per 20 s segment: fitted grid near ref and the kick positions on it (12 bins per beat: 16ths AND triplets).
        var segStart = 0.0
        while segStart < dur {
            let seg = kicks.filter { $0.t >= segStart && $0.t < segStart + 20 }
            if seg.count >= 8 {
                let g = fitGrid(seg.map(\.t), around: ref)
                let P = 60 / g.bpm
                var hist = [Int](repeating: 0, count: 12)
                for e in seg { var x = ((e.t - g.phase) / P).truncatingRemainder(dividingBy: 1); if x < 0 { x += 1 }
                    hist[Int((x * 12).rounded()) % 12] += 1 }
                let ioi = zip(seg.dropFirst(), seg).map { ($0.t - $1.t) / P }
                let ioiStr = ioi.prefix(16).map { String(format: "%.2f", $0) }.joined(separator: " ")
                print(String(format: "[seg %3.0f–%3.0f] fit %.2f BPM r=%.2f  kicks %d (shaped %d) | beat pos /12: %@ | IOI(beats): %@",
                             segStart, segStart + 20, g.bpm, g.r, seg.count, seg.filter(\.shaped).count,
                             hist.map(String.init).joined(separator: " "), ioiStr))
            }
            segStart += 20
        }
        _ = kt
        for (name, ev) in [("snare", an.snares), ("hat", an.hats)] {
            var s0 = 0.0
            while s0 < dur {
                let seg = ev.filter { $0 >= s0 && $0 < s0 + 40 }
                if seg.count >= 8 {
                    let g = fitGrid(seg, around: ref)
                    let P = 60 / g.bpm
                    var hist = [Int](repeating: 0, count: 12)
                    for t in seg { var x = ((t - g.phase) / P).truncatingRemainder(dividingBy: 1); if x < 0 { x += 1 }
                        hist[Int((x * 12).rounded()) % 12] += 1 }
                    print(String(format: "[%@ %3.0f–%3.0f] fit %.2f BPM r=%.2f n=%d | beat pos /12: %@", name, s0, s0 + 40, g.bpm, g.r,
                                 seg.count, hist.map(String.init).joined(separator: " ")))
                }
                s0 += 40
            }
        }
        if let refBPM {
            // A reading within 3 % of the reference (or its double: same 4/4 octave) must be reached within 30 s and then
            // hold on ≥ 90 % of the hops (the Lobotomie bug: a 3:2 grid seeded in the intro was kept for 4.5 min).
            func ok(_ b: Double) -> Bool { abs(b / refBPM - 1) < 0.03 || abs(b / (2 * refBPM) - 1) < 0.03 }
            var firstOK: Double? = nil, runStart: Double? = nil
            for h in hops {
                if ok(h.feat.audioBPM) { if runStart == nil { runStart = h.t } } else { runStart = nil }
                if let r = runStart, h.t - r >= 10 { firstOK = r; break }
            }
            let since = hops.filter { $0.t >= (firstOK ?? dur) }
            let share = since.isEmpty ? 0 : Double(since.filter { ok($0.feat.audioBPM) }.count) / Double(since.count)
            print(String(format: "[result] first stable (10 s) reading within 3%% of %.1f at t = %@; share within 3%% since then: %.1f %%",
                         refBPM, firstOK.map { String(format: "%.1f s", $0) } ?? "never", share * 100))
            #expect(firstOK != nil && firstOK! <= 30)
            #expect(share >= 0.9)
        }
    }

    static func median(_ xs: [Double]) -> Double {
        guard !xs.isEmpty else { return .nan }
        let s = xs.sorted(); return s[s.count / 2]
    }
}
