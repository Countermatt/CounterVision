// Universal MIDI Packet stepping (review S4). Pure.
// One CoreMIDI event packet can carry several UMP messages back to back (a burst of CCs / notes with one
// timestamp). Each message is 1, 2, 3 or 4 words long depending on its type nibble, so the words must be
// walked message by message: reading only the first word dropped the rest of a burst, and walking word by
// word would read a SysEx / data tail as a note or CC.
import Foundation

enum UMPDecoder {
    /// A MIDI 1.0 channel-voice message (UMP type 0x2): status nibble (0x80…0xE0), channel, two data bytes.
    struct ChannelVoice: Equatable, Sendable {
        let status: UInt8
        let channel: UInt8
        let data1: UInt8
        let data2: UInt8
    }

    /// Words in a UMP message, from the type nibble of its first word (M2-104-UM, UMP format).
    static func wordCount(type: UInt32) -> Int {
        switch type & 0xF {
        case 0x0, 0x1, 0x2, 0x6, 0x7: 1
        case 0x3, 0x4, 0x8, 0x9, 0xA: 2
        case 0xB, 0xC: 3
        default: 4   // 0x5, 0xD, 0xE, 0xF
        }
    }

    /// Calls `body` for every MIDI 1.0 channel-voice message in `words`, in order. Other message types are
    /// skipped whole. A message cut short at the end of the packet is ignored. No allocation.
    static func forEachChannelVoice<W: Collection>(in words: W, _ body: (ChannelVoice) -> Void) where W.Element == UInt32 {
        var i = words.startIndex
        while i != words.endIndex {
            let w = words[i]
            let type = (w >> 28) & 0xF
            let n = wordCount(type: type)
            guard let next = words.index(i, offsetBy: n, limitedBy: words.endIndex) else { return }
            if type == 0x2 {
                body(ChannelVoice(status: UInt8((w >> 16) & 0xF0), channel: UInt8((w >> 16) & 0x0F),
                                  data1: UInt8((w >> 8) & 0x7F), data2: UInt8(w & 0x7F)))
            }
            i = next
        }
    }
}
