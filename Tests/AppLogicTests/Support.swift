import Foundation
@testable import Visualiser
import VisCore
import VisEngine

enum Fixtures {
    static let catalog = Catalog(
        scenes: [
            SceneInfo(name: "Calm", energy: 0.1, params: [ParamInfo(name: "palette", defaultValue: 0, steps: 4),
                                                          ParamInfo(name: "speed", defaultValue: 0.5, steps: nil),
                                                          ParamInfo(name: "hue", defaultValue: 0, steps: nil)]),
            SceneInfo(name: "Mid", energy: 0.5, params: [ParamInfo(name: "palette", defaultValue: 0, steps: 4),
                                                         ParamInfo(name: "kickSnap", defaultValue: 0.7, steps: nil)]),
            SceneInfo(name: "Wild", energy: 0.95, params: [ParamInfo(name: "palette", defaultValue: 0, steps: 4),
                                                           ParamInfo(name: "glitch", defaultValue: 0.7, steps: nil)]),
            SceneInfo(name: "Wilder", energy: 0.9, params: [ParamInfo(name: "palette", defaultValue: 0, steps: 4)]),
            SceneInfo(name: "Idle", energy: 0, params: [ParamInfo(name: "palette", defaultValue: 0.33, steps: 4)]),
        ],
        effects: [
            EffectInfo(name: "Soft", energy: 0.3, params: [ParamInfo(name: "mix", defaultValue: 1, steps: nil)]),
            EffectInfo(name: "Medium", energy: 0.5, params: []),
            EffectInfo(name: "Hard", energy: 0.85, params: [ParamInfo(name: "amount", defaultValue: 0.5, steps: nil)]),
            EffectInfo(name: "Harder", energy: 0.95, params: []),
        ],
        palettes: (0..<4).map { PaletteInfo(index: $0, name: "P\($0)", energy: [0.8, 0.55, 0.3, 0.9][$0]) })
}

/// Simulated clock + music feeding an AutoPilot at 30 Hz.
struct Sim {
    var pilot: AutoPilot
    var bpm = 175.0
    var t = 0.0
    var beat = 0.0
    var low: Float = 0.6
    var rms: Float = 0.6
    var silent = false
    /// Simulated kick drum: one kick per beat while true (nil feeds no kick info).
    var kicks: Bool? = nil
    var kickCount: UInt32 = 0
    var captureHealthy = true
    var linkPeers = 0
    private var lastWholeBeat = 0.0
    var actions: [(beat: Double, action: AutoPilotAction)] = []
    var events: [(beat: Double, event: AutoPilotEvent)] = []

    init(pilot: AutoPilot, startBeat: Double = 0) { self.pilot = pilot; beat = startBeat }

    mutating func run(beats: Double) {
        let dt = 1.0 / 30
        let end = beat + beats
        while beat < end {
            t += dt
            beat += dt * bpm / 60
            if kicks == true, beat.rounded(.down) != lastWholeBeat { kickCount &+= 1 }
            lastWholeBeat = beat.rounded(.down)
            let (a, e) = pilot.step(AutoPilotInput(beat: beat, quantum: 4, bpm: bpm, time: t, low: low, rms: rms, silent: silent,
                                                   kickCount: kicks == nil ? nil : kickCount,
                                                   captureHealthy: captureHealthy, linkPeers: linkPeers))
            actions += a.map { (beat, $0) }
            events += e.map { (beat, $0) }
        }
    }
    mutating func run(bars: Double) { run(beats: bars * 4) }

    var sceneChanges: [(beat: Double, name: String, transition: SceneTransition)] {
        actions.compactMap { if case .scene(let n, let tr) = $0.action { return ($0.beat, n, tr) }; return nil }
    }
}

func tempDir() -> URL {
    let u = FileManager.default.temporaryDirectory.appendingPathComponent("AppLogicTests-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}
