// S2 — Ableton Link spike.
// Joins the Link session and reports tempo / beat / phase / peers, measures the cost of
// capturing session state (it will run on the render thread), and checks beat continuity.
//
//   spike-link [--seconds 30] [--quantum 4]          follow the session (Live / rekordbox)
//   spike-link --emit 200 [--seconds 30]             act as a peer that sets the tempo (self-test)
import Foundation
import CLink
import SpikeKit

let seconds = Args.double("--seconds", 30)
let quantum = Args.double("--quantum", 4)
let emitBPM = Args.value("--emit").flatMap(Double.init)

let link = abl_link_create(emitBPM ?? 120)
abl_link_enable_start_stop_sync(link, true)
abl_link_enable(link, true)
let state = abl_link_create_session_state()

if let bpm = emitBPM {
    abl_link_capture_app_session_state(link, state)
    abl_link_set_tempo(state, bpm, abl_link_clock_micros(link))
    abl_link_commit_app_session_state(link, state)
    say("Emitting \(bpm) BPM into the Link session for \(Int(seconds)) s…")
} else {
    say("Following the Link session for \(Int(seconds)) s (quantum \(quantum)). Start Live or rekordbox (PERFORMANCE mode, LINK on).")
}

let captureCost = Stats()
var maxPeers: UInt64 = 0
var tempos = Set<Int>()
var lastBeat = -Double.infinity
var backwardJumps = 0
var biggestForwardJump = 0.0
var lastTempo = 0.0
let start = now()
var lastPrint = 0.0

// ~120 Hz sampling, like a render thread asking "what beat is it at presentation time?"
while now() - start < seconds {
    let t0 = now()
    abl_link_capture_app_session_state(link, state)
    let micros = abl_link_clock_micros(link)
    let presentAt = micros + 16_667  // pretend the frame is shown one 60 Hz frame later
    let tempo = abl_link_tempo(state)
    let beat = abl_link_beat_at_time(state, presentAt, quantum)
    let phase = abl_link_phase_at_time(state, presentAt, quantum)
    let playing = abl_link_is_playing(state)
    captureCost.add((now() - t0) * 1_000_000)  // µs

    let peers = abl_link_num_peers(link)
    maxPeers = max(maxPeers, peers)
    if peers > 0 { tempos.insert(Int(tempo.rounded())) }

    // Continuity: beat must never go backwards, except when the tempo changed (Link may realign).
    if beat < lastBeat - 1e-6 && abs(tempo - lastTempo) < 0.01 { backwardJumps += 1 }
    if lastBeat.isFinite, abs(tempo - lastTempo) < 0.01 {
        // expected advance over ~8.3 ms at this tempo, anything much bigger is a jump
        biggestForwardJump = max(biggestForwardJump, beat - lastBeat)
    }
    lastBeat = beat
    lastTempo = tempo

    if now() - lastPrint >= 0.5 {
        lastPrint = now()
        let bar = Int(phase) + 1
        let meter = String(repeating: "█", count: bar) + String(repeating: "·", count: max(0, Int(quantum) - bar))
        say(String(format: "peers %llu  tempo %7.2f BPM  beat %9.3f  phase %5.2f  %@  %@",
                   peers, tempo, beat, phase, meter, playing ? "▶︎ playing" : "■ stopped"))
    }
    Thread.sleep(forTimeInterval: 1.0 / 120)
}

say("\n— S2 results —")
say("Link session state capture cost: \(captureCost.summary(unit: "µs"))")
say("Max peers seen: \(maxPeers)   tempos seen: \(tempos.sorted())")
say(String(format: "Largest beat advance between samples: %.4f beats", biggestForwardJump))
verdict(captureCost.percentile(99) < 50, "session capture p99 < 50 µs (cheap enough for the render thread)")
verdict(backwardJumps == 0, "beat never went backwards at steady tempo (\(backwardJumps) backward jumps)")
if emitBPM == nil {
    verdict(maxPeers > 0, "found at least one Link peer (Live or rekordbox)")
}

abl_link_destroy_session_state(state)
abl_link_destroy(link)
