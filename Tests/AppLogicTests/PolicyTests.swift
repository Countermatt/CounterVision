import CoreGraphics
import Foundation
import Testing
@testable import Visualiser
import VisCore

@Suite struct ShowModeTests {
    @Test func lockRules() {
        for a in [ControlAction.scene, .palette, .effects, .slides, .decks, .sceneParam, .effectParam, .strobeAllowed, .autoPilotToggle,
                  .autoPilotDials, .outputDisplay, .audioSettings, .midiLearn, .showModeEnter] {
            #expect(!ShowModePolicy.isAllowed(a, showMode: true), "\(a) must be locked")
            if a != .showModeEnter { #expect(ShowModePolicy.isAllowed(a, showMode: false)) }
        }
        for a in [ControlAction.masterBrightness, .masterIntensity, .masterSpeed, .blackout, .freeze, .panic, .tap, .nudge,
                  .resumeAuto, .nextScene, .presetRecall, .showModeExit] {
            #expect(ShowModePolicy.isAllowed(a, showMode: true), "\(a) must stay available")
        }
        #expect(!ShowModePolicy.isAllowed(.showModeExit, showMode: false))
        #expect(ShowModePolicy.isAllowed(.showModeEnter, showMode: false))
    }

    @Test func keyMap() {
        #expect(KeyMap.action(chars: "b", keyCode: 11, modifiers: []) == .blackout)
        #expect(KeyMap.action(chars: "B", keyCode: 11, modifiers: [.shift]) == .blackout)
        #expect(KeyMap.action(chars: "f", keyCode: 3, modifiers: []) == .freeze)
        #expect(KeyMap.action(chars: "p", keyCode: 35, modifiers: []) == nil)        // panic needs ⇧
        #expect(KeyMap.action(chars: "P", keyCode: 35, modifiers: [.shift]) == .panic)
        #expect(KeyMap.action(chars: "\u{1b}", keyCode: 53, modifiers: []) == nil)   // Esc is NOT panic
        #expect(KeyMap.action(chars: " ", keyCode: 49, modifiers: []) == .tap)
        #expect(KeyMap.action(chars: "", keyCode: KeyMap.rightArrow, modifiers: []) == .nextScene)
        #expect(KeyMap.action(chars: "s", keyCode: 1, modifiers: [.command, .shift]) == .showModeToggle)
        #expect(KeyMap.action(chars: "s", keyCode: 1, modifiers: [.command]) == nil)
        #expect(KeyMap.action(chars: "q", keyCode: 12, modifiers: [.command]) == nil)   // ⌘Q passes through
        #expect(KeyMap.action(chars: "a", keyCode: 0, modifiers: []) == .autoPilotToggle)
        #expect(KeyMap.action(chars: "[", keyCode: 33, modifiers: []) == .nudge(ms: -10))
    }
}

@Suite struct DisplaySelectionTests {
    let builtin = DisplayInfo(uuid: "B", name: "Built-in Retina Display", isBuiltin: true, frame: CGRect(x: 0, y: 0, width: 1512, height: 982))
    let benq = DisplayInfo(uuid: "P1", name: "BenQ", isBuiltin: false, frame: CGRect(x: 1512, y: 0, width: 1920, height: 1080))
    let tv = DisplayInfo(uuid: "T1", name: "Samsung TV", isBuiltin: false, frame: CGRect(x: 3432, y: 0, width: 1920, height: 1080))

