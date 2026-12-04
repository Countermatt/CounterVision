import Foundation
import Testing
import VisCore
@testable import VisSync

// rkbx_link as an optional clock source (rekordbox profile, user decision 2026-11-26).
// Arbiter tests inject a fake `RkbxSource` whose snapshot follows a simulated deck timeline (packets at 60 Hz,
// optional lead / jitter); the audio side is the usual `FakeAudio` per-beat tracker model.

/// Fake rkbx_link receiver. `update(t)` emulates the receiver's view at presentation time `t`.
final class FakeRkbx: RkbxSource {
    var snap = RkbxSnapshot()
    var deck: SimTimeline
    var running = true
    /// rkbx timeline ahead of the heard audio by this many seconds (rekordbox playhead vs FLX4 output).
    var lead = 0.0
    var rate = 60.0
    var bpmJitter = 0.0
    var anchorJitterMs = 0.0
    var period = 4.0
    var rng = LCG(s: 7)
    private var lastPacket = -1.0

    init(_ deck: SimTimeline) {
        self.deck = deck
        snap.status = .listening
        snap.port = RkbxReceiver.defaultPort
    }

    func latestSnapshot() -> RkbxSnapshot { snap }

    func update(_ t: Double) {
        guard running else { return }
        let tp = (t * rate).rounded(.down) / rate  // latest packet at or before t
        guard tp > lastPacket else { return }
        lastPacket = tp
        let aj = anchorJitterMs == 0 ? 0 : rng.next() * anchorJitterMs / 1000
        snap.status = .receiving
        snap.anchorHostTime = host(tp)
        snap.lastPacketHostTime = host(tp)
        snap.anchorBeat = deck.beat(at: tp + lead + aj)
        snap.bpm = deck.bpm(at: tp) + (bpmJitter == 0 ? 0 : rng.next() * bpmJitter)
        snap.reportedBPM = deck.bpm(at: tp)
        snap.period = period
        snap.beatPackets &+= 1
        snap.packetRateHz = rate
    }
}

func rkbxArbiter(_ fake: FakeRkbx, bpm: Double = 175, configure: (inout ClockSettings) -> Void = { _ in }) -> ClockArbiter {
    var s = rbSettings(bpm: bpm)
    configure(&s)
    return ClockArbiter(link: nil, settings: s, rkbx: fake)
}

/// Per-frame continuity for the rkbx chain (like the E2E `continuityOK`): monotonic, every frame within the ±8 %
/// slew cap (+ float margin), skips only whole beats on beat-boundary frames (bar alignment, like Link), and
/// `ClockState.bpm` never steps on rkbx: rkbx → rkbx at most `rkbxTempoSlewPerSecond` × min(dt, 0.05) (+ε),
/// entering rkbx with no step at all.
struct RkbxContinuity {
    var c: Continuity
    var worstRkbxStep = 0.0
    var worstEntryStep = 0.0
    var ok: Bool { c.backwards == 0 && c.badSkips == 0 && c.minRatio >= 0.919 && c.maxRatio <= 1.081 && worstRkbxStep <= 1e-9 && worstEntryStep <= 1e-9 }
}

func rkbxContinuity(_ log: [FrameLog], slew: Double = 0.1) -> RkbxContinuity {
    var r = RkbxContinuity(c: continuity(log))
    for j in 1..<log.count where log[j].state.source == .rkbx {
        let step = abs(log[j].state.bpm / log[j - 1].state.bpm - 1)
        if log[j - 1].state.source == .rkbx {
            r.worstRkbxStep = max(r.worstRkbxStep, step - slew * min(log[j].t - log[j - 1].t, 0.05) * 1.000001)
        } else {
            r.worstEntryStep = max(r.worstEntryStep, step)
        }
    }
    return r
}

func expectRkbxContinuity(_ log: [FrameLog], sourceLocation: SourceLocation = #_sourceLocation) {
    let r = rkbxContinuity(log)
    #expect(r.c.backwards == 0, sourceLocation: sourceLocation)
    #expect(r.c.badSkips == 0, sourceLocation: sourceLocation)
    #expect(r.c.minRatio >= 0.919 && r.c.maxRatio <= 1.081, "rate ratio \(r.c.minRatio)…\(r.c.maxRatio)", sourceLocation: sourceLocation)
    #expect(r.worstRkbxStep <= 1e-9 && r.worstEntryStep <= 1e-9, "bpm steps rkbx \(r.worstRkbxStep) entry \(r.worstEntryStep)", sourceLocation: sourceLocation)
}

/// Bar-phase error (ms) vs the music, modulo 4 beats.
func barErrMs(_ f: FrameLog, _ music: SimTimeline) -> Double {
    phaseErrorMs(visual: f.state.beat, reference: music.beat(at: f.t), modulo: 4, bpm: music.bpm(at: f.t))
}

@Suite struct RkbxClockTests {

    // MARK: Agreement

    /// rkbx starts while audio already drives on a kick-confirmed grid: it must agree for `rkbxAgreeBeats` anchors
    /// (`.verifying`) before it takes over, then be followed, bar-aligned to rekordbox's grid. rkbx runs 15 ms ahead of
    /// the heard audio (rekordbox playhead vs FLX4 output): the learned offset compensates it (sign check).
    @Test func agreesThenFollowed() {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let fake = FakeRkbx(music)
        fake.lead = 0.015
        fake.running = false
        let arb = rkbxArbiter(fake) { $0.rkbxTrusted = false }  // verified mode (pre-2026-11-28 behaviour)
        let tStart = 8.0
        let log = runFrames(arb, audio: audio, from: 0, to: 40, before: { t in
            if t >= tStart { fake.running = true }
            fake.update(t)
        })
        let pre = log.filter { $0.t > 6 && $0.t < tStart }
        #expect(pre.allSatisfy { $0.state.source == .audio })  // precondition: audio drives, confirmed
        let verifying = log.filter { $0.t >= tStart && $0.diag.rkbxBlock == .verifying }
        #expect(!verifying.isEmpty)
        let enter = log.first { $0.state.source == .rkbx }
        #expect(enter != nil)
        if let e = enter {
            // 4 agreeing anchors at 175 (0.34 s apart; the first is the latest one before the start) ≈ 1 s
            #expect(e.t > tStart + 0.6 && e.t < tStart + 3.0, "entered at \(e.t)")
            #expect(!e.diag.rkbxUnverified)
        }
        let after = log.filter { $0.t > (enter?.t ?? 99) }
        #expect(after.allSatisfy { $0.state.source == .rkbx })
        let last = log.last!
        #expect(last.diag.rkbxAgreeing && last.diag.rkbxAudioReference && !last.diag.rkbxWarning)
        #expect(last.diag.rkbxBarAligned)
        // Learned offset: rkbx is AHEAD by 15 ms → positive, converging on 15.
        #expect(last.diag.rkbxAudioOffsetMs > 12 && last.diag.rkbxAudioOffsetMs < 16.5, "offset \(last.diag.rkbxAudioOffsetMs)")
        // Visuals on the heard beat (< 5 ms) and on rekordbox's bar (mod 4) at the end.
        let tail = log.filter { $0.t > 35 }
        #expect(tail.allSatisfy { abs(errMs($0, music)) < 5 }, "max err \(maxErrMs(log, music, from: 35, to: 40))")
        #expect(tail.allSatisfy { abs(barErrMs($0, music)) < 5 })
        expectRkbxContinuity(log)
        print(String(format: "rkbx agree: entered %.2f s after start, offset learned %.1f ms, tail max err %.2f ms",
                     (enter?.t ?? 0) - tStart, last.diag.rkbxAudioOffsetMs, maxErrMs(log, music, from: 35, to: 40)))
    }

