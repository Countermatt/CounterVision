import Foundation
import Testing
import VisCore
@testable import VisSync

/// rt-review pass 11 MAJOR M3 (consumer side): the unconfirmed-grid safety valve must also require
/// `AudioFeatures.audioGridKickShapedSinceSeed`. A grid seeded on an off-beat bassline (cold start / relaunch in a
/// bass-only intro or breakdown) can stay locked, stable and confident with no kick confirmation; without the shape
/// requirement the valve entered audio on it after 8 beats, i.e. on the off-beat.
@Suite struct ValveKickShapeTests {
    struct Run { var log: [FrameLog]; var maxLockedConfidentSeconds: Double }

    /// perBeat tracker, kicks never confirmed; `shaped(t)` = whether they pass the shape check at t.
    static func run(bpm: Double, to end: Double = 20, offbeat: Bool, shaped: @escaping (Double) -> Bool) -> Run {
        let music = SimTimeline(bpm: bpm)
        let audio = rbAudio(music, lag: 0.5)
        audio.kicksUnconfirmed = true
        let arb = ClockArbiter(link: nil, settings: rbSettings(bpm: 160))
        var lockedConfSince = -1.0, maxLockedConf = 0.0
        let half = 30 / bpm
        let log = runFrames(arb, audio: audio, from: 2, to: end, before: { t in audio.kicksNotShaped = !shaped(t) },
                            mutate: { t, f in
            // An off-beat bassline: the grid's anchors sit half a beat after the true beats.
            if offbeat, f.audioBeatHostTime != 0 { f.audioBeatHostTime &+= HostTime.host(seconds: half) }
            if f.audioBeatLocked && f.audioTempoConfidence >= 0.5 {
                if lockedConfSince < 0 { lockedConfSince = t }
                maxLockedConf = max(maxLockedConf, t - lockedConfSince)
            } else {
                lockedConfSince = -1
            }
        })
        return Run(log: log, maxLockedConfidentSeconds: maxLockedConf)
    }

    /// Locked, confident (≥ 0.5 for well over 8 beats), unconfirmed, never kick-shaped (off-beat anchors): never
    /// enters audio; the UI sees `.kick` for the whole time.
    @Test(arguments: [150.0, 175.0, 230.0])
    func unshapedUnconfirmedGridNeverEnters(bpm: Double) {
        let r = Self.run(bpm: bpm, offbeat: true) { _ in false }
        let beatSec = 60 / bpm
        expectAudioContinuity(r.log)
        #expect(r.maxLockedConfidentSeconds > 12 * beatSec)       // the old valve's conditions were met
        #expect(r.log.allSatisfy { !$0.diag.audioKickConfirmed && !$0.diag.audioKickShaped })
        #expect(r.log.allSatisfy { $0.state.source != .audio })
        let seededAt = r.log.first { $0.diag.audioGridEpoch > 0 }?.t ?? .infinity
        let late = r.log.filter { $0.t > seededAt + 2.5 * beatSec + 0.6 }
        #expect(!late.isEmpty && late.allSatisfy { $0.diag.audioEntryBlocked == .kick })
        print(String(format: "M3 valve @ %.0f: unshaped grid locked & conf ≥ 0.5 for %.1f s (%.0f beats), audio frames %d, blocked .kick %.1f s",
                     bpm, r.maxLockedConfidentSeconds, r.maxLockedConfidentSeconds / beatSec,
                     r.log.filter { $0.state.source == .audio }.count, late.last?.diag.audioEntryBlockedSeconds ?? 0))
    }

    /// The same stream with kick-shaped (but unconfirmed) kicks: the valve enters after 8 locked beats.
    @Test(arguments: [150.0, 175.0, 230.0])
    func shapedUnconfirmedGridEntersViaValve(bpm: Double) {
        let r = Self.run(bpm: bpm, offbeat: false) { _ in true }
        let beatSec = 60 / bpm
        expectAudioContinuity(r.log)
        #expect(r.log.allSatisfy { !$0.diag.audioKickConfirmed })
        let seededAt = r.log.first { $0.diag.audioGridEpoch > 0 }?.t ?? .infinity
        let enter = r.log.first { $0.state.source == .audio }
        #expect(enter != nil)
        if let e = enter {
            #expect(e.diag.audioKickShaped)
            #expect(e.t - seededAt >= 8 * beatSec && e.t - seededAt <= 8 * beatSec + 1.0)
        }
        print(String(format: "M3 valve @ %.0f: shaped grid entered %.2f s (%.1f beats) after the seed",
                     bpm, (enter?.t ?? .nan) - seededAt, ((enter?.t ?? .nan) - seededAt) / beatSec))
    }

    /// The grid already stood unshaped for > 8 beats; once a kick-shaped hit lands the valve opens at once (within
    /// the 0.5 s health hold plus a beat), it does not restart its 8-beat count.
    @Test func valveOpensWhenTheFirstShapedKickLands() {
        let bpm = 175.0, tShaped = 12.0
        let r = Self.run(bpm: bpm, offbeat: false) { t in t >= tShaped }
        expectAudioContinuity(r.log)
        #expect(r.log.filter { $0.t < tShaped }.allSatisfy { $0.state.source != .audio })
        let enter = r.log.first { $0.state.source == .audio }
        #expect(enter != nil)
        if let e = enter { #expect(e.t >= tShaped && e.t - tShaped <= 0.5 + 60 / bpm + 0.1) }
        print(String(format: "M3 valve: entered %.2f s after kicks became kick-shaped", (enter?.t ?? .nan) - tShaped))
    }
}
