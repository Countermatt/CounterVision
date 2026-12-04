import Foundation
import ImageIO
import Metal
import VisCore

/// V11 — Idle scene for silence between sets. Slow (cycles of 1–4 minutes), dark (mean luma ~0.04),
/// driven by engine time so it keeps moving with no clock or audio. Shader: SceneIdle.metal.
/// Shows the artist logo (user request 2026-11-28) from `Images/idle-logo.png` in the VisEngine resource bundle
/// (an 8-bit mask: white = logo). If the file is missing or unreadable the scene renders without it (never fails).
/// ⚠️ Flash safety relies on "white = logo, black = empty" with a small lit area (~14 % of the image ≈ 3.6 % of the
/// screen at the default size, 7 % at the maximum). A replacement must keep that convention (an inverted image would
/// light most of the logo box).
public final class IdleScene: VisualScene, @unchecked Sendable {
    private var pso: MTLRenderPipelineState?
    private var logo: MTLTexture?
    private var blank: MTLTexture?   // bound when there is no logo (shader argument never unbound)
    private var tracker = FXMusicTracker()

    public init() {}
    public let name = "Idle"
    public let parameters: [SceneParameter] = [
        FXPalette.parameter(default: .ultraviolet),
        SceneParameter("brightness", default: 0.5, range: 0.2...1.2),
        SceneParameter("drift", default: 0.5, range: 0.25...4, curve: .exponential),
        SceneParameter("density", default: 0.5),
        SceneParameter("hue", default: 0),
        SceneParameter("logo", default: 1),                       // logo amount (0 = off)
        SceneParameter("logo size", default: 0.5, range: 0.4...0.95),  // logo height, fraction of screen height
    ]

    struct U: BitwiseCopyable { var a: SIMD4<Float>; var b: SIMD4<Float> }

    public func prepare(_ context: ScenePrepareContext) throws {
        let lib = try FXShaders.library(context, "SceneIdle.metal")
        pso = try context.shaders.fullscreenPipeline(library: lib, fragment: "idle_fragment", pixelFormat: context.pixelFormat)
        logo = Self.loadLogo(device: context.device, shaderDirectory: context.shaders.directory)
        let bd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: 1, height: 1, mipmapped: false)
        bd.usage = .shaderRead
        bd.storageMode = .shared
        blank = context.device.makeTexture(descriptor: bd)
        var zero: UInt8 = 0
        blank?.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &zero, bytesPerRow: 1)
    }

    /// Logo mask path: `<bundle resources>/Images/idle-logo.png` (sibling of the `Shaders` folder).
    static func logoURL(shaderDirectory: URL) -> URL {
        shaderDirectory.deletingLastPathComponent().appendingPathComponent("Images/idle-logo.png")
    }

    /// Loads the logo as an r8Unorm mask (prepare thread only). nil on any failure: Idle then draws no logo.
    static func loadLogo(device: MTLDevice, shaderDirectory: URL) -> MTLTexture? {
        let url = logoURL(shaderDirectory: shaderDirectory)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = img.width, h = img.height
        guard w > 0, h > 0, w <= 4096, h <= 4096,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let data = ctx.data else { return nil }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r8Unorm, width: w, height: h, mipmapped: false)
        d.usage = .shaderRead
        d.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: d) else { return nil }
        tex.label = "vis.idle.logo"
        tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: ctx.bytesPerRow)
        return tex
    }

    public func encode(into commandBuffer: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let pso, let enc = context.beginFullscreenPass(commandBuffer, target: target, label: name) else { return }
        let m = tracker.update(context)
        let t = context.time * Double(context.p(2))
        let twoPi = 2 * Double.pi
        func ph(_ period: Double) -> Float { Float(twoPi * fxMod(t / period, 1)) }
        // Bar pulse only while music is present (fades out over ~2 s of silence).
        let barPulse = Float(exp(-6 * Double(m.phase.y))) * m.env2.w
        var u = U(a: SIMD4(ph(240), ph(19), ph(97), Float(fxMod(t / 300, 1))),
                  b: SIMD4(barPulse, Float(context.quality), logo == nil ? 0 : 1, ph(11)))
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(logo ?? blank, index: 0)
        enc.setFXMusic(m)
        enc.setFragmentBytes(&u, length: MemoryLayout<U>.stride, index: 3)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}
