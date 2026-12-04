import Foundation
import Testing
import VisCore
@testable import VisSync

// rekordbox profile (user decision 2026-11-17): the clock comes from the master-channel audio beat tracker,
// coasting on the internal clock through beatless passages. Link is never used.
//
// Phase continuity bound used throughout: every frame's beat increment (no whole-beat skips allowed on the audio
// chain) is within ±8.1 % of the nominal increment at the reported tempo (the ±8 % slew cap + float margin), i.e.
// at 60 fps and 175 BPM no frame moves more than 0.0039 beat (1.3 ms) away from where a steady clock would be.
// "Settled" = |phase error vs the music| < 5 ms on every frame from then on.

/// rekordbox-profile settings with a known start tempo.
/// Music above the 2026-11-28 default range (110–220) runs with the former hardcore range (150–260).
func rbSettings(bpm: Double = 175) -> ClockSettings {
    var s = bpm > 220 ? ClockSettings.rekordboxHardcore : ClockSettings.rekordbox
    s.initialBPM = bpm
    return s
}

/// Tracker model for these tests (`FakeAudio.Model.perBeat`, the kick-driven grid PLL): tempo published once
/// per matched kick with ±0.3 BPM jitter and a lag, anchors within ±2 ms of the kicks, per-beat presence.
func rbAudio(_ music: SimTimeline, lag: Double = 1.0) -> FakeAudio {
    let a = FakeAudio(music)
    a.model = .perBeat
    a.trackerLag = lag
    a.bpmJitter = 0.3
    a.anchorJitterMs = 2
    return a
}

/// Phase error (ms) of a frame against the music (modulo 1 beat).
func errMs(_ f: FrameLog, _ music: SimTimeline) -> Double {
    phaseErrorMs(visual: f.state.beat, reference: music.beat(at: f.t), modulo: 1, bpm: music.bpm(at: f.t))
}

/// First time after `t0` from which the error stays below `tol` ms to the end of the log.
func settledAt(_ log: [FrameLog], _ music: SimTimeline, after t0: Double, tol: Double = 5) -> Double? {
    var at: Double? = nil
    for f in log where f.t >= t0 {
        if abs(errMs(f, music)) < tol { if at == nil { at = f.t } } else { at = nil }
    }
    return at
}

func maxErrMs(_ log: [FrameLog], _ music: SimTimeline, from a: Double, to b: Double) -> Double {
    log.filter { $0.t >= a && $0.t <= b }.map { abs(errMs($0, music)) }.max() ?? 0
}

/// Audio-chain continuity: monotonic, no bar skips, every frame within the ±8 % slew cap.
func expectAudioContinuity(_ log: [FrameLog], sourceLocation: SourceLocation = #_sourceLocation) {
    let c = continuity(log)
    #expect(c.backwards == 0, sourceLocation: sourceLocation)
    #expect(c.skips == 0, sourceLocation: sourceLocation)
    #expect(c.minRatio >= 0.919 && c.maxRatio <= 1.081, "rate ratio \(c.minRatio)…\(c.maxRatio)", sourceLocation: sourceLocation)
}

@Suite struct RekordboxClockTests {

    // MARK: Tempo fader

