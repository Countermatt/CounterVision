import Foundation
import ImageIO
import Metal
import simd
import VisCore

/// Bouncing Face (user request 2026-11-30) — the DVD-player waiting-screen motion with the operator's face photos:
/// one face glides diagonally at constant speed, bounces off the frame edges, and a different face is shown at each
/// bounce (or only on a corner hit, `corners`). Faces never repeat until 20 others were shown (NoRepeatPicker).
/// `logo` mode: the artist logo (bundled `Images/idle-logo.png`), white, instead of the faces.
///
/// Photos: the SAME texture array Face on Kick loaded (`source`, one set in memory); passthrough without photos.
/// Drawn with Face on Kick's shader (`fx_face_fragment`: params 0 opacity, 4 invert; position / size / slice in the
/// uniforms). Box ≤ 20 % of the frame (`size`); the kick pulse grows its AREA by ≤ 24 % (≤ 0.248 of the frame).
/// Bounces use the un-pulsed size, so a kick near a wall never adds a bounce.
///
/// Flash safety: the face moves continuously (a pixel is covered once per pass) and only changes photo at a bounce
/// (≥ ~0.4 s apart at max speed and size); measured through the real limiter in BouncingFaceTests.
public final class BouncingFaceEffect: FXPostBase, @unchecked Sendable {
    public static let effectName = "Bouncing Face"
    /// Photo owner (Face on Kick in the same chain). Read-only on the render thread after prepare.
    private let source: FaceOnKickEffect?
    private var blank: MTLTexture?
    private let picker = NoRepeatPicker(window: FaceOnKickEffect.noRepeatCount, capacity: FaceOnKickEffect.maxPhotos)
    // Motion state (render thread): centre in centred units (x ±aspect, y ±1), unit diagonal direction.
    private var pos = SIMD2<Float>(0, 0)
    private var dir = SIMD2<Float>(0.7071, 0.7071)
    private var started = false
    private var slice = 0
    private var changes: UInt32 = 0
    private var time = 0.0, lastHitX = -10.0, lastHitY = -10.0, lastChange = -10.0
    /// Diagnostics (tests): bounces off the edges and face changes so far.
    public private(set) var bounceCount = 0
    public private(set) var changeCount = 0
    public var currentSlice: Int { slice }

    public init(source: FaceOnKickEffect?) {
        self.source = source
        super.init(name: Self.effectName, fragment: "fx_face_fragment", parameters: [
            SceneParameter("opacity", default: 1),                               // 0 (shader)
            SceneParameter("size", default: 0.5, range: 0.04...0.2),             // 1: box area (fraction of the frame)
            // 2: screen heights per second. Max 0.6 (measured 2026-11-30: at 1.5 the moving face, stacked with Invert /
            // Face on Kick / Code Rain on 16th rolls, took the flash limiter over the 25 % area — dimmed; at 0.6: 0.19).
            // (2026-11-30: range widened to 0.03–0.6 — "more range for speed")
            SceneParameter("speed", default: (0.25 - 0.03) / 0.57, range: 0.03...0.6),
            SceneParameter("corners", default: 0, range: 0...1, curve: .stepped(2)),  // 3: change only on a corner hit
            SceneParameter("invert", default: 0, range: 0...1, curve: .stepped(2)),   // 4 (shader): inverted photo
            SceneParameter("pulse", default: 0.5),                               // 5: area grows ≤ 24 % on each kick
            // 6: the artist logo (white) instead of the faces (user request 2026-11-30).
            SceneParameter("logo", default: 0, range: 0...1, curve: .stepped(2)),
        ])
    }

    override public var skippableUnderLoad: Bool { false }   // skipping would freeze the motion

    override func prepareExtra(_ context: ScenePrepareContext) throws {
        blank = FaceOnKickEffect.blankArray(context.device)
        if let (t, ext) = Self.loadLogo(device: context.device, shaderDirectory: context.shaders.directory) {
            logo = t; logoExtent = ext
        }
    }

