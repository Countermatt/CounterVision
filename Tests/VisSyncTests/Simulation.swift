import Foundation
import VisCore
@testable import VisSync

/// Simulated time origin (seconds of host time) so host times are realistic and positive.
let simBase = 1000.0
func host(_ t: Double) -> UInt64 { HostTime.host(seconds: simBase + t) }
func simSeconds(_ h: UInt64) -> Double { HostTime.seconds(h) - simBase }

/// Piecewise tempo timeline with linear tempo ramps; beat is the exact integral of tempo (continuous unless `jump`).
final class SimTimeline {
    struct Seg { var t0: Double; var beat0: Double; var bpm0: Double; var slope: Double }  // slope: BPM per second
    private(set) var segs: [Seg]

    init(bpm: Double, t0: Double = 0, beat0: Double = 0) { segs = [Seg(t0: t0, beat0: beat0, bpm0: bpm, slope: 0)] }

    private func seg(_ t: Double) -> Seg { segs.last(where: { $0.t0 <= t }) ?? segs[0] }
    func beat(at t: Double) -> Double {
        let s = seg(t); let tau = t - s.t0
        return s.beat0 + (s.bpm0 * tau + 0.5 * s.slope * tau * tau) / 60
    }
    func bpm(at t: Double) -> Double { let s = seg(t); return s.bpm0 + s.slope * (t - s.t0) }

    func setTempo(_ bpm: Double, at t: Double) { segs.append(Seg(t0: t, beat0: beat(at: t), bpm0: bpm, slope: 0)) }
    func ramp(to bpm1: Double, from t: Double, over d: Double) {
        let b0 = bpm(at: t)
        segs.append(Seg(t0: t, beat0: beat(at: t), bpm0: b0, slope: (bpm1 - b0) / d))
        setTempo(bpm1, at: t + d)
    }
    func jump(by db: Double, at t: Double) { segs.append(Seg(t0: t, beat0: beat(at: t) + db, bpm0: bpm(at: t), slope: 0)) }
    /// Re-align to another timeline at time t (a DJ bringing in a synced deck).
    func align(to other: SimTimeline, at t: Double) {
        segs.append(Seg(t0: t, beat0: other.beat(at: t), bpm0: other.bpm(at: t), slope: 0))
    }
    /// Time at which `b` is reached in (lo, hi] (bisection; beat is increasing within a segment).
    func time(ofBeat b: Double, lo: Double, hi: Double) -> Double {
        var a = lo, z = hi
        for _ in 0..<50 { let m = 0.5 * (a + z); if beat(at: m) < b { a = m } else { z = m } }
        return z
    }
}

/// Fake Link peer session following a `SimTimeline`.
final class FakeLink: LinkSource {
    var timeline: SimTimeline
    var peers = 1
    var enabled = true
    init(_ timeline: SimTimeline) { self.timeline = timeline }
    func capture(atHostTime h: UInt64, quantum: Double) -> LinkSnapshot {
        let t = simSeconds(h)
        return LinkSnapshot(hostTime: h, bpm: timeline.bpm(at: t), beat: timeline.beat(at: t),
                            peers: peers, enabled: enabled, isPlaying: false)
    }
}

/// Deterministic LCG for jitter.
struct LCG {
    var s: UInt64
    mutating func next() -> Double {  // uniform [-1, 1)
        s = s &* 6364136223846793005 &+ 1442695040888963407
        return Double(s >> 11) / Double(1 << 52) - 1
    }
}