    @Test func preferredByUUID() {
        #expect(DisplaySelection.choose(preferredUUID: "T1", builtinTestWindow: false, displays: [builtin, benq, tv]) == .fullscreen(tv))
    }
    @Test func missingPreferredFallsBackToFirstExternal() {
        #expect(DisplaySelection.choose(preferredUUID: "GONE", builtinTestWindow: false, displays: [builtin, tv, benq]) == .fullscreen(benq))
        #expect(DisplaySelection.choose(preferredUUID: nil, builtinTestWindow: false, displays: [builtin, tv]) == .fullscreen(tv))
    }
    @Test func neverCoversOperatorScreenAutomatically() {
        #expect(DisplaySelection.choose(preferredUUID: "P1", builtinTestWindow: false, displays: [builtin]) == .none)
        #expect(DisplaySelection.choose(preferredUUID: "B", builtinTestWindow: false, displays: [builtin]) == .none)
        #expect(DisplaySelection.choose(preferredUUID: "B", builtinTestWindow: true, displays: [builtin]) == .testWindow(builtin))
        #expect(DisplaySelection.choose(preferredUUID: "P1", builtinTestWindow: true, displays: [builtin]) == .testWindow(builtin))
    }
    @Test func externalAlwaysBeatsTestWindow() {
        #expect(DisplaySelection.choose(preferredUUID: "B", builtinTestWindow: true, displays: [builtin, benq]) == .fullscreen(benq))
        #expect(DisplaySelection.choose(preferredUUID: nil, builtinTestWindow: true, displays: [builtin, tv]) == .fullscreen(tv))
    }
    @Test func hideImmediatelyWhenPlacedDisplayVanishes() {
        #expect(DisplaySelection.mustHideNow(placed: .fullscreen(benq), currentUUIDs: ["B"]))
        #expect(!DisplaySelection.mustHideNow(placed: .fullscreen(benq), currentUUIDs: ["B", "P1"]))
        #expect(!DisplaySelection.mustHideNow(placed: .none, currentUUIDs: []))
        #expect(DisplaySelection.mustHideNow(placed: .testWindow(builtin), currentUUIDs: ["P1"]))
    }
    @Test func testWindowFlagIsNeverPersisted() throws {
        var f = ShowFile()
        f.output = OutputSettings(displayUUID: "P1", displayName: "BenQ", builtinTestWindow: true)
        let json = String(decoding: try ShowStore.encode(f), as: UTF8.self)
        #expect(!json.contains("builtinTestWindow"))
        let back = try JSONDecoder().decode(ShowFile.self, from: Data(json.utf8))
        #expect(back.output.builtinTestWindow == false)
        #expect(back.output.displayUUID == "P1")
    }
    @Test func unplugReplugTransitions() {
        let on = DisplaySelection.choose(preferredUUID: "P1", builtinTestWindow: false, displays: [builtin, benq])
        let off = DisplaySelection.choose(preferredUUID: "P1", builtinTestWindow: false, displays: [builtin])
        #expect(DisplaySelection.transition(from: on, to: off) == .hide)
        #expect(DisplaySelection.transition(from: off, to: on) == .show)
        var moved = benq; moved.frame.size = CGSize(width: 3840, height: 2160)
        #expect(DisplaySelection.transition(from: on, to: .fullscreen(moved)) == .reattach)
        #expect(DisplaySelection.transition(from: on, to: .fullscreen(tv)) == .move)
        #expect(DisplaySelection.transition(from: on, to: on) == .nothing)
    }
}

@Suite struct ChecklistAndStatusTests {
    func inputs() -> ChecklistInputs {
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

    @Test func allGreenIsReady() {
        let items = Checklist.evaluate(inputs())
        #expect(Checklist.isReady(items))
        #expect(items.filter { !$0.optional }.allSatisfy { $0.state == .ok })
    }

    @Test func permissionNeedsLiveLevelProof() {
        var i = inputs(); i.maxTapLevelDBFS = -120; i.audio.status = .startBlocked
        let p = Checklist.evaluate(i).first { $0.id == .audioPermission }
        #expect(p?.state == .fail)
        #expect(p?.action == .openAudioRecordingSettings)
        #expect(!Checklist.isReady(Checklist.evaluate(i)))
        // Silence is not proof of a missing permission (review U1): WARN, see PermissionSilenceTests.
        i.audio.status = .silentNoPermission
        #expect(Checklist.evaluate(i).first { $0.id == .audioPermission }?.state == .warn)
        i.audio.status = .targetNotRunning
        #expect(Checklist.evaluate(i).first { $0.id == .audioPermission }?.state == .warn)
    }

    func item(_ i: ChecklistInputs, _ id: ChecklistItem.ID, profile: RigKind = .rekordbox) -> ChecklistItem? {
        Checklist.evaluate(i, profile: profile).first { $0.id == id }
    }

    @Test func rekordboxProfileHasNoLinkItems() {
        var i = inputs(); i.clock.linkPeers = 0
        let ids = Checklist.evaluate(i).map(\.id)
        #expect(!ids.contains(.abletonLink))
        #expect(!ids.contains(.localNetwork))
        #expect(ids.contains(.flx4))
        #expect(ids.contains(.rekordboxPlaying))
        #expect(ids.contains(.beatLocked))
        #expect(!Checklist.evaluate(i).contains { $0.detail.contains("LINK") || $0.detail.contains("Link") })
    }

    @Test func rekordboxPlaying() {
        var i = inputs()
        #expect(item(i, .rekordboxPlaying)?.state == .ok)
        // On the backup input (tap silent, fallback delivering) the music is still playing.
        var f = i; f.audio.status = .silentNoPermission; f.audio.active = .input; f.audio.fallbackStatus = .running
        #expect(item(f, .rekordboxPlaying)?.state == .ok)
        i.audio.silent = true; i.audio.levelDBFS = -120
        #expect(item(i, .rekordboxPlaying)?.state == .warn)        // open, not playing yet
        #expect(Checklist.isReady(Checklist.evaluate(i)))
        i.rekordboxRunning = false
        #expect(item(i, .rekordboxPlaying)?.state == .fail)
        #expect(item(i, .rekordboxPlaying)?.detail == "Start rekordbox in PERFORMANCE mode, playing through the DDJ-FLX4")
    }

    @Test func beatLocked() {
        var i = inputs()
        #expect(item(i, .beatLocked)?.state == .ok)
        // Not playing yet: pending (info), never fail.
        i.audio.silent = true; i.audio.levelDBFS = -120; i.clock.source = .freeRun; i.clock.locked = false
        #expect(item(i, .beatLocked)?.state == .info)
        #expect(item(i, .beatLocked)?.detail == "Waiting for music")
        #expect(Checklist.isReady(Checklist.evaluate(i)))
        // Playing, audio source but still slewing on.
        i.audio.silent = false; i.audio.levelDBFS = -25; i.clock.source = .audio
        #expect(item(i, .beatLocked)?.state == .warn)
        // Playing, coasting (internal clock).
        i.clock.source = .freeRun; i.clock.coasting = true; i.clock.coastingSeconds = 5
        #expect(item(i, .beatLocked)?.state == .warn)
        // Locked on Link doesn't count in the rekordbox profile.
        i.clock.source = .link; i.clock.locked = true; i.clock.coasting = false
        #expect(item(i, .beatLocked)?.state == .warn)
    }

    @Test func abletonHookKeepsLinkItems() {
        var i = inputs(); i.clock.linkPeers = 0
        #expect(item(i, .abletonLink, profile: .ableton)?.state == .warn)
        #expect(item(i, .localNetwork, profile: .ableton)?.action == .openLocalNetworkSettings)
        #expect(item(i, .beatLocked, profile: .ableton) == nil)
        i.clock.linkPeers = 2
        #expect(item(i, .abletonLink, profile: .ableton)?.state == .ok)
    }

    @Test func batteryOutputFLX4() {
        var i = inputs(); i.onACPower = false; i.output = .none; i.flx4MIDIPresent = false; i.audio.status = .deviceMissing
        let items = Checklist.evaluate(i)
        #expect(items.first { $0.id == .power }?.state == .fail)
        #expect(items.first { $0.id == .output }?.state == .fail)
        #expect(items.first { $0.id == .flx4 }?.state == .fail)
    }

    @Test func backupIsOptional() {
        var i = inputs(); i.audio.fallbackEnabled = true; i.audio.fallbackStatus = .notConfigured
        let items = Checklist.evaluate(i)
        #expect(items.first { $0.id == .backupInput }?.state == .warn)
        #expect(Checklist.isReady(items))
    }

    @Test func audioHealthMapping() {
        var a = AudioInputSnapshot()
        a.status = .startBlocked; #expect(StatusLogic.audioHealth(a) == .startBlocked)
        a.status = .silentNoPermission; #expect(StatusLogic.audioHealth(a) == .noPermission)
        a.status = .running; a.primarySilent = true; #expect(StatusLogic.audioHealth(a) == .silent)
        a.primarySilent = false; #expect(StatusLogic.audioHealth(a) == .ok)
        a.heartbeatAge = 5; #expect(StatusLogic.audioHealth(a) == .wedged)
        a.heartbeatAge = 1; a.status = .deviceMissing; #expect(StatusLogic.audioHealth(a) == .flx4Missing)
        a.status = .running; a.active = .input; a.fallbackStatus = .running; #expect(StatusLogic.audioHealth(a) == .onFallback)
        a.readerMissing = true; #expect(StatusLogic.audioHealth(a) == .noReader)
    }

    @Test func captureHealth() {
        var a = AudioInputSnapshot()
        #expect(!StatusLogic.captureHealthy(a))
        a.status = .running; a.active = .tap; a.heartbeatAge = 1
        #expect(StatusLogic.captureHealthy(a))
        a.primarySilent = true
        #expect(StatusLogic.captureHealthy(a))          // healthy capture, rekordbox paused = real silence
        a.status = .silentNoPermission
        #expect(!StatusLogic.captureHealthy(a))
        a.active = .input; a.fallbackStatus = .running
        #expect(StatusLogic.captureHealthy(a))
        a.heartbeatAge = 10
        #expect(!StatusLogic.captureHealthy(a))
    }

    func clock(_ src: ClockSource, bpm: Double = 175, locked: Bool = false, coast: Double? = nil) -> ClockState {
        var c = ClockState(); c.source = src; c.bpm = bpm; c.locked = locked
        if let coast { c.coasting = true; c.coastingSeconds = coast }
        return c
    }

    @Test func clockLocked() {
        let l = StatusLogic.clockLine(clock(.audio, locked: true), stale: false)
        #expect(l == StatusLine(severity: .ok, text: "AUDIO 175.0 BPM"))
        #expect(StatusLogic.clockBadge(clock(.audio, locked: true)) == "AUDIO")
    }

    @Test func clockLocking() {
        let l = StatusLogic.clockLine(clock(.audio), stale: false)
        #expect(l == StatusLine(severity: .info, text: "AUDIO 175.0 BPM (locking)"))
    }

    @Test func clockCoastingShortIsInfo() {
        let c = clock(.freeRun, coast: 12.4)
        #expect(StatusLogic.clockLine(c, stale: false) == StatusLine(severity: .info, text: "Coasting 12 s at 175 BPM"))
        #expect(StatusLogic.clockBadge(c) == "COAST")
        // The arbiter flags audioSilent while coasting after the music stops: the coast line wins.
        var s = c; s.warning = .audioSilent
        #expect(StatusLogic.clockLine(s, stale: false).text == "Coasting 12 s at 175 BPM")
        #expect(StatusLogic.clockLine(s, stale: false).severity == .info)
    }

    @Test func clockCoastingWithDeadCaptureWarns() {
        var s = clock(.freeRun, coast: 12.4); s.warning = .audioSilent
        // Healthy capture: a normal breakdown stays info.
        #expect(StatusLogic.clockLine(s, stale: false, captureHealthy: true)
                == StatusLine(severity: .info, text: "Coasting 12 s at 175 BPM"))
        // Dead tap within the first 60 s: warning, cause on the clock line.
        #expect(StatusLogic.clockLine(s, stale: false, captureHealthy: false)
                == StatusLine(severity: .warn, text: "Coasting 12 s at 175 BPM — audio lost"))
        // Past 60 s the cause is still known, so it beats the generic "music stopped or tap lost?" text.
        var long = clock(.freeRun, coast: 75); long.warning = .audioSilent
        #expect(StatusLogic.clockLine(long, stale: false, captureHealthy: false).text == "Coasting 75 s at 175 BPM — audio lost")
        // Unhealthy capture but no audioSilent warning: unchanged.
        #expect(StatusLogic.clockLine(clock(.freeRun, coast: 12.4), stale: false, captureHealthy: false).severity == .info)
    }

