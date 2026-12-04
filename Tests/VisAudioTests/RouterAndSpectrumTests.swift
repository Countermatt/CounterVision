import Foundation
import Testing
import CoreAudio
@testable import VisAudio
import VisCore

/// Builds an AudioBufferList with the given buffers; each buffer = (channels, per-channel DC values).
private func withABL(_ layout: [[Float]], frames: Int, _ body: (UnsafePointer<AudioBufferList>) -> Void) {
    let abl = AudioBufferList.allocate(maximumBuffers: layout.count)
    var storage: [UnsafeMutablePointer<Float>] = []
    for (b, chans) in layout.enumerated() {
        let nc = chans.count
        let p = UnsafeMutablePointer<Float>.allocate(capacity: frames * nc)
        for f in 0..<frames { for c in 0..<nc { p[f * nc + c] = chans[c] + Float(f) * 0 } }
        storage.append(p)
        abl[b] = AudioBuffer(mNumberChannels: UInt32(nc), mDataByteSize: UInt32(frames * nc * 4), mData: p)
    }
    body(UnsafePointer(abl.unsafeMutablePointer))
    storage.forEach { $0.deallocate() }
    free(abl.unsafeMutablePointer)
}

@Suite struct ChannelRouterTests {
    // Aggregate layout seen with the FLX4: device inputs first (devIn1/2), then the tap's 4 channels.
    // T1/T2 = master (use), T3/T4 = headphone cue (never use).
    let devIn: [Float] = [1.5, 2.5]   // distinct in-range values (router clamps to ±4)
    let tap: [Float] = [0.25, 0.75, 3, 3.5]

    @Test func tapMasterFromInterleavedBuffers() {
        var out = [Float](repeating: -1, count: 64)
        withABL([devIn, tap], frames: 32) { abl in
            #expect(ChannelRouter.channelCount(abl) == 6)
            let n = ChannelRouter.downmix(abl, selection: .tapMaster(tapChannelCount: 4), into: &out, capacity: 64)
            #expect(n == 32)
        }
        #expect(out[0..<32].allSatisfy { $0 == 0.5 })   // (T1 + T2) / 2
        #expect(out[0..<32].allSatisfy { $0 < 1 })   // no cue, no device input leaked in
    }

    @Test func tapMasterFromMonoBuffers() {
        var out = [Float](repeating: -1, count: 64)
        withABL([[1.5], [2.5], [0.25], [0.75], [3], [3.5]], frames: 16) { abl in
            let n = ChannelRouter.downmix(abl, selection: .tapMaster(tapChannelCount: 4), into: &out, capacity: 64)
            #expect(n == 16)
        }
        #expect(out[0..<16].allSatisfy { $0 == 0.5 })
    }

    @Test func tapWithoutDeviceInputs() {
        var out = [Float](repeating: -1, count: 64)
        withABL([tap], frames: 8) { abl in
            _ = ChannelRouter.downmix(abl, selection: .tapMaster(tapChannelCount: 4), into: &out, capacity: 64)
        }
        #expect(out[0..<8].allSatisfy { $0 == 0.5 })
    }

    @Test func missingTapChannelsGiveSilenceButKeepTimeline() {
        var out = [Float](repeating: -1, count: 64)
        withABL([[7, 9]], frames: 10) { abl in
            let n = ChannelRouter.downmix(abl, selection: .tapMaster(tapChannelCount: 4), into: &out, capacity: 64)
            #expect(n == 10)
        }
        #expect(out[0..<10].allSatisfy { $0 == 0 })
    }

    @Test func deviceInputStereoAndMono() {
        var out = [Float](repeating: -1, count: 64)
        withABL([[2, 4]], frames: 8) { abl in
            _ = ChannelRouter.downmix(abl, selection: .deviceInput(), into: &out, capacity: 64)
        }
        #expect(out[0..<8].allSatisfy { $0 == 3 })
        withABL([[1.5]], frames: 8) { abl in
            _ = ChannelRouter.downmix(abl, selection: .deviceInput(), into: &out, capacity: 64)
        }
        #expect(out[0..<8].allSatisfy { $0 == 1.5 })
    }

    @Test func capacityIsRespected() {
        var out = [Float](repeating: -1, count: 8)
        withABL([devIn, tap], frames: 32) { abl in
            let n = ChannelRouter.downmix(abl, selection: .tapMaster(tapChannelCount: 4), into: &out, capacity: 8)
            #expect(n == 8)
        }
    }
}

@Suite struct SpectrumTests {
    @Test func sinePowerIsCalibrated() {
        let n = 2048
        let fft = SpectrumAnalyzer(size: n)
        for (hz, amp) in [(1000.0, Float(0.5)), (440.0, 0.1), (5000.0, 1.0)] {
            let x = (0..<n).map { amp * Float(sin(2 * .pi * hz * Double($0) / 44_100)) }
            x.withUnsafeBufferPointer { fft.analyze($0.baseAddress!) }
            var total: Float = 0
            for k in 1..<fft.bins { total += fft.power[k] }
            #expect(abs(total / (amp * amp / 2) - 1) < 0.02, "hz \(hz): \(total) vs \(amp * amp / 2)")
            var peak: Float = 0
            for k in 0..<fft.bins { peak = max(peak, fft.magnitude[k]) }
            #expect(peak > amp * 0.8 && peak < amp * 1.05, "magnitude \(peak) vs \(amp)")
        }
    }
}

@Suite struct CaptureTimelineTests {
    @Test func anchorRoundTrip() {
        let t = CaptureTimeline()
        #expect(t.anchor() == nil)
        t.publishAnchor(frames: 512, host: 1234)
        let a = t.anchor()
        #expect(a?.frames == 512 && a?.host == 1234)
    }
}
