import Foundation
import Testing
@testable import Visualiser
import VisEngine

@Suite struct SlidesTests {
    func sim(enabled: Bool, chaos: Double = 0.8, energy: Double = 0.6) -> Sim {
        var p = AutoPilot(catalog: Fixtures.catalog, seed: 21, scene: "Mid")
        p.settings.chaos = chaos
        p.settings.energy = energy
        p.observeSlides(enabled: enabled, decks: ["/a", "/b", "/c"], deck: "/a", cut: .bar)
        return Sim(pilot: p)
    }

    @Test func autoPilotPicksDecksAndCutsWhenSlidesOn() {
        var s = sim(enabled: true)
        s.run(bars: 256)
        let decks = s.actions.compactMap { if case .slideDeck(let d) = $0.action { return d }; return nil }
        let cuts = s.actions.compactMap { if case .slideCut(let c) = $0.action { return c }; return nil }
        #expect(!decks.isEmpty)
        #expect(!cuts.isEmpty)
        #expect(Set(decks).isSubset(of: ["/a", "/b", "/c"]))
        // Auto-pilot never picks ¼-beat cuts.
        #expect(!cuts.contains(.quarterBeat))
    }

    @Test func nothingWhenSlidesOffOrManual() {
        var off = sim(enabled: false)
        off.run(bars: 256)
        #expect(!off.actions.contains { if case .slideDeck = $0.action { return true }; if case .slideCut = $0.action { return true }; return false })
        var manual = sim(enabled: true)
        manual.pilot.settings.overrideTimeoutBars = 0
        manual.pilot.touch(.slides, beat: 0, quantum: 4)
        manual.run(bars: 256)
        #expect(!manual.actions.contains { if case .slideDeck = $0.action { return true }; if case .slideCut = $0.action { return true }; return false })
    }

    @Test func cutPolicyFollowsEnergy() {
        #expect(SlidePolicy.autoCuts(energy: 0.1, chaos: 1).allSatisfy { $0.rawValue >= SlideCut.twoBeats.rawValue })
        #expect(SlidePolicy.autoCuts(energy: 0.95, chaos: 0.2) == [.beat])
        #expect(SlidePolicy.autoCuts(energy: 0.95, chaos: 0.9).contains(.halfBeat))
    }

    @Test func cutRawValuesMatchEngine() {
        for c in SlideCut.allCases { #expect(SlideCutMode(rawValue: c.rawValue) != nil) }
        #expect(SlideCut.allCases.count == SlideCutMode.allCases.count)
        #expect(SlideCut.phrase.normalized == 1)
    }

    @Test func slidesPersistAndUnknownDeckIsDropped() throws {
        var f = ShowFile()
        f.decks = [DeckRef(path: "/clips/acid", name: "acid")]
        var live = LiveState(scene: "Mid")
        live.slides.enabled = true
        live.slides.deck = "/clips/acid"
        live.slides.cut = .twoBeats
        live.slides.mix = .add
        f.capture(live)
        let data = try ShowStore.encode(f)
        let back = try JSONDecoder().decode(ShowFile.self, from: data)
        #expect(back.liveState(catalog: Fixtures.catalog).slides == live.slides)
        var gone = back
        gone.decks = []
        #expect(gone.liveState(catalog: Fixtures.catalog).slides.deck == nil)
    }
}