    @Test func clockCoastingLongIsWarn() {
        let l = StatusLogic.clockLine(clock(.freeRun, coast: 75), stale: false)
        #expect(l.severity == .warn)
        #expect(l.text.hasPrefix("Coasting 75 s at 175 BPM"))
        #expect(StatusLogic.clockLine(clock(.freeRun, coast: 59.9), stale: false).severity == .info)
        #expect(StatusLogic.clockLine(clock(.freeRun, coast: .nan), stale: false).severity == .info)
        #expect(StatusLogic.clockLine(clock(.freeRun, coast: .infinity), stale: false).severity == .warn)
    }

    @Test func clockInternal() {
        let c = clock(.freeRun)
        #expect(StatusLogic.clockLine(c, stale: false) == StatusLine(severity: .warn, text: "Internal clock"))
        #expect(StatusLogic.clockBadge(c) == "INTERNAL")
    }

    @Test func clockNoLinkTextsInRekordbox() {
        var c = clock(.audio, locked: true)
        c.warning = .noLinkPeers
        #expect(StatusLogic.clockLine(c, stale: false).text == "AUDIO 175.0 BPM")
        c.warning = .linkAudioMismatch
        #expect(StatusLogic.clockLine(c, stale: false).text == "AUDIO 175.0 BPM")
        c.warning = .noLinkPeers; c.source = .link
        #expect(StatusLogic.clockLine(c, stale: false, profile: .ableton).severity == .warn)
        #expect(!StatusLogic.clockLine(c, stale: false, profile: .ableton).text.contains("rekordbox"))
    }

