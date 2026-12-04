import Foundation
import Testing
import simd
@testable import VisEngine

/// Sacred Geometry's 3D logo shape (user request 2026-11-28): flash-safe at 250 BPM with kicks on every beat, at the
/// defaults and with every parameter at 1 (shape pinned to the logo), and the edge list is well formed.
@Suite(.serialized) struct SacredLogoShapeTests {
    static let logo: Float = Float(SacredGeometryScene.logoShape) / Float(SacredGeometryScene.shapeCount)

    @Test func logoEdgesWellFormed() {
        let e = SacredGeometryScene.logoEdges()
        #expect(e.count % 2 == 0 && e.count > 200)
        #expect(e.allSatisfy { $0.x.isFinite && $0.y.isFinite && $0.z.isFinite && simd_length($0) < 1.7 })
    }

    @Test(arguments: [false, true])
    func logoShapeFlashSafe(maxed: Bool) throws {
        let t = SceneContentTests()
        var o: [String: Float] = maxed ? SceneContentTests.all(SacredGeometryScene().parameters, 1) : [:]
        o["shape"] = Self.logo
        let r = try t.flashRun(scene: { SacredGeometryScene() }, effect: nil, label: "Sacred Geometry logo shape\(maxed ? " maxed" : "")",
                               sceneOverrides: o)
        #expect(r.bad == 0)
    }
}
