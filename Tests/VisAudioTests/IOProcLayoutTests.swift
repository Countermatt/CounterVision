import Foundation
import Testing
import CoreAudio
@testable import VisAudio

// Review A2: the IO proc reaches `mBuffers` through layout constants, not a KeyPath.
@Suite struct IOProcLayoutTests {
    @Test func buffersOffsetMatchesKeyPathOffset() {
        #expect(ChannelRouter.buffersOffset == MemoryLayout<AudioBufferList>.offset(of: \AudioBufferList.mBuffers))
    }
}
