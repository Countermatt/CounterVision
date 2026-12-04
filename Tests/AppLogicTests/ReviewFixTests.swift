import Foundation
import Synchronization
import Testing
@testable import Visualiser

// Review 2026-11-30: S3/E3 (idle clock vs render thread), U1 (silence ≠ missing permission),
// U2 (pad on master brightness), U3 (bare R undid PANIC).

// MARK: - S3/E3: render ↔ idle clock hand-over

@Suite struct RendererHandoverTests {
    @Test func cleanStopStartsIdleClock() {
        var h = RendererHandover()
        let e = h.newRequest()
        #expect(h.stopFinished(epoch: e, clean: true, attempt: 1) == .startIdle(nil))
    }

    @Test func uncleanStopNeverStartsIdleClock() {
        var h = RendererHandover()
        let e = h.newRequest()
        // Timeout: a render thread may still be inside encodeFrame → retry, with one status line.
        guard case .retry(let d, let line?) = h.stopFinished(epoch: e, clean: false, attempt: 1) else {
            Issue.record("expected retry with a status line"); return
        }
        #expect(d > 0)
        #expect(line.severity == .warn)
        // Later attempts stay quiet, never start the idle clock, and give up (FAIL) at the bound.
        for a in 2..<h.stopMaxAttempts {
            #expect(h.stopFinished(epoch: e, clean: false, attempt: a) == .retry(after: h.stopRetryDelay, nil))
        }
        guard case .giveUp(let l) = h.stopFinished(epoch: e, clean: false, attempt: h.stopMaxAttempts) else {
            Issue.record("expected give-up"); return
        }
        #expect(l.severity == .fail)
        // A late clean re-check reports the recovery.
        guard case .startIdle(let r?) = h.stopFinished(epoch: e, clean: true, attempt: 3) else {
            Issue.record("expected startIdle with recovery line"); return
        }
        #expect(r.severity == .info)
    }

    @Test func staleStopCompletionIsIgnoredAfterRestart() {
        var h = RendererHandover()
        let stop = h.newRequest()
        _ = h.newRequest()   // output came back: renderer start requested
        #expect(h.stopFinished(epoch: stop, clean: true, attempt: 1) == .ignore)
        #expect(h.stopFinished(epoch: stop, clean: false, attempt: 1) == .ignore)
    }

    @Test func rendererWaitsForIdleClockExit() {
        var h = RendererHandover()
        let e = h.newRequest()
        #expect(h.idleStopResult(epoch: e, stopped: true, attempt: 1) == .start(nil))
        // Not stopped: never start; fast retries, then one FAIL, then slow retries.
        for a in 1..<h.idleFailAfter {
            #expect(h.idleStopResult(epoch: e, stopped: false, attempt: a) == .retry(after: h.idleFastDelay, nil))
        }
        guard case .retry(let d, let l?) = h.idleStopResult(epoch: e, stopped: false, attempt: h.idleFailAfter) else {
            Issue.record("expected FAIL line at the bound"); return
        }
        #expect(d == h.idleSlowDelay && l.severity == .fail)
        #expect(h.idleStopResult(epoch: e, stopped: false, attempt: h.idleFailAfter + 1) == .retry(after: h.idleSlowDelay, nil))
        guard case .start(let r?) = h.idleStopResult(epoch: e, stopped: true, attempt: h.idleFailAfter + 2) else {
            Issue.record("expected start with recovery line"); return
        }
        #expect(r.severity == .info)
        // A newer request (output unplugged again) cancels the pending start.
        _ = h.newRequest()
        #expect(h.idleStopResult(epoch: e, stopped: true, attempt: 3) == .ignore)
    }
}

/// Counts how many idle steps run concurrently; `gate` can hold a step (a stuck arbiter call).
private final class StepProbe: Sendable {
    let active = Atomic<Int>(0)
    let maxActive = Atomic<Int>(0)
    let calls = Atomic<Int>(0)
    let hold = Atomic<Bool>(false)
    let gate = DispatchSemaphore(value: 0)

