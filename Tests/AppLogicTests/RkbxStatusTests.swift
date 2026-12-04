import Foundation
import Testing
@testable import Visualiser
import VisCore

/// rkbx_link (optional clock source, rekordbox profile): lock, status lines, diagnostics, checklist.
@Suite struct RkbxStatusTests {
    static func clock(_ src: ClockSource, bpm: Double = 155, locked: Bool = true) -> ClockState {
        var c = ClockState(); c.source = src; c.bpm = bpm; c.locked = locked; return c
    }

    static func raw(_ receiver: RkbxReceiverKind = .receiving, block: RkbxBlockKind = .none, healthy: Bool = true,
                    agreeing: Bool = false, unverified: Bool = false, warning: Bool = false) -> RkbxRaw {
        var r = RkbxRaw()
        r.receiver = receiver; r.block = block; r.healthy = healthy; r.agreeing = agreeing
        r.unverified = unverified; r.warning = warning
        return r
    }

    /// Display fed for `seconds` at 30 Hz (past every 1 s hold).
    static func display(_ r: RkbxRaw, driving: Bool, seconds: Double = 1.5) -> RkbxDisplay {
        var d = RkbxDisplay()
        var t = 0.0
        while t <= seconds { d.update(r, driving: driving, now: t); t += 1.0 / 30 }
        return d
    }

    static func entry(_ d: RkbxDisplay) -> ClockEntryStatus { ClockEntryStatus(rkbx: d) }

    // MARK: Lock

    @Test func rkbxCountsAsLockedThroughDebouncer() {
        var l = LockDebouncer()
        let c = Self.clock(.rkbx)
        #expect(l.update(c, now: 0) == false)
        #expect(l.update(c, now: 0.5) == false)          // held < 1 s
        #expect(l.update(c, now: 1.1) == true)
        // Raw unlock (phase error > 10 ms) also needs the hold.
        let u = Self.clock(.rkbx, locked: false)
        #expect(l.update(u, now: 1.2) == true)
        #expect(l.update(u, now: 2.3) == false)
    }

    @Test func checklistBeatLockedOKWhileRkbxDrives() {
        var i = ChecklistInputs(); i.clock = Self.clock(.rkbx)
        let lock = Checklist.rekordboxClockItems(i).first { $0.id == .beatLocked }
        #expect(lock?.state == .ok)
        #expect(lock?.detail == "Following rekordbox's master deck: 155.0 BPM")
    }

    // MARK: Clock line

    @Test func verifiedAndUnverifiedTexts() {
        let v = Self.display(Self.raw(unverified: false), driving: true)
        let lv = StatusLogic.clockLine(Self.clock(.rkbx), stale: false, entry: Self.entry(v))
        #expect(lv == StatusLine(severity: .ok, text: "REKORDBOX 155.0 BPM (master deck, verified)"))
        let u = Self.display(Self.raw(unverified: true), driving: true)
        let lu = StatusLogic.clockLine(Self.clock(.rkbx), stale: false, entry: Self.entry(u))
        #expect(lu == StatusLine(severity: .info, text: "REKORDBOX 155.0 BPM (master deck, not confirmed by audio)"))
        #expect(StatusLogic.clockBadge(Self.clock(.rkbx)) == "RKBX")
    }

    @Test func unverifiedShowsAtOnceAndVerifiedMustHold() {
        var d = RkbxDisplay()
        d.update(Self.raw(unverified: true), driving: true, now: 0)
        #expect(d.unverified)                                       // conservative text immediately
        d.update(Self.raw(unverified: false), driving: true, now: 0.1)
        d.update(Self.raw(unverified: false), driving: true, now: 0.6)
        #expect(d.unverified)                                       // not verified yet (< 1 s)
        d.update(Self.raw(unverified: false), driving: true, now: 1.2)
        #expect(!d.unverified)
    }

    @Test func rkbxLineWinsOverStuckKickAndAudioSilent() {
        var raw = ClockEntryRaw(); raw.block = .kick; raw.blockedSeconds = 30
        var e = ClockEntryStatus(raw: raw)
        e.rkbx = Self.display(Self.raw(unverified: true), driving: true)
        #expect(e.kickStuck)
        var c = Self.clock(.rkbx); c.warning = .audioSilent
        let l = StatusLogic.clockLine(c, stale: false, entry: e, captureHealthy: false)
        #expect(l.text == "REKORDBOX 155.0 BPM (master deck, not confirmed by audio)")
        #expect(l.severity == .info)
    }

    // MARK: Problem line

    @Test func warningLineWhenRkbxDisagrees() {
        let d = Self.display(Self.raw(warning: true), driving: false)
        #expect(StatusLogic.rkbxLine(d) == StatusLine(severity: .warn, text: "rekordbox grid disagrees with the music, following the audio"))
    }