    /// rekordbox gridded a 230 BPM track at half tempo (115, its analysis range): folded into the genre range like
    /// the audio tempo, so the clock runs at 230, agrees with the kick-confirmed audio grid (260 BPM-class tempo:
    /// a beat every 0.26 s), no BPM step at entry, on the kicks.
    @Test(arguments: [(230.0, 115.0), (260.0, 260.0), (260.0, 130.0)])
    func halfTempoGridFoldedAndFastTempo(music bpm: Double, grid: Double) {
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music)
        let deck = SimTimeline(bpm: grid)  // same downbeats, beat count at the grid tempo
        let fake = FakeRkbx(deck)
        fake.lead = 0.01  // 10 ms ahead
        let arb = rkbxArbiter(fake, bpm: bpm) { $0.rkbxTrusted = false }  // octave folding is a verified-mode feature (trusted: as rekordbox shows)
        let log = runFrames(arb, audio: audio, from: 0, to: 25, before: { fake.update($0) })
        let tail = log.filter { $0.t > 20 }
        #expect(tail.allSatisfy { $0.state.source == .rkbx && abs($0.state.bpm - bpm) < 0.1 })
        #expect(tail.allSatisfy { abs(errMs($0, music)) < 5 }, "max err \(maxErrMs(log, music, from: 20, to: 25))")
        #expect(log.last!.diag.rkbxAgreeing && !log.last!.diag.rkbxUnverified)
        #expect(abs(log.last!.diag.rkbxBPM - bpm) < 0.1)
        expectRkbxContinuity(log)
    }


    // MARK: rt-review fixes (B1, M1, m1, m3, m4)

    /// B1: a 260 BPM track gridded at 130 with ±3 BPM slope jitter (straddling the 130 fold threshold) and ±3 ms
    /// anchors, with and without audio. The fold is latched once per grid: the clock runs at 260 throughout, no
    /// octave flips, on the beat. Also a steady 130.1 grid (just above the old ≤ 130 rule).
    @Test(arguments: [(130.0, true), (130.0, false), (130.1, true), (130.1, false)])
    func jitteredHalfTempoGridStaysFolded(grid: Double, withAudio: Bool) {
        let music = SimTimeline(bpm: grid * 2)
        let audio = rbAudio(music)
        if !withAudio { audio.silent = true }
        let fake = FakeRkbx(SimTimeline(bpm: grid))
        fake.bpmJitter = 3
        fake.anchorJitterMs = 3
        let arb = rkbxArbiter(fake, bpm: grid * 2) { $0.rkbxTrusted = false }  // octave folding is a verified-mode feature (trusted: as rekordbox shows)
        let log = runFrames(arb, audio: audio, from: 0, to: 25, before: { fake.update($0) })
        let enter = log.firstIndex { $0.state.source == .rkbx }
        #expect(enter != nil)
        let after = log[(enter ?? 0)...]
        #expect(after.allSatisfy { $0.state.source == .rkbx })
        #expect(after.allSatisfy { abs($0.state.bpm / (grid * 2) - 1) < 0.01 }, "bpm \(after.map(\.state.bpm).min()!)…\(after.map(\.state.bpm).max()!)")
        #expect(log.filter { $0.t > 15 }.allSatisfy { abs(errMs($0, music)) < 5 }, "max err \(maxErrMs(log, music, from: 15, to: 25))")
        expectRkbxContinuity(log)
    }

    /// B1: tempo-fader sweep through the fold threshold (half-gridded deck 125 → 135 → 125, music 250 → 270 → 250).
    /// The latched fold never flips; the clock follows the sweep continuously.
    @Test func faderSweepThroughFoldThreshold() {
        let music = SimTimeline(bpm: 250)
        music.ramp(to: 270, from: 8, over: 6)
        music.ramp(to: 250, from: 16, over: 6)
        let deck = SimTimeline(bpm: 125)
        deck.ramp(to: 135, from: 8, over: 6)
        deck.ramp(to: 125, from: 16, over: 6)
        let audio = rbAudio(music)
        let fake = FakeRkbx(deck)
        fake.bpmJitter = 1
        let arb = rkbxArbiter(fake, bpm: 250) { $0.rkbxTrusted = false }  // octave folding is a verified-mode feature (trusted: as rekordbox shows)
        let log = runFrames(arb, audio: audio, from: 0, to: 28, before: { fake.update($0) })
        let on = log.filter { $0.t > 4 }
        #expect(on.allSatisfy { $0.state.source == .rkbx })
        #expect(on.allSatisfy { $0.state.bpm > 240 && $0.state.bpm < 280 })  // never the 125–135 octave
        #expect(maxErrMs(log, music, from: 4, to: 28) < 15, "max err \(maxErrMs(log, music, from: 4, to: 28))")
        #expect(maxErrMs(log, music, from: 24, to: 28) < 5)
        expectRkbxContinuity(log)
    }

    /// M1: a grid half a beat off is verifying against the confirmed audio grid; the audio reference drops for one
    /// frame (confirmation flicker) after 1–2 disagreeing anchors. rkbx must not take over as "unverified", and is
    /// then rejected. Same right after a master change (counts cleared).
    @Test(arguments: [false, true])
    func referenceBlipDoesNotLetDisagreeingGridIn(afterMasterChange: Bool) {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let deck = SimTimeline(bpm: 175, beat0: 0.5)
        let fake = FakeRkbx(deck)
        fake.running = false
        let arb = rkbxArbiter(fake) { $0.rkbxTrusted = false }  // verified mode (pre-2026-11-28 behaviour)
        let tStart = 8.0
        let tBlip = tStart + 0.75
        var bumped = false
        let log = runFrames(arb, audio: audio, from: 0, to: 14, before: { t in
            if t >= tStart { fake.running = true }
            if afterMasterChange, t >= tBlip - 0.05, !bumped { bumped = true; fake.snap.masterChanges &+= 1 }
            fake.update(t)
        }, mutate: { t, f in
            if t >= tBlip && t < tBlip + 1.0 / 60 { f.audioGridKickConfirmed = false }  // one-frame reference loss
        })
        #expect(log.filter { $0.t > 6 && $0.t < tStart }.allSatisfy { $0.state.source == .audio })
        #expect(log.contains { abs($0.t - tBlip) < 0.01 && !$0.diag.rkbxAudioReference })  // the blip happened
        #expect(log.allSatisfy { $0.state.source != .rkbx })
        #expect(log.last!.diag.rkbxBlock == .disagreePhase)
        expectAudioContinuity(log.filter { $0.t > 5 })
    }

    /// m4 / pass-2 NM1: entering with a tempo far from the clock's (internal 150, rkbx 200, 33 %): rkbx's tempo is
    /// taken at once (a BPM step, phase slewed) instead of seconds of wrong-rate visuals; on the beat within
    /// ~6.25 beats of the 0.5-beat worst case. Within 8 % (150 → 160) the entry starts from the clock tempo (no step).
    @Test(arguments: [200.0, 160.0])
    func entryWithLargeTempoDifference(rkbxBPM: Double) {
        let music = SimTimeline(bpm: rkbxBPM)
        let audio = rbAudio(music)
        audio.silent = true
        let fake = FakeRkbx(music)
        let arb = rkbxArbiter(fake, bpm: 150)
        let log = runFrames(arb, audio: audio, from: 0, to: 20, before: { fake.update($0) })
        let enter = log.firstIndex { $0.state.source == .rkbx }!
        let tE = log[enter].t
        if rkbxBPM > 150 * 1.08 {
            #expect(abs(log[enter].state.bpm - rkbxBPM) < 0.5)  // seeded with rkbx's tempo
        } else {
            #expect(abs(log[enter].state.bpm - 150) < 0.5)      // no step within ±8 %
        }
        // Rate right away: seeded → within 0.5 % from 0.1 s after entry; the ≤ 8 % slew case (10 %/s + EMA) from 2 s.
        let rateFrom = rkbxBPM > 150 * 1.08 ? 0.1 : 2.0
        #expect(log.filter { $0.t > tE + rateFrom }.allSatisfy { abs($0.state.bpm / rkbxBPM - 1) < 0.005 })
        // On the beat within ~2.5 s of entry (≤ 6.25 beats of slew at 160–200 BPM).
        #expect(maxErrMs(log, music, from: tE + 2.5, to: 20) < 5, "max err \(maxErrMs(log, music, from: tE + 2.5, to: 20))")
        let c = continuity(log)
        #expect(c.backwards == 0 && c.badSkips == 0 && c.minRatio >= 0.919 && c.maxRatio <= 1.081)
    }

    /// pass-2 NB1: the audio tempo filter accepts an octave flip (tracker at ×½, accepted after the octave hold; genre
    /// range off so it can) while rkbx drives on the correct octave. rkbx must never be re-anchored off the beat: it
    /// either keeps 170 on the beat or is rejected cleanly (tempo disagreement), phase-continuously.
    @Test func audioOctaveFlipWhileRkbxDrives() {
        let music = SimTimeline(bpm: 170)
        let audio = rbAudio(music)
        let fake = FakeRkbx(music)
        let arb = rkbxArbiter(fake, bpm: 170) { $0.audioPreferredMinBPM = 0 }
        let tFlip = 10.0
        let log = runFrames(arb, audio: audio, from: 0, to: 30, before: { fake.update($0) },
                            mutate: { t, f in if t >= tFlip, f.audioBPM > 0 { f.audioBPM *= 0.5 } })
        #expect(log.filter { $0.t > 6 && $0.t < tFlip }.allSatisfy { $0.state.source == .rkbx && !$0.diag.rkbxUnverified })
        #expect(log.contains { $0.t > tFlip && abs($0.diag.smoothedAudioBPM - 85) < 1 })  // the flip was accepted
        let rk = log.filter { $0.t > 6 && $0.state.source == .rkbx }
        #expect(rk.allSatisfy { abs(errMs($0, music)) < 5 && abs($0.state.bpm - 170) < 0.5 }, "max err on rkbx \(rk.map { abs(errMs($0, music)) }.max() ?? 0)")
        let last = log.last!
        #expect(last.state.source == .rkbx || last.diag.rkbxBlock == .disagreeTempo || last.diag.rkbxBlock == .disagreePhase)
        let c = continuity(log)
        #expect(c.backwards == 0 && c.badSkips == 0 && c.minRatio >= 0.919 && c.maxRatio <= 1.081)
        print("rkbx octave flip: final source \(last.state.source), block \(last.diag.rkbxBlock), bpm \(last.state.bpm)")
    }

    /// m3: a hot cue / beat jump (one discontinuity) keeps rkbx driving: the tempo survives the re-fit.
    @Test func hotCueKeepsRkbx() {
        var tl = RkbxTimeline()
        for i in 0..<120 {
            let t = Double(i) / 60
            tl.handle(.beat(deck: -1, period: 4, value: Float((t * 3).truncatingRemainder(dividingBy: 4) / 4)), at: host(t))
        }
        tl.handle(.beat(deck: -1, period: 4, value: 0.6), at: host(2.0))  // jump
        #expect(tl.snapshot.discontinuities == 1)
        #expect(abs(tl.snapshot.bpm - 180) < 1)  // not 0: the arbiter stays healthy
    }

    // MARK: Disagreement

    /// Badly gridded track: rekordbox's grid tempo is 0.6 % off, so rkbx drifts away from the kicks (~5 ms/s). It
    /// is followed while within tolerance, then dropped to audio (phase disagreement), with a warning, sticky, and
    /// no phase jump; the visuals end on the real kicks.
    @Test func driftingGridDropsToAudio() {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let fake = FakeRkbx(SimTimeline(bpm: 175 * 1.006))
        let arb = rkbxArbiter(fake) { $0.rkbxTrusted = false }  // verified mode (pre-2026-11-28 behaviour)
        let log = runFrames(arb, audio: audio, from: 0, to: 45, before: { fake.update($0) })
        #expect(log.contains { $0.state.source == .rkbx })
        let drop = log.indices.last { $0 > 0 && log[$0 - 1].state.source == .rkbx && log[$0].state.source != .rkbx }
        #expect(drop != nil)
        if let d = drop {
            #expect(log[d].state.source == .audio)
            #expect(log[d].diag.rkbxBlock == .disagreePhase && log[d].diag.rkbxWarning)
            #expect(log[d...].allSatisfy { $0.state.source == .audio })  // sticky (no master change)
            print(String(format: "rkbx drift: dropped at %.2f s (drops %d), final err %.2f ms", log[d].t,
                         log.last!.diag.rkbxDrops, errMs(log.last!, music)))
        }
        #expect(log.last!.diag.rkbxDrops == 1)
        #expect(abs(log.last!.diag.rkbxAudioOffsetMs) < 3, "offset \(log.last!.diag.rkbxAudioOffsetMs)")  // rolled back
        #expect(settledAt(log, music, after: 0) ?? 99 < 44)
        expectRkbxContinuity(log)
    }

    /// rkbx reports a clearly different tempo (wrong deck / garbage, 2.9 % off). With no confirmed audio grid yet it
    /// may drive alone; once audio confirms, it is rejected and audio takes over without a phase jump.
    @Test func wrongTempoRejectedOnceAudioConfirms() {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let fake = FakeRkbx(SimTimeline(bpm: 180))
        let arb = rkbxArbiter(fake) { $0.rkbxTrusted = false }  // verified mode (pre-2026-11-28 behaviour)
        let log = runFrames(arb, audio: audio, from: 0, to: 20, before: { fake.update($0) })
        if let first = log.first(where: { $0.state.source == .rkbx }) { #expect(first.diag.rkbxUnverified) }
        let last = log.last!
        #expect(last.state.source == .audio)
        #expect(last.diag.rkbxBlock == .disagreeTempo || last.diag.rkbxBlock == .disagreePhase)
        #expect(last.diag.rkbxWarning)
        #expect(log.filter { $0.t > 12 }.allSatisfy { $0.state.source != .rkbx })
        #expect(settledAt(log, music, after: 0) ?? 99 < 19)
        expectRkbxContinuity(log)
    }

    // MARK: Trusted mode (default, user decision 2026-11-28: "use rekordbox BPM instead of audio")

    /// Default profile: rkbx starts while audio drives on a kick-confirmed grid and takes over after the health hold
    /// only (no agreement wait), phase-continuous, bar-aligned; the learned offset still converges.
    @Test func trustedEntersWithoutWaitingForAudio() {
        #expect(ClockSettings.rekordbox.rkbxTrusted && !ClockSettings.ableton.rkbxTrusted)
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let fake = FakeRkbx(music)
        fake.lead = 0.015
        fake.running = false
        let arb = rkbxArbiter(fake)
        let tStart = 8.0
        let log = runFrames(arb, audio: audio, from: 0, to: 40, before: { t in
            if t >= tStart { fake.running = true }
            fake.update(t)
        })
        #expect(log.filter { $0.t > 6 && $0.t < tStart }.allSatisfy { $0.state.source == .audio })
        #expect(!log.contains { $0.diag.rkbxBlock == .verifying })
        let enter = log.first { $0.state.source == .rkbx }
        #expect(enter != nil)
        if let e = enter { #expect(e.t < tStart + 0.5, "entered at \(e.t)") }
        #expect(log.filter { $0.t > (enter?.t ?? 99) }.allSatisfy { $0.state.source == .rkbx })
        let last = log.last!
        #expect(last.diag.rkbxBarAligned && !last.diag.rkbxDisagreesWithAudio && last.diag.rkbxDrops == 0)
        #expect(last.diag.rkbxAudioOffsetMs > 12 && last.diag.rkbxAudioOffsetMs < 16.5, "offset \(last.diag.rkbxAudioOffsetMs)")
        #expect(log.filter { $0.t > 35 }.allSatisfy { abs(errMs($0, music)) < 5 && abs(barErrMs($0, music)) < 5 })
        expectRkbxContinuity(log)
    }

    /// rekordbox's grid tempo is 0.6 % off the music (badly gridded track). Trusted: rekordbox keeps driving at its
    /// own tempo the whole time (never dropped), and the disagreement is reported, not acted on.
    @Test func trustedKeepsDrivingWhenAudioDisagrees() {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let deck = SimTimeline(bpm: 175 * 1.006)
        let fake = FakeRkbx(deck)
        let arb = rkbxArbiter(fake)
        let log = runFrames(arb, audio: audio, from: 0, to: 45, before: { fake.update($0) })
        let enter = log.firstIndex { $0.state.source == .rkbx }
        #expect(enter != nil)
        if let e = enter { #expect(log[e...].allSatisfy { $0.state.source == .rkbx }) }
        let last = log.last!
        #expect(last.diag.rkbxDrops == 0 && last.diag.rkbxBlock == .none && !last.diag.rkbxWarning)
        #expect(log.contains { $0.diag.rkbxDisagreesWithAudio })
        #expect(abs(last.state.bpm / (175 * 1.006) - 1) < 0.001, "bpm \(last.state.bpm)")
        // A drifting grid must not drag the learned offset (rolled back when the streak reaches the threshold).
        #expect(abs(last.diag.rkbxAudioOffsetMs) < 3, "offset \(last.diag.rkbxAudioOffsetMs)")
        expectRkbxContinuity(log)
    }

    /// A grid half a beat off the kicks (audio would say "off-beat"): trusted, the visuals follow rekordbox's grid.
    @Test func trustedFollowsRekordboxPhase() {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let deck = SimTimeline(bpm: 175, beat0: 0.5)
        let fake = FakeRkbx(deck)
        let arb = rkbxArbiter(fake)
        let log = runFrames(arb, audio: audio, from: 0, to: 20, before: { fake.update($0) })
        let tail = log.filter { $0.t > 15 }
        #expect(tail.allSatisfy { $0.state.source == .rkbx })
        #expect(tail.allSatisfy { abs(errMs($0, deck)) < 5 }, "max err vs deck \(maxErrMs(log, deck, from: 15, to: 20))")
        expectRkbxContinuity(log)
    }

    /// Trusted (user decision 2026-11-28): rekordbox's BPM exactly as rekordbox shows it, never folded: a 130 grid
    /// runs at 130, a hardcore track gridded at 115 runs at 115 (the visuals land on every other kick).
    @Test(arguments: [(130.0, 130.0), (230.0, 115.0), (140.0, 140.0)])
    func trustedUsesRekordboxBPMAsIs(music bpm: Double, grid: Double) {
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music)
        let fake = FakeRkbx(SimTimeline(bpm: grid))
        let arb = rkbxArbiter(fake, bpm: bpm)
        let log = runFrames(arb, audio: audio, from: 0, to: 15, before: { fake.update($0) })
        let tail = log.filter { $0.t > 12 }
        #expect(tail.allSatisfy { $0.state.source == .rkbx && abs($0.state.bpm - grid) < 0.2 },
                "bpm \(tail.last?.state.bpm ?? 0)")
        if grid == bpm {
            expectRkbxContinuity(log)
        } else {
            // Audio drove at 230 first: entering rekordbox's 115 is a deliberate tempo step (as in
            // `entryWithLargeTempoDifference`), phase-continuous: no backwards motion, only whole-beat skips.
            let c = continuity(log)
            #expect(c.backwards == 0 && c.badSkips == 0)
        }
    }

    // MARK: Packets stop

    /// rkbx_link quits / the deck pauses: no beat packets. Off rkbx within 0.3 s, phase-continuous, onto audio.
    @Test func packetsStopFallsBackQuickly() {
        let music = SimTimeline(bpm: 190)
        let audio = rbAudio(music)
        let fake = FakeRkbx(music)
        let arb = rkbxArbiter(fake, bpm: 190)
        let tStop = 15.0
        let log = runFrames(arb, audio: audio, from: 0, to: 22, before: { t in
            if t >= tStop { fake.running = false }
            fake.update(t)
        })
        #expect(log.filter { $0.t > 8 && $0.t < tStop }.allSatisfy { $0.state.source == .rkbx })
        let off = log.first { $0.t >= tStop && $0.state.source != .rkbx }
        #expect(off != nil)
        if let o = off {
            #expect(o.t - tStop <= 0.3, "fell back after \(o.t - tStop) s")
            #expect(o.state.source == .audio)
            #expect(o.diag.rkbxBlock == .stale)
        }
        #expect(maxErrMs(log, music, from: tStop, to: 22) < 5)
        expectRkbxContinuity(log)
    }

    /// Same with no audio (silent capture): falls back to the internal clock (coasting), continuously.
    @Test func packetsStopWithoutAudioCoasts() {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        audio.silent = true
        let fake = FakeRkbx(music)
        let arb = rkbxArbiter(fake)
        let log = runFrames(arb, audio: audio, from: 0, to: 12, before: { t in
            if t >= 8 { fake.running = false }
            fake.update(t)
        })
        let off = log.first { $0.t >= 8 && $0.state.source != .rkbx }!
        #expect(off.t - 8 <= 0.3)
        #expect(off.state.source == .freeRun && off.state.coasting)
        #expect(maxErrMs(log, music, from: 6, to: 12) < 5)  // coasting at rkbx's tempo keeps the beat
        expectRkbxContinuity(log)
    }

    // MARK: No confirmed audio grid

    /// Audio has no kick-confirmed grid (beatless, or kicks the tracker can't confirm → tempo-only): rkbx drives
    /// alone, flagged unverified, on the beat and bar.
    @Test(arguments: [0, 1, 2])
    func noConfirmedGridRkbxAlone(mode: Int) {
        let music = SimTimeline(bpm: 165)
        let audio = rbAudio(music)
        switch mode {
        case 0: audio.beatless = true
        case 1: audio.kicksUnconfirmed = true; audio.kicksNotShaped = true
        default: audio.silent = true
        }
        let fake = FakeRkbx(music)
        let arb = rkbxArbiter(fake, bpm: 165)
        let log = runFrames(arb, audio: audio, from: 0, to: 20, before: { fake.update($0) })
        let tail = log.filter { $0.t > 2.6 }  // alone only after 2 s without an audio reference (+ hold)
        #expect(tail.allSatisfy { $0.state.source == .rkbx && $0.diag.rkbxUnverified && !$0.diag.rkbxAudioReference })
        #expect(log.filter { $0.t > 10 }.allSatisfy { abs(barErrMs($0, music)) < 5 }, "max err \(maxErrMs(log, music, from: 10, to: 20))")
        #expect(log.last!.state.locked)
        expectRkbxContinuity(log)
    }

    // MARK: Master-deck switch

    /// DJ switches master to the incoming deck at 180 (beat-synced, so the phase continues; title message bumps
    /// `masterChanges`). The clock tempo slews (≤ 10 %/s), stays on rkbx, and ends on the new tempo and beat.
    @Test func masterSwitchTempoStepIsSlewed() {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let fake = FakeRkbx(music)
        let arb = rkbxArbiter(fake)
        let tSw = 15.0
        var switched = false
        let log = runFrames(arb, audio: audio, from: 0, to: 30, before: { t in
            if t >= tSw && !switched {
                switched = true
                music.setTempo(180, at: tSw)
                fake.snap.masterChanges &+= 1
            }
            fake.update(t)
        })
        #expect(log.filter { $0.t > 8 }.allSatisfy { $0.state.source == .rkbx })
        let around = log.filter { $0.t >= tSw && $0.t < tSw + 1 }
        #expect(around.contains { $0.state.bpm > 175.5 && $0.state.bpm < 179.5 })  // in between = slewed
        #expect(abs(log.last!.state.bpm - 180) < 0.05)
        #expect(maxErrMs(log, music, from: tSw + 6, to: 30) < 5)
        expectRkbxContinuity(log)
        print(String(format: "rkbx master switch: max err during switch %.2f ms", maxErrMs(log, music, from: tSw, to: tSw + 6)))
    }

    /// A master switch to a deck that is NOT beat-synced (bar phase jumps 1.5 beats → one discontinuity): slewed
    /// (fractional part) + a whole-beat forward skip at a beat boundary; never backwards, no frame beyond ±8 %.
    @Test func unsyncedMasterSwitchSlewsPhase() {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        audio.silent = true  // rkbx alone (no audio reference to disagree with)
        let fake = FakeRkbx(music)
        let arb = rkbxArbiter(fake)
        var done = false
        let log = runFrames(arb, audio: audio, from: 0, to: 20, before: { t in
            if t >= 10 && !done {
                done = true
                music.jump(by: 1.5, at: 10)
                fake.snap.discontinuities &+= 1
                fake.snap.masterChanges &+= 1
            }
            fake.update(t)
        })
        #expect(log.filter { $0.t > 2.6 }.allSatisfy { $0.state.source == .rkbx })
        #expect(maxErrMs(log, music, from: 18, to: 20) < 5)
        #expect(log.contains { $0.t > 10 && $0.diag.skippedBeats > 0 })
        expectRkbxContinuity(log)
    }

    // MARK: Jitter

    /// rkbx BPM jitters ±1 BPM per packet (pitch bend / sample-position steps) and anchors ±3 ms: the clock tempo
    /// stays within ±0.25 BPM (0.14 %), the phase within 5 ms.
    @Test func pitchBendJitterIsSmoothed() {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        audio.silent = true
        let fake = FakeRkbx(music)
        fake.bpmJitter = 1.0
        fake.anchorJitterMs = 3
        let arb = rkbxArbiter(fake)
        let log = runFrames(arb, audio: audio, from: 0, to: 20, before: { fake.update($0) })
        let tail = log.filter { $0.t > 5 }
        let bpms = tail.map(\.state.bpm)
        #expect((bpms.max()! - 175) < 0.25 && (175 - bpms.min()!) < 0.25, "bpm \(bpms.min()!)…\(bpms.max()!)")
        #expect(maxErrMs(log, music, from: 5, to: 20) < 5)
        expectRkbxContinuity(log)
    }

    // MARK: Garbage

    /// NaN / out-of-range / mismatching / jumping snapshots are never followed; the clock stays finite.
    @Test(arguments: [0, 1, 2, 3, 4, 5])
    func garbageIgnored(kind: Int) {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let fake = FakeRkbx(music)
        let arb = rkbxArbiter(fake)
        var n = 0
        let log = runFrames(arb, audio: audio, from: 0, to: 12, before: { t in
            fake.update(t)
            n += 1
            switch kind {
            case 0: fake.snap.bpm = .nan
            case 1: fake.snap.anchorBeat = .infinity
            case 2: fake.snap.bpm = 1000
            case 3: fake.snap.period = 3
            case 4: fake.snap.bpmMismatch = true
            default: if n % 30 == 0 { fake.snap.discontinuities &+= 1 }  // a jump every 0.5 s
            }
        })
        // (kind 5: unstable from the 2nd jump on; before it there is no evidence against rkbx)
        #expect(log.filter { kind < 5 || $0.t > 1.05 }.allSatisfy { $0.state.source != .rkbx })
        #expect(log.allSatisfy { $0.state.beat.isFinite && $0.state.bpm.isFinite })
        #expect(log.last!.diag.nonFiniteRecoveries == 0)
        #expect(log.last!.state.source == .audio)  // the audio chain is unaffected
        let expected: RkbxBlock = kind <= 3 ? .badData : (kind == 4 ? .bpmMismatch : .unstable)
        #expect(log.last!.diag.rkbxBlock == expected)
        if kind >= 4 { #expect(log.last!.diag.rkbxWarning) }
    }

    // MARK: Never a dependency

    /// A receiver that never gets a packet (rkbx_link not installed) changes nothing: frame-for-frame identical to
    /// no receiver at all. The Ableton profile never uses rkbx, even when it is receiving.
    @Test func absentRkbxIsBitIdentical() {
        func run(_ rk: FakeRkbx?) -> [FrameLog] {
            let music = SimTimeline(bpm: 175)
            music.setTempo(182, at: 9)
            let audio = rbAudio(music)
            let arb = ClockArbiter(link: nil, settings: rbSettings(), rkbx: rk)
            return runFrames(arb, audio: audio, from: 0, to: 15)
        }
        let silentRk = FakeRkbx(SimTimeline(bpm: 175))
        silentRk.running = false
        let a = run(nil), b = run(silentRk)
        #expect(a.count == b.count)
        #expect(zip(a, b).allSatisfy { $0.state == $1.state })
        #expect(b.last!.diag.rkbxBlock == .notReceiving)

        let music = SimTimeline(bpm: 175)
        let fake = FakeRkbx(music)
        let arb = ClockArbiter(link: nil, settings: .ableton, rkbx: fake)
        let log = runFrames(arb, audio: rbAudio(music), from: 0, to: 8, before: { fake.update($0) })
        #expect(log.allSatisfy { $0.state.source != .rkbx && $0.diag.rkbxBlock == .disabled })
    }

    /// Recording with an rkbx source replays identically.
    @Test func replayWithRkbxIsDeterministic() {
        let music = SimTimeline(bpm: 175)
        let audio = rbAudio(music)
        let fake = FakeRkbx(music)
        fake.lead = 0.01
        let arb = rkbxArbiter(fake)
        let rec = ClockRecorder(capacity: 2000)
        arb.attachRecorder(rec)
        let log = runFrames(arb, audio: audio, from: 0, to: 12, before: { t in
            if t >= 9 { fake.running = false }
            fake.update(t)
        })
        let replay = ClockReplayer.replay(rec.recording())
        #expect(replay.count == log.count)
        #expect(zip(replay, log).allSatisfy { $0 == $1.state })
        #expect(log.contains { $0.state.source == .rkbx })
    }
}

// MARK: - OSC parser + timeline filter

/// Builds OSC bytes (big-endian, 4-byte padded) the way rosc (rkbx_link) encodes them.
enum OSCBytes {
    static func str(_ s: String) -> [UInt8] {
        var b = Array(s.utf8); b.append(0)
        while b.count % 4 != 0 { b.append(0) }
        return b
    }
    static func be32(_ v: UInt32) -> [UInt8] { [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
    static func float(_ addr: String, _ v: Float) -> [UInt8] { str(addr) + str(",f") + be32(v.bitPattern) }
    static func int(_ addr: String, _ v: Int32) -> [UInt8] { str(addr) + str(",i") + be32(UInt32(bitPattern: v)) }
    static func string(_ addr: String, _ v: String) -> [UInt8] { str(addr) + str(",s") + str(v) }
    static func bundle(_ elements: [[UInt8]]) -> [UInt8] {
        var b = str("#bundle") + [0, 0, 0, 0, 0, 0, 0, 1]
        for e in elements { b += be32(UInt32(e.count)) + e }
        return b
    }
}

func decodeAll(_ bytes: [UInt8]) -> (ok: Bool, msgs: [RkbxMessage]) {
    var out: [RkbxMessage] = []
    let ok = bytes.withUnsafeBytes { p in OSCReader.parse(p) { a, arg in out.append(RkbxDecoder.decode(address: a, argument: arg)) } }
    return (ok, out)
}

@Suite struct RkbxOSCTests {
    @Test func capturedMessagesDecode() {
        // Exact bytes of rkbx_link's default bar-phase message: "/master/beat/subdiv/4" ,f 0.5
        let bar = OSCBytes.float("/master/beat/subdiv/4", 0.5)
        #expect(bar == [0x2F, 0x6D, 0x61, 0x73, 0x74, 0x65, 0x72, 0x2F, 0x62, 0x65, 0x61, 0x74, 0x2F, 0x73, 0x75, 0x62,
                        0x64, 0x69, 0x76, 0x2F, 0x34, 0x00, 0x00, 0x00, 0x2C, 0x66, 0x00, 0x00, 0x3F, 0x00, 0x00, 0x00])
        #expect(decodeAll(bar).msgs == [.beat(deck: -1, period: 4, value: 0.5)])
        #expect(decodeAll(OSCBytes.float("/master/beat/subdiv/1", 0.25)).msgs == [.beat(deck: -1, period: 1, value: 0.25)])
        #expect(decodeAll(OSCBytes.float("/master/beat/subdiv/0.25", 0.5)).msgs == [.ignored])  // 16ths: unused
        #expect(decodeAll(OSCBytes.float("/master/bpm/current", 175.5)).msgs == [.bpm(deck: -1, value: 175.5)])
        #expect(decodeAll(OSCBytes.float("/master/bpm/original", 172)).msgs == [.originalBPM(value: 172)])
        #expect(decodeAll(OSCBytes.string("/master/track/title", "Lobotomie")).msgs == [.masterTitle])
        #expect(decodeAll(OSCBytes.float("/1/beat/subdiv/4", 0.75)).msgs == [.beat(deck: 1, period: 4, value: 0.75)])
        #expect(decodeAll(OSCBytes.float("/0/bpm/current", 170)).msgs == [.bpm(deck: 0, value: 170)])
        #expect(decodeAll(OSCBytes.float("/master/time", 12)).msgs == [.ignored])
        #expect(decodeAll(OSCBytes.float("/master/phrase/countin", 8)).msgs == [.ignored])
        let b = decodeAll(OSCBytes.bundle([OSCBytes.float("/master/bpm/current", 180), OSCBytes.float("/master/beat/subdiv/4", 0.1)]))
        #expect(b.ok && b.msgs == [.bpm(deck: -1, value: 180), .beat(deck: -1, period: 4, value: 0.1)])
    }

    @Test func garbageBytesNeverTrap() {
        #expect(decodeAll(OSCBytes.float("/master/bpm/current", .nan)).msgs == [.rejected])
        #expect(decodeAll(OSCBytes.float("/master/bpm/current", -5)).msgs == [.rejected])
        #expect(decodeAll(OSCBytes.float("/master/beat/subdiv/4", 7)).msgs == [.rejected])
        #expect(decodeAll(OSCBytes.int("/master/bpm/current", 175)).msgs == [.rejected])  // wrong type
        #expect(decodeAll(OSCBytes.float("/master/beat/subdiv/x", 0.5)).msgs == [.rejected])
        let full = OSCBytes.float("/master/beat/subdiv/4", 0.5)
        for n in 0..<full.count { _ = decodeAll(Array(full[0..<n])) }  // every truncation
        #expect(!decodeAll(Array(full[0..<30])).ok)
        var bad = OSCBytes.bundle([full]); bad[19] = 200  // element size beyond the packet
        #expect(!decodeAll(bad).ok)
        var rng = LCG(s: 99)
        for _ in 0..<2000 {
            let len = Int((rng.next() + 1) * 40) & ~3
            var junk = (0..<len).map { _ in UInt8(truncatingIfNeeded: Int((rng.next() + 1) * 128)) }
            if !junk.isEmpty && rng.next() > 0 { junk[0] = UInt8(ascii: "/") }
            _ = decodeAll(junk)
        }
    }

    /// The receiver-side filter: 60 Hz bar-phase packets with ±6 ms arrival jitter → tempo within 0.3 %, phase
    /// within 3 ms; reported BPM only on change (never arrives here) is not needed.
    @Test func timelineFitsJitteryPackets() {
        var tl = RkbxTimeline()
        var rng = LCG(s: 3)
        let bpm = 187.0
        var maxPhaseErrMs = 0.0
        for i in 0..<240 {  // 4 s
            let tTrue = Double(i) / 60
            let h = host(tTrue + rng.next() * 0.006)
            let beat = 0.37 + tTrue * bpm / 60
            let v = Float(beat.truncatingRemainder(dividingBy: 4) / 4)
            tl.handle(.beat(deck: -1, period: 4, value: v), at: h)
            if i > 90 {
                let s = tl.snapshot
                let ref = 0.37 + simSeconds(s.anchorHostTime) * bpm / 60
                maxPhaseErrMs = max(maxPhaseErrMs, abs(wrap(s.anchorBeat - ref, 4)) * 60_000 / bpm)
            }
        }
        let s = tl.snapshot
        #expect(abs(s.bpm / bpm - 1) < 0.003, "bpm \(s.bpm)")
        #expect(maxPhaseErrMs < 6, "phase \(maxPhaseErrMs) ms")  // vs the jittered arrival times
        #expect(s.period == 4 && s.discontinuities == 0 && !s.bpmMismatch && s.status == .receiving)
        #expect(abs(s.packetRateHz - 60) < 3)
        // anchorBeat ≡ grid position mod 4
        #expect(abs(wrap(s.anchorBeat - (0.37 + simSeconds(s.anchorHostTime) * bpm / 60), 4)) < 0.03)
    }

    /// 260 BPM (a beat every 0.23 s) with rekordbox's playhead moving in 1024-sample audio-buffer steps (23 ms) and
    /// 60 Hz packets: never a discontinuity (threshold 0.15 beat = 35 ms here), tempo within 0.3 %.
    @Test func timelineAt260WithBufferSteps() {
        var tl = RkbxTimeline()
        let bpm = 260.0, step = 1024.0 / 44_100
        for i in 0..<300 {
            let t = Double(i) / 60
            let pos = (t / step).rounded(.down) * step  // playhead last advanced at a buffer boundary
            let beat = pos * bpm / 60
            tl.handle(.beat(deck: -1, period: 4, value: Float(beat.truncatingRemainder(dividingBy: 4) / 4)), at: host(t))
        }
        #expect(tl.snapshot.discontinuities == 0)
        #expect(abs(tl.snapshot.bpm / bpm - 1) < 0.003, "bpm \(tl.snapshot.bpm)")
    }

    /// rkbx_link converts the sample position with a hard-coded 44100: for a 48 kHz source its beats would advance
    /// 8.8 % faster than its reported BPM. The filter must use the slope (never sawtooth) and flag the mismatch.
    @Test func reportedVsSlopeMismatchFlagged() {
        var tl = RkbxTimeline()
        let reported = 175.0, actual = 175.0 * 48_000 / 44_100
        tl.handle(.bpm(deck: -1, value: Float(reported)), at: host(0))
        var lastBeat = -1.0
        var monotonic = true
        for i in 1...240 {
            let t = Double(i) / 60
            let beat = t * actual / 60
            tl.handle(.beat(deck: -1, period: 4, value: Float(beat.truncatingRemainder(dividingBy: 4) / 4)), at: host(t))
            let b = tl.snapshot.anchorBeat
            if b < lastBeat { monotonic = false }
            lastBeat = b
        }
        let s = tl.snapshot
        #expect(monotonic)
        #expect(abs(s.bpm / actual - 1) < 0.002)
        #expect(s.bpmMismatch)
        #expect(s.discontinuities == 0)
    }

    @Test func discontinuityPauseAndMasterInference() {
        var tl = RkbxTimeline()
        var t = 0.0
        func feed(_ beat: Double, deck: Int8? = nil) {
            let v = Float(beat.truncatingRemainder(dividingBy: 4) / 4)
            if let d = deck { tl.handle(.beat(deck: d, period: 4, value: v), at: host(t)) }
            tl.handle(.beat(deck: -1, period: 4, value: v), at: host(t))
        }
        for i in 0..<120 { t = Double(i) / 60; feed(t * 3, deck: 1) }  // 180 BPM, per-deck messages on, deck 1 master
        #expect(tl.snapshot.masterDeck == 1 && tl.snapshot.masterChanges == 0)
        // Synced decks: one packet where deck 0 precedes the master with a bit-identical value: no master change.
        t = 120.0 / 60
        tl.handle(.beat(deck: 0, period: 4, value: Float((t * 3).truncatingRemainder(dividingBy: 4) / 4)), at: host(t))
        tl.handle(.beat(deck: -1, period: 4, value: Float((t * 3).truncatingRemainder(dividingBy: 4) / 4)), at: host(t))
        #expect(tl.snapshot.masterDeck == 1 && tl.snapshot.masterChanges == 0)
        for i in 120..<180 { t = Double(i) / 60; feed(t * 3 + 1.5, deck: 0) }  // jump 1.5 beats + master now deck 0
        #expect(tl.snapshot.discontinuities == 1)
        #expect(tl.snapshot.masterDeck == 0 && tl.snapshot.masterChanges == 1)
        // Pause 2 s (no packets), resume where it stopped: a gap, not a discontinuity.
        let resumeBeat = t * 3 + 1.5
        for i in 0..<60 { t = 5 + Double(i) / 60; feed(resumeBeat + Double(i) / 20) }
        #expect(tl.snapshot.discontinuities == 1)
        tl.idle(at: host(t + 1.5))
        #expect(tl.snapshot.status == .listening)
        tl.handle(.masterTitle, at: host(t + 2))
        #expect(tl.snapshot.masterChanges == 2)
        tl.handle(.rejected, at: host(t + 2))
        #expect(tl.snapshot.rejectedPackets == 1)
    }
}

// MARK: - Receiver socket (loopback)

@Suite(.serialized) struct RkbxReceiverTests {
    static func send(_ bytes: [UInt8], port: UInt16) {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        _ = bytes.withUnsafeBytes { b in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, b.baseAddress, b.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    static func waitFor(_ r: RkbxReceiver, timeout: Double = 2, _ cond: (RkbxSnapshot) -> Bool) -> RkbxSnapshot {
        let end = Date().addingTimeInterval(timeout)
        var s = r.latestSnapshot()
        while !cond(s) && Date() < end { Thread.sleep(forTimeInterval: 0.01); s = r.latestSnapshot() }
        return s
    }

    @Test func receivesOverLoopbackAndStops() {
        let port: UInt16 = 47_461
        let r = RkbxReceiver()
        r.start(port: port)
        #expect(Self.waitFor(r) { $0.status == .listening }.port == port)
        for i in 0..<40 {
            let beat = Double(i) / 60 * 3
            Self.send(OSCBytes.float("/master/beat/subdiv/4", Float(beat.truncatingRemainder(dividingBy: 4) / 4)), port: port)
            Thread.sleep(forTimeInterval: 1.0 / 60)
        }
        Self.send(OSCBytes.float("/master/bpm/current", .nan), port: port)
        Self.send([1, 2, 3, 4, 5, 6, 7, 8], port: port)
        let s = Self.waitFor(r) { $0.beatPackets >= 30 && $0.rejectedPackets >= 1 }
        #expect(s.status == .receiving && s.beatPackets >= 30 && s.rejectedPackets >= 1)
        #expect(s.period == 4 && s.anchorHostTime != 0)
        r.stop()
        #expect(Self.waitFor(r) { $0.status == .off }.status == .off)
    }

    @Test func portInUseReportsBindFailedThenRecovers() {
        let port: UInt16 = 47_462
        let blocker = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(blocker, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        #expect(bound == 0)
        let r = RkbxReceiver()
        r.start(port: port)
        #expect(Self.waitFor(r) { $0.status == .bindFailed }.status == .bindFailed)
        close(blocker)
        #expect(Self.waitFor(r, timeout: 3) { $0.status == .listening }.status == .listening)
        r.stop()
        _ = Self.waitFor(r) { $0.status == .off }
    }
}
