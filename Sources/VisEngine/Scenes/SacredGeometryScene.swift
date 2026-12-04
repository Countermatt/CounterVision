import Foundation
import Metal
import simd
import VisCore

/// V1 — Sacred geometry / polyhedra. Wireframe 4D/3D polytopes folding through a 4D rotation (per bar,
/// half-time), multiplied into ring / nested arrangements that cut every 2 bars, with a rotation + 4D-fold
/// snap on every kick and a dim flower-of-life lattice behind. Shaders: SceneSacred.metal.
///
/// Flash safety (CLAUDE.md §1b): the wireframe and the kick ring are drawn into a scene-owned line texture and
/// composed over the slow background as a WCAG layer cap (≤ ΔY 0.07 / Δ(R − G − B) 0.04 above it), so the
/// moving lines, kick snaps and arrangement cuts never count as flashes. Owns one texture (lines) at the max
/// render size, allocated in `prepare`.
///
/// Reactivity: bar/phrase → rotation, arrangement, auto shape; kick count → snap (eased 0.15 beat);
/// kick env → scale punch + line intensity; acid → 4D wobble; rms → intensity. Silence: keeps rotating
/// on the (free-running) clock at base intensity.
public final class SacredGeometryScene: VisualScene, @unchecked Sendable {
    public static let shapeNames = ["Tesseract", "24-cell", "16-cell", "Icosahedron", "Dodecahedron", "Logo", "Auto (per 8 bars)"]
    static let shapeCount = 6   // shapes before "Auto"
    static let logoShape = 5

    // prepare-time (read-only afterwards)
    private var resolvePSO: MTLRenderPipelineState?
    private var linePSO: MTLRenderPipelineState?
    private var lineTex: MTLTexture?
    private var edgeBuffer: MTLBuffer?
    private var shapeRanges: [(start: Int, count: Int)] = []
    // render-thread state
    private var tracker = FXMusicTracker()

    public init() {}
    public let name = "Sacred Geometry"
    public let parameters: [SceneParameter] = [
        FXPalette.parameter(default: .acidNeon),
        // 0–4 polytopes, 5 the COUNTERMATT logo in 3D (user request 2026-11-28), 6 auto. Normalised 1 = auto.
        SceneParameter("shape", default: 1, range: 0...6, curve: .stepped(7)),
        SceneParameter("speed", default: 0.5, range: 0.25...4, curve: .exponential),
        SceneParameter("fold", default: 0.6),
        SceneParameter("copies", default: 0.5, range: 2...8, curve: .stepped(7)),
        SceneParameter("kickSnap", default: 0.7),
        SceneParameter("glow", default: 0.6),
        SceneParameter("lattice", default: 0.5),
        SceneParameter("acidWarp", default: 0.6),
        SceneParameter("hue", default: 0),
    ]

    struct Lines: BitwiseCopyable {
        var rot4: simd_float4x4
        var rot3: simd_float4x4
        var proj: SIMD4<Float>
        var style: SIMD4<Float>
        var layout: SIMD4<Float>
        var color: SIMD4<Float>
    }

    // MARK: 3D logo

