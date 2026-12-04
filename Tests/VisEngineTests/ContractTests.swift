import Foundation
import Testing
import Metal
@testable import VisEngine

@Suite struct ContractTests {
    @Test func gpuStructLayoutsMatchMSL() {
        #expect(MemoryLayout<FrameUniforms>.stride == 128)
        #expect(MemoryLayout<SceneParameterValues>.stride == 128)
        #expect(MemoryLayout<CompositeParams>.stride == 16)
        #expect(MemoryLayout<TransitionParams>.stride == 16)
        #expect(MemoryLayout<MeasureParams>.stride == 96)
        #expect(MemoryLayout<MeasureParams>.offset(of: \.deltaY) == 32)
        #expect(MemoryLayout<MeasureParams>.offset(of: \.reset) == 48)
        #expect(MemoryLayout<MeasureParams>.offset(of: \.prevGrid) == 64)
        #expect(MemoryLayout<MeasureParams>.offset(of: \.vLimit) == 72)
        #expect(MemoryLayout<MeasureParams>.offset(of: \.prevBlack) == 80)
        #expect(MemoryLayout<MeasureParams>.offset(of: \.outChanged) == 84)
        #expect(MemoryLayout<MeasureParams>.offset(of: \.outSize) == 88)
        #expect(FlashPartials.chunkStride == 136 && FlashPartials.chunks == 256 && FlashPartials.byteCount == 256 * 136 * 4)
        #expect(MemoryLayout<LimiterParams>.stride == 64)
        #expect(MemoryLayout<LimiterParams>.offset(of: \.vLimit) == 36)
        #expect(MemoryLayout<LimiterParams>.offset(of: \.updateGroupsX) == 48)
        #expect(MemoryLayout<LimiterParams>.offset(of: \.prevBlack) == 56)
        #expect(MemoryLayout<FinalParams>.stride == 32)
        #expect(MemoryLayout<FinalParams>.offset(of: \.outSize) == 8)
        #expect(MemoryLayout<FinalParams>.offset(of: \.brightness) == 16)
        #expect(MemoryLayout<FinalParams>.offset(of: \.encoded) == 24)
        #expect(MemoryLayout<FinalParams>.offset(of: \.linearContent) == 28)
        #expect(MemoryLayout<LimiterState>.offset(of: \.displayedRed) == 32)
        #expect(MemoryLayout<LimiterState>.offset(of: \.fullExtQ) == 44)
        #expect(MemoryLayout<LimiterState>.offset(of: \.flashTimes) == 48)
        #expect(MemoryLayout<LimiterState>.offset(of: \.flashedThisFrame) == 176)
        #expect(MemoryLayout<LimiterState>.offset(of: \.flaggedArea) == 180)
        #expect(MemoryLayout<LimiterState>.offset(of: \.areaFlashes) == 184)
        #expect(MemoryLayout<LimiterState>.offset(of: \.gainBin) == 188)
        #expect(MemoryLayout<LimiterState>.offset(of: \.unapproved) == 192)
        #expect(MemoryLayout<LimiterState>.offset(of: \.fullInit) == 200)
        #expect(MemoryLayout<LimiterState>.stride == 208)
    }

    @Test func bundledShadersAreFound() throws {
        let dir = try #require(ShaderLibrary.locateBundledShaders())
        for f in ["VisCommon.metal", "Engine.metal", "TestPattern.metal"] {
            #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(f).path))
        }
    }

    @Test func parameterMapping() {
        let lin = SceneParameter("a", default: 0.5, range: 2...6)
        #expect(lin.map(0.5) == 4)
        #expect(lin.map(-1) == 2)
        let ex = SceneParameter("b", default: 0, range: 1...100, curve: .exponential)
        #expect(abs(ex.map(0.5) - 10) < 1e-3)
        let st = SceneParameter("c", default: 0, range: 4...12, curve: .stepped(9))
        #expect(st.map(0.49) == 8)
        #expect(st.map(1) == 12)
    }

    @Test func quantisedStartBeats() {
        #expect(SceneTransition.cutOnBeat.startBeat(after: 3.2, quantum: 4) == 4)
        #expect(SceneTransition.cutOnBeat.startBeat(after: 4.0, quantum: 4) == 4)
        #expect(SceneTransition(.cut, quantize: .bar).startBeat(after: 4.1, quantum: 4) == 8)
        #expect(SceneTransition(.cut, quantize: .immediate).startBeat(after: 4.1, quantum: 4) == 4.1)
        #expect(SceneTransition(.cut, quantize: .beats(2)).startBeat(after: 4.1, quantum: 4) == 6)
    }

    @Test func renderRectFitsAspectAndScale() {
        #expect(RenderEngine.renderRect(output: [1920, 1080], maxInternal: [1920, 1080], scale: 1) == [1920, 1080])
        #expect(RenderEngine.renderRect(output: [3840, 2160], maxInternal: [1920, 1080], scale: 1) == [1920, 1080])
        #expect(RenderEngine.renderRect(output: [2560, 1600], maxInternal: [1920, 1080], scale: 1) == [1728, 1080])
        #expect(RenderEngine.renderRect(output: [1280, 720], maxInternal: [1920, 1080], scale: 1) == [1280, 720])
        #expect(RenderEngine.renderRect(output: [1920, 1080], maxInternal: [1920, 1080], scale: 0.5) == [960, 540])
    }

    @Test func mailboxHandsOverAndReleases() {
        final class Obj { let v: Int; init(_ v: Int) { self.v = v } }
        let m = Mailbox<Obj>()
        #expect(m.take() == nil)
        #expect(m.post(Obj(1)) == nil)
        #expect(m.post(Obj(2))?.v == 1)
        #expect(m.take()?.v == 2)
        #expect(m.isEmpty)
        weak var weakObj: Obj?
        do {
            let o = Obj(3); weakObj = o
            #expect(m.tryPost(o))
            #expect(!m.tryPost(Obj(4)))
        }
        #expect(weakObj != nil)
        _ = m.take()
        #expect(weakObj == nil)
    }
}