    @Test func warningIsDebounced() {
        var d = RkbxDisplay()
        d.update(Self.raw(), driving: false, now: 0)
        d.update(Self.raw(), driving: false, now: 1.1)
        d.update(Self.raw(warning: true), driving: false, now: 1.2)
        d.update(Self.raw(warning: true), driving: false, now: 1.7)
        #expect(StatusLogic.rkbxLine(d) == nil)
        d.update(Self.raw(warning: true), driving: false, now: 2.3)
        #expect(StatusLogic.rkbxLine(d)?.severity == .warn)
    }

    @Test func portInUseWinsOverWarning() {
        let bind = Self.display(Self.raw(.bindFailed, block: .portInUse, healthy: false, warning: true), driving: false)
        #expect(StatusLogic.rkbxLine(bind) == StatusLine(severity: .warn, text: "rkbx_link port 4460 in use"))
        let blockOnly = Self.display(Self.raw(.listening, block: .portInUse, healthy: false), driving: false)
        #expect(StatusLogic.rkbxLine(blockOnly)?.text == "rkbx_link port 4460 in use")
    }

    @Test func absenceNeverWarns() {
        for r in [Self.raw(.listening, block: .notReceiving, healthy: false), Self.raw(.off, block: .disabled, healthy: false),
                  Self.raw(.receiving, block: .stale, healthy: false), Self.raw(.receiving, block: .verifying)] {
            let d = Self.display(r, driving: false)
            #expect(StatusLogic.rkbxLine(d) == nil)
        }
        let absent = Self.display(Self.raw(.listening, block: .notReceiving, healthy: false), driving: false)
        #expect(absent.state == .absent)
    }

    @Test func abletonProfileHasNoRkbxLineOrItem() {
        let d = Self.display(Self.raw(warning: true), driving: false)
        #expect(StatusLogic.rkbxLine(d, profile: .ableton) == nil)
        var i = ChecklistInputs(); i.rkbx = .disagree
        #expect(!Checklist.evaluate(i, profile: .ableton).contains { $0.id == .rkbx })
        #expect(Checklist.evaluate(i, profile: .rekordbox).contains { $0.id == .rkbx })
    }

    // MARK: Diagnostics

    @Test func detailFormatting() {
        var r = Self.raw(); r.bpm = 155; r.packetRateHz = 60; r.audioOffsetMs = 12; r.masterDeck = 0
        #expect(StatusLogic.rkbxDetail(r) == "rkbx: 155.0 BPM · 60 Hz · offset +12 ms · deck 1")
        r.masterDeck = nil; r.audioOffsetMs = .nan; r.packetRateHz = .infinity; r.bpm = 0
        #expect(StatusLogic.rkbxDetail(r) == "rkbx: — BPM · — Hz · offset — · deck —")
        r.receiver = .listening
        #expect(StatusLogic.rkbxDetail(r) == nil)
    }

    // MARK: Checklist item

    @Test func checklistItemStates() {
        func item(_ s: RkbxState, unverified: Bool = false) -> ChecklistItem? {
            var i = ChecklistInputs(); i.rkbx = s; i.rkbxUnverified = unverified
            return Checklist.evaluate(i).first { $0.id == .rkbx }
        }
        #expect(item(.driving)?.state == .ok)
        #expect(item(.driving, unverified: true)?.state == .info)
        #expect(item(.agreeing)?.state == .ok)
        #expect(item(.receiving)?.state == .info)
        #expect(item(.absent)?.state == .info)
        #expect(item(.off)?.state == .info)
        #expect(item(.disagree)?.state == .warn)
        #expect(item(.portInUse)?.state == .warn)
        #expect(item(.absent)?.title == "rkbx_link (master-deck tempo, optional)")
        for s in [RkbxState.off, .portInUse, .disagree, .driving, .agreeing, .receiving, .absent] {
            #expect(item(s)?.optional == true)
            #expect(item(s)?.state != .fail)
        }
    }

    @Test func rkbxItemNeverBlocksReady() {
        var items = [ChecklistItem(id: .output, title: "x", state: .ok, detail: "", action: nil)]
        var i = ChecklistInputs(); i.rkbx = .disagree
        items.append(Checklist.rkbxItem(i))
        #expect(Checklist.isReady(items))
        i.rkbx = .portInUse
        items[1] = Checklist.rkbxItem(i)
        #expect(Checklist.isReady(items))
    }

    @Test func stateDerivation() {
        #expect(RkbxState.from(Self.raw(agreeing: true), driving: false) == .agreeing)
        #expect(RkbxState.from(Self.raw(healthy: false, agreeing: true), driving: false) == .receiving)
        #expect(RkbxState.from(Self.raw(), driving: true) == .driving)
        #expect(RkbxState.from(Self.raw(.bindFailed, healthy: false), driving: false) == .portInUse)
        #expect(RkbxState.from(Self.raw(.off, block: .disabled, healthy: false), driving: false) == .off)
    }
}