    /// The COUNTERMATT symbol as a 3D wireframe (user request 2026-11-28): the outline (5 rings, wing edges + stripes +
    /// centre lines, rays; proportions from logo/…transparent.png in units of the disk radius) on a front and a back
    /// layer (z = ±depth), joined by struts at the ray / wing / centre-line tips and around the outer ring, so it reads as
    /// a solid badge when the 3D rotation turns it. Scaled so the ray tips sit at radius ≈ 1.57 (polytopes: 1).
    static func logoEdges() -> [SIMD4<Float>] {
        let k: Float = 1 / 1.5, depth: Float = 0.08
        var out: [SIMD4<Float>] = []
        func seg(_ a: SIMD2<Float>, _ b: SIMD2<Float>) {
            for z in [-depth, depth] {
                out.append(SIMD4(a.x * k, a.y * k, z, 0)); out.append(SIMD4(b.x * k, b.y * k, z, 0))
            }
        }
        func strut(_ a: SIMD2<Float>) {
            out.append(SIMD4(a.x * k, a.y * k, -depth, 0)); out.append(SIMD4(a.x * k, a.y * k, depth, 0))
        }
        // rings
        for r: Float in [1, 0.744, 0.562, 0.422, 0.313] {
            let n = r > 0.7 ? 48 : 32
            for i in 0..<n {
                let a0 = Float(i) / Float(n) * 2 * .pi, a1 = Float(i + 1) / Float(n) * 2 * .pi
                seg(SIMD2(r * cos(a0), r * sin(a0)), SIMD2(r * cos(a1), r * sin(a1)))
            }
        }
        for i in 0..<8 { let a = Float(i) / 8 * 2 * .pi + .pi / 8; strut(SIMD2(cos(a), sin(a))) }
        // wings (4 quadrants): outer edge, stripe edge; centre line (both sides) with a tip cap
        for sx: Float in [-1, 1] {
            for sy: Float in [-1, 1] {
                seg(SIMD2(0.891 * sx, 0.456 * sy), SIMD2(2.233 * sx, 0.171 * sy))
                seg(SIMD2(0.986 * sx, 0.168 * sy), SIMD2(2.233 * sx, 0.168 * sy))
                seg(SIMD2(1.0 * sx, 0.0285 * sy), SIMD2(2.32 * sx, 0.0285 * sy))
                strut(SIMD2(2.233 * sx, 0.171 * sy))
            }
            seg(SIMD2(2.32 * sx, 0.0285), SIMD2(2.32 * sx, -0.0285))
            strut(SIMD2(2.32 * sx, 0))
        }
        // rays: top 0 → 2.35, ±0.212 → 2.17, ±0.425 → 1.67; bottom 0 → −1.78, ±0.425 → −1.25
        let rays: [(Float, Float, Float)] = [(0, 1, 2.35), (0.212, 0.977, 2.17), (-0.212, 0.977, 2.17), (0.425, 0.905, 1.67),
                                             (-0.425, 0.905, 1.67), (0, -1, -1.78), (0.425, -0.905, -1.25), (-0.425, -0.905, -1.25)]
        for (x, y0, y1) in rays { seg(SIMD2(x, y0), SIMD2(x, y1)); strut(SIMD2(x, y1)) }
        return out
    }

    // MARK: polytopes

    static func polytopes() -> [[SIMD4<Float>]] {
        let phi: Float = (1 + 5.0.squareRoot().asFloat) / 2
        var tess: [SIMD4<Float>] = []
        for i in 0..<16 { tess.append(SIMD4((i & 1) != 0 ? 1 : -1, (i & 2) != 0 ? 1 : -1, (i & 4) != 0 ? 1 : -1, (i & 8) != 0 ? 1 : -1)) }
        var c24: [SIMD4<Float>] = []
        for a in 0..<4 { for b in (a + 1)..<4 { for sa in [Float(-1), 1] { for sb in [Float(-1), 1] {
            var v = SIMD4<Float>(repeating: 0); v[a] = sa; v[b] = sb; c24.append(v)
        } } } }
        var c16: [SIMD4<Float>] = []
        for a in 0..<4 { for s in [Float(-1), 1] { var v = SIMD4<Float>(repeating: 0); v[a] = s; c16.append(v) } }
        func cyc(_ x: Float, _ y: Float, _ z: Float) -> [SIMD4<Float>] { [SIMD4(x, y, z, 0), SIMD4(y, z, x, 0), SIMD4(z, x, y, 0)] }
        var ico: [SIMD4<Float>] = []
        for s1 in [Float(-1), 1] { for s2 in [Float(-1), 1] { ico += cyc(0, s1, s2 * phi) } }
        var dod: [SIMD4<Float>] = []
        for i in 0..<8 { dod.append(SIMD4((i & 1) != 0 ? 1 : -1, (i & 2) != 0 ? 1 : -1, (i & 4) != 0 ? 1 : -1, 0)) }
        for s1 in [Float(-1), 1] { for s2 in [Float(-1), 1] { dod += cyc(0, s1 / phi, s2 * phi) } }
        return [tess, c24, c16, ico, dod]
    }