    func step() {
        let n = active.add(1, ordering: .acquiringAndReleasing).newValue
        var m = maxActive.load(ordering: .relaxed)
        while n > m {
            let (done, cur) = maxActive.compareExchange(expected: m, desired: n, ordering: .relaxed)
            if done { break }
            m = cur
        }
        calls.add(1, ordering: .relaxed)
        if hold.load(ordering: .acquiring) { _ = gate.wait(timeout: .now() + 5) }
        active.subtract(1, ordering: .acquiringAndReleasing)
    }
}

@MainActor @Suite struct IdleClockDriverTests {
    private func waitUntil(_ timeout: Double = 2, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if cond() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        return cond()
    }

    @Test func stopConfirmsExit() {
        let d = IdleClockDriver(interval: 0.005, startDelay: 0)
        let p = StepProbe()
        #expect(d.start { p.step() })
        #expect(waitUntil { p.calls.load(ordering: .relaxed) > 2 })
        #expect(d.stop())
        let n = p.calls.load(ordering: .relaxed)
        #expect(d.pollStopped())
        _ = waitUntil(0.05) { false }
        #expect(p.calls.load(ordering: .relaxed) == n, "no step after a confirmed stop")
    }

    @Test func stuckThreadBlocksRestartUntilItExits() {
        let d = IdleClockDriver(interval: 0.005, startDelay: 0)
        let p = StepProbe()
        p.hold.store(true, ordering: .releasing)
        #expect(d.start { p.step() })
        #expect(waitUntil { p.active.load(ordering: .acquiring) == 1 })   // thread stuck inside step()
        #expect(!d.stop(timeout: 0.02), "stop must report the thread hasn't exited")
        #expect(!d.pollStopped())
        #expect(!d.start { p.step() }, "no second idle thread while the first is exiting")
        #expect(!d.isRunning)
        p.hold.store(false, ordering: .releasing)
        p.gate.signal()
        #expect(waitUntil { d.pollStopped() })
        #expect(d.start { p.step() })
        #expect(waitUntil { p.calls.load(ordering: .relaxed) > 3 })
        #expect(d.stop())
        #expect(p.maxActive.load(ordering: .relaxed) == 1, "never two idle steps at once")
    }
}

// MARK: - U1: silence before anything plays is not a missing permission

@Suite struct PermissionSilenceTests {
    func inputs(_ st: AudioStatus, primarySilent: Bool = false) -> ChecklistInputs {
        var i = ChecklistInputs()
        i.audio.status = st
        i.audio.active = .tap
        i.audio.primarySilent = primarySilent
        i.maxTapLevelDBFS = -120
        i.rekordboxRunning = true
        return i
    }

    func perm(_ i: ChecklistInputs, _ profile: RigKind = .rekordbox) -> ChecklistItem? {
        Checklist.evaluate(i, profile: profile).first { $0.id == .audioPermission }
    }

    @Test func silenceIsWarnNotFailAndDoesNotPopUp() {
        for i in [inputs(.silentNoPermission), inputs(.running, primarySilent: true)] {
            let p = perm(i)
            #expect(p?.state == .warn)
            #expect(p?.detail == Checklist.permissionSilentDetail)
            #expect(p?.action == .openAudioRecordingSettings)
            #expect(!Checklist.shouldAutoShow(Checklist.evaluate(i), firstRun: false))
            #expect(perm(i, .listening)?.detail == Checklist.permissionSilentListeningDetail)
        }
    }

    @Test func statusBarAgreesWithChecklist() {
        for p in [RigKind.rekordbox, .listening] {
            #expect(AudioHealth.noPermission.line(p).severity == .warn)
            #expect(AudioHealth.silent.line(p).severity == .warn)
            #expect(AudioHealth.startBlocked.line(p).severity == .fail)
            #expect(AudioHealth.noPermission.line(p).text.contains("not verified"))
        }
        #expect(AudioHealth.noPermission.needsPermissionButton)
    }

