import Foundation
@testable import VisEngine

/// Test-side WCAG 2.x flash definition (CLAUDE.md §1b, user decision 2026-11-16), with the EXACT thresholds:
/// general transitions ΔY ≥ 0.1 of relative luminance (linear sRGB / Rec.709) with the darker state < 0.8;
/// red transitions Δ max(0, R − G − B) ≥ 0.0625 (linear; WCAG's (R − G − B) × 320 ≥ 20) where either state is
/// saturated red, R / (R + G + B) ≥ 0.8. A flash is a pair of opposing transitions; "more than 3 flashes in a
/// second" = ≥ 7 transitions in it. The engine detects with margins (ΔY 0.09, Δq 0.05, …), so it is stricter.
/// Independent implementation (CPU, per value over time, running extremes, no hold window).
enum WCAG {
    static let deltaY: Float = 0.1
    static let darkMax: Float = 0.8
    static let deltaRed: Float = 0.0625
    static let redRatio: Float = 0.8

    /// sRGB EOTF of the 256 8-bit codes.
    static let lut: [Float] = (0..<256).map { i in linear(Float(i) / 255) }
    static func linear(_ c: Float) -> Float { c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4) }
    static func encoded(_ l: Float) -> Float { l <= 0.0031308 ? l * 12.92 : 1.055 * powf(l, 1 / 2.4) - 0.055 }
    static func Y(_ lin: SIMD3<Float>) -> Float { 0.2126 * lin.x + 0.7152 * lin.y + 0.0722 * lin.z }

    /// One value's opposing-transition tracker: `e` = running extreme since the last transition (the initial
    /// value until the first one), `d` = direction of the last transition (0 = none yet).
    struct Axis {
        var e: Float = .nan
        var d: Int8 = 0
        /// +1 rise, −1 fall, 0 none. `allowed` gates the transition (red: either state saturated).
        mutating func step(_ v: Float, delta: Float, darkMax: Float, allowed: Bool = true) -> Int {
            if e.isNaN { e = v; return 0 }
            if v > e {
                if d == 1 { e = v; return 0 }
                if v - e >= delta && e < darkMax && allowed { d = 1; e = v; return 1 }
                if d == 0 { return 0 }
            } else if v < e {
                if d == -1 { e = v; return 0 }
                if e - v >= delta && v < darkMax && allowed { d = -1; e = v; return -1 }
            }
            return 0
        }
    }

    /// One pixel: Y and red axes; one frame's transitions of both count as one.
    struct Pixel {
        var y = Axis(), q = Axis()
        var satExt = false
        mutating func step(_ lin: SIMD3<Float>) -> (transition: Bool, rise: Bool) {
            let Yv = WCAG.Y(lin)
            let Q = max(0, lin.x - lin.y - lin.z)
            let s = lin.x + lin.y + lin.z
            let sat = s > 1e-6 && lin.x >= WCAG.redRatio * s
            let a = y.step(Yv, delta: WCAG.deltaY, darkMax: WCAG.darkMax)
            let old = q.e, oldD = q.d
            let b = q.step(Q, delta: WCAG.deltaRed, darkMax: 2, allowed: satExt || sat)
            if q.e != old || q.d != oldD || old.isNaN { satExt = sat }
            return (a != 0 || b != 0, a == 1 || b == 1)
        }
    }

    /// Frames with a rise transition of a per-frame series (e.g. a region's mean relative luminance).
    static func riseFrames(_ series: [Float], delta: Float = deltaY, darkMax: Float = darkMax) -> [Int] {
        var a = Axis()
        var out: [Int] = []
        for (i, v) in series.enumerated() where a.step(v, delta: delta, darkMax: darkMax) == 1 { out.append(i) }
        return out
    }

    /// Linear RGB of output pixel `i` of a BGRA8 readback.
    @inline(__always) static func pixel(_ b: [UInt8], _ i: Int) -> SIMD3<Float> {
        SIMD3(lut[Int(b[4 * i + 2])], lut[Int(b[4 * i + 1])], lut[Int(b[4 * i])])
    }
}

extension GPUHarness {
    /// Mean relative luminance (linear) of a BGRA8 output.
    func meanY() -> Float {
        let b = bytes()
        let n = b.count / 4
        var s: Float = 0
        for i in 0..<n { s += WCAG.Y(WCAG.pixel(b, i)) }
        return s / Float(max(n, 1))
    }
    /// Mean linear max(0, R − G − B) of a BGRA8 output.
    func meanRedQ() -> Float {
        let b = bytes()
        let n = b.count / 4
        var s: Float = 0
        for i in 0..<n { let p = WCAG.pixel(b, i); s += max(0, p.x - p.y - p.z) }
        return s / Float(max(n, 1))
    }
}
