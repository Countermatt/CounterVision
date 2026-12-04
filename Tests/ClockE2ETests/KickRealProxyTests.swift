import Foundation
import Testing
@testable import VisAudio
import VisCore

/// Kick detection on REAL files without hand annotations (prompt.md §3, 2026-11-30): a PROXY, not true precision /
/// recall. Reference = the analyzer's own audio beat grid (`audioBeatHostTime` + k·60/`audioBPM`) while it is locked.
///   on-beat   = share of hits within ±40 ms of a grid beat (off-beat hits are rolls, off-beat kicks — or bass notes)
///   coverage  = share of grid beats (while locked) with a hit within ±40 ms (missed kicks — or kickless beats)
/// Run: VIS_KICK_FILES="a.mp3|b.aiff" swift test --skip-build --scratch-path .build-shared --filter KickRealProxyTests
@Suite(.serialized) struct KickRealProxyTests {
    struct Row { var name: String; var minutes: Double; var strict: [Double]; var visual: [Double]; var upper: Int
                 var grid: [(t: Double, beat: Double, period: Double)] }

    static func analyse(_ path: String) throws -> Row {
        let (x, sr) = try decodeMono(path)
        let a = AudioAnalyzer(configuration: AnalyzerConfiguration(sampleRate: sr))
        let base = HostTime.host(seconds: 1000)
        var lastK: UInt32 = 0, lastH: UInt32 = 0
        var strict: [Double] = [], visual: [Double] = [], grid: [(Double, Double, Double)] = []
        x.withUnsafeBufferPointer { buf in
            var i = 0
            while i < buf.count {
                let n = min(512, buf.count - i)
                a.process(buf.baseAddress! + i, count: n, firstSampleHostTime: base + HostTime.host(seconds: Double(i) / sr)) { f in
                    let t = HostTime.delta(f.hostTime, base)
                    if f.kickCount != lastK { lastK = f.kickCount; strict.append(HostTime.delta(f.lastKickHostTime, base)) }
                    if f.kickHitCount != lastH { lastH = f.kickHitCount; visual.append(HostTime.delta(f.lastKickHitHostTime, base)) }
                    if f.audioBeatLocked && f.audioBPM > 0 { grid.append((t, HostTime.delta(f.audioBeatHostTime, base), 60 / Double(f.audioBPM))) }
                }
                i += n
            }
        }
        return Row(name: URL(fileURLWithPath: path).lastPathComponent, minutes: Double(x.count) / sr / 60, strict: strict,
                   visual: visual, upper: Int(a.kickTransientCount), grid: grid)
    }

    /// (on-beat share, coverage) of `hits` against the locked grid, after the first 20 s.
    static func proxy(_ hits: [Double], grid: [(t: Double, beat: Double, period: Double)], tol: Double = 0.04) -> (Double, Double) {
        guard !grid.isEmpty else { return (.nan, .nan) }
        // Grid snapshot in force at time t (latest locked hop ≤ t, if within 0.5 s).
        func snap(_ t: Double) -> (Double, Double)? {
            var lo = 0, hi = grid.count - 1
            if grid[0].t > t { return nil }
            while lo < hi { let m = (lo + hi + 1) / 2; if grid[m].t <= t { lo = m } else { hi = m - 1 } }
            return t - grid[lo].t < 0.5 ? (grid[lo].beat, grid[lo].period) : nil
        }
        var on = 0, n = 0
        for h in hits where h > 20 {
            guard let (b, p) = snap(h) else { continue }
            n += 1
            let ph = ((h - b) / p).truncatingRemainder(dividingBy: 1)
            let err = min(abs(ph), 1 - abs(ph)) * p
            if err <= tol { on += 1 }
        }
        // Coverage: walk grid beats every hop-snapshot (deduplicated by beat index).
        var covered = 0, beats = 0
        var seen = Set<Int>()
        let sorted = hits.sorted()
        for g in grid where g.t > 20 {
            let k = Int(((g.t - g.beat) / g.period).rounded(.down))
            let bt = g.beat + Double(k) * g.period
            let key = Int((bt * 10).rounded())   // ~100 ms buckets
            if seen.contains(key) { continue }
            seen.insert(key); beats += 1
            var lo = 0, hi = sorted.count
            while lo < hi { let m = (lo + hi) / 2; if sorted[m] < bt - tol { lo = m + 1 } else { hi = m } }
            if lo < sorted.count && sorted[lo] <= bt + tol { covered += 1 }
        }
        return (n == 0 ? .nan : Double(on) / Double(n), beats == 0 ? .nan : Double(covered) / Double(beats))
    }