    override func bindExtra(_ enc: MTLRenderCommandEncoder) {
        let t = logoMode ? (logo ?? blank) : (source?.photos ?? blank)
        if let t { enc.setFragmentTexture(t, index: 1) }
    }

    // Logo mode: the bundled artist logo (same file as Idle's), as a 1-slice premultiplied white array with mips.
    private var logo: MTLTexture?
    /// Half-size of the logo's drawn content as a fraction of its square (x, y): the walls use it, so the logo itself
    /// touches the edges when it bounces.
    private var logoExtent = SIMD2<Float>(1, 1)
    private var logoMode = false   // render thread: set in uniforms, read in bindExtra of the same frame
    private var hue: Float = 0.58
    /// Logo speed above which the full kick-effect stack needs the flash limiter (measured 2026-11-30, see `uniforms`).
    public static let logoStackSafeSpeed: Float = 0.2
    /// Logo-mode size: the Size slider's area × this.
    public static let logoAreaScale: Float = 0.6

    /// Loads `Images/idle-logo.png` (white-on-black mask) into a `slicePixels`² premultiplied white texture array
    /// (alpha = mask) with mips, plus its content extent. Prepare queue only. nil on any failure (logo mode → nothing).
    static func loadLogo(device: MTLDevice, shaderDirectory: URL) -> (MTLTexture, SIMD2<Float>)? {
        let url = IdleScene.logoURL(shaderDirectory: shaderDirectory)
        let S = FaceOnKickEffect.slicePixels
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let ctx = CGContext(data: nil, width: S, height: S, bitsPerComponent: 8, bytesPerRow: S,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let gray = ctx.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        ctx.setFillColor(gray: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: S, height: S))
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: S, height: S))
        var bgra = [UInt8](repeating: 0, count: S * S * 4)
        var minX = S, maxX = -1, minY = S, maxY = -1
        for y in 0..<S {
            for x in 0..<S {
                let v = gray[y * ctx.bytesPerRow + x]
                let o = (y * S + x) * 4
                bgra[o] = v; bgra[o + 1] = v; bgra[o + 2] = v; bgra[o + 3] = v
                if v > 16 { minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let d = MTLTextureDescriptor()
        d.textureType = .type2DArray
        d.pixelFormat = .bgra8Unorm
        d.width = S; d.height = S; d.arrayLength = 1
        d.mipmapLevelCount = FaceOnKickEffect.mipLevels
        d.usage = [.shaderRead]
        d.storageMode = .shared
        guard let t = device.makeTexture(descriptor: d) else { return nil }
        t.label = "bouncing face logo"
        FaceOnKickEffect.upload(bgra, to: t, slice: 0)
        // Half extents from the square's centre to the farthest content edge, as a fraction of the half side.
        let c = Float(S) / 2
        let ex = max(c - Float(minX), Float(maxX + 1) - c) / c, ey = max(c - Float(minY), Float(maxY + 1) - c) / c
        return (t, SIMD2(min(max(ex, 0.1), 1), min(max(ey, 0.1), 1)))
    }

    override func uniforms(_ c: FrameContext, _ m: FXMusic) -> U {
        logoMode = c.p(6) > 0.5
        let n = source?.loadedCount ?? 0
        if logoMode { guard logo != nil else { return U() } } else { guard n > 0, source?.photos != nil else { return U() } }
        let aspect = Float(c.renderSize.x) / Float(max(c.renderSize.y, 1))
        let kick = m.env.x.isFinite ? min(max(m.env.x, 0), 1) : 0
        // Logo mode: area × 0.6 (≤ 0.12 of the frame): its thin strokes sweep fewer pixels — flash margin in the stack
        // with the other kick effects (rt-review 2026-11-30: 0.247 → see BouncingFace / CodeRainReverse tests).
        let area = min(max(c.p(1), 0.04), 0.2) * (logoMode ? Self.logoAreaScale : 1)
        let base = (area * 4 * aspect).squareRoot()                              // un-pulsed box side
        let side = base * (1 + 0.24 * min(max(c.p(5), 0), 1) * kick).squareRoot()   // pulse on the area (rt-review m1)
        // Walls from the un-pulsed size (m2); the logo uses its drawn content's extent, so it touches the edges.
        let ext = 0.5 * base * (logoMode ? logoExtent : SIMD2<Float>(1, 1))
        let rx = max(aspect - ext.x, 0), ry = max(1 - ext.y, 0)
        if !started {
            started = true
            slice = n > 0 ? picker.pick(random: 0.37, count: n) : 0
            pos = SIMD2(rx * 0.35, -ry * 0.45)
        }
        let dt = c.dt.isFinite ? min(max(c.dt, 0), 0.1) : 0          // a stall never teleports the face
        time += dt
        // 0.03–0.6 screen heights/s for faces AND the logo (user decision 2026-11-30, accepting the trade-off): the
        // logo's thin bright strokes sweeping over a pixel are one flash each; measured (white logo, 60 % area) stacked
        // with Invert / Face on Kick / Code Rain on 16th rolls: 0.2 → 0.232 of 0.25, never dimmed; 0.3 → the limiter
        // dims 7/700 frames; 0.4 → 51/700. The limiter keeps the output safe; alone the logo never needs it.
        let speed = min(max(c.p(2), 0.03), 0.6)
        pos += dir * speed * 2 * Float(dt)        // speed in screen heights (2 units) per second
        var hitX = false, hitY = false
        // Reflect a normal overshoot; clamp to the wall when far outside (size turned up fast) instead of teleporting.
        let step = 2 * 0.6 * 0.1 as Float   // farthest one frame can move (max speed, dt ≤ 0.1 s)
        if pos.x > rx { pos.x = pos.x > rx + step ? rx : max(2 * rx - pos.x, -rx); dir.x = -abs(dir.x); hitX = true }
        else if pos.x < -rx { pos.x = pos.x < -rx - step ? -rx : min(-2 * rx - pos.x, rx); dir.x = abs(dir.x); hitX = true }
        if pos.y > ry { pos.y = pos.y > ry + step ? ry : max(2 * ry - pos.y, -ry); dir.y = -abs(dir.y); hitY = true }
        else if pos.y < -ry { pos.y = pos.y < -ry - step ? -ry : min(-2 * ry - pos.y, ry); dir.y = abs(dir.y); hitY = true }
        if hitX { lastHitX = time; bounceCount += 1 }
        if hitY { lastHitY = time; bounceCount += 1 }
        let corner = (hitX || hitY) && abs(lastHitX - lastHitY) < 0.12          // both walls within 0.12 s
        let change = c.p(3) > 0.5 ? corner : (hitX || hitY)
        if change && time - lastChange > 0.15 {                                  // a corner = one change, not two
            lastChange = time
            changes &+= 1
            changeCount += 1
            var x = changes &* 2654435761 &+ 0x9E3779B9
            x ^= x >> 16; x = x &* 0x7feb352d; x ^= x >> 15
            if n > 0 { slice = picker.pick(random: Float(x & 0xffffff) / 16_777_216, count: n) }
            hue = (hue + 0.381966).truncatingRemainder(dividingBy: 1)   // golden-ratio step: always a clearly new colour
        }
        if !pos.x.isFinite || !pos.y.isFinite { pos = .zero }
        // Logo stays white (user request 2026-11-30): no tint (b.w = 0); `hue` is kept for a possible colour option.
        return logoMode ? U(a: SIMD4(1, 0, pos.x, pos.y), b: SIMD4(0, side, 0, 0))
                        : U(a: SIMD4(1, Float(slice), pos.x, pos.y), b: SIMD4(0, side, 0, 0))
    }
}