    /// Edges = vertex pairs at the minimum distance; vertices normalised to radius 1.
    static func edges(_ verts: [SIMD4<Float>]) -> [SIMD4<Float>] {
        let r = verts.map { simd_length($0) }.max() ?? 1
        let v = verts.map { $0 / max(r, 1e-6) }
        var dmin = Float.greatestFiniteMagnitude
        for i in 0..<v.count { for j in (i + 1)..<v.count { dmin = min(dmin, simd_distance(v[i], v[j])) } }
        var out: [SIMD4<Float>] = []
        for i in 0..<v.count { for j in (i + 1)..<v.count where abs(simd_distance(v[i], v[j]) - dmin) < 1e-3 {
            out.append(v[i]); out.append(v[j])
        } }
        return out
    }

    public func prepare(_ context: ScenePrepareContext) throws {
        let lib = try FXShaders.library(context, "SceneSacred.metal")
        resolvePSO = try context.shaders.fullscreenPipeline(library: lib, fragment: "sacred_resolve_fragment", pixelFormat: context.pixelFormat)
        lineTex = try FXShaders.texture(context, label: "sacred lines")
        linePSO = try FXShaders.pipeline(context, library: lib, vertex: "sacred_line_vertex", fragment: "sacred_line_fragment", additive: true)
        var all: [SIMD4<Float>] = []
        var ranges: [(Int, Int)] = []
        for shape in Self.polytopes() {
            let e = Self.edges(shape)
            ranges.append((all.count / 2, e.count / 2))
            all += e
        }
        let logo = Self.logoEdges()
        ranges.append((all.count / 2, logo.count / 2))
        all += logo
        guard let buf = context.device.makeBuffer(bytes: all, length: all.count * MemoryLayout<SIMD4<Float>>.stride, options: .storageModeShared) else {
            throw VisEngineError.allocation("sacred edges")
        }
        buf.label = "sacred edges"
        edgeBuffer = buf
        shapeRanges = ranges
    }

