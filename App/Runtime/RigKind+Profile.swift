// Runtime adapters to VisSync types: rig choice → `RigProfile`, `ClockDiagnostics` → `ClockEntryRaw` / `RkbxRaw`.
import VisSync

extension RigKind {
    var profile: RigProfile {
        switch self {
        case .rekordbox: .rekordbox
        case .ableton: .ableton
        case .listening: .listening
        }
    }
}

extension ClockEntryRaw {
    /// Main actor (status tick): app-side mirror of the arbiter's entry diagnostics.
    init(_ d: ClockDiagnostics) {
        let block: EntryBlock = switch d.audioEntryBlocked {
        case .none: .none
        case .stale: .stale
        case .coasting: .coasting
        case .notLocked: .notLocked
        case .step: .step
        case .octave: .octave
        case .grid: .grid
        case .kick: .kick
        }
        let pending: TempoPendingKind = switch d.audioTempoPending {
        case .none: .none
        case .step: .step
        case .octave: .octave
        }
        self.init(block: block, blockedSeconds: d.audioEntryBlockedSeconds.isFinite ? max(0, d.audioEntryBlockedSeconds) : 0,
                  tempoPending: pending, tempoOnly: d.audioTempoOnly)
    }
}

extension RkbxRaw {
    /// Main actor (status tick): app-side mirror of the arbiter's rkbx_link diagnostics. Exhaustive switches (no
    /// `default`) so a new VisSync case breaks the build here. Non-finite doubles become safe values.
    init(_ d: ClockDiagnostics) {
        let block: RkbxBlockKind = switch d.rkbxBlock {
        case .none: .none
        case .disabled: .disabled
        case .notReceiving: .notReceiving
        case .portInUse: .portInUse
        case .stale: .stale
        case .badData: .badData
        case .bpmMismatch: .bpmMismatch
        case .unstable: .unstable
        case .settling: .settling
        case .verifying: .verifying
        case .disagreeTempo: .disagreeTempo
        case .disagreePhase: .disagreePhase
        }
        let receiver: RkbxReceiverKind = switch d.rkbxReceiver {
        case .off: .off
        case .listening: .listening
        case .receiving: .receiving
        case .bindFailed: .bindFailed
        }
        func fin(_ v: Double, _ fallback: Double = 0) -> Double { v.isFinite ? v : fallback }
        self.init(block: block, receiver: receiver, healthy: d.rkbxHealthy, agreeing: d.rkbxAgreeing,
                  audioReference: d.rkbxAudioReference, unverified: d.rkbxUnverified, warning: d.rkbxWarning,
                  disagreesWithAudio: d.rkbxDisagreesWithAudio,
                  packetAgeSeconds: fin(d.rkbxPacketAgeSeconds, -1), packetRateHz: max(0, fin(d.rkbxPacketRateHz)),
                  bpm: max(0, fin(d.rkbxBPM)), smoothedBPM: max(0, fin(d.rkbxSmoothedBPM)),
                  phaseErrorMs: fin(d.rkbxPhaseErrorMs), audioOffsetMs: fin(d.rkbxAudioOffsetMs),
                  masterDeck: d.rkbxMasterDeck >= 0 ? Int(d.rkbxMasterDeck) : nil, masterChanges: d.rkbxMasterChanges,
                  barAligned: d.rkbxBarAligned, port: RkbxReceiver.defaultPort)
    }
}
