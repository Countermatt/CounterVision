import Foundation
import Testing
@testable import Visualiser
import VisAudio
import VisSync

/// Listening mode (user request 2026-11-29): visuals for music playing in a browser (Spotify Web…) or the Spotify app.
struct ListeningModeTests {
    @Test func tapsBrowsersAndSpotifyNotRekordbox() {
        let procs: [(object: UInt32, bundleID: String)] = [
            (1, "com.google.Chrome.helper"), (2, "com.apple.WebKit.GPU"), (3, "com.spotify.client.helper"),
            (4, "com.pioneerdj.rekordboxdj"), (5, "com.apple.Music"), (6, "org.mozilla.firefox"), (7, "company.thebrowser.Browser"),
        ]
        let t = CaptureMatching.targetProcesses(procs, bundlePrefixes: AudioAdapter.listeningBundlePrefixes)
        #expect(t == [1, 2, 3, 6, 7])
    }

    @Test func listeningClockIsAudioOnlyWithGeneralTempoRange() {
        let s = RigProfile.listening.clockSettings
        #expect(!s.rkbxEnabled && !s.linkDrivesClock)
        #expect(s.audioPreferredMinBPM == 90 && s.audioPreferredMaxBPM == 180)
        #expect(RigKind.listening.profile == .listening)
        #expect(RigKind.selectable == [.rekordbox, .listening])
    }

    @Test func rigIsSavedWithTheShow() {
        let url = tempDir().appendingPathComponent("show.json")
        var f = ShowFile()
        f.rig = .listening
        ShowStore(url: url).saveNow(f)
        #expect(ShowStore(url: url).load().0.rig == .listening)
        // older files without the key stay on rekordbox
        let old = tempDir().appendingPathComponent("show.json")
        try? Data(#"{"version":2}"#.utf8).write(to: old)
        #expect(ShowStore(url: old).load().0.rig == .rekordbox)
    }

    @Test func listeningChecklistHasNoControllerAndOwnWording() {
        let items = Checklist.evaluate(ChecklistInputs(), profile: .listening)
        #expect(!items.contains { $0.id == .flx4 })
        #expect(items.contains { $0.id == .rekordboxPlaying && $0.title == "Music playing" })
        #expect(AudioHealth.rekordboxNotRunning.line(.listening).text.contains("browser"))
        #expect(AudioHealth.rekordboxNotRunning.line(.rekordbox).text.contains("rekordbox"))
    }
}