    @inline(__always) static func rot(_ a: Int, _ b: Int, _ t: Float) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        let c = cos(t), s = sin(t)
        m[a][a] = c; m[b][b] = c; m[a][b] = s; m[b][a] = -s
        return m
    }

    public func encode(into commandBuffer: MTLCommandBuffer, target: MTLTexture, context: FrameContext) {
        guard let resolvePSO, let linePSO, let edgeBuffer, let lineTex, shapeRanges.count == Self.shapeCount else { return }
        let m = tracker.update(context)
        let q = max(context.clock.quantum, 1)
        let beat = context.clock.beat
        let quality = context.quality

        let speed = Double(context.p(2))
        let fold = context.p(3)
        let copiesParam = fxIndex(context.p(4), 2, 8)
        let kickSnap = context.p(5)
        let glowP = context.p(6)
        let acidWarp = context.p(8)
        let hue = context.p(9)

        // Shape: fixed, or auto per 8-bar phrase.
        let shapeParam = fxIndex(context.p(1), 0, Self.shapeCount)
        let shape = shapeParam >= Self.shapeCount ? fxIndex(m.phrase.z, 0, 63, round: false) % Self.shapeCount : shapeParam
        let range = shapeRanges[shape]

        // Arrangement cuts every 2 bars.
        let mode = (fxIndex(m.phase.z, 0, 63, round: false) / 2) % 3
        var copies: Int
        switch mode {
        case 0: copies = 2
        case 1: copies = copiesParam + 1
        default: copies = copiesParam
        }
        if quality == 0 { copies = min(copies, 3) }
        // The logo is a flat badge: one copy (mode 0, copy 0 only), no 4D fold (it warps the badge unreadable) — a true
        // 3D tumble (yaw per 8 bars, pitch sway) plus the in-plane kick snap.
        let isLogo = shape == Self.logoShape
        if isLogo { copies = 1 }
        let arrangement = isLogo ? 0 : mode

        // Bar-level rotations (exact periodic wrap in Double).
        let twoPi = 2 * Double.pi
        func turn(_ beatsPerTurn: Double) -> Float { Float(twoPi * fxMod(beat * speed / beatsPerTurn, 1)) }
        let yaw = turn(q * 8)
        let pitch = 0.45 + 0.3 * sin(turn(q * 16))
        let xw = turn(q * 4)
        let yw = turn(q * 8)
        // Kick snaps: rotate the arrangement and fold the shape through 4D; eased over 0.15 beats.
        let ease = Double(1 - pow(1 - min(max(m.snap.y / 0.15, 0), 1), 3))
        let snapCount = Double(tracker.kickSnaps)
        let snapsDone = snapCount - 1 + ease
        let stepRot = Double.pi / Double(max(copies, 2)) * Double(kickSnap)
        let snapRot = Float(fxMod(max(snapsDone, 0) * stepRot, twoPi))
        let zw = Float(fxMod(max(snapsDone, 0) * Double.pi / 8 * Double(kickSnap), twoPi))
        let acidWob = acidWarp * m.env.w
        let rot4 = isLogo ? matrix_identity_float4x4
            : Self.rot(0, 3, xw + 0.5 * acidWob * sin(m.extra.y)) * Self.rot(1, 3, yw) * Self.rot(2, 3, zw)
        let rot3 = Self.rot(0, 2, yaw) * Self.rot(1, 2, pitch)

        let kick = m.env.x
        let scale: Float = 0.56 * (1 + 0.07 * kick * kickSnap)
        let resScale = Float(context.renderSize.y) / 1080
        let glowPx: Float = quality == 0 ? 0 : glowP * 10 * resScale * (quality == 1 ? 0.5 : 1)
        let active = m.env2.w
        let intensity = (0.9 + 0.2 * m.env2.z + 0.3 * kick * kickSnap) * (0.85 + 0.15 * active) / (1 + 0.06 * Float(copies))
        let palOffset = hue + Float(fxMod(beat / q, 64)) / 16
        var L = Lines(rot4: rot4, rot3: rot3,
                      proj: SIMD4(6.0 - 4.2 * fold, 3.2, scale, Float(context.renderSize.x) / Float(max(context.renderSize.y, 1))),
                      style: SIMD4(1.15 * max(resScale, 0.5), glowPx, intensity, Float(copies)),
                      layout: SIMD4(0.62, snapRot, Float(arrangement), isLogo ? 0 : acidWob),
                      color: SIMD4(context.p(0), palOffset, kick, m.extra.y))
        var edgeCount = UInt32(range.count)

        // Pass 1: lines (+ glow), additive into the cleared line texture.
        if let enc = context.beginFullscreenPass(commandBuffer, target: lineTex, clearColor: MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0),
                                                 label: "sacred lines") {
            enc.setRenderPipelineState(linePSO)
            enc.setVertexBytes(&L, length: MemoryLayout<Lines>.stride, index: 3)
            enc.setFragmentBytes(&L, length: MemoryLayout<Lines>.stride, index: 3)
            enc.setVertexBuffer(edgeBuffer, offset: range.start * 2 * MemoryLayout<SIMD4<Float>>.stride, index: 4)
            enc.setVertexBytes(&edgeCount, length: 4, index: 5)
            enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: range.count * copies)
            enc.endEncoding()
        }
        // Pass 2: background + lines / kick ring as a flash-safe layer cap.
        guard let enc = context.beginFullscreenPass(commandBuffer, target: target, label: name) else { return }
        enc.setFXMusic(m)
        enc.setRenderPipelineState(resolvePSO)
        enc.setFragmentTexture(lineTex, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}

private extension Double {
    var asFloat: Float { Float(self) }
}
