//! Port of `Sources/VisAudio/DSP.swift`: analysis-thread DSP primitives. All storage is allocated in `new`;
//! nothing allocates per call. Precision follows Swift: `Float` → f32, `Double` → f64.

use std::sync::Arc;

use realfft::num_complex::Complex;
use realfft::{RealFftPlanner, RealToComplex};

/// Real FFT of a Hann-windowed frame (Swift `SpectrumAnalyzer`).
/// `power[k]` is calibrated so that `sum(power[1..]) ≈ mean square of the (unwindowed) signal`;
/// `magnitude[k]` reads ≈ 1 for a full-scale sine at a bin centre. Bins = size/2 (Nyquist dropped).
pub struct SpectrumAnalyzer {
    pub size: usize,
    pub bins: usize,
    fft: Arc<dyn RealToComplex<f32>>,
    window: Vec<f32>,
    windowed: Vec<f32>,
    spectrum: Vec<Complex<f32>>,
    scratch: Vec<Complex<f32>>,
    pub power: Vec<f32>,
    pub magnitude: Vec<f32>,
    power_scale: f32,
    mag_scale: f32,
}

impl SpectrumAnalyzer {
    pub fn new(size: usize) -> Self {
        let mut planner = RealFftPlanner::<f32>::new();
        let fft = planner.plan_fft_forward(size);
        // vDSP_hann_window(…, vDSP_HANN_DENORM): w[n] = 0.5 · (1 − cos(2πn / N)), n = 0…N−1.
        let window: Vec<f32> =
            (0..size).map(|n| (0.5 * (1.0 - (2.0 * std::f64::consts::PI * n as f64 / size as f64).cos())) as f32).collect();
        let w_sum: f32 = window.iter().sum();
        let w_sq: f32 = window.iter().map(|w| w * w).sum();
        let spectrum = fft.make_output_vec();
        let scratch = fft.make_scratch_vec();
        let bins = size / 2;
        Self {
            size,
            bins,
            fft,
            window,
            windowed: vec![0.0; size],
            spectrum,
            scratch,
            power: vec![0.0; bins],
            magnitude: vec![0.0; bins],
            // zrop output = 2 × DFT. One-sided power of a true DFT X: 2|X|² / (N · Σw²) per bin.
            power_scale: 2.0 / (4.0 * w_sq * size as f32),
            mag_scale: 1.0 / w_sum,
        }
    }

    /// Analyses the `size` samples of `frame`.
    pub fn analyze(&mut self, frame: &[f32]) {
        if frame.len() < self.size {
            return;
        }
        for ((o, x), w) in self.windowed.iter_mut().zip(frame).zip(&self.window) {
            *o = x * w;
        }
        if self.fft.process_with_scratch(&mut self.windowed, &mut self.spectrum, &mut self.scratch).is_err() {
            return;
        }
        for k in 0..self.bins {
            // vDSP zrop = 2 × DFT; bin 0's imaginary part holds the packed Nyquist, which Swift zeroes.
            let c = self.spectrum[k];
            let (re, im) = (2.0 * c.re, if k == 0 { 0.0 } else { 2.0 * c.im });
            let m2 = re * re + im * im;
            self.power[k] = m2 * self.power_scale;
            self.magnitude[k] = m2.sqrt() * self.mag_scale;
        }
        self.power[0] *= 0.5; // DC is not doubled in the one-sided spectrum
    }
}

/// Cascaded biquads with state across calls (Swift `BiquadFilter` over `vDSP_biquad`, Direct Form I).
pub struct BiquadFilter {
    /// Per section: b0, b1, b2, a1, a2 (normalised by a0).
    coef: Vec<[f64; 5]>,
    /// Per section: x[n−1], x[n−2], y[n−1], y[n−2].
    state: Vec<[f64; 4]>,
}

impl BiquadFilter {
    pub fn new(coefficients: &[f64]) -> Self {
        let coef: Vec<[f64; 5]> =
            coefficients.chunks_exact(5).map(|c| [c[0], c[1], c[2], c[3], c[4]]).collect();
        let state = vec![[0.0; 4]; coef.len()];
        Self { coef, state }
    }

    pub fn process(&mut self, input: &[f32], output: &mut [f32]) {
        let n = input.len().min(output.len());
        for i in 0..n {
            let mut x = input[i] as f64;
            for (c, s) in self.coef.iter().zip(self.state.iter_mut()) {
                let y = c[0] * x + c[1] * s[0] + c[2] * s[1] - c[3] * s[2] - c[4] * s[3];
                s[1] = s[0];
                s[0] = x;
                s[3] = s[2];
                s[2] = y;
                x = y;
            }
            output[i] = x as f32;
        }
        // A non-finite state would ring forever: reset and output silence for this block.
        if n > 0 && (!output[n - 1].is_finite() || !self.state.first().is_none_or(|s| s[0].is_finite() && s[2].is_finite())) {
            self.reset();
            output[..n].fill(0.0);
        }
    }

    pub fn reset(&mut self) {
        self.state.iter_mut().for_each(|s| *s = [0.0; 4]);
    }

