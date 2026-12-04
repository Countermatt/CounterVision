import Foundation
import Testing
import Metal
@testable import VisEngine

/// Idle logo (user request 2026-11-28): the bundled mask loads; a missing file gives nil (Idle runs without it).
@Suite struct IdleLogoTests {
    @Test func bundledLogoLoads() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let dir = try #require(ShaderLibrary.locateBundledShaders())
        let tex = try #require(IdleScene.loadLogo(device: device, shaderDirectory: dir))
        #expect(tex.width == 768 && tex.height == 768 && tex.pixelFormat == .r8Unorm)
        // Convention check (flash safety): mostly black, a small white logo.
        var px = [UInt8](repeating: 0, count: 768 * 768)
        tex.getBytes(&px, bytesPerRow: 768, from: MTLRegionMake2D(0, 0, 768, 768), mipmapLevel: 0)
        let lit = Double(px.filter { $0 > 128 }.count) / Double(px.count)
        #expect(lit > 0.05 && lit < 0.25, "lit fraction \(lit)")
        #expect(px[0] < 16)  // top-left corner is empty
    }

    @Test func missingLogoIsNil() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("no-such-\(UUID().uuidString)/Shaders")
        #expect(IdleScene.loadLogo(device: device, shaderDirectory: dir) == nil)
    }
}