    @Test func blockedStartStillFailsAndPopsUp() {
        let i = inputs(.startBlocked)
        #expect(perm(i)?.state == .fail)
        #expect(Checklist.shouldAutoShow(Checklist.evaluate(i), firstRun: false))
    }

    @Test func provenAudioIsOKAndFirstRunStillPopsUp() {
        var i = inputs(.silentNoPermission)
        i.maxTapLevelDBFS = -30   // audio was seen once: the permission works
        #expect(perm(i)?.state == .ok)
        #expect(Checklist.shouldAutoShow(Checklist.evaluate(inputs(.silentNoPermission)), firstRun: true))
    }

    /// Everything else green (same as ChecklistAndStatusTests.inputs), so only the permission item decides.
    func greenInputs(_ p: RigKind) -> ChecklistInputs {
        var i = ChecklistInputs()
        i.audio.status = .running
        i.audio.active = .tap
        i.maxTapLevelDBFS = -25
        i.audio.levelDBFS = -25
        i.audio.silent = false
        i.clock.source = .audio
        i.clock.locked = true
        i.clock.bpm = 175
        i.flx4MIDIPresent = true
        i.rekordboxRunning = true
        i.output = .fullscreen(DisplayInfo(uuid: "P", name: "BenQ", isBuiltin: false, frame: .zero))
        i.onACPower = true
        i.focusConfirmed = true
        i.displayMirroring = false
        i.outputHDR = false
        i.manualConfirmed = Set(ManualCheck.allCases)
        return i
    }

    /// U1 follow-up: unproven audio permission (WARN) never reads as plain READY in the header.
    @Test func unprovenPermissionIsNeverPlainReady() {
        for p in [RigKind.rekordbox, .listening] {
            var silentNoPerm = greenInputs(p)
            silentNoPerm.maxTapLevelDBFS = -120; silentNoPerm.audio.status = .silentNoPermission
            var primarySilent = greenInputs(p)
            primarySilent.maxTapLevelDBFS = -120; primarySilent.audio.primarySilent = true
            for i in [silentNoPerm, primarySilent] {
                let items = Checklist.evaluate(i, profile: p)
                #expect(items.first { $0.id == .audioPermission }?.state == .warn)
                #expect(Checklist.isReady(items))   // WARN never blocks (no hard block on Show Mode)
                let r = Checklist.readiness(items)
                #expect(r == .readyAudioUnverified)
                let title = Checklist.readinessTitle(r, profile: p)
                #expect(title != Checklist.readinessTitle(.ready, profile: p))
                #expect(title.contains("audio not verified"))
            }
        }
    }

    @Test func provenPermissionIsPlainReady() {
        for p in [RigKind.rekordbox, .listening] {
            let items = Checklist.evaluate(greenInputs(p), profile: p)
            #expect(items.first { $0.id == .audioPermission }?.state == .ok)
            #expect(Checklist.readiness(items) == .ready)
            #expect(Checklist.readinessTitle(.ready, profile: p) == "READY TO PLAY")
        }
    }

    @Test func blockedStartIsNotReady() {
        let items = Checklist.evaluate(inputs(.startBlocked))
        #expect(!Checklist.isReady(items))
        #expect(Checklist.readiness(items) == .notReady)
        #expect(Checklist.readinessTitle(.notReady) == "NOT READY YET")
    }
}

// MARK: - U2: a pad on master brightness

@Suite struct BrightnessNoteTests {
    func note(_ n: UInt8, _ v: UInt8) -> MIDIMessage {
        MIDIMessage(source: "Pioneer DDJ-FLX4", channel: 0, kind: .note, number: n, value: v, hostTime: 1)
    }
    func cc(_ n: UInt8, _ v: UInt8) -> MIDIMessage {
        MIDIMessage(source: "Pioneer DDJ-FLX4", channel: 0, kind: .cc, number: n, value: v, hostTime: 1)
    }