    /// RBJ cookbook low-pass section.
    pub fn lowpass_section(cutoff: f64, q: f64, sample_rate: f64) -> [f64; 5] {
        let w0 = 2.0 * std::f64::consts::PI * cutoff / sample_rate;
        let alpha = w0.sin() / (2.0 * q);
        let c = w0.cos();
        let a0 = 1.0 + alpha;
        [(1.0 - c) / 2.0 / a0, (1.0 - c) / a0, (1.0 - c) / 2.0 / a0, (-2.0 * c) / a0, (1.0 - alpha) / a0]
    }

    /// RBJ cookbook high-pass section.
    pub fn highpass_section(cutoff: f64, q: f64, sample_rate: f64) -> [f64; 5] {
        let w0 = 2.0 * std::f64::consts::PI * cutoff / sample_rate;
        let alpha = w0.sin() / (2.0 * q);
        let c = w0.cos();
        let a0 = 1.0 + alpha;
        [(1.0 + c) / 2.0 / a0, -(1.0 + c) / a0, (1.0 + c) / 2.0 / a0, (-2.0 * c) / a0, (1.0 - alpha) / a0]
    }

    const Q1: f64 = 0.54119610;
    const Q2: f64 = 1.30656296;

    /// 4th-order Butterworth low-pass.
    pub fn butterworth_lowpass4(cutoff: f64, sr: f64) -> Self {
        Self::new(&[Self::lowpass_section(cutoff, Self::Q1, sr), Self::lowpass_section(cutoff, Self::Q2, sr)].concat())
    }

    /// 4th-order Butterworth high-pass.
    pub fn butterworth_highpass4(cutoff: f64, sr: f64) -> Self {
        Self::new(&[Self::highpass_section(cutoff, Self::Q1, sr), Self::highpass_section(cutoff, Self::Q2, sr)].concat())
    }

    /// 4th-order Butterworth HP at `low` followed by 4th-order Butterworth LP at `high`.
    pub fn butterworth_bandpass(low: f64, high: f64, sr: f64) -> Self {
        Self::new(
            &[
                Self::highpass_section(low, Self::Q1, sr),
                Self::highpass_section(low, Self::Q2, sr),
                Self::lowpass_section(high, Self::Q1, sr),
                Self::lowpass_section(high, Self::Q2, sr),
            ]
            .concat(),
        )
    }
}

/// One-pole smoothing coefficient for time constant `tau` s at update interval `dt`.
#[inline]
pub fn one_pole(tau: f64, dt: f64) -> f32 {
    if tau <= 0.0 { 1.0 } else { (1.0 - (-dt / tau).exp()) as f32 }
}

#[inline]
pub fn db(mean_square: f32) -> f32 {
    10.0 * mean_square.max(1e-14).log10()
}

#[inline]
pub fn clamp01(x: f32) -> f32 {
    x.max(0.0).min(1.0)
}

#[inline]
pub fn smoothstep(x: f32, e0: f32, e1: f32) -> f32 {
    let t = clamp01((x - e0) / (e1 - e0));
    t * t * (3.0 - 2.0 * t)
}

/// Mean of squares (`vDSP_measqv`).
#[inline]
pub fn mean_square(x: &[f32]) -> f32 {
    if x.is_empty() { 0.0 } else { x.iter().map(|v| v * v).sum::<f32>() / x.len() as f32 }
}

/// Maximum magnitude (`vDSP_maxmgv`).
#[inline]
pub fn max_mag(x: &[f32]) -> f32 {
    x.iter().fold(0.0f32, |m, v| m.max(v.abs()))
}

#[cfg(test)]
mod tests {
    #![allow(clippy::unwrap_used)]
    use super::*;

    #[test]
    fn sine_power_and_magnitude_are_calibrated() {
        let n = 2048;
        let mut s = SpectrumAnalyzer::new(n);
        let k = 64.0; // bin centre
        let x: Vec<f32> = (0..n).map(|i| (0.5 * (2.0 * std::f64::consts::PI * k * i as f64 / n as f64).sin()) as f32).collect();
        s.analyze(&x);
        let total: f32 = s.power[1..].iter().sum();
        assert!((total - 0.125).abs() < 0.005, "power {total}");
        assert!((s.magnitude[64] - 0.5).abs() < 0.01, "mag {}", s.magnitude[64]);
    }

    #[test]
    fn lowpass_passes_dc_and_kills_highs() {
        let mut f = BiquadFilter::butterworth_lowpass4(180.0, 44_100.0);
        let x = vec![1.0f32; 4096];
        let mut y = vec![0.0f32; 4096];
        f.process(&x, &mut y);
        assert!((y[4095] - 1.0).abs() < 1e-3);
        let mut f = BiquadFilter::butterworth_lowpass4(180.0, 44_100.0);
        let x: Vec<f32> = (0..4096).map(|i| if i % 2 == 0 { 1.0 } else { -1.0 }).collect();
        f.process(&x, &mut y);
        assert!(y[4000].abs() < 1e-4);
    }
}
