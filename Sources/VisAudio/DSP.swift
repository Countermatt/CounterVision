// Analysis-thread DSP primitives. All storage preallocated at init; no allocation per call.
import Accelerate

/// Real FFT of a Hann-windowed frame (vDSP DFT, setup created once).
/// `power[k]` is calibrated so that `sum(power[1...]) ≈ mean square of the (unwindowed) signal`:
/// a sine of amplitude A gives a total of A²/2.
final class SpectrumAnalyzer {
    let size: Int
    let bins: Int                     // size / 2 (bin k ↔ k · sampleRate / size; Nyquist dropped)
    private let setup: vDSP_DFT_Setup?
    private let window: UnsafeMutablePointer<Float>
    private let windowed: UnsafeMutablePointer<Float>
    private let inReal: UnsafeMutablePointer<Float>
    private let inImag: UnsafeMutablePointer<Float>
    private let outReal: UnsafeMutablePointer<Float>
    private let outImag: UnsafeMutablePointer<Float>
    /// Power per bin (calibrated, see above). Valid after `analyze`.
    let power: UnsafeMutablePointer<Float>
    /// Magnitude per bin, scaled so a full-scale sine at a bin centre reads ≈ 1. Valid after `analyze`.
    let magnitude: UnsafeMutablePointer<Float>
    private let powerScale: Float
    private let magScale: Float

    init(size: Int) {
        self.size = size
        bins = size / 2
        setup = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(size), .FORWARD)
        window = .allocate(capacity: size)
        vDSP_hann_window(window, vDSP_Length(size), Int32(vDSP_HANN_DENORM))
        windowed = .allocate(capacity: size); windowed.initialize(repeating: 0, count: size)
        inReal = .allocate(capacity: bins); inReal.initialize(repeating: 0, count: bins)
        inImag = .allocate(capacity: bins); inImag.initialize(repeating: 0, count: bins)
        outReal = .allocate(capacity: bins); outReal.initialize(repeating: 0, count: bins)
        outImag = .allocate(capacity: bins); outImag.initialize(repeating: 0, count: bins)
        power = .allocate(capacity: bins); power.initialize(repeating: 0, count: bins)
        magnitude = .allocate(capacity: bins); magnitude.initialize(repeating: 0, count: bins)
        var wSum: Float = 0, wSq: Float = 0
        vDSP_sve(window, 1, &wSum, vDSP_Length(size))
        vDSP_svesq(window, 1, &wSq, vDSP_Length(size))
        // zrop output = 2 × DFT. One-sided power of a true DFT X: 2|X|² / (N · Σw²) per bin.
        powerScale = 2 / (4 * wSq * Float(size))  // = 1 / (2 N Σw²)
        // Sine amplitude A at a bin centre: |X| = A Σw / 2 → |zrop| = A Σw.
        magScale = 1 / wSum
    }

    deinit {
        if let setup { vDSP_DFT_DestroySetup(setup) }
        window.deallocate(); windowed.deallocate()
        inReal.deallocate(); inImag.deallocate(); outReal.deallocate(); outImag.deallocate()
        power.deallocate(); magnitude.deallocate()
    }

    /// Analyses the `size` samples at `frame`.
    func analyze(_ frame: UnsafePointer<Float>) {
        guard let setup else { return }
        vDSP_vmul(frame, 1, window, 1, windowed, 1, vDSP_Length(size))
        windowed.withMemoryRebound(to: DSPComplex.self, capacity: bins) { cplx in
            var split = DSPSplitComplex(realp: inReal, imagp: inImag)
            vDSP_ctoz(cplx, 2, &split, 1, vDSP_Length(bins))
        }
        vDSP_DFT_Execute(setup, inReal, inImag, outReal, outImag)
        outImag[0] = 0  // packed Nyquist; DC kept in outReal[0]
        var split = DSPSplitComplex(realp: outReal, imagp: outImag)
        vDSP_zvmags(&split, 1, power, 1, vDSP_Length(bins))
        var ps = powerScale
        vDSP_vsmul(power, 1, &ps, power, 1, vDSP_Length(bins))
        power[0] *= 0.5  // DC is not doubled in the one-sided spectrum
        vDSP_zvabs(&split, 1, magnitude, 1, vDSP_Length(bins))
        var ms = magScale
        vDSP_vsmul(magnitude, 1, &ms, magnitude, 1, vDSP_Length(bins))
    }
}

/// Cascaded biquads (vDSP), state kept across calls.
final class BiquadFilter {
    private let setup: vDSP_biquad_Setup?
    private let delay: UnsafeMutablePointer<Float>
    private let sections: Int

    /// `coefficients`: 5 per section (b0, b1, b2, a1, a2), normalised by a0.
    init(coefficients: [Double]) {
        sections = coefficients.count / 5
        setup = coefficients.withUnsafeBufferPointer { buf in
            buf.baseAddress.flatMap { vDSP_biquad_CreateSetup($0, vDSP_Length(buf.count / 5)) }
        }
        delay = .allocate(capacity: 2 * sections + 2)
        delay.initialize(repeating: 0, count: 2 * sections + 2)
    }
    deinit {
        if let setup { vDSP_biquad_DestroySetup(setup) }
        delay.deallocate()
    }

    func process(_ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>, count: Int) {
        guard let setup else { output.update(from: input, count: count); return }
        vDSP_biquad(setup, delay, input, 1, output, 1, vDSP_Length(count))
        // A non-finite state would ring forever: reset the delay line and output silence for this block.
        if count > 0, !output[count - 1].isFinite || !delay[0].isFinite {
            reset()
            output.update(repeating: 0, count: count)
        }
    }

    func reset() { delay.update(repeating: 0, count: 2 * sections + 2) }

    /// RBJ cookbook low-pass section.
    static func lowpassSection(cutoff: Double, q: Double, sampleRate: Double) -> [Double] {
        let w0 = 2 * Double.pi * cutoff / sampleRate
        let alpha = sin(w0) / (2 * q)
        let c = cos(w0)
        let a0 = 1 + alpha
        return [(1 - c) / 2 / a0, (1 - c) / a0, (1 - c) / 2 / a0, (-2 * c) / a0, (1 - alpha) / a0]
    }

    /// 4th-order Butterworth low-pass (two sections, Q = 0.5412 / 1.3066).
    static func butterworthLowpass4(cutoff: Double, sampleRate: Double) -> BiquadFilter {
        BiquadFilter(coefficients: lowpassSection(cutoff: cutoff, q: 0.54119610, sampleRate: sampleRate)
                     + lowpassSection(cutoff: cutoff, q: 1.30656296, sampleRate: sampleRate))
    }
}

/// One-pole smoothing coefficient for time constant `tau` seconds at update interval `dt`.
@inline(__always) func onePole(_ tau: Double, _ dt: Double) -> Float {
    tau <= 0 ? 1 : Float(1 - exp(-dt / tau))
}

@inline(__always) func dB(_ meanSquare: Float) -> Float { 10 * log10f(max(meanSquare, 1e-14)) }
@inline(__always) func clamp01(_ x: Float) -> Float { min(1, max(0, x)) }
@inline(__always) func smoothstep(_ x: Float, _ e0: Float, _ e1: Float) -> Float {
    let t = clamp01((x - e0) / (e1 - e0)); return t * t * (3 - 2 * t)
}