    @Test func learnRefusesNoteForBrightnessAndStaysArmed() {
        var m = MIDIMapper()
        m.learnTarget = .masterBrightness
        let out = m.handle(note(36, 100)) { _ in 0.5 }
        #expect(out == [.learnRefused(.masterBrightness, reason: MIDIMapper.noteOnBrightnessReason)])
        #expect(MIDIMapper.noteOnBrightnessReason.contains("knob/fader"))
        #expect(m.bindings.isEmpty)
        #expect(m.learnTarget == .masterBrightness)
        // Note-off doesn't do anything either; a knob then binds.
        #expect(m.handle(note(36, 0)) { _ in 0.5 }.isEmpty)
        guard case .learned(let b) = m.handle(cc(7, 64), current: { _ in 0.5 }).first else { Issue.record("knob must bind"); return }
        #expect(b.kind == .cc && b.target == .masterBrightness)
    }

    @Test func otherContinuousTargetsStillLearnNotes() {
        var m = MIDIMapper()
        m.learnTarget = .masterIntensity
        guard case .learned = m.handle(note(36, 100), current: { _ in 0.5 }).first else { Issue.record("note must bind"); return }
        #expect(m.handle(note(36, 100)) { _ in 0.5 } == [.set(.masterIntensity, 1)])
        #expect(m.handle(note(36, 0)) { _ in 0.5 } == [.set(.masterIntensity, 0)])
    }

    @Test func loadedNoteOnBrightnessIsIgnoredAndSoftTakeoverStillWorks() {
        let padBrightness = MIDIBinding(source: "DDJ-FLX4", channel: 0, kind: .note, number: 36, target: .masterBrightness)
        let fader = MIDIBinding(source: "DDJ-FLX4", channel: 0, kind: .cc, number: 7, target: .masterSpeed)
        var m = MIDIMapper(bindings: [padBrightness, fader])
        #expect(m.inactiveBindings == [padBrightness])
        #expect(m.bindings.count == 2, "kept in the show file, just ignored")
        #expect(m.handle(note(36, 127)) { _ in 0.8 }.isEmpty)
        #expect(m.handle(note(36, 0)) { _ in 0.8 }.isEmpty, "release must never black out")
        // Soft takeover on the other binding is untouched.
        var current: Float = 0.8
        #expect(m.handle(cc(7, 0)) { _ in current }.isEmpty)
        let out = m.handle(cc(7, 110)) { _ in current }
        #expect(out == [.set(.masterSpeed, Float(110) / 127)])
        current = Float(110) / 127
        #expect(m.handle(cc(7, 20)) { _ in current } == [.set(.masterSpeed, Float(20) / 127)])
    }
}

// MARK: - U3: resume auto needs ⇧R

@Suite struct ResumeKeyTests {
    @Test func bareRDoesNothingShiftRResumes() {
        #expect(KeyMap.action(chars: "r", keyCode: 15, modifiers: []) == nil)
        #expect(KeyMap.action(chars: "R", keyCode: 15, modifiers: [.shift]) == .resumeAuto)
        #expect(KeyMap.action(chars: "r", keyCode: 15, modifiers: [.command, .shift]) == nil)
    }

    @Test func helpTextMatchesKeysAndPanic() {
        let help = Dictionary(KeyMap.help.map { ($0.keys, $0.what) }, uniquingKeysWith: { a, _ in a })
        #expect(help["R"] == nil)
        #expect(help["⇧R"]?.contains("Resume auto") == true)
        let panic = help["⇧P"] ?? ""
        #expect(!panic.contains("clock guard"))
        #expect(panic.contains("blackout") && panic.contains("Idle") && panic.contains("auto-pilot off"))
    }
}
