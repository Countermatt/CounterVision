import Foundation
import Testing
import VisCore
@testable import VisSync

/// rt-review pass 13 MAJOR MJ-1 (consumer side): the kick gate (`audioGridKickConfirmed` /
/// `audioGridKickShapedSinceSeed`) must hold for every grid the clock follows, not only at entry. A tracker re-seed
/// (`audioGridEpoch` change) while audio drives the clock, with neither flag set for the new grid, leaves audio at
/// once and phase-continuously (free-run from the current visual beat and tempo); re-entry only through the normal
/// gated entry. A re-seed whose grid is kick-backed (a phase jump made of 3 kick-shaped hits) is followed without
/// leaving. Also: the valve's shaped evidence must be newer than the last coast (the flag is sticky through it).
@Suite struct ReseedKickGateTests {
    static let tReseed = 10.0

    /// On audio at `bpm` (perBeat tracker); from `tReseed` the features carry a new epoch, transformed by `reseed`.
    static func run(bpm: Double, to end: Double, music: SimTimeline? = nil, configure: (FakeAudio) -> Void = { _ in },
                    before: (Double) -> Void = { _ in },
                    reseed: @escaping (Double, inout AudioFeatures) -> Void) -> [FrameLog] {
        let m = music ?? SimTimeline(bpm: bpm)
        let audio = rbAudio(m, lag: 0.5)
        configure(audio)
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: 160))
        return runFrames(arb, audio: audio, from: 2, to: end, before: before, mutate: { t, f in
            if t >= tReseed { reseed(t, &f) }
        })
    }

    /// New epoch, neither flag set, anchors on the off-beat (a monitor re-seed onto an off-beat bassline), for the
    /// rest of the run: audio is left on the re-seed frame, the visual beat continues exactly at the free-run
    /// tempo (no step, no slew towards the new anchors), and audio is never re-entered.
    @Test(arguments: [150.0, 175.0, 230.0])
    func unbackedReseedLeavesAudioPhaseContinuously(bpm: Double) {
        let half = 30 / bpm
        let log = Self.run(bpm: bpm, to: Self.tReseed + 10) { _, f in
            f.audioGridEpoch &+= 1
            f.audioGridKickConfirmed = false
            f.audioGridKickShapedSinceSeed = false
            if f.audioBeatHostTime != 0 { f.audioBeatHostTime &+= HostTime.host(seconds: half) }
        }
        expectAudioContinuity(log)
        let before = log.filter { $0.t < Self.tReseed }
        let after = log.filter { $0.t >= Self.tReseed }
        #expect(before.last?.state.source == .audio)
        #expect(log.filter { $0.t > Self.tReseed - 2 && $0.t < Self.tReseed }.allSatisfy { $0.state.source == .audio })
        #expect(after.first?.state.source == .freeRun)        // same frame, no health hold
        #expect(after.allSatisfy { $0.state.source != .audio })
        #expect(log.last?.diag.audioReseedDrops == 1)
        // No phase step: every frame from the drop on advances by exactly the nominal free-run increment.
        var maxDev = 0.0
        var prev = before.last
        for f in after {
            if let p = prev {
                let nominal = f.state.bpm / 60 * (f.t - p.t)
                maxDev = max(maxDev, abs((f.state.beat - p.state.beat) / nominal - 1))
            }
            prev = f
        }
        #expect(maxDev < 1e-6)
        // Still on the true grid (same tempo, free-run from the locked visual beat) a second later.
        let music = SimTimeline(bpm: bpm)
        let e1 = after.first { $0.t >= Self.tReseed + 1 }.map { abs(errMs($0, music)) } ?? .infinity
        #expect(e1 < 5)
        // The UI says why: the new grid is waiting for a kick.
        let late = after.filter { $0.t > Self.tReseed + 3 }
        #expect(!late.isEmpty && late.allSatisfy { $0.diag.audioEntryBlocked == .kick })
        print(String(format: "MJ-1 unit @ %.0f: unbacked re-seed → freeRun on the re-seed frame, max per-frame rate deviation %.1e, " +
                     "error vs true grid 1 s later %.2f ms, %.0f s without re-entry (blocked .kick)",
                     bpm, maxDev, e1, (after.last?.t ?? 0) - Self.tReseed))
    }

    /// The same re-seed, but the new grid gets its kicks 1 beat later (both flags rise): audio is left, then re-entered
    /// through the normal gate (2-beat grid + kick-confirmed + 0.5 s health hold), and the clock settles on the grid.
    @Test(arguments: [150.0, 175.0, 230.0])
    func backedLaterReseedReentersThroughTheGate(bpm: Double) {
        let beat = 60 / bpm
        let music = SimTimeline(bpm: bpm)
        let log = Self.run(bpm: bpm, to: Self.tReseed + 8) { t, f in
            f.audioGridEpoch &+= 1
            if t < Self.tReseed + beat {
                f.audioGridKickConfirmed = false
                f.audioGridKickShapedSinceSeed = false
            }
        }
        expectAudioContinuity(log)
        let after = log.filter { $0.t >= Self.tReseed }
        #expect(after.first?.state.source == .freeRun)
        let reenter = after.first { $0.state.source == .audio }?.t ?? .infinity
        let wait = reenter - Self.tReseed
        // Grid gate (2 beats) and the flags (1 beat) run in parallel, then the 0.5 s hold, plus a frame or two.
        #expect(wait >= 0.5 && wait <= 2 * beat + 0.5 + 0.1)
        #expect(after.filter { $0.t > reenter }.allSatisfy { $0.state.source == .audio })
        let settled = settleTime(log, from: Self.tReseed, tol: 5) { errMs($0, music) }
        #expect(settled - Self.tReseed < wait + 1)
        #expect(log.last?.diag.audioReseedDrops == 1)
        print(String(format: "MJ-1 unit @ %.0f: re-seed backed 1 beat later → %.2f s (%.1f beats) on freeRun, < 5 ms %.2f s after the re-seed",
                     bpm, wait, wait / beat, settled - Self.tReseed))
    }

    /// MODEL-ONLY case (pass 16 m3): the FAKE tracker keeps the phase-jumped grid kick-confirmed at once. The real
    /// BeatTracker resets its on-grid confirmed-kick count on a phase jump, so with it every phase jump on audio
    /// drops to free-run / tempo-only and re-enters through the gate (accepted cost; covered in the E2E hard-cut
    /// tests). This pins only the arbiter rule: a re-seed that IS confirmed is followed on audio without leaving,
    /// slewed (continuity), converging on the new grid.
    @Test(arguments: [150.0, 175.0, 230.0])
    func kickBackedPhaseJumpIsFollowedWithoutLeaving(bpm: Double) {
        let music = SimTimeline(bpm: bpm)
        music.jump(by: -0.3, at: Self.tReseed)
        let log = Self.run(bpm: bpm, to: Self.tReseed + 10, music: music) { _, _ in }
        expectAudioContinuity(log)
        let epochAt = log.last { $0.t < Self.tReseed }?.diag.audioGridEpoch ?? 0
        let jumpedAt = log.first { $0.diag.audioGridEpoch != epochAt }
        #expect(jumpedAt != nil)
        #expect(jumpedAt?.diag.audioKickShaped == true)
        #expect(log.filter { $0.t > Self.tReseed - 2 }.allSatisfy { $0.state.source == .audio })
        #expect(log.last?.diag.audioReseedDrops == 0)
        let settled = settleTime(log, from: Self.tReseed, tol: 5) { errMs($0, music) }
        #expect(settled - Self.tReseed < 6)
        print(String(format: "MJ-1 unit @ %.0f: kick-backed phase jump (epoch at +%.2f s) followed on audio, < 5 ms after %.2f s",
                     bpm, (jumpedAt?.t ?? .nan) - Self.tReseed, settled - Self.tReseed))
    }

    /// Valve arming: a grid with shaped but never-confirmed kicks enters via the valve; then the kicks stop (the grid
    /// coasts, audio is left) and the grid re-locks on off-beat material without a kick-shaped hit. The shaped flag
    /// is still set (sticky through coasting) but describes the old kicks: the valve must not reopen.
    @Test func stickyShapedFlagDoesNotReopenTheValveAfterACoast() {
        let bpm = 175.0, half = 30 / bpm
        let tStop = 12.0, tOff = tStop + 4 * 60 / bpm
        var audioRef: FakeAudio?
        let log = Self.run(bpm: bpm, to: tOff + 10, configure: { a in a.kicksUnconfirmed = true; audioRef = a },
                           before: { t in audioRef?.beatless = t >= tStop && t < tOff },
                           reseed: { t, f in
            // From tOff the "kicks" are off-beat non-kick hits on the same grid: anchors shifted ½ beat. The shaped
            // flag keeps the value the fake tracker reports (still true: sticky since the old kicks).
            if t >= tOff, f.audioBeatHostTime != 0 { f.audioBeatHostTime &+= HostTime.host(seconds: half) }
        })
        expectAudioContinuity(log)
        let enteredViaValve = log.contains { $0.t < tStop && $0.state.source == .audio && !$0.diag.audioKickConfirmed }
        #expect(enteredViaValve)
        let coasted = log.contains { $0.t > tStop && $0.t < tOff + 1 && $0.state.coasting }
        #expect(coasted)
        let late = log.filter { $0.t >= tOff }
        #expect(late.contains { $0.diag.audioKickShaped })                 // the sticky flag is there…
        #expect(late.allSatisfy { $0.state.source != .audio })             // …but doesn't reopen the valve
        print(String(format: "Valve arming: shaped-unconfirmed grid coasted at +%.2f s, re-locked on off-beats with the sticky shaped flag: %.0f s without re-entry",
                     (log.first { $0.t > tStop && $0.state.coasting }?.t ?? .nan) - tStop, (late.last?.t ?? 0) - tOff))
    }

    /// pass 14 MJ-1: the shaped flag is a ratio, so within ONE epoch it can go true → false → true. After a coast
    /// (old grid re-locks on the new track's off-beats, same epoch) a rising edge must not re-arm the valve; only a
    /// held confirmation may.
    @Test func shapedRatioRisingAgainAfterACoastKeepsTheValveClosed() {
        let bpm = 175.0, half = 30 / bpm
        let tStop = 12.0, tOff = tStop + 4 * 60 / bpm
        let tDip = tOff + 1, tRise = tOff + 6
        var audioRef: FakeAudio?
        var epochAtStop: UInt32?
        var epochs = Set<UInt32>()
        let log = Self.run(bpm: bpm, to: tOff + 16, configure: { a in a.kicksUnconfirmed = true; audioRef = a },
                           before: { t in audioRef?.beatless = t >= tStop && t < tOff },
                           reseed: { t, f in
            if t >= tStop { if epochAtStop == nil { epochAtStop = f.audioGridEpoch }; f.audioGridEpoch = epochAtStop!; epochs.insert(f.audioGridEpoch) }
            if t >= tOff, f.audioBeatHostTime != 0 { f.audioBeatHostTime &+= HostTime.host(seconds: half) }
            if t >= tDip && t < tRise { f.audioGridKickShapedSinceSeed = false }   // ratio sank below ½
            // from tRise: the fake's sticky `true` again = the rising edge (one shaped bass+hat hit at the crossing)
        })
        expectAudioContinuity(log)
        #expect(epochs.count == 1)                                                           // same epoch throughout
        #expect(log.contains { $0.t < tStop && $0.state.source == .audio && !$0.diag.audioKickConfirmed })  // valve-entered
        #expect(log.contains { $0.t > tStop && $0.t < tOff + 1 && $0.state.coasting })
        #expect(log.contains { $0.t >= tDip && $0.t < tRise && !$0.diag.audioKickShaped })
        #expect(log.contains { $0.t >= tRise && $0.diag.audioKickShaped })                    // the edge happened…
        #expect(log.filter { $0.t >= tOff }.allSatisfy { $0.state.source != .audio })        // …the valve stayed closed
    }

    /// pass 14 m4: a one-hop `audioGridKickConfirmed` blip after a coast must not latch the valve for the epoch.
    @Test func oneHopConfirmationBlipDoesNotArmTheValve() {
        let bpm = 175.0, half = 30 / bpm
        let tStop = 12.0, tOff = tStop + 4 * 60 / bpm, tBlip = tOff + 2
        var audioRef: FakeAudio?
        var epochAtStop: UInt32?
        var blipped = false
        let log = Self.run(bpm: bpm, to: tOff + 14, configure: { a in a.kicksUnconfirmed = true; audioRef = a },
                           before: { t in audioRef?.beatless = t >= tStop && t < tOff },
                           reseed: { t, f in
            if t >= tStop { if epochAtStop == nil { epochAtStop = f.audioGridEpoch }; f.audioGridEpoch = epochAtStop! }
            if t >= tOff, f.audioBeatHostTime != 0 { f.audioBeatHostTime &+= HostTime.host(seconds: half) }
            if t >= tBlip && !blipped { f.audioGridKickConfirmed = true; blipped = true }  // exactly one frame
        })
        expectAudioContinuity(log)
        #expect(blipped)
        #expect(log.filter { $0.t >= tOff }.allSatisfy { $0.state.source != .audio })
    }

    /// pass 14 MAJOR-3 (flapping, worst case): the tracker re-seeds every 2.5 s while on audio (epoch++ on the same
    /// grid), the new grid gets its kick backing one beat later. Each re-seed drops audio (accepted cost, user
    /// 2026-11-20). Asserts phase continuity and a minimum audio share; prints the numbers.
    @Test func repeatedReseedsKeepContinuityAndAudioShare() {
        let bpm = 175.0, beat = 60 / bpm, period = 2.5
        var bump: UInt32 = 0
        let log = Self.run(bpm: bpm, to: 40, reseed: { t, f in
            let k = Int((t - Self.tReseed) / period)
            let since = t - Self.tReseed - Double(k) * period
            bump = UInt32(k + 1)
            f.audioGridEpoch &+= 100 &+ bump
            if since < beat { f.audioGridKickShapedSinceSeed = false; f.audioGridKickConfirmed = false }
        })
        expectAudioContinuity(log)
        let w = log.filter { $0.t >= Self.tReseed + 1 }
        let share = Double(w.filter { $0.state.source == .audio }.count) / Double(w.count)
        let drops = log.last!.diag.audioReseedDrops
        print(String(format: "Flapping (re-seed every %.1f s, backed after 1 beat): audio share %.1f %%, re-seed drops %d in %.0f s",
                     period, share * 100, drops, 40 - Self.tReseed))
        #expect(drops >= 10)
        #expect(share >= 0.4)
    }
}

/// First time after `t0` from which |err| stays below `tol` ms to the end of the log (.infinity = never).
private func settleTime(_ log: [FrameLog], from t0: Double, tol: Double, _ err: (FrameLog) -> Double) -> Double {
    var t = Double.infinity
    for f in log.reversed() where f.t >= t0 {
        if abs(err(f)) < tol { t = f.t } else { break }
    }
    return t
}