/// Fake `VisAudio`: publishes features every hop (512 @ 44.1 kHz) from a music timeline.
///
/// Two tracker models:
/// - `.legacy` (Ableton tests, unchanged from M1): a kick on every beat, exact anchors, `audioBPM` refreshed every
///   hop with a lag, constant `confidence`.
/// - `.perBeat` (rekordbox tests; models the 2026-11-17 `BeatTracker`, a kick-driven grid PLL):
///   - kicks only on beats where `kickOn(beatIndex)` (default every beat; `halfTime` = every other beat) and not
///     `beatless`;
///   - `audioBPM` changes once per matched kick (lagged music tempo + jitter); unchanged between kicks;
///   - per expected beat: presence += 0.35 · (hit − presence); confidence = presence. Half-time: ≈ 0.39 / 0.61;
///   - anchors: kick time on hits, the tracker's own grid (last anchor + 60/audioBPM) on misses (keeps advancing);
///   - `audioCoasting` after ≥ 2 missed beats in a row, `audioBeatLocked` = grid seeded && !coasting;
///   - the grid seeds after 2 onsets (presence starts at 0.55, like the tracker's `seedPresence`, epoch++);
///     silence resets it;
///   - an onset more than 15 % of a period off the grid doesn't move it; 3 in a row = phase jump (epoch++,
///     kick-confirmed at once);
///   - `audioGridKickConfirmed` = locked && ≥ 2 on-grid kicks since the seed (never with `onsetsAreNotKicks`).
///   - `audioGridKickShapedSinceSeed` = seeded && an on-grid kick landed since the seed (sticky through coasting;
///     cleared by a seed and by silence; a 3-kick phase jump keeps / sets it). Unconfirmed kicks are still
///     kick-shaped; never with `onsetsAreNotKicks` or `kicksNotShaped`.
final class FakeAudio {
    enum Model { case legacy, perBeat }
    var music: SimTimeline
    var model: Model = .legacy
    var hop = 512.0 / 44_100
    var lead = 0.03            // features are this much older than the frame's presentation time
    var trackerLag = 0.5       // audio tempo estimate lags the music by this much
    var silent = false
    var beatless = false
    var halfTime = false       // perBeat: kicks only on even beats
    /// perBeat: the onsets are 303 / pad material, not kicks: they land on the grid irregularly (beats 0, 1, 3, 6
    /// of every 8, so the grid locks but drops into coasting every 8 beats, matching audio-dsp's "locked on ~1/3
    /// of hops"), never confirm it and don't count as kicks.
    var onsetsAreNotKicks = false
    /// perBeat: real kicks (counted, every beat) that the tracker's confirmation check rejects (tight clean kicks,
    /// rolling bass): the grid locks normally but `audioGridKickConfirmed` stays false.
    var kicksUnconfirmed = false
    /// perBeat: the onsets are counted as kicks but fail the tracker's kick-SHAPE check too (pass 11 M3: an
    /// off-beat bassline that seeded the grid): `audioGridKickShapedSinceSeed` stays false. Use with
    /// `kicksUnconfirmed` for a "locked, confident, unconfirmed, unshaped" grid.
    var kicksNotShaped = false
    var confidence: Float = 0.8  // legacy only
    var kickJitterMs = 0.0
    var anchorJitterMs = 0.0
    var bpmJitter = 0.0
    var rng = LCG(s: 42)
    private(set) var features = AudioFeatures()
    private var lastHop = 0.0
    // perBeat tracker state
    private(set) var presence: Float = 0
    private var seeded = false
    private var seedKicks = 0
    private var missed = 0
    private var offGrid = 0
    private var confirmedKicks = 0
    private var kickShaped = false
    private var lastAnchor = 0.0

    init(_ music: SimTimeline, startAt t: Double = 0) { self.music = music; lastHop = t }

    /// Advance hops up to the latest one visible to a frame presented at `t`.
    func features(forFrameAt t: Double) -> AudioFeatures {
        while lastHop + hop <= t - lead {
            let h = lastHop + hop
            features.hostTime = host(h)
            features.silent = silent
            if silent {
                features.audioTempoConfidence = 0
                features.inputLevelDBFS = -120
                presence = 0; seeded = false; seedKicks = 0; missed = 0; offGrid = 0; confirmedKicks = 0; kickShaped = false
                features.audioBeatLocked = false; features.audioCoasting = false; features.audioGridKickConfirmed = false
                features.audioGridKickShapedSinceSeed = false
            } else {
                features.inputLevelDBFS = -20
                switch model {
                case .legacy: legacyHop(from: lastHop, to: h)
                case .perBeat: perBeatHop(from: lastHop, to: h)
                }
            }
            lastHop = h
        }
        return features
    }

    private func legacyHop(from h0: Double, to h: Double) {
        let b0 = music.beat(at: h0), b1 = music.beat(at: h)
        if b1 > b0, floor(b1) > floor(b0) {
            let kt = music.time(ofBeat: floor(b1), lo: h0, hi: h)
            let jit = kickJitterMs == 0 ? 0 : rng.next() * kickJitterMs / 1000
            features.kickCount &+= 1
            features.lastKickHostTime = host(kt + jit)
            features.audioBeatHostTime = host(kt)
            features.kick = 1
        } else {
            features.kick *= 0.9
        }
        features.audioBPM = music.bpm(at: max(0, h - trackerLag)) + (bpmJitter == 0 ? 0 : rng.next() * bpmJitter)
        features.audioTempoConfidence = confidence
    }

