import Foundation
import Testing
@testable import Visualiser

// Review 2026-11-30, second batch: S4 (MIDI bursts), U5 (newer show file overwritten).

// MARK: - S4: every UMP message of a packet

@Suite struct UMPDecoderTests {
    /// MIDI 1.0 channel voice word: type 0x2, group 0.
    func cv(_ status: UInt32, _ ch: UInt32, _ d1: UInt32, _ d2: UInt32) -> UInt32 {
        (0x2 << 28) | ((status | ch) << 16) | (d1 << 8) | d2
    }

    func decode(_ words: [UInt32]) -> [UMPDecoder.ChannelVoice] {
        var out: [UMPDecoder.ChannelVoice] = []
        UMPDecoder.forEachChannelVoice(in: words) { out.append($0) }
        return out
    }

    @Test func burstKeepsEveryMessage() {
        // Three CCs and a note sharing one packet (one timestamp): the old decoder kept only the first.
        let out = decode([cv(0xB0, 0, 7, 100), cv(0xB0, 1, 8, 50), cv(0x90, 9, 36, 127), cv(0xB0, 0, 10, 0)])
        #expect(out.count == 4)
        #expect(out[1] == .init(status: 0xB0, channel: 1, data1: 8, data2: 50))
        #expect(out[2] == .init(status: 0x90, channel: 9, data1: 36, data2: 127))
        #expect(out[3].data1 == 10)
    }

    @Test func multiWordMessagesAreSkippedWhole() {
        // A 2-word SysEx7 (type 0x3) whose second word looks like a CC, and a 4-word type-0x5 message whose
        // tail words look like notes: neither tail may be read as a channel-voice message.
        let fakeCC = cv(0xB0, 0, 1, 1)
        let fakeNote = cv(0x90, 0, 60, 100)
        let out = decode([0x3000_0000, fakeCC, cv(0xB0, 2, 20, 64),
                          0x5000_0000, fakeNote, fakeNote, fakeNote, cv(0x80, 3, 40, 0)])
        #expect(out == [.init(status: 0xB0, channel: 2, data1: 20, data2: 64),
                        .init(status: 0x80, channel: 3, data1: 40, data2: 0)])
    }

    @Test func truncatedMessageIsIgnored() {
        // A 2-word message cut after its first word: stop, never read past the end.
        #expect(decode([cv(0xB0, 0, 7, 1), 0x4000_0000]).count == 1)
        #expect(decode([]).isEmpty)
    }

    @Test func wordCounts() {
        for t: UInt32 in [0x0, 0x1, 0x2, 0x6, 0x7] { #expect(UMPDecoder.wordCount(type: t) == 1) }
        for t: UInt32 in [0x3, 0x4, 0x8, 0x9, 0xA] { #expect(UMPDecoder.wordCount(type: t) == 2) }
        for t: UInt32 in [0xB, 0xC] { #expect(UMPDecoder.wordCount(type: t) == 3) }
        for t: UInt32 in [0x5, 0xD, 0xE, 0xF] { #expect(UMPDecoder.wordCount(type: t) == 4) }
    }
}

// MARK: - U5: a newer-version show file is never lost

@Suite struct NewerShowFileTests {
    struct CopyFailed: Error {}

    func writeNewer(_ dir: URL) throws -> (URL, Data) {
        let url = dir.appendingPathComponent("show.json")
        let data = Data("{\"version\": \(ShowFile.currentVersion + 1), \"future\": true}".utf8)
        try data.write(to: url)
        return (url, data)
    }

    @Test func copyFailureTurnsSavingOff() throws {
        let dir = tempDir()
        let (url, original) = try writeNewer(dir)
        let store = ShowStore(url: url, debounce: 0.01, copyItem: { _, _ in throw CopyFailed() })
        let (_, outcome) = store.load()
        #expect(outcome == .newerVersion(ShowFile.currentVersion + 1, backup: nil))
        #expect(store.savingDisabled)
        // Neither the debounced auto-save nor the quit save may overwrite it.
        store.scheduleSave(ShowFile())
        Thread.sleep(forTimeInterval: 0.1)
        store.flush()
        store.saveNow(ShowFile())
        #expect(try Data(contentsOf: url) == original)
    }

    @Test func successfulCopyKeepsTheNewerFileAndSaves() throws {
        let dir = tempDir()
        let (url, original) = try writeNewer(dir)
        let store = ShowStore(url: url, debounce: 0.01)
        let (_, outcome) = store.load()
        guard case .newerVersion(_, let backup?) = outcome else { Issue.record("expected a backup"); return }
        #expect(!store.savingDisabled)
        #expect(try Data(contentsOf: URL(fileURLWithPath: backup)) == original)
        store.saveNow(ShowFile())
        #expect(store.load().1 == .loaded)
    }
}
