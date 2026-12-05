import Foundation
import Testing
import Metal
@testable import VisEngine

/// Reference frames for the Rust/wgpu port (rust/): renders `tunnel_fragment` (SceneTunnel.metal) with the
/// raw uniform values of `rust/fixtures/tunnel-cases.txt` into rgba32Float at 960×540 and writes each case as
/// raw little-endian f32 RGBA (`<dir>/<case>.f32`, top row first). Opt-in:
/// `VIS_TUNNEL_GOLDEN=/tmp/golden swift test --skip-build --scratch-path .build-shared --filter TunnelGoldenTests`,
/// then `CV_GOLDEN_DIR=/tmp/golden rust/cargo.sh test -p cv-render --test golden`.
@Suite struct TunnelGoldenTests {
    @Test func writeReferenceFrames() throws {
        guard let dir = ProcessInfo.processInfo.environment["VIS_TUNNEL_GOLDEN"] else { return }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("rust/fixtures/tunnel-cases.txt"), encoding: .utf8)
        let (w, h) = (960, 540)
        let h0 = try FXHarness(size: [w, h])
        let lib = try FXShaders.library(h0.prepareContext, "SceneTunnel.metal")
        let pso = try h0.shaders.fullscreenPipeline(library: lib, fragment: "tunnel_fragment", pixelFormat: .rgba32Float)
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: w, height: h, mipmapped: false)
        td.usage = [.renderTarget]
        td.storageMode = .shared
        let tex = try #require(h0.device.makeTexture(descriptor: td))
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        var cases = 0
        for line in text.split(separator: "\n") where !line.hasPrefix("#") && !line.isEmpty {
            let parts = line.split(separator: " ")
            let name = String(parts[0])
            var v = parts.dropFirst().compactMap { Float($0) }
            try #require(v.count == 100, "case \(name): \(v.count) values")
            let cb = try #require(h0.queue.makeCommandBuffer())
            let rp = MTLRenderPassDescriptor()
            rp.colorAttachments[0].texture = tex
            rp.colorAttachments[0].loadAction = .clear
            rp.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            rp.colorAttachments[0].storeAction = .store
            let enc = try #require(cb.makeRenderCommandEncoder(descriptor: rp))
            enc.setRenderPipelineState(pso)
            v.withUnsafeMutableBufferPointer { b in
                guard let base = b.baseAddress else { return }
                enc.setFragmentBytes(base, length: 32 * 4, index: 0)
                enc.setFragmentBytes(base + 32, length: 32 * 4, index: 1)
                enc.setFragmentBytes(base + 64, length: 24 * 4, index: 2)
                enc.setFragmentBytes(base + 88, length: 12 * 4, index: 3)
            }
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            cb.commit()
            cb.waitUntilCompleted()
            var out = [Float](repeating: 0, count: w * h * 4)
            out.withUnsafeMutableBytes { b in
                guard let p = b.baseAddress else { return }
                tex.getBytes(p, bytesPerRow: w * 16, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
            try out.withUnsafeBytes { try Data($0).write(to: URL(fileURLWithPath: "\(dir)/\(name).f32")) }
            cases += 1
        }
        #expect(cases == 4)
    }
}