    @Test func lockDebounceNeedsOneSecondToLock() {
        var d = LockDebouncer()
        var c = clock(.audio, locked: true)
        do { let r = d.update(c, now: 10.0); #expect(!r) }
        do { let r = d.update(c, now: 10.5); #expect(!r) }
        do { let r = d.update(c, now: 11.0); #expect(r) }
        #expect(d.applied(to: c).locked)
        // Raw unlocked by applied() while debounced still locked:
        c.locked = false
        #expect(d.applied(to: c).locked)
    }

    @Test func lockDebounceIgnoresFlickerDuringRamp() {
        var d = LockDebouncer()
        var c = clock(.audio, locked: true)
        d.update(c, now: 0); d.update(c, now: 1.0)
        #expect(d.locked)
        // Flicker every 0.3 s during a tempo ramp: stays locked.
        var t = 1.0
        for i in 0..<20 {
            t += 0.3; c.locked = i % 2 == 1
            do { let r = d.update(c, now: t); #expect(r) }
        }
        // Unlocked for a full second: drops.
        c.locked = false
        d.update(c, now: t + 0.1)
        do { let r = d.update(c, now: t + 0.6); #expect(r) }
        do { let r = d.update(c, now: t + 1.1); #expect(!r) }
        // And a locked blip shorter than 1 s doesn't re-lock.
        c.locked = true; d.update(c, now: t + 1.2)
        c.locked = false; do { let r = d.update(c, now: t + 1.9); #expect(!r) }
        c.locked = true; do { let r = d.update(c, now: t + 2.0); #expect(!r) }
    }

    @Test func lockDebounceDropsAtOnceWhenCoasting() {
        var d = LockDebouncer()
        let c = clock(.audio, locked: true)
        d.update(c, now: 0); d.update(c, now: 1)
        #expect(d.locked)
        do { let r = d.update(clock(.freeRun, coast: 0.1), now: 1.1); #expect(!r) }
        // Time going backwards restarts the hold instead of flipping.
        var e = LockDebouncer()
        e.update(c, now: 5); do { let r = e.update(c, now: 3); #expect(!r) }; do { let r = e.update(c, now: 3.5); #expect(!r) }; do { let r = e.update(c, now: 4.0); #expect(r) }
        var f = LockDebouncer()
        do { let r = f.update(c, now: .nan); #expect(!r) }   // bad time never flips the state
    }

    @Test func debouncedLockDrivesStatusAndChecklist() {
        var d = LockDebouncer()
        let raw = clock(.audio, locked: true)
        d.update(raw, now: 0)
        #expect(StatusLogic.clockLine(d.applied(to: raw), stale: false).text == "AUDIO 175.0 BPM (locking)")
        d.update(raw, now: 1.2)
        #expect(StatusLogic.clockLine(d.applied(to: raw), stale: false).text == "AUDIO 175.0 BPM")
        var i = inputs(); i.clock = d.applied(to: raw)
        #expect(item(i, .beatLocked)?.state == .ok)
    }

    func entry(_ b: EntryBlock, secs: Double = 0, pending: TempoPendingKind = .none, debounced: Bool = true) -> ClockEntryStatus {
        let raw = ClockEntryRaw(block: b, blockedSeconds: secs, tempoPending: pending)
        return ClockEntryStatus(reason: debounced ? LockingReason.from(raw) : nil, raw: raw)
    }

    @Test func kickStuckWarnsAfterEightSeconds() {
        let c = clock(.freeRun)
        let stuck = StatusLogic.clockLine(c, stale: false, entry: entry(.kick, secs: 8.5))
        #expect(stuck == StatusLine(severity: .warn, text: "Beat found but not confirmed — tap to sync"))
        // Also over a coast (beat back after a breakdown but kicks not confirmed).
        #expect(StatusLogic.clockLine(clock(.freeRun, coast: 20), stale: false, entry: entry(.kick, secs: 9)).text
                == "Beat found but not confirmed — tap to sync")
        // Under 8 s: just locking, at the severity of the underlying line.
        let early = StatusLogic.clockLine(c, stale: false, entry: entry(.kick, secs: 3))
        #expect(early.text == "Internal clock (locking: confirming kicks)")
        // Other blocks never produce the kick text.
        #expect(StatusLogic.clockLine(c, stale: false, entry: entry(.grid, secs: 30)).text == "Internal clock (locking: new beat grid)")
        #expect(StatusLogic.clockLine(c, stale: false, entry: entry(.kick, secs: .nan)).text != "Beat found but not confirmed — tap to sync")
        // Never shown while audio already drives the clock.
        #expect(StatusLogic.clockLine(clock(.audio, locked: true), stale: false, entry: entry(.kick, secs: 20)).text == "AUDIO 175.0 BPM")
    }

    @Test func lockingReasonTexts() {
        #expect(StatusLogic.clockLine(clock(.audio), stale: false, entry: entry(.none, pending: .step))
                == StatusLine(severity: .info, text: "AUDIO 175.0 BPM (locking: tempo change)"))
        #expect(StatusLogic.clockLine(clock(.audio), stale: false, entry: entry(.none, pending: .octave)).text
                == "AUDIO 175.0 BPM (locking: double/half tempo)")
        #expect(StatusLogic.clockLine(clock(.freeRun, coast: 5), stale: false, entry: entry(.kick, secs: 2))
                == StatusLine(severity: .info, text: "Coasting 5 s at 175 BPM (locking: confirming kicks)"))
        // Not-yet-debounced reason: plain text.
        #expect(StatusLogic.clockLine(clock(.audio), stale: false, entry: entry(.none, pending: .step, debounced: false)).text
                == "AUDIO 175.0 BPM (locking)")
        // No-beat blocks are not "locking".
        for b in [EntryBlock.stale, .coasting, .notLocked, .none] { #expect(LockingReason.from(ClockEntryRaw(block: b)) == nil) }
    }

    @Test func longCoastWithBeatIsNotMusicStopped() {
        for (b, word) in [(EntryBlock.step, "tempo change"), (.octave, "double/half tempo"), (.kick, "confirming kicks")] {
            let l = StatusLogic.clockLine(clock(.freeRun, coast: 75), stale: false, entry: entry(b, secs: b == .kick ? 5 : 70))
            #expect(l.severity == .warn)
            #expect(!l.text.contains("music stopped"))
            #expect(l.text.contains(word))
            #expect(l.text.hasPrefix("Coasting 75 s at 175 BPM — beat found"))
        }
        // No beat at all: the old text.
        let none = StatusLogic.clockLine(clock(.freeRun, coast: 75), stale: false, entry: entry(.stale))
        #expect(none.text == "Coasting 75 s at 175 BPM — no beat: music stopped or audio tap lost?")
    }

    @Test func reasonDebounceHoldsOneSecond() {
        var d = HoldDebouncer<LockingReason?>(nil)
        do { let r = d.update(.confirmingKicks, now: 0); #expect(r == nil) }
        do { let r = d.update(.confirmingKicks, now: 0.9); #expect(r == nil) }
        do { let r = d.update(.confirmingKicks, now: 1.0); #expect(r == .confirmingKicks) }
        // Flicker between reasons (and none) every 0.4 s: shown reason doesn't change.
        var t = 1.0
        for i in 0..<10 {
            t += 0.4
            let raw: LockingReason? = i % 2 == 0 ? .newGrid : nil
            let r = d.update(raw, now: t); #expect(r == .confirmingKicks)
        }
        // A new reason that holds 1 s replaces it.
        do { let r = d.update(.tempoChange, now: t + 0.1); #expect(r == .confirmingKicks) }
        do { let r = d.update(.tempoChange, now: t + 1.1); #expect(r == .tempoChange) }
        // Bad time never flips; time going backwards restarts the hold.
        do { let r = d.update(nil, now: .nan); #expect(r == .tempoChange) }
        do { let r = d.update(nil, now: t + 5); #expect(r == .tempoChange) }
        do { let r = d.update(nil, now: t + 4); #expect(r == .tempoChange) }
        do { let r = d.update(nil, now: t + 4.5); #expect(r == .tempoChange) }
        do { let r = d.update(nil, now: t + 5.0); #expect(r == nil) }
    }

    func tempoOnlyEntry(_ on: Bool = true, kickSecs: Double = 0) -> ClockEntryStatus {
        let raw = ClockEntryRaw(block: kickSecs > 0 ? .kick : .none, blockedSeconds: kickSecs, tempoOnly: on)
        return ClockEntryStatus(reason: LockingReason.from(raw), raw: raw, tempoOnly: on)
    }

    @Test func followTempoOnlyLineAndBadge() {
        let c = clock(.freeRun, bpm: 160)
        let e = tempoOnlyEntry()
        #expect(StatusLogic.clockLine(c, stale: false, entry: e)
                == StatusLine(severity: .warn, text: "Following tempo 160.0 BPM (beat not confirmed) — tap to sync"))
        #expect(StatusLogic.clockBadge(c, entry: e) == "TEMPO")
        // Replaces the stuck-kick line too.
        #expect(StatusLogic.clockLine(c, stale: false, entry: tempoOnlyEntry(kickSecs: 12)).text
                == "Following tempo 160.0 BPM (beat not confirmed) — tap to sync")
        // Stale still wins; coasting / audio / flag off: not tempo-only.
        #expect(StatusLogic.clockLine(c, stale: true, entry: e).text == "Clock paused (no output running)")
        #expect(StatusLogic.clockLine(clock(.freeRun, bpm: 160, coast: 5), stale: false, entry: e).text == "Coasting 5 s at 160 BPM")
        #expect(StatusLogic.clockBadge(clock(.freeRun, coast: 5), entry: e) == "COAST")
        #expect(StatusLogic.clockLine(clock(.audio, bpm: 160, locked: true), stale: false, entry: e).text == "AUDIO 160.0 BPM")
        #expect(StatusLogic.clockLine(c, stale: false, entry: tempoOnlyEntry(false)).text == "Internal clock")
        #expect(StatusLogic.clockBadge(c, entry: tempoOnlyEntry(false)) == "INTERNAL")
    }

    @Test func followTempoOnlyIsDebounced() {
        let raw = ClockEntryRaw(tempoOnly: true)
        var d = HoldDebouncer<Bool>(false)
        d.update(raw.tempoOnly, now: 0)
        // Raw flag set but not held for 1 s yet: the normal line.
        let early = ClockEntryStatus(reason: nil, raw: raw, tempoOnly: d.value)
        #expect(StatusLogic.clockLine(clock(.freeRun, bpm: 160), stale: false, entry: early).text == "Internal clock")
        d.update(true, now: 0.5); d.update(false, now: 0.7); d.update(true, now: 1.2)   // flicker: still off
        #expect(!d.value)
        d.update(true, now: 2.2)
        #expect(d.value)
        let late = ClockEntryStatus(reason: nil, raw: raw, tempoOnly: d.value)
        let l = StatusLogic.clockLine(clock(.freeRun, bpm: 160), stale: false, entry: late)
        #expect(l.severity == .warn)
        #expect(l.text.hasPrefix("Following tempo"))
        // Dropping also needs 1 s.
        d.update(false, now: 2.5); #expect(d.value)
        d.update(false, now: 3.5); #expect(!d.value)
    }

    @Test func followTempoOnlyChecklist() {
        var i = inputs()
        i.clock = clock(.freeRun, bpm: 160); i.tempoOnly = true
        let it = item(i, .beatLocked)
        #expect(it?.state == .warn)
        #expect(it?.detail == "Following tempo only — tap to sync")
        #expect(Checklist.isReady(Checklist.evaluate(i)))
        // Coasting is not tempo-only.
        i.clock = clock(.freeRun, bpm: 160, coast: 3)
        #expect(item(i, .beatLocked)?.detail != "Following tempo only — tap to sync")
        // Locked on audio wins.
        i.clock = clock(.audio, bpm: 160, locked: true)
        #expect(item(i, .beatLocked)?.state == .ok)
    }

    @Test func kickDropLineFormatting() {
        var k = KickDropStats(medianDB: 8.43, p10DB: 6.06, shapedShare: 0.9375, samples: 32,
                              shapedThresholdDB: 2.5, strongThresholdDB: 4.0)
        #expect(StatusLogic.kickDropLine(k)
                == "Kick pitch drop (all kick-band hits): median 8.4 dB · p10 6.1 dB · 94 % shaped (32) · thresholds 2.5 / 4.0 dB")
        k.samples = 0
        #expect(StatusLogic.kickDropLine(k) == "Kick pitch drop (all kick-band hits): — · thresholds 2.5 / 4.0 dB")
        // Defensive: non-finite and out-of-range values never trap.
        k = KickDropStats(medianDB: .nan, p10DB: .infinity, shapedShare: 1.7, samples: 3,
                          shapedThresholdDB: 2.5, strongThresholdDB: 4.0)
        #expect(StatusLogic.kickDropLine(k)
                == "Kick pitch drop (all kick-band hits): median — dB · p10 — dB · 100 % shaped (3) · thresholds 2.5 / 4.0 dB")
        k.shapedShare = .nan
        #expect(StatusLogic.kickDropLine(k).contains("0 % shaped (3)"))
    }

    @Test func clockStaleAndSilent() {
        #expect(StatusLogic.clockLine(clock(.audio, locked: true), stale: true).severity == .warn)
        var c = clock(.freeRun); c.warning = .audioSilent
        #expect(StatusLogic.clockLine(c, stale: false).text == "No audio for the beat tracker")
    }
}

@Suite struct MacroTests {
    @Test func neutralAtHalf() {
        let m = MasterState()
        #expect(Macros.effective(0.6, param: "kickSnap", master: m) == 0.6)
        #expect(Macros.effective(0.6, param: "speed", master: m) == 0.6)
    }
    @Test func scalesOnlyMatchingParams() {
        var m = MasterState(); m.intensity = 1; m.speed = 0
        #expect(Macros.effective(0.4, param: "glitch", master: m) == 0.8)
        #expect(Macros.effective(0.4, param: "rotateSpeed", master: m) == 0)
        #expect(Macros.effective(0.4, param: "hue", master: m) == 0.4)
        #expect(Macros.effective(0.4, param: "rotate", master: m) == 0.4)   // bipolar: untouched
        #expect(Macros.effective(1.0, param: "palette", master: m) == 1.0)
        #expect(Macros.effective(.nan, param: "glitch", master: m) == 0)
    }
}