    /// A real tempo-fader move (±8 % over 2–4 s), tracker lagging 1 s: followed without coasting, phase lag far
    /// below 1 beat during the ramp, < 5 ms soon after.
    @Test(arguments: [(175.0, 189.0, 2.0), (175.0, 161.0, 2.0), (175.0, 189.0, 4.0), (240.0, 259.2, 3.0), (150.0, 138.0, 3.0)])
    func tempoFaderRamp(from: Double, to: Double, over: Double) {
        let music = SimTimeline(bpm: from)
        let t0 = 10.0
        music.ramp(to: to, from: t0, over: over)
        let audio = rbAudio(music, lag: 1.0)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: from))
        let log = runFrames(arb, audio: audio, from: 2, to: 30)

        expectAudioContinuity(log)
        #expect(log.filter { $0.t > 4 }.allSatisfy { $0.state.source == .audio && !$0.state.coasting })
        let during = maxErrMs(log, music, from: t0, to: t0 + over + 3)
        let beatMs = 60_000 / min(from, to)
        #expect(during < beatMs)              // requirement: ≤ ~1 beat
        #expect(during < 0.25 * beatMs)       // what we actually get
        let settled = settledAt(log, music, after: t0)
        #expect(settled != nil)
        if let s = settled { #expect(s <= t0 + over + 4) }
        #expect(abs(log.last!.state.bpm - to) < 0.5)
        #expect(log.last!.state.locked)
        print(String(format: "ramp %.0f→%.1f over %.0f s: max phase error during ramp %.1f ms (%.3f beat), settled %.2f s after ramp end",
                     from, to, over, during, during / beatMs, (settled ?? .nan) - (t0 + over)))
    }

    // MARK: Pitch bend / jog nudge

    /// Jog-wheel nudge: the deck runs ±3–6 % fast/slow for 0.4 s then returns (phase moved by up to ~24 ms).
    /// The visual tempo must not lurch (±2.5 %), the source must not change and the new phase is taken smoothly.
    @Test(arguments: [0.06, 0.03, -0.06])
    func pitchBendNudgeIsRiddenOut(amount: Double) {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        music.setTempo(bpm * (1 + amount), at: 10)
        music.setTempo(bpm, at: 10.4)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let log = runFrames(arb, audio: audio, from: 2, to: 20)

        expectAudioContinuity(log)
        let after = log.filter { $0.t > 4 }
        #expect(after.allSatisfy { $0.state.source == .audio })
        let maxDev = after.map { abs($0.state.bpm / bpm - 1) }.max() ?? 0
        #expect(maxDev < 0.025)
        let during = maxErrMs(log, music, from: 10, to: 14)
        let settled = settledAt(log, music, after: 10)
        #expect(settled != nil)
        if let s = settled { #expect(s <= 13) }
        print(String(format: "nudge %+.0f %%: max tempo deviation %.2f %%, max phase error %.1f ms, settled %.2f s after the nudge",
                     amount * 100, maxDev * 100, during, (settled ?? .nan) - 10))
    }

    // MARK: Breakdown

    /// 16-bar beatless breakdown (no kicks, tracker coasting with falling presence and advancing anchors), the
    /// beat returns on the same grid: coast from the tracker's own coasting onset, no phase jump, then re-lock.
    @Test func breakdown16BarsCoastsAndRelocks() {
        let bpm = 175.0, beatSec = 60 / bpm
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 1.0)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let tb = 10.0, tr = tb + 64 * beatSec
        let log = runFrames(arb, audio: audio, from: 2, to: tr + 12) { t in audio.beatless = t >= tb && t < tr }

        expectAudioContinuity(log)
        let entry = log.first { $0.t >= tb && $0.state.coasting }
        #expect(entry != nil)
        guard let e = entry else { return }
        // The tracker declares coasting at the 2nd missed beat; we follow within a frame or two (+ feature lead).
        #expect(e.t - tb <= 2 * beatSec + 0.1)
        #expect(!log.contains { $0.t >= tb && $0.t < e.t && $0.state.locked && $0.t > tb + 2 * beatSec + 0.05 })
        let coast = log.filter { $0.t >= e.t && $0.t < tr }
        #expect(coast.allSatisfy { $0.state.source == .freeRun && $0.state.coasting && !$0.state.locked })
        #expect(coast.allSatisfy { abs($0.state.bpm - bpm) < 0.3 })
        #expect(zip(coast, coast.dropFirst()).allSatisfy { $1.state.coastingSeconds > $0.state.coastingSeconds })
        let coastErr = maxErrMs(log, music, from: tb, to: tr)
        #expect(coastErr < 15)
        let settled = settledAt(log, music, after: tr)
        #expect(settled != nil)
        if let s = settled { #expect(s - tr <= 3 + 7 * beatSec) }
        // Re-acquired (not just still on the coasted grid): back on audio and locked within 2 s of the beat.
        let back = log.first { $0.t >= tr && $0.state.source == .audio && $0.state.locked }
        #expect(back != nil)
        if let b = back { #expect(b.t - tr <= 2) }
        #expect(log.filter { $0.t > tr + 2 }.allSatisfy { $0.state.source == .audio })
        #expect(log.last!.state.source == .audio && log.last!.state.locked && !log.last!.state.coasting)
        #expect(log.last!.state.coastingSeconds == 0)
        print(String(format: "breakdown 16 bars: coasting %.2f s after the last kick, max drift while coasting %.1f ms over %.1f s, " +
                     "back on audio + locked %.2f s after the beat returned",
                     e.t - tb, coastErr, tr - tb, (back?.t ?? .nan) - tr))
    }

    /// The DJ mixes into the next track under the breakdown: the beat returns at 185 BPM, 0.37 beat off the old
    /// grid. Coast, then lock onto the new tempo and phase without a jump.
    @Test func breakdownIntoNewTrackRelocks() {
        let bpm = 175.0, newBPM = 185.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 1.0)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let tb = 10.0, tm = 20.0, tr = tb + 64 * 60 / bpm
        var mixed = false
        let log = runFrames(arb, audio: audio, from: 2, to: tr + 12) { t in
            audio.beatless = t >= tb && t < tr
            if t >= tm && !mixed { music.setTempo(newBPM, at: t); music.jump(by: 0.37, at: t); mixed = true }
        }
        expectAudioContinuity(log)
        #expect(log.filter { $0.t > tb + 2 && $0.t < tr }.allSatisfy { $0.state.coasting && abs($0.state.bpm - bpm) < 0.3 })
        let back = log.first { $0.t >= tr && $0.state.source == .audio }
        #expect(back != nil)
        if let b = back { #expect(b.t - tr <= 3) }
        let settled = settledAt(log, music, after: tr)
        #expect(settled != nil)
        if let s = settled { #expect(s - tr <= 3 + 7 * 60 / newBPM) }
        #expect(abs(log.last!.state.bpm - newBPM) < 0.5 && log.last!.state.locked)
        print(String(format: "breakdown into a new track (175 → 185, +0.37 beat): re-locked %.2f s (%.1f beats) after the beat returned",
                     (settled ?? .nan) - tr, ((settled ?? .nan) - tr) * newBPM / 60))
    }

    // MARK: Half-time sections (rt-review pass 8, MAJOR 1)

    /// After a breakdown the next track comes in half-time only (kick every other beat, presence alternating
    /// ≈ 0.39 / 0.61, ≥ 0.5 for one beat in two). The clock must re-enter audio and lock, not coast for the section.
    @Test(arguments: [(175.0, 180.0), (240.0, 240.0), (150.0, 160.0)])
    func halfTimeSectionAfterCoastIsEntered(bpm: Double, newBPM: Double) {
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 1.0)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let tb = 10.0, tr = tb + 32 * 60 / bpm
        var mixed = false
        let log = runFrames(arb, audio: audio, from: 2, to: tr + 14) { t in
            audio.beatless = t >= tb && t < tr
            if t >= tb + 3 && !mixed { music.setTempo(newBPM, at: t); music.jump(by: 0.3, at: t); mixed = true }
            audio.halfTime = t >= tr
        }
        expectAudioContinuity(log)
        let presences = log.filter { $0.t > tr + 4 }.map { Double($0.state.confidence) }
        #expect((presences.min() ?? 1) < 0.45 && (presences.max() ?? 0) > 0.55)  // the fake really alternates
        let back = log.first { $0.t >= tr && $0.state.source == .audio }
        #expect(back != nil)
        if let b = back { #expect(b.t - tr <= 3) }
        #expect(log.filter { $0.t > tr + 4 }.allSatisfy { $0.state.source == .audio && !$0.state.coasting })
        let settled = settledAt(log, music, after: tr)
        #expect(settled != nil)
        if let s = settled { #expect(s - tr <= 3 + 7 * 60 / newBPM) }
        #expect(abs(log.last!.state.bpm - newBPM) < 0.5 && log.last!.state.locked)
        print(String(format: "half-time after coast %.0f → %.0f: audio after %.2f s, settled < 5 ms %.2f s after the beat returned",
                     bpm, newBPM, (back?.t ?? .nan) - tr, (settled ?? .nan) - tr))
    }

    /// Breakdown with a loud 303: the tracker's `audioBeatLocked` flickers true (confidence 0.35, coasting off) on
    /// about a third of the hops. The clock must keep coasting, not flap between AUDIO and COAST.
    @Test func lockFlickerInBreakdownDoesNotFlap() {
        let bpm = 190.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let tb = 10.0, tr = tb + 64 * 60 / bpm
        var rng = LCG(s: 7)
        let log = runFrames(arb, audio: audio, from: 2, to: tr + 6, before: { t in
            audio.beatless = t >= tb && t < tr
        }, mutate: { t, f in
            guard t > tb + 1.5 && t < tr, rng.next() < -0.33 else { return }  // ≈ 1/3 of frames
            f.audioBeatLocked = true; f.audioCoasting = false; f.audioTempoConfidence = 0.35
        })
        expectAudioContinuity(log)
        let coast = log.filter { $0.t > tb + 1.5 && $0.t < tr }
        #expect(coast.allSatisfy { $0.state.coasting && $0.state.source == .freeRun })
        #expect(maxErrMs(log, music, from: tb, to: tr) < 10)
        #expect(log.last!.state.source == .audio)
    }

    /// A wrong seed during the breakdown (tracker re-seeds at 230, locked, confidence 0.55, for 3 beats, then falls
    /// back to coasting): the 2-beat grid hold + 0.5 s health hold keep it out; tempo and phase untouched.
    @Test func shortWrongSeedIsNotEntered() {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let tb = 10.0, tr = tb + 64 * 60 / bpm
        let seedT = 16.0, seedEnd = seedT + 3 * 60 / 230
        let log = runFrames(arb, audio: audio, from: 2, to: tr + 6, before: { t in
            audio.beatless = t >= tb && t < tr
        }, mutate: { t, f in
            guard t >= seedT && t < seedEnd else { return }
            f.audioBPM = 230; f.audioBeatLocked = true; f.audioCoasting = false; f.audioTempoConfidence = 0.55
            f.audioBeatHostTime = host(t - 0.05)
        })
        expectAudioContinuity(log)
        #expect(log.filter { $0.t > tb + 1.5 && $0.t < tr }.allSatisfy { ($0.state.coasting || $0.diag.audioTempoOnly) && $0.state.source == .freeRun && abs($0.state.bpm - bpm) < 0.3 })
        #expect(maxErrMs(log, music, from: tb, to: tr) < 10)
    }

    // MARK: Grid epoch / kick confirmation (2026-11-17 tracker fields)

    /// Beatless intro with a loud 303 on every beat: the tracker seeds and locks a grid from it, but it is never
    /// kick-confirmed. The clock must not enter audio on it; it enters only once real kicks land on the grid.
    @Test func acidSeededGridIsNeverEntered() {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        audio.onsetsAreNotKicks = true
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: 160))
        let tKicks = 20.0
        let log = runFrames(arb, audio: audio, from: 2, to: 30) { t in audio.onsetsAreNotKicks = t < tKicks }
        expectAudioContinuity(log)
        let intro = log.filter { $0.t < tKicks }
        #expect(intro.contains { $0.diag.audioGridEpoch > 0 })                  // the 303 did seed a grid
        // Never on the 303 grid's phase. Follow-tempo-only (2026-11-20) may take its tempo while it holds a lock:
        // the visual tempo moves from 160 towards the 303's 175, never beyond, the phase stays free-running.
        // (Coasting may follow a tempo-only stretch: the 303 grid drops into coasting every 8 beats.)
        #expect(intro.allSatisfy { $0.state.source == .freeRun && $0.state.bpm >= 160 - 1e-9 && $0.state.bpm <= 175.5 })
        #expect(intro.filter { $0.state.coasting }.allSatisfy { f in intro.contains { $0.t < f.t && $0.diag.audioTempoOnly } })
        let tempoOnlyShare = Double(intro.filter { $0.diag.audioTempoOnly }.count) / Double(intro.count)
        print(String(format: "303-seeded intro: tempo-only on %.1f %% of intro frames, intro tempo at the end %.2f BPM",
                     tempoOnlyShare * 100, intro.last?.state.bpm ?? 0))
        let enter = log.first { $0.state.source == .audio }
        #expect(enter != nil)
        if let e = enter { #expect(e.t >= tKicks && e.t - tKicks <= 3) }
        #expect(maxErrMs(log, music, from: tKicks + 6, to: 30) < 5)
        print(String(format: "303-seeded intro: audio entered %.2f s after the first kick", (enter?.t ?? .nan) - tKicks))
    }

    /// pass 9 MAJOR 1: kicks the tracker can't confirm (tight clean kicks, rolling bass). The grid locks normally
    /// but is never kick-confirmed; the safety valve enters after 8 continuously locked, stable beats. Before that
    /// the UI sees `.kick` with a growing blocked time.
    @Test(arguments: [150.0, 175.0, 230.0])
    func unconfirmedKicksEnterViaSafetyValve(bpm: Double) {
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        audio.kicksUnconfirmed = true
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: 160))
        let log = runFrames(arb, audio: audio, from: 2, to: 20)
        expectAudioContinuity(log)
        #expect(log.allSatisfy { !$0.diag.audioKickConfirmed })
        let seededAt = log.first { $0.diag.audioGridEpoch > 0 }?.t ?? .infinity
        let enter = log.first { $0.state.source == .audio }
        #expect(enter != nil)
        let beatSec = 60 / bpm
        if let e = enter {
            #expect(e.t - seededAt >= 8 * beatSec && e.t - seededAt <= 8 * beatSec + 1.0)
            let before = log.filter { $0.t > seededAt + 2.5 * beatSec + 0.6 && $0.t < e.t - 0.6 }
            #expect(!before.isEmpty && before.allSatisfy { $0.diag.audioEntryBlocked == .kick })
            #expect((before.last?.diag.audioEntryBlockedSeconds ?? 0) > 1)
        }
        #expect(log.filter { $0.t > (enter?.t ?? 99) }.allSatisfy { $0.diag.audioEntryBlocked == .none && $0.diag.audioEntryBlockedSeconds == 0 })
        #expect(maxErrMs(log, music, from: (enter?.t ?? 0) + 3, to: 20) < 5)
        print(String(format: "unconfirmed kicks @ %.0f: entered via the valve %.2f s (%.1f beats) after the seed",
                     bpm, (enter?.t ?? .nan) - seededAt, ((enter?.t ?? .nan) - seededAt) / beatSec))
    }

    /// Entry-block reasons reported to the UI: coasting in a breakdown, stale on silence.
    @Test func entryBlockReasons() {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let log = runFrames(arb, audio: audio, from: 2, to: 30) { t in
            audio.beatless = t >= 10 && t < 16
            audio.silent = t >= 20 && t < 24
        }
        #expect(log.filter { $0.t > 6 && $0.t < 10 }.allSatisfy { $0.diag.audioEntryBlocked == .none })
        #expect(log.filter { $0.t > 11.5 && $0.t < 16 }.allSatisfy { $0.diag.audioEntryBlocked == .coasting })
        #expect(log.filter { $0.t > 20.6 && $0.t < 24 }.allSatisfy { $0.diag.audioEntryBlocked == .stale })  // after the 0.5 s health hold

        #expect(log.allSatisfy { $0.diag.audioEntryBlockedSeconds < 1.5 })  // tracker never locked while blocked long
    }

    /// Same-tempo phase-jump re-seed (DJ jumps the deck 0.4 beat; the tracker re-seeds after 3 off-grid kicks,
    /// epoch++). While on audio: the gate timer restarts, the source stays audio and the new phase is slewed in
    /// (no jump). While coasting: entry waits ≥ 2 beats after the epoch change.
    @Test func phaseJumpReseedRestartsGateWithoutJump() {
        let bpm = 175.0, beatSec = 60 / bpm
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let tj = 10.0
        var jumped = false
        let log = runFrames(arb, audio: audio, from: 2, to: 22) { t in
            if t >= tj && !jumped { music.jump(by: 0.4, at: t); jumped = true }
        }
        expectAudioContinuity(log)
        let before = log.last { $0.t < tj }!.diag.audioGridEpoch
        let change = log.first { $0.t >= tj && $0.diag.audioGridEpoch != before }
        #expect(change != nil)
        if let c = change {
            #expect(c.t - tj <= 4 * beatSec)
            #expect(c.diag.audioGridStableSeconds < 0.02)                       // gate restarted
        }
        #expect(log.filter { $0.t > 4 }.allSatisfy { $0.state.source == .audio })
        let settled = settledAt(log, music, after: tj)
        #expect(settled != nil)
        if let st = settled { #expect(st - tj <= 4 * beatSec + 0.4 / 0.08 * beatSec + 1) }
        print(String(format: "phase-jump re-seed on audio: epoch change %.2f s after the jump, settled %.2f s after",
                     (change?.t ?? .nan) - tj, (settled ?? .nan) - tj))

        // Coasting case: breakdown, the beat returns 0.4 beat off → phase-jump re-seed → gate → entry.
        let music2 = SimTimeline(bpm: bpm)
        let audio2 = rbAudio(music2, lag: 0.5)
        let arb2 = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let tb = 10.0, tr = tb + 16 * beatSec
        var j2 = false
        let log2 = runFrames(arb2, audio: audio2, from: 2, to: tr + 10) { t in
            audio2.beatless = t >= tb && t < tr
            if t >= tr && !j2 { music2.jump(by: 0.4, at: t); j2 = true }
        }
        expectAudioContinuity(log2)
        let e0 = log2.last { $0.t < tr }!.diag.audioGridEpoch
        let c2 = log2.first { $0.t >= tr && $0.diag.audioGridEpoch != e0 }
        let enter2 = log2.first { $0.t >= tr && $0.state.source == .audio }
        #expect(c2 != nil && enter2 != nil)
        if let c = c2, let e = enter2 { #expect(e.t - c.t >= 2 * beatSec) }
        #expect(settledAt(log2, music2, after: tr) != nil)
        print(String(format: "phase-jump re-seed while coasting: entry %.2f s after the epoch change",
                     (enter2?.t ?? .nan) - (c2?.t ?? .nan)))
    }

    /// Whole set in half-time from the start: enters and stays.
    @Test func halfTimeFromStart() {
        let music = SimTimeline(bpm: 200)
        let audio = rbAudio(music, lag: 0.5)
        audio.halfTime = true
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: 175))
        let log = runFrames(arb, audio: audio, from: 2, to: 20)
        expectAudioContinuity(log)
        let first = log.first { $0.state.source == .audio }
        #expect(first != nil && first!.t < 5)
        #expect(log.filter { $0.t > 6 }.allSatisfy { $0.state.source == .audio })
        #expect(maxErrMs(log, music, from: 10, to: 20) < 5)
    }

    // MARK: Octave re-seed after a lost lock (rt-review pass 8, MAJOR 2)

    /// After a breakdown the tracker re-seeds at ×½ of the new track (180 → reports 90, confidence 0.55, anchors on
    /// every other beat = true beats). The clock reads it as half-time of 180 (genre range 150–260): locks on the
    /// true beats at 180 and never shows 75–130 BPM.
    @Test func halfTempoReseedLocksAtFoldedTempo() {
        let bpm = 175.0, newBPM = 180.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let tb = 10.0, tr = tb + 32 * 60 / bpm
        var mixed = false
        let log = runFrames(arb, audio: audio, from: 2, to: tr + 14, before: { t in
            audio.beatless = t >= tb && t < tr
            if t >= tb + 3 && !mixed { music.setTempo(newBPM, at: t); music.jump(by: 0.3, at: t); mixed = true }
        }, mutate: { t, f in
            guard t >= tr, f.audioBPM > 0 else { return }
            f.audioBPM = newBPM / 2
            let b = floor(music.beat(at: t - 0.03))
            let even = b - b.truncatingRemainder(dividingBy: 2)
            f.audioBeatHostTime = host(music.time(ofBeat: even, lo: tr - 2, hi: t))
        })
        expectAudioContinuity(log)
        #expect(log.allSatisfy { $0.state.bpm >= 150 })
        let back = log.first { $0.t >= tr && $0.state.source == .audio }
        #expect(back != nil)
        let settled = settledAt(log, music, after: tr)
        #expect(settled != nil)
        // Folded (doubled below-range) tempo: the entry gate is 8 beats instead of 2.
        if let s = settled { #expect(s - tr <= 3 + 8 * 60 / newBPM + 7 * 60 / newBPM) }
        #expect(abs(log.last!.state.bpm - newBPM) < 0.5 && log.last!.state.locked)
        print(String(format: "×½ re-seed (180 reported as 90): audio after %.2f s, settled %.2f s after the beat returned; bpm never below %.1f",
                     (back?.t ?? .nan) - tr, (settled ?? .nan) - tr, log.map(\.state.bpm).min() ?? 0))
    }

    /// After a breakdown the tracker re-seeds at ×2 (150 → reports 300) with anchors on the off-beats half the time.
    /// Entry is blocked while the ×2 flip is pending (300 is outside 150–260, never accepted). After the 8 s octave
    /// give-up the tracker is taken as running at ×2: the clock enters at the folded 150 and follows its anchors
    /// modulo ½ beat (keeping the coasted beat, never jumping to the off-beat), and never doubles.
    @Test func doubleTempoReseedBlocksThenGivesUpFolded() {
        let bpm = 150.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let tb = 10.0, tr = tb + 16 * 60 / bpm
        let halfBeat = HostTime.host(seconds: 0.5 * 60 / bpm)
        var n = 0
        let log = runFrames(arb, audio: audio, from: 2, to: tr + 20, before: { t in
            audio.beatless = t >= tb && t < tr
        }, mutate: { t, f in
            guard t >= tr, f.audioBPM > 0 else { return }
            n += 1
            f.audioBPM = bpm * 2
            if (n / 20) % 2 == 1 { f.audioBeatHostTime &+= halfBeat }
        })
        expectAudioContinuity(log)
        #expect(log.allSatisfy { $0.state.bpm < 160 })
        let pendingAt = log.first { $0.t >= tr && $0.diag.audioTempoPending == .octave }?.t ?? .infinity
        // Off audio while blocked: coasting, or following the (folded, 150) tempo only — never doubled.
        #expect(log.filter { $0.t > tr && $0.t < pendingAt + 7.9 }.allSatisfy { $0.state.source == .freeRun && ($0.state.coasting || $0.diag.audioTempoOnly) })
        #expect(log.contains { $0.diag.audioEntryBlocked == .octave })
        let enter = log.first { $0.t > tr && $0.state.source == .audio }
        #expect(enter != nil)
        if let e = enter { #expect(e.t - pendingAt >= 8 && e.t - pendingAt <= 8 + 2) }
        #expect(log.last!.diag.audioTrackerDouble && log.last!.state.source == .audio)
        #expect(maxErrMs(log, music, from: 4, to: tr + 20) < 10)
        print(String(format: "×2 re-seed: blocked, entered folded %.2f s after the flip started pending", (enter?.t ?? .nan) - pendingAt))
    }

    /// rekordbox: a tracker that reports half of the accepted in-range tempo for good (half-time section) is
    /// the same music: never adopted, however long, and the visuals stay on the kicks at full tempo.
    @Test func persistentHalfTimeReportNeverHalves() {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let log = runFrames(arb, audio: audio, from: 2, to: 60, mutate: { t, f in
            guard t >= 10, f.audioBPM > 0 else { return }
            f.audioBPM = bpm / 2 + (f.audioBPM - bpm) * 0.5  // keep the per-kick jitter (distinct updates)
            let b = floor(music.beat(at: t - 0.03))
            let even = b - b.truncatingRemainder(dividingBy: 2)
            f.audioBeatHostTime = host(music.time(ofBeat: even, lo: 0, hi: t))
        })
        expectAudioContinuity(log)
        #expect(log.filter { $0.t > 4 }.allSatisfy { abs($0.state.bpm / bpm - 1) < 0.01 && $0.state.source == .audio })
        #expect(maxErrMs(log, music, from: 5, to: 60) < 5)
    }

    /// rt-review pass 9 MAJOR 2: half-time reported at ×½, a 30 s breakdown, then half-time at ×½ again. The
    /// below-range timer must not survive the gap: full tempo throughout.
    @Test func halfTimeReportAcrossLongBreakdownStaysFullTempo() {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        audio.halfTime = true
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let tb = 20.0, tr = tb + 30
        let log = runFrames(arb, audio: audio, from: 2, to: tr + 25, before: { t in
            audio.beatless = t >= tb && t < tr
        }, mutate: { t, f in
            guard f.audioBPM > 0 else { return }
            f.audioBPM = bpm / 2 + (f.audioBPM - bpm) * 0.5
            let b = floor(music.beat(at: t - 0.03))
            let even = b - b.truncatingRemainder(dividingBy: 2)
            f.audioBeatHostTime = host(music.time(ofBeat: even, lo: 0, hi: t))
        })
        expectAudioContinuity(log)
        #expect(log.allSatisfy { $0.state.bpm > 170 })
        #expect(log.filter { $0.t > tr + 6 }.allSatisfy { $0.state.source == .audio })
        #expect(maxErrMs(log, music, from: tr + 8, to: tr + 25) < 5)
    }

    /// pass 9 minor 7: a wrong 2/3-tempo seed (116.7 for 175) is below range and gets doubled to 233. Whether it
    /// appears after a breakdown (coasting) or while on audio, for ~1 s until the tracker's monitor re-seeds, the
    /// clock must neither enter on it nor take 233.
    @Test(arguments: [true, false])
    func twoThirdsSeedIsNotTaken(afterBreakdown: Bool) {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let tb = 10.0, tr = afterBreakdown ? tb + 16 * 60 / bpm : tb
        let wrongEnd = tr + 1.2
        var epochBumped = false, epochRestored = false
        let log = runFrames(arb, audio: audio, from: 2, to: tr + 10, before: { t in
            audio.beatless = afterBreakdown && t >= tb && t < tr
        }, mutate: { t, f in
            guard t >= tr, t < tr + 3 else { return }
            if t < wrongEnd {
                f.audioBPM = bpm * 2 / 3
                f.audioBeatLocked = true; f.audioCoasting = false; f.audioTempoConfidence = 0.55
                f.audioGridKickConfirmed = true
                f.audioBeatHostTime = host(tr + floor((t - 0.03 - tr) / (60 / f.audioBPM)) * 60 / f.audioBPM)
                f.audioGridEpoch &+= 50  // seed
                epochBumped = true
            } else {
                f.audioGridEpoch &+= 51  // monitor re-seed back to the real tempo
                epochRestored = true
            }
        })
        #expect(epochBumped && epochRestored)
        expectAudioContinuity(log)
        #expect(log.allSatisfy { $0.state.bpm < 180 })
        #expect(!log.contains { $0.t >= tr && $0.t < wrongEnd + 0.1 && $0.state.source == .audio && afterBreakdown })
        #expect(log.last!.state.source == .audio && abs(log.last!.state.bpm - bpm) < 0.5)
        #expect(maxErrMs(log, music, from: tr + 7, to: tr + 10) < 5)
    }

    // MARK: Hard cut

    /// Hard cut between tracks at different tempi, landing mid-beat. The tracker needs 1.5 s to report the new
    /// tempo; the clock takes it after the step hold and slews the phase in (≤ 6.25 beats at the ±8 % cap).
    /// 150 → 190 is inside the old 0.75–1.33 EMA band (would have lagged); it must take the step path too.
    @Test(arguments: [(150.0, 200.0), (150.0, 190.0), (200.0, 150.0), (175.0, 260.0)])
    func hardCutRelocks(from: Double, to: Double) {
        let music = SimTimeline(bpm: from)
        let lag = 1.5, tc = 12.0
        let audio = rbAudio(music, lag: lag)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: from))
        var cut = false
        let log = runFrames(arb, audio: audio, from: 2, to: 30) { t in
            if t >= tc && !cut { music.setTempo(to, at: t); music.jump(by: 0.37, at: t); cut = true }
        }
        expectAudioContinuity(log)
        let reported = tc + lag
        let settled = settledAt(log, music, after: tc)
        let beatSec = 60 / to
        #expect(settled != nil)
        if let s = settled { #expect(s - reported <= 0.6 + 2 * beatSec + 7 * beatSec) }
        #expect(abs(log.last!.state.bpm - to) < 0.5 && log.last!.state.locked)
        // The tempo is taken in one step (no EMA crawl through the in-between tempi).
        let mids = log.filter { $0.t > tc && abs($0.state.bpm - from) > 3 && abs($0.state.bpm - to) > 3 }
        #expect(mids.isEmpty)
        print(String(format: "hard cut %.0f → %.0f: re-locked < 5 ms %.2f s (%.1f beats) after the tracker reported the new tempo",
                     from, to, (settled ?? .nan) - reported, ((settled ?? .nan) - reported) / beatSec))
    }

    /// A step that never confirms (tracker alternating 200 / 220 against 175) is taken at its newest value after
    /// `audioStepGiveUpSeconds`, so the clock never sits on frozen anchors indefinitely (pass 8, minor 5).
    @Test func unresolvedStepGivesUp() {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let log = runFrames(arb, audio: audio, from: 2, to: 20, mutate: { t, f in
            guard t >= 10 else { return }
            f.audioBPM = Int(music.beat(at: t - 0.03)) % 2 == 0 ? 200 : 220
        })
        expectAudioContinuity(log)
        let firstPending = log.first { $0.diag.audioTempoPending == .step }
        #expect(firstPending != nil)
        let resolved = log.first { $0.t > (firstPending?.t ?? 0) && $0.diag.audioTempoPending == .none }
        #expect(resolved != nil)
        if let r = resolved, let p = firstPending { #expect(r.t - p.t <= 3.1) }
        #expect(log.last!.state.bpm >= 199)
    }

    // MARK: Silence

    /// Deck stopped for 4 s (silence on the master), then restarted 0.4 beat off: warning, coast, re-lock.
    @Test func silentGapCoastsAndRelocks() {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 1.0)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let ts = 10.0, te = 14.0
        var jumped = false
        let log = runFrames(arb, audio: audio, from: 2, to: 25) { t in
            audio.silent = t >= ts && t < te
            if t >= te && !jumped { music.jump(by: 0.4, at: t); jumped = true }
        }
        expectAudioContinuity(log)
        let gap = log.filter { $0.t >= ts + 0.1 && $0.t < te }
        #expect(gap.allSatisfy { $0.state.warning == .audioSilent })
        #expect(gap.filter { $0.t > ts + 0.7 }.allSatisfy { $0.state.coasting && $0.state.source == .freeRun })
        #expect(maxErrMs(log, music, from: ts, to: te - 0.05) < 5)  // coasting keeps the old grid exactly
        let settled = settledAt(log, music, after: te)
        #expect(settled != nil)
        if let s = settled { #expect(s - te <= 2 + 7 * 60 / bpm) }
        #expect(log.last!.state.warning == .none && log.last!.state.locked)
        print(String(format: "silent gap 4 s, restart +0.4 beat: re-locked %.2f s after the audio returned", (settled ?? .nan) - te))
    }

    // MARK: Octave flips

    /// One bad tracker update (one kick interval) at ×½ or ×2 — the ×2 one with its beat anchor on the off-beat —
    /// must not halve or double the visual tempo, nor move the phase.
    @Test(arguments: [(175.0, 0.5), (150.0, 2.0), (240.0, 0.5)])
    func singleOctaveFlipIsIgnored(bpm: Double, multiple: Double) {
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let half = HostTime.host(seconds: 0.5 * 60 / bpm)
        let badStart = music.time(ofBeat: floor(music.beat(at: 10)) + 1, lo: 9, hi: 11) + 0.035
        let log = runFrames(arb, audio: audio, from: 2, to: 20, mutate: { t, f in
            if t >= badStart && t < badStart + 60 / bpm - 0.01 {
                f.audioBPM = bpm * multiple
                if multiple > 1 { f.audioBeatHostTime &+= half }
            }
        })
        expectAudioContinuity(log)
        let after = log.filter { $0.t > 4 }
        #expect(after.allSatisfy { $0.state.source == .audio && abs($0.state.bpm / bpm - 1) < 0.01 })
        #expect(maxErrMs(log, music, from: 5, to: 20) < 5)
        // ×2: held as an octave flip. ×½ is below the genre range: read as half-time of the same tempo (no flip).
        #expect(log.contains { $0.diag.audioTempoPending == .octave } == (multiple > 1))
    }

    /// A flickering tracker (alternating 175 / 87.5 / 350-ish every update for 10 s) never wins.
    @Test(arguments: [0.5, 2.0])
    func flickeringOctaveNeverWins(multiple: Double) {
        let bpm = 150.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        let log = runFrames(arb, audio: audio, from: 2, to: 25, mutate: { t, f in
            if t >= 10 && t < 20, Int(music.beat(at: t - 0.03)) % 2 == 0 { f.audioBPM = bpm * multiple }
        })
        expectAudioContinuity(log)
        #expect(log.filter { $0.t > 4 }.allSatisfy { $0.state.source == .audio && abs($0.state.bpm / bpm - 1) < 0.01 })
        #expect(maxErrMs(log, music, from: 5, to: 25) < 5)
    }

    // MARK: Link is not the clock

    /// Link peers at a different tempo (rekordbox's Link sub-screen at 140) are ignored: Link is never even captured.
    @Test func linkPeersAreIgnored() {
        let link = CountingLink(FakeLink(SimTimeline(bpm: 140)))
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: link, settings: rbSettings(bpm: 175))
        let log = runFrames(arb, audio: audio, from: 2, to: 15)
        #expect(link.captures == 0)
        #expect(log.allSatisfy { $0.state.source != .link && $0.state.warning != .noLinkPeers && $0.state.linkPeers == 0 })
        #expect(log.allSatisfy { !$0.diag.linkUsable })
        #expect(abs(log.last!.state.bpm - 175) < 0.5)
        #expect(maxErrMs(log, music, from: 4, to: 15) < 5)
        // Also through the replay path (step with a Link snapshot handed in directly).
        let s = arb.step(at: host(15.5), link: LinkSnapshot(hostTime: host(15.5), bpm: 140, beat: 3, peers: 2, enabled: true),
                         audio: audio.features(forFrameAt: 15.5))
        #expect(s.source == .audio && s.linkPeers == 0)
    }

    // MARK: Profile switch

    /// Ableton → rekordbox at soundcheck: Link at 175 on one grid, the music at 175 but 0.3 beat later (deck not on
    /// Link). One `setSettings` and the clock slews from Link onto the music, no bar skip, no jump.
    @Test @MainActor func profileSwitchHandsOverPhaseContinuously() {
        let link = CountingLink(FakeLink(SimTimeline(bpm: 175)))
        let music = SimTimeline(bpm: 175, t0: 0.3 * 60 / 175, beat0: 0)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: link, settings: settings(bpm: 175))  // Ableton
        var switched = false
        var capturesAtSwitch = 0
        let log = runFrames(arb, audio: audio, from: 2, to: 20) { t in
            if t >= 8 && !switched { capturesAtSwitch = link.captures; arb.post(.setSettings(RigProfile.rekordbox.clockSettings)); switched = true }
        }
        expectAudioContinuity(Array(log.filter { $0.t >= 8 - 1.0 / 60 }))
        #expect(log.filter { $0.t > 3 && $0.t < 8 }.allSatisfy { $0.state.source == .link })
        #expect(log.filter { $0.t >= 8 }.allSatisfy { $0.state.source == .audio })
        #expect(link.captures == capturesAtSwitch)
        let settled = settledAt(log, music, after: 8)
        #expect(settled != nil)
        if let s = settled { #expect(s - 8 <= 7 * 60 / 175) }
        #expect(RigProfile.rekordbox.usesLink == false && RigProfile.ableton.usesLink == true)
    }

    // MARK: Tap

    /// A tap from long ago (while audio was driving) must not replace coasting at a breakdown.
    @Test @MainActor func staleTapDoesNotReplaceCoasting() {
        let bpm = 175.0
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: bpm))
        var taps = (0..<4).map { 5.05 + Double($0) * 0.4 }  // 150 BPM, off-grid
        let log = runFrames(arb, audio: audio, from: 2, to: 20) { t in
            while let first = taps.first, first <= t { arb.postTap(at: host(first)); taps.removeFirst() }
            audio.beatless = t >= 10
        }
        expectAudioContinuity(log)
        #expect(log.allSatisfy { $0.state.source != .tap })
        #expect(log.last!.state.coasting && abs(log.last!.state.bpm - bpm) < 0.3)
        #expect(maxErrMs(log, music, from: 4, to: 20) < 15)
    }
}