    private func perBeatHop(from h0: Double, to h: Double) {
        let b0 = music.beat(at: h0), b1 = music.beat(at: h)
        features.kick *= 0.9
        guard b1 > b0, floor(b1) > floor(b0) else { return }
        let n = Int(floor(b1))
        let kt = music.time(ofBeat: floor(b1), lo: h0, hi: h)
        let acidHit = [0, 1, 3, 6].contains(((n % 8) + 8) % 8)
        let hit = !beatless && (!halfTime || n % 2 == 0) && (!onsetsAreNotKicks || acidHit)
        let isKick = hit && !onsetsAreNotKicks
        if isKick {
            let jit = kickJitterMs == 0 ? 0 : rng.next() * kickJitterMs / 1000
            features.kickCount &+= 1
            features.lastKickHostTime = host(kt + jit)
            features.kick = 1
        }
        let ajit = anchorJitterMs == 0 ? 0 : rng.next() * anchorJitterMs / 1000
        if hit {
            missed = 0
            var onGrid = true
            if seeded, features.audioBPM > 0 {
                let period = 60 / features.audioBPM
                let k = ((kt - lastAnchor) / period).rounded()
                onGrid = abs(kt - (lastAnchor + k * period)) <= 0.15 * period
            }
            if onGrid {
                offGrid = 0
                lastAnchor = kt + ajit
                if isKick && seeded && !kicksUnconfirmed { confirmedKicks += 1 }
                if isKick && seeded && !kicksNotShaped { kickShaped = true }
            } else {
                offGrid += 1
                if offGrid >= 3 {  // phase jump onto 3 matching off-grid kicks: re-seed, confirmed at once
                    offGrid = 0
                    features.audioGridEpoch &+= 1
                    lastAnchor = kt + ajit
                    confirmedKicks = isKick && !kicksUnconfirmed ? 2 : 0
                    kickShaped = isKick && !kicksNotShaped
                } else if features.audioBPM > 0 {
                    lastAnchor += 60 / features.audioBPM * max(1, ((kt - lastAnchor) * features.audioBPM / 60).rounded())
                }
            }
            features.audioBeatHostTime = host(lastAnchor)
            // Half-time: the PLL sees one kick per 2 beats but keeps the grid at the full tempo.
            features.audioBPM = music.bpm(at: max(0, kt - trackerLag)) + (bpmJitter == 0 ? 0 : rng.next() * bpmJitter)
            if !seeded {
                seedKicks += 1
                if seedKicks >= 2 { seeded = true; presence = 0.55; confirmedKicks = 0; kickShaped = false; features.audioGridEpoch &+= 1 }
            } else {
                presence += 0.35 * (1 - presence)
            }
        } else {
            missed += 1
            if seeded {
                presence += 0.35 * (0 - presence)
                if features.audioBPM > 0 {
                    lastAnchor += 60 / features.audioBPM
                    features.audioBeatHostTime = host(lastAnchor)
                }
            }
        }
        features.audioCoasting = seeded && missed >= 2
        features.audioBeatLocked = seeded && !features.audioCoasting
        features.audioGridKickConfirmed = features.audioBeatLocked && confirmedKicks >= 2
        features.audioGridKickShapedSinceSeed = seeded && kickShaped
        features.audioTempoConfidence = seeded ? presence : 0
        if !seeded { features.audioBPM = 0 }
    }
}

/// Link fake that counts how often the arbiter captured it.
final class CountingLink: LinkSource {
    let inner: FakeLink
    private(set) var captures = 0
    init(_ inner: FakeLink) { self.inner = inner }
    func capture(atHostTime h: UInt64, quantum: Double) -> LinkSnapshot {
        captures += 1
        return inner.capture(atHostTime: h, quantum: quantum)
    }
}

struct FrameLog {
    var t: Double
    var state: ClockState
    var diag: ClockDiagnostics
}

/// Runs frames at `fps` from t0 to t1 (seconds, presentation times). `before` runs before each frame
/// (scenario changes).
func runFrames(_ arbiter: ClockArbiter, audio: FakeAudio, from t0: Double, to t1: Double, fps: Double = 60,
               before: (Double) -> Void = { _ in },
               mutate: (Double, inout AudioFeatures) -> Void = { _, _ in }) -> [FrameLog] {
    var out: [FrameLog] = []
    let n = Int(((t1 - t0) * fps).rounded())
    out.reserveCapacity(n)
    for i in 0..<n {
        let t = t0 + Double(i) / fps
        before(t)
        var f = audio.features(forFrameAt: t)
        mutate(t, &f)
        let s = arbiter.state(at: host(t), audio: f)
        out.append(FrameLog(t: t, state: s, diag: arbiter.diagnostics))
    }
    return out
}

struct Continuity {
    var minRatio = Double.infinity
    var maxRatio = -Double.infinity
    var backwards = 0
    var skips = 0
    var skippedBeats = 0.0
    /// Skips that were not whole beats or did not happen on a frame that crossed a beat boundary.
    var badSkips = 0
}

/// Per-frame beat increment (excluding whole-beat bar skips) relative to the nominal increment at the active
/// source's tempo. Skips are checked separately: whole beats, only on frames crossing a beat boundary.
func continuity(_ log: [FrameLog]) -> Continuity {
    var c = Continuity()
    for i in 1..<log.count {
        let dt = log[i].t - log[i - 1].t
        let skip = log[i].diag.skippedBeats
        if skip != 0 {
            c.skips += 1; c.skippedBeats += skip
            let withoutSkip = log[i].state.beat - skip
            if skip != skip.rounded() || skip < 0 || floor(withoutSkip) <= floor(log[i - 1].state.beat) { c.badSkips += 1 }
        }
        let inc = log[i].state.beat - log[i - 1].state.beat - skip
        if inc < 0 { c.backwards += 1 }
        let nominal = log[i].state.bpm / 60 * dt
        let r = inc / nominal
        c.minRatio = min(c.minRatio, r); c.maxRatio = max(c.maxRatio, r)
    }
    return c
}

/// Phase error (ms) of the visual beat vs a reference beat, modulo `m` beats, at tempo `bpm`.
func phaseErrorMs(visual: Double, reference: Double, modulo m: Double, bpm: Double) -> Double {
    let d = reference - visual
    return (d - m * (d / m).rounded()) * 60_000 / bpm
}
