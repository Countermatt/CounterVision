import Foundation
import Testing
@testable import Visualiser
import VisEngine

@Suite struct AutoPilotTests {
    func pilot(seed: UInt64 = 1, energy: Double = 0.6, chaos: Double = 0.4) -> AutoPilot {
        var p = AutoPilot(catalog: Fixtures.catalog, seed: seed, scene: "Mid")
        p.settings.energy = energy
        p.settings.chaos = chaos
        return p
    }

    @Test func phraseDecisionLandsOnPhraseLineViaBarQuantize() {
        var sim = Sim(pilot: pilot(chaos: 1.0))   // chaos 1 → 8-bar phrases, changes almost always
        sim.run(bars: 8 * 6 + 1)
        let phrases = sim.events.filter { if case .phrase = $0.event { return true }; return false }
        #expect(phrases.count >= 5)
        for p in phrases {
            // Decided during the last beat before a phrase line (multiple of 32 beats).
            let line = (p.beat / 32).rounded(.up) * 32
            #expect(line - p.beat <= 1.0 + 1e-6 && line - p.beat > 0)
        }
        // Scene changes at phrases are bar-quantised, never immediate.
        let phraseScenes = sim.sceneChanges
        #expect(!phraseScenes.isEmpty)
        for s in phraseScenes { #expect(s.transition.quantize == .bar) }
    }

    @Test func nonSceneChangesLandOnThePhraseLine() {
        var sim = Sim(pilot: pilot(chaos: 1.0))   // 8-bar phrases = 32 beats
        sim.run(bars: 8 * 10 + 1)
        var count = 0
        for a in sim.actions {
            if case .scene = a.action { continue }
            count += 1
            let line = (a.beat / 32).rounded(.down) * 32
            #expect(a.beat >= line && a.beat - line < 0.2, "action at \(a.beat) not right after a phrase line")
        }
        #expect(count > 5)
    }

    @Test func deferredChangeRespectsTouchBeforeTheLine() {
        var sim = Sim(pilot: pilot(seed: 5, chaos: 1.0))
        sim.run(beats: 31.5)   // decision made at 31…32, palette change deferred
        sim.pilot.touch(.palette, beat: sim.beat, quantum: 4)
        sim.pilot.touch(.effects, beat: sim.beat, quantum: 4)
        let n = sim.actions.count
        sim.run(beats: 2)
        #expect(!sim.actions.dropFirst(n).contains { if case .palette = $0.action { return true }; if case .effects = $0.action { return true }; return false })
    }

    @Test func neverPicksCurrentSceneOrIdleWhileMusicPlays() {
        var sim = Sim(pilot: pilot(chaos: 1.0))
        sim.run(bars: 200)
        var current = "Mid"
        for s in sim.sceneChanges {
            #expect(s.name != current)
            #expect(s.name != "Idle")
            current = s.name
        }
    }

    @Test func deterministicForSameSeed() {
        var a = Sim(pilot: pilot(seed: 42)), b = Sim(pilot: pilot(seed: 42))
        a.run(bars: 128); b.run(bars: 128)
        #expect(a.actions.map(\.action) == b.actions.map(\.action))
    }

    @Test func chaosIncreasesChangeFrequency() {
        var calm = Sim(pilot: pilot(seed: 7, chaos: 0.0)), wild = Sim(pilot: pilot(seed: 7, chaos: 1.0))
        calm.run(bars: 512); wild.run(bars: 512)
        #expect(wild.sceneChanges.count > calm.sceneChanges.count * 3)
        #expect(wild.actions.count > calm.actions.count * 2)
    }

    @Test func energyDialSteersSceneChoice() {
        func meanEnergy(_ e: Double) -> Double {
            var sim = Sim(pilot: pilot(seed: 3, energy: e, chaos: 0.5))
            sim.run(bars: 1024)
            let es = sim.sceneChanges.compactMap { Fixtures.catalog.scene($0.name)?.energy }
            return es.reduce(0, +) / Double(max(es.count, 1))
        }
        let low = meanEnergy(0.0), high = meanEnergy(1.0)
        #expect(high > low + 0.2, "high \(high) low \(low)")
    }

    @Test func overrideTakesOnlyThatAspectAndReturnsAfterTimeout() {
        var p = pilot(chaos: 1.0)
        p.settings.overrideTimeoutBars = 32
        var sim = Sim(pilot: p)
        sim.run(bars: 1)
        sim.pilot.touch(.scene, beat: sim.beat, quantum: 4)
        let touchedAt = sim.beat
        #expect(!sim.pilot.isAuto(.scene))
        #expect(sim.pilot.isAuto(.palette))
        sim.run(bars: 31)
        // No scene changes while manual, but palette/FX still auto.
        #expect(sim.sceneChanges.isEmpty)
        #expect(sim.actions.contains { if case .palette = $0.action { return true }; return false })
        sim.run(bars: 2)
        #expect(sim.pilot.isAuto(.scene))
        sim.run(bars: 40)
        #expect(sim.sceneChanges.contains { $0.beat > touchedAt + 32 * 4 })
    }

    @Test func resumeButtonReturnsImmediately() {
        var sim = Sim(pilot: pilot())
        sim.pilot.touch(.palette, beat: 0, quantum: 4)
        sim.pilot.touch(.sceneParam(scene: "Mid", param: "kickSnap"), beat: 0, quantum: 4)
        #expect(sim.pilot.overrides.manualAspects.count == 2)
        sim.pilot.overrides.resumeAll()
        #expect(sim.pilot.isAuto(.palette))
        #expect(sim.pilot.overrides.manualAspects.isEmpty)
    }

    @Test func manualParamIsNotTouchedByAutoPilot() {
        var p = pilot(chaos: 1.0)
        p.settings.overrideTimeoutBars = 0   // never expires
        var sim = Sim(pilot: p)
        for s in Fixtures.catalog.scenes { for prm in s.params { sim.pilot.touch(.sceneParam(scene: s.name, param: prm.name), beat: 0, quantum: 4) } }
        sim.run(bars: 256)
        #expect(!sim.actions.contains { if case .sceneParam = $0.action { return true }; return false })
    }

    @Test func disabledAutoPilotDoesNothing() {
        var p = pilot(chaos: 1.0)
        p.settings.enabled = false
        var sim = Sim(pilot: p)
        sim.run(bars: 128)
        #expect(sim.actions.isEmpty)
    }

    @Test func dropCutsOnBeatAndRestartsPhrase() {
        var sim = Sim(pilot: pilot(seed: 9, chaos: 0.0))   // chaos 0: 32-bar phrases, few phrase changes
        sim.run(bars: 16)                // loud
        sim.low = 0.05; sim.rms = 0.05
        sim.run(bars: 4)                 // breakdown
        #expect(sim.events.contains { $0.event == .breakdown })
        let before = sim.beat
        sim.low = 0.7; sim.rms = 0.7
        sim.run(bars: 2)                 // drop
        let drops = sim.events.filter { $0.event == .drop && $0.beat > before }
        #expect(drops.count == 1)
        let cut = sim.sceneChanges.first { $0.beat >= drops[0].beat }
        #expect(cut?.transition == .cutOnBeat)
        // Phrase restarts at the drop bar: next phrase decision ~32 bars after it.
        let dropBar = (drops[0].beat / 4).rounded(.up) * 4
        #expect(sim.pilot.phraseStartBeat == dropBar)
    }

    @Test func dropDetectedFromKicksEvenWhenAGCHoldsLevel() {
        var sim = Sim(pilot: pilot(seed: 11, chaos: 0.0))
        sim.kicks = true
        sim.low = 0.5; sim.rms = 0.5          // AGC: level stays the same throughout
        sim.run(bars: 16)
        sim.kicks = false                      // breakdown: kicks stop, AGC keeps the level up
        sim.run(bars: 4)
        #expect(sim.events.contains { $0.event == .breakdown })
        sim.kicks = true
        sim.run(bars: 2)
        #expect(sim.events.contains { $0.event == .drop })
    }

    @Test func silenceGoesIdleAndSignalComesBack() {
        var sim = Sim(pilot: pilot())
        sim.run(bars: 4)
        sim.silent = true
        sim.run(beats: 6 * 175 / 60 + 4)   // > 6 s
        #expect(sim.sceneChanges.last?.name == "Idle")
        #expect(sim.events.contains { $0.event == .silence })
        sim.silent = false
        sim.run(beats: 2)
        #expect(sim.events.contains { $0.event == .signalBack })
        #expect(sim.sceneChanges.last?.name != "Idle")
    }

    @Test func deadCaptureNeverFadesToIdleAndHoldsWithoutLink() {
        var sim = Sim(pilot: pilot(chaos: 1.0))
        sim.run(bars: 4)
        let n = sim.actions.count
        sim.captureHealthy = false
        sim.silent = true                       // zeros from a dead capture
        sim.run(bars: 32)                       // > 6 s and several phrases
        #expect(sim.events.contains { $0.event == .captureLost })
        #expect(!sim.events.contains { $0.event == .silence })
        #expect(sim.actions.count == n)         // no Link peers: hold the current look entirely
        #expect(sim.pilot.inSilence == false)
    }

    @Test func deadCaptureWithLinkKeepsPhraseChangesButNoDrops() {
        var sim = Sim(pilot: pilot(chaos: 1.0))
        sim.run(bars: 4)
        sim.captureHealthy = false
        sim.linkPeers = 1
        sim.silent = true
        sim.run(bars: 64)
        #expect(!sim.events.contains { $0.event == .silence || $0.event == .breakdown || $0.event == .drop })
        #expect(sim.sceneChanges.contains { $0.beat > 16 })
        #expect(!sim.sceneChanges.contains { $0.name == "Idle" })
        sim.captureHealthy = true
        sim.silent = false
        sim.run(bars: 1)
        #expect(sim.events.contains { $0.event == .captureRestored })
    }

    @Test func confirmedSilenceFromHealthyCaptureStillGoesIdle() {
        var sim = Sim(pilot: pilot())
        sim.linkPeers = 1
        sim.run(bars: 4)
        sim.silent = true                       // capture healthy: real silence (deck stopped)
        sim.run(beats: 6 * 175 / 60 + 4)
        #expect(sim.sceneChanges.last?.name == "Idle")
    }

    @Test func multiBeatClockSkipIsOneDecision() {
        var sim = Sim(pilot: pilot(chaos: 1.0))
        sim.run(beats: 30)
        sim.beat += 7   // forward skip across the phrase line
        sim.run(beats: 1)
        let phrases = sim.events.filter { if case .phrase = $0.event { return true }; return false }
        #expect(phrases.count == 1)
    }

    @Test func nonFiniteInputIsIgnored() {
        var p = pilot()
        let r = p.step(AutoPilotInput(beat: .nan, time: 1))
        #expect(r.actions.isEmpty)
    }

    @Test func settingsDecodeLeniently() throws {
        let json = #"{"enabled":false,"energy":7,"chaos":"x","overrideTimeoutBars":-3,"phraseBars":13}"#
        let s = try JSONDecoder().decode(AutoPilotSettings.self, from: Data(json.utf8))
        #expect(s.enabled == false)
        #expect(s.energy == 1)
        #expect(s.chaos == AutoPilotSettings().chaos)
        #expect(s.overrideTimeoutBars == 0)
        #expect(s.phraseBars == 16)
    }

    @Test func phraseLengthFollowsChaos() {
        var s = AutoPilotSettings()
        s.chaos = 0.1; #expect(s.effectivePhraseBars == 32)
        s.chaos = 0.5; #expect(s.effectivePhraseBars == 16)
        s.chaos = 0.9; #expect(s.effectivePhraseBars == 8)
    }

    /// Auto-pilot pool (user request 2026-11-30): unticked scenes / FX / palettes are never picked by auto-pilot.
    @Test func excludedContentIsNeverPicked() {
        var p = pilot(seed: 7, energy: 0.8, chaos: 1.0)
        p.settings.excludedScenes = ["Wild", "Wilder"]
        p.settings.excludedEffects = ["Hard", "Harder"]
        p.settings.excludedPalettes = [0, 3]
        var sim = Sim(pilot: p)
        sim.run(bars: 8 * 30)
        var scenes = Set<String>(), fx = Set<String>(), pals = Set<Int>()
        for a in sim.actions {
            switch a.action {
            case .scene(let n, _): scenes.insert(n)
            case .effects(let e): fx.formUnion(e)
            case .palette(let i): pals.insert(i)
            default: break
            }
        }
        #expect(!scenes.isEmpty && !pals.isEmpty)
        #expect(scenes.isDisjoint(with: ["Wild", "Wilder"]), "\(scenes)")
        #expect(fx.isDisjoint(with: ["Hard", "Harder"]), "\(fx)")
        #expect(pals.isDisjoint(with: [0, 3]), "\(pals)")
    }

    /// Exclusions survive a save / load; old files without them allow everything.
    @Test func exclusionsAreSaved() throws {
        var s = AutoPilotSettings()
        s.excludedScenes = ["Glitch"]; s.excludedEffects = ["Bouncing Face"]; s.excludedPalettes = [2]
        let back = try JSONDecoder().decode(AutoPilotSettings.self, from: JSONEncoder().encode(s))
        #expect(back.excludedScenes == ["Glitch"] && back.excludedEffects == ["Bouncing Face"] && back.excludedPalettes == [2])
        let old = try JSONDecoder().decode(AutoPilotSettings.self, from: Data(#"{"energy":0.5}"#.utf8))
        #expect(old.excludedScenes.isEmpty && old.excludedEffects.isEmpty && old.excludedPalettes.isEmpty)
    }
}