    /// Per-hop KickTransientDetector trace of a real file with the grid distance (env KICK_TRACE_DIR): CSV for tuning.
    static func dumpTrace(_ path: String, to dir: URL) throws {
        let (x, sr) = try decodeMono(path)
        let r = try analyse(path)
        let hop = AnalyzerConfiguration.defaultHopSize(sampleRate: sr)
        let d = KickTransientDetector(configuration: KickDetectorConfiguration(), sampleRate: sr, hop: hop)
        var rows = ["t,energy,derivative,flux,click,amplitude,onset,threshold,reference,armed,kick,truth,fluxlo,fluxhi,griderr"]
        var gi = 0
        x.withUnsafeBufferPointer { buf in
            var i = 0
            while i + hop <= buf.count {
                let end = Int64(i + hop)
                d.process(buf.baseAddress! + i, hopEnd: end)
                let t = Double(end) / sr
                while gi + 1 < r.grid.count && r.grid[gi + 1].t <= t { gi += 1 }
                var ge = -1.0
                if !r.grid.isEmpty, r.grid[gi].t <= t, t - r.grid[gi].t < 0.5 {
                    let g = r.grid[gi]
                    // signed distance (s) from the hop end to the nearest grid beat; kick attack ≈ 1–2 hops before
                    let ph = (t - g.beat) / g.period
                    ge = (ph - ph.rounded()) * g.period
                }
                let tr = d.trace
                rows.append(String(format: "%.5f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%.2f,%d,%d,0,%.2f,%.2f,%.4f", t, tr.energyDB,
                                   tr.derivativeDB, tr.fluxDB, tr.clickDB, tr.amplitudeDB, tr.onset, tr.threshold, tr.reference,
                                   tr.armed ? 1 : 0, tr.kick ? 1 : 0, tr.fluxLowDB, tr.fluxHighDB, ge))
                i += hop
            }
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try rows.joined(separator: "\n").write(to: dir.appendingPathComponent(URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent + ".csv"),
                                              atomically: true, encoding: .utf8)
    }

    @Test func realFilesTrace() throws {
        guard let list = ProcessInfo.processInfo.environment["VIS_KICK_FILES"],
              let dir = ProcessInfo.processInfo.environment["KICK_TRACE_DIR"] else { return }
        for path in list.split(separator: "|").map(String.init) { try Self.dumpTrace(path, to: URL(fileURLWithPath: dir)) }
    }

    @Test func realFilesProxy() throws {
        guard let list = ProcessInfo.processInfo.environment["VIS_KICK_FILES"] else { return }
        print("[kick-real] track                                      min   strict/min on-beat cover | visual/min on-beat cover | transient/min")
        for path in list.split(separator: "|").map(String.init) {
            let r = try Self.analyse(path)
            let (so, sc) = Self.proxy(r.strict, grid: r.grid), (vo, vc) = Self.proxy(r.visual, grid: r.grid)
            print(String(format: "[kick-real] %@ %5.1f   %6.0f   %5.2f  %5.2f  |  %6.0f   %5.2f  %5.2f  | %.0f",
                         r.name.prefix(42).padding(toLength: 42, withPad: " ", startingAt: 0), r.minutes,
                         Double(r.strict.count) / r.minutes, so, sc, Double(r.visual.count) / r.minutes, vo, vc, Double(r.upper) / r.minutes))
        }
    }

    /// Weight sweep on real files (env VIS_KICK_FILES + KICK_SWEEP=1): each candidate KickTransientDetector run over the
    /// decoded samples, scored by the grid proxy (onset times; coverage only on beats with a clock kick within ±2 beats).
    @Test func realFilesSweep() throws {
        guard let list = ProcessInfo.processInfo.environment["VIS_KICK_FILES"],
              ProcessInfo.processInfo.environment["KICK_SWEEP"] != nil else { return }
        func cfg(_ d: Float, _ h: Float, _ l: Float, _ c: Float, _ t: Float) -> KickDetectorConfiguration {
            var k = KickDetectorConfiguration()
            k.weightDerivative = d; k.weightFlux = 0; k.weightFluxHigh = h; k.weightFluxLow = l; k.weightClick = c
            k.weightAmplitude = 0; k.thresholdFloor = t
            return k
        }
        var cands: [(String, KickDetectorConfiguration)] = []
        if let spec = ProcessInfo.processInfo.environment["KICK_CANDS"] {
            // "name:d,h,l,c,t;name2:..."
            for item in spec.split(separator: ";") {
                let p = item.split(separator: ":"); guard p.count == 2 else { continue }
                let v = p[1].split(separator: ",").compactMap { Float($0) }; guard v.count == 5 else { continue }
                cands.append((String(p[0]), cfg(v[0], v[1], v[2], v[3], v[4])))
            }
        }
        var tot: [String: (on: Int, n: Int, cov: Int, beats: Int, hits: Int)] = [:]
        for path in list.split(separator: "|").map(String.init) {
            let (x, sr) = try decodeMono(path)
            let r = try Self.analyse(path)
            let hop = AnalyzerConfiguration.defaultHopSize(sampleRate: sr)
            // kick-section beats: grid beats with a strict kick within ±2 beats
            func score(_ hits: [Double]) -> (on: Int, n: Int, cov: Int, beats: Int) {
                var on = 0, n = 0, cov = 0, beats = 0
                let sh = hits.sorted(), sk = r.strict.sorted()
                func near(_ arr: [Double], _ t: Double, _ tol: Double) -> Bool {
                    var lo = 0, hi = arr.count
                    while lo < hi { let m = (lo + hi) / 2; if arr[m] < t - tol { lo = m + 1 } else { hi = m } }
                    return lo < arr.count && arr[lo] <= t + tol
                }
                var gi = 0
                for h in sh where h > 20 {
                    while gi + 1 < r.grid.count && r.grid[gi + 1].t <= h { gi += 1 }
                    guard !r.grid.isEmpty, r.grid[gi].t <= h, h - r.grid[gi].t < 0.5 else { continue }
                    let g = r.grid[gi]; let ph = (h - g.beat) / g.period
                    n += 1; if abs(ph - ph.rounded()) * g.period <= 0.04 { on += 1 }
                }
                var seen = Set<Int>()
                for g in r.grid where g.t > 20 {
                    let k = ((g.t - g.beat) / g.period).rounded(.down)
                    let bt = g.beat + k * g.period
                    let key = Int((bt * 10).rounded()); if seen.contains(key) { continue }; seen.insert(key)
                    guard near(sk, bt, 2 * g.period) else { continue }
                    beats += 1; if near(sh, bt, 0.04) { cov += 1 }
                }
                return (on, n, cov, beats)
            }
            var line = String(format: "[kick-sweep] %@", String(r.name.prefix(24)).padding(toLength: 24, withPad: " ", startingAt: 0))
            let st = score(r.strict)
            line += String(format: " strict %.2f/%.2f/%3.0f", Double(st.on) / Double(max(1, st.n)), Double(st.cov) / Double(max(1, st.beats)), Double(r.strict.count) / r.minutes)
            var t0 = tot["strict"] ?? (0, 0, 0, 0, 0); t0.on += st.on; t0.n += st.n; t0.cov += st.cov; t0.beats += st.beats; t0.hits += r.strict.count; tot["strict"] = t0
            for (name, c) in cands {
                let d = KickTransientDetector(configuration: c, sampleRate: sr, hop: hop)
                var hits: [Double] = []
                x.withUnsafeBufferPointer { buf in
                    var i = 0
                    while i + hop <= buf.count {
                        if d.process(buf.baseAddress! + i, hopEnd: Int64(i + hop)) { hits.append(Double(d.lastEvent.onsetSample) / sr) }
                        i += hop
                    }
                }
                if ProcessInfo.processInfo.environment["KICK_UNION"] == name {
                    // union: every strict kick + candidate hits ≥ 70 ms from any strict kick
                    let sk = r.strict.sorted()
                    var u = sk
                    for h in hits {
                        var lo = 0, hi = sk.count
                        while lo < hi { let m = (lo + hi) / 2; if sk[m] < h - 0.07 { lo = m + 1 } else { hi = m } }
                        if !(lo < sk.count && sk[lo] <= h + 0.07) { u.append(h) }
                    }
                    let su = score(u)
                    line += String(format: " | U %.2f/%.2f/%3.0f", Double(su.on) / Double(max(1, su.n)), Double(su.cov) / Double(max(1, su.beats)), Double(u.count) / r.minutes)
                    var t = tot["U"] ?? (0, 0, 0, 0, 0); t.on += su.on; t.n += su.n; t.cov += su.cov; t.beats += su.beats; t.hits += u.count; tot["U"] = t
                }
                let sc = score(hits)
                line += String(format: " | %@ %.2f/%.2f/%3.0f", name, Double(sc.on) / Double(max(1, sc.n)), Double(sc.cov) / Double(max(1, sc.beats)), Double(hits.count) / r.minutes)
                var t = tot[name] ?? (0, 0, 0, 0, 0); t.on += sc.on; t.n += sc.n; t.cov += sc.cov; t.beats += sc.beats; t.hits += hits.count; tot[name] = t
            }
            print(line)
        }
        for name in ["strict", "U"] + cands.map(\.0) {
            guard let t = tot[name] else { continue }
            print(String(format: "[kick-sweep] TOTAL %@ on-beat %.3f coverage %.3f hits %d", name, Double(t.on) / Double(max(1, t.n)),
                         Double(t.cov) / Double(max(1, t.beats)), t.hits))
        }
    }
}
