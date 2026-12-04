import Foundation
import Testing
import Metal
import VisCore
@testable import VisEngine

/// rt-review E1 / F1: displayed = measured. A frame the engine skips (non-owner thread / overlapping call) or
/// whose output it couldn't write must never let an unmeasured black frame through the flash limiter, and the
/// display driver must treat such frames as "not presented, not progress" (stall alarm / watchdog).
@Suite(.serialized) struct SkippedFrameLimiterTests {
    enum Interruption { case none, ownerBlack, foreign, unwrittenOutput }

    /// Full-screen strobe with 5 transitions (rise, fall, rise, fall, rise: 2.5 flashes, inside the cap of 3),
    /// then steady white. At frame 54 the interruption happens; one black frame there adds a fall + a rise =
    /// the 4th flash in 1.1 s, so the white frame after it must be dimmed — but only if the black was counted.
    /// Returns (limiter gain, mean Y) of the first owner frame after the interruption.
    static func run(_ kind: Interruption) throws -> (gain: Float, y: Float) {
        let h = try GPUHarness(internal: [32, 18], bpm: 175)
        let s = try h.prepareAndShow(SolidColorScene(SIMD4(0, 0, 0, 1)))
        for _ in 0..<30 { s.setGray(0); h.render() }        // settle on black
        for i in 0..<24 {                                    // 6-frame phases: W B W B (rise, fall, rise, fall)
            s.setGray((i / 6) % 2 == 0 ? 1 : 0)
            h.render()
        }
        s.setGray(1)                                         // 5th transition (rise), then hold white
        for _ in 0..<6 { h.render() }
        #expect(h.engine.limiterGain >= 0.9999, "the strobe alone stays inside the cap")
        switch kind {
        case .none:
            break
        case .ownerBlack:                                    // reference: a real, measured black frame
            s.setGray(0)
            h.render()
            s.setGray(1)
        case .foreign:                                       // rejected frame on another thread (cleared black)
            let engine = h.engine, host = h.hostTime(frame: h.frame)
            let gpu = UncheckedBox((h.queue, h.output))
            let info = onOtherThread { () -> FrameInfo? in
                let (queue, output) = gpu.value
                guard let cb = queue.makeCommandBuffer() else { return nil }
                let info = engine.encodeFrame(commandBuffer: cb, output: output, presentationHostTime: host)
                cb.commit(); cb.waitUntilCompleted()
                return info
            }
            let skippedInfo = try #require(info)
            #expect(skippedInfo.skipped)
            #expect(!FrameDisposition(skippedInfo).present && !FrameDisposition(skippedInfo).progress)
            #expect(h.meanY() == 0, "the skipped frame's output is black")
        case .unwrittenOutput:                               // no final pipeline for this format → black, unwritten
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: h.output.width,
                                                              height: h.output.height, mipmapped: false)
            td.usage = [.renderTarget, .shaderRead]
            td.storageMode = .private
            let other = try #require(h.device.makeTexture(descriptor: td))
            let cb = try #require(h.queue.makeCommandBuffer())
            let info = h.engine.encodeFrame(commandBuffer: cb, output: other, presentationHostTime: h.hostTime(frame: h.frame),
                                            refreshInterval: 1 / h.fps)
            cb.commit(); cb.waitUntilCompleted()
            h.frame += 1
            #expect(!info.skipped && !info.outputWritten)
            let d = FrameDisposition(info)
            #expect(!d.present && !d.progress && d.reportDropped)
        }
        h.render()
        return (h.engine.limiterGain, h.meanY())
    }

    @Test func blackFramesAreCounted() throws {
        let none = try Self.run(.none)
        let owner = try Self.run(.ownerBlack)
        let foreign = try Self.run(.foreign)
        let unwritten = try Self.run(.unwrittenOutput)
        print("[E1] gain/Y after: none \(none), owner black \(owner), foreign \(foreign), unwritten \(unwritten)")
        #expect(none.gain >= 0.9999, "control: no extra black → not dimmed")
        #expect(owner.gain < 0.5, "reference: a measured black frame makes the next rise the 4th flash")
        #expect(foreign.gain < 0.5, "a skipped (black) frame on another thread is counted by the limiter")
        #expect(unwritten.gain < 0.5, "an unwritten output is counted as black")
        #expect(foreign.y < 0.5 && unwritten.y < 0.5)
    }

    // MARK: display driver bookkeeping (pure)

    static func info(skipped: Bool, written: Bool) -> FrameInfo {
        FrameInfo(frameIndex: skipped ? .max : 7, renderSize: .zero, qualityLevel: 0, time: 0, frozen: false,
                  outputWritten: written, skipped: skipped, step: QualityGovernor.ladder[0], scaleChangePending: false)
    }

    @Test func onlyWrittenOwnerFramesArePresentedAndCounted() {
        let ok = FrameDisposition(Self.info(skipped: false, written: true))
        #expect(ok.present && ok.progress && !ok.reportDropped)
        let skipped = FrameDisposition(Self.info(skipped: true, written: false))
        #expect(!skipped.present && !skipped.progress && !skipped.reportDropped)
        let unwritten = FrameDisposition(Self.info(skipped: false, written: false))
        #expect(!unwritten.present && !unwritten.progress && unwritten.reportDropped)
    }

    /// A render thread whose frames are all rejected (wedged owner) commits command buffers at the display rate,
    /// but none is progress: the watchdog sees a stall (it used to see progress), and after 2 s the wedge rule fires.
    @Test func rejectedFramesStallTheWatchdog() {
        var wd = DisplayLinkWatchdog()
        var committed: UInt64 = 0
        var lastCommit = 0.0, lastReject = 0.0
        var actions: [DisplayLinkWatchdog.Action] = []
        var wedgedAt: Double?
        var t = 1.0
        // 1 s of good frames, then 4 s of rejected frames, at 60 Hz; watchdog ticks every 0.1 s.
        var nextTick = 1.0
        while t < 6 {
            let info = Self.info(skipped: t >= 2, written: t < 2)
            let d = FrameDisposition(info)
            if d.progress { committed += 1; lastCommit = t }
            if info.skipped { lastReject = t }
            if t >= nextTick {
                nextTick += 0.1
                let a = wd.check(committedFrames: committed, consecutiveTimeouts: 0, pingAge: nil, now: t, active: true)
                if a != .none { actions.append(a) }
                if wedgedAt == nil, RenderWedgeRule.isWedged(running: true, lastCommit: lastCommit, lastReject: lastReject, now: t) {
                    wedgedAt = t
                }
            }
            #expect(!(t < 2.4 && t - lastCommit > 0.5), "no stall while frames are presented")
            t += 1.0 / 60
        }
        #expect(actions.contains(.recreateLink), "rejected frames are not progress: the watchdog acts")
        #expect(t - lastCommit > 0.5, "stall alarm condition holds")
        let w = wedgedAt ?? 0
        #expect(w > 4 && w < 4.2, "wedged after 2 s of rejected-only frames (at \(w))")
        #expect(!RenderWedgeRule.isWedged(running: true, lastCommit: 3, lastReject: 0, now: 10), "plain stall ≠ wedge")
        #expect(!RenderWedgeRule.isWedged(running: false, lastCommit: 1, lastReject: 9.9, now: 10))
    }
}
