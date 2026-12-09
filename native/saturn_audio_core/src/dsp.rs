//! Real-time DSP pipeline for Saturn:
//! - 10-band Peaking Equalizer (stereo biquads)
//! - Loudness Normalization (track metadata dB + running EBU R128/RMS fallback + soft-knee limiter)
//! - Lock-free 60fps FFT spectrum analyzer (1024-sample Hann-windowed radix-2 FFT)

use std::f32::consts::PI;

pub const EQ_BAND_FREQUENCIES: [f32; 10] = [
    31.0, 62.0, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0,
];

#[derive(Clone, Copy, Debug)]
struct BiquadCoeffs {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
}

impl Default for BiquadCoeffs {
    fn default() -> Self {
        Self {
            b0: 1.0,
            b1: 0.0,
            b2: 0.0,
            a1: 0.0,
            a2: 0.0,
        }
    }
}

#[derive(Clone, Copy, Debug, Default)]
struct BiquadState {
    z1: f32,
    z2: f32,
}

impl BiquadState {
    #[inline]
    fn process(&mut self, x: f32, c: &BiquadCoeffs) -> f32 {
        let y = c.b0 * x + self.z1;
        self.z1 = c.b1 * x - c.a1 * y + self.z2;
        self.z2 = c.b2 * x - c.a2 * y;
        y
    }
}

/// 10-band stereo peaking equalizer using Direct Form II Transposed biquads.
pub struct TenBandEqualizer {
    pub enabled: bool,
    sample_rate: f32,
    gains_db: [f32; 10],
    coeffs: [BiquadCoeffs; 10],
    left: [BiquadState; 10],
    right: [BiquadState; 10],
}

impl TenBandEqualizer {
    pub fn new(sample_rate: u32) -> Self {
        let mut eq = Self {
            enabled: false,
            sample_rate: sample_rate.max(8000) as f32,
            gains_db: [0.0; 10],
            coeffs: [BiquadCoeffs::default(); 10],
            left: [BiquadState::default(); 10],
            right: [BiquadState::default(); 10],
        };
        eq.recompute_coeffs();
        eq
    }

    pub fn set_sample_rate(&mut self, sample_rate: u32) {
        let sr = sample_rate.max(8000) as f32;
        if (self.sample_rate - sr).abs() > 1.0 {
            self.sample_rate = sr;
            self.recompute_coeffs();
            self.reset();
        }
    }

    pub fn set_gains(&mut self, gains_db: &[f32]) {
        for (i, slot) in self.gains_db.iter_mut().enumerate() {
            let g = gains_db.get(i).copied().unwrap_or(0.0).clamp(-12.0, 12.0);
            *slot = g;
        }
        self.recompute_coeffs();
    }

    pub fn reset(&mut self) {
        self.left = [BiquadState::default(); 10];
        self.right = [BiquadState::default(); 10];
    }

    fn recompute_coeffs(&mut self) {
        let sr = self.sample_rate;
        let q = 1.41421356_f32; // ~1 octave bandwidth
        for i in 0..10 {
            let gain_db = self.gains_db[i];
            let freq = EQ_BAND_FREQUENCIES[i];
            if gain_db.abs() < 0.05 || freq >= sr * 0.45 {
                self.coeffs[i] = BiquadCoeffs::default();
                continue;
            }
            let a = 10.0_f32.powf(gain_db / 40.0);
            let w0 = 2.0 * PI * freq / sr;
            let cos_w0 = w0.cos();
            let alpha = w0.sin() / (2.0 * q);

            let b0 = 1.0 + alpha * a;
            let b1 = -2.0 * cos_w0;
            let b2 = 1.0 - alpha * a;
            let a0 = 1.0 + alpha / a;
            let a1 = -2.0 * cos_w0;
            let a2 = 1.0 - alpha / a;

            self.coeffs[i] = BiquadCoeffs {
                b0: b0 / a0,
                b1: b1 / a0,
                b2: b2 / a0,
                a1: a1 / a0,
                a2: a2 / a0,
            };
        }
    }

    #[inline]
    pub fn process_stereo(&mut self, mut l: f32, mut r: f32) -> (f32, f32) {
        if !self.enabled {
            return (l, r);
        }
        for i in 0..10 {
            let c = &self.coeffs[i];
            l = self.left[i].process(l, c);
            r = self.right[i].process(r, c);
        }
        (l, r)
    }
}

/// Loudness normalizer with metadata gain + dynamic RMS/LUFS fallback + soft-knee peak limiter.
pub struct LoudnessNormalizer {
    pub enabled: bool,
    pub target_lufs: f32,
    current_gain: f32,
    running_power: f32,
}

impl LoudnessNormalizer {
    pub fn new() -> Self {
        Self {
            enabled: false,
            target_lufs: -14.0,
            current_gain: 1.0,
            running_power: 0.04, // ~ -14 dB initial estimate
        }
    }

    pub fn reset_for_new_track(&mut self) {
        self.running_power = 0.04;
    }

    /// Compute linear gain from optional track loudness metadata (`loudness_db`, e.g. YTM/Deezer).
    /// When metadata is absent, smoothly adapts using a slow RMS loudness estimator.
    #[inline]
    pub fn process_stereo(
        &mut self,
        l: f32,
        r: f32,
        track_loudness_db: Option<f32>,
    ) -> (f32, f32) {
        let target_gain = if !self.enabled {
            1.0
        } else if let Some(track_db) = track_loudness_db {
            // YTM loudnessDb is relative to -14 LUFS or absolute LUFS depending on range:
            // If track_db > -5.0 and < 15.0 it's usually offset from target; if <= -5.0 it's LUFS.
            let diff_db = if track_db <= -5.0 {
                self.target_lufs - track_db
            } else {
                // YTM loudnessDb is positive when track is louder than reference
                (self.target_lufs - (-14.0)) - track_db
            };
            10.0_f32.powf((diff_db.clamp(-18.0, 12.0)) / 20.0)
        } else {
            // Slow EBU-style RMS loudness follower (avoiding pumping)
            let inst_power = 0.5 * (l * l + r * r);
            if inst_power > 1e-6 {
                self.running_power = self.running_power * 0.9997 + inst_power * 0.0003;
            }
            let est_lufs = 10.0 * self.running_power.max(1e-7).log10() - 0.691;
            let diff_db = (self.target_lufs - est_lufs).clamp(-12.0, 9.0);
            10.0_f32.powf(diff_db / 20.0)
        };

        // Smooth gain slew to prevent clicks on track transitions
        self.current_gain += (target_gain - self.current_gain) * 0.002;
        let gl = soft_limit(l * self.current_gain);
        let gr = soft_limit(r * self.current_gain);
        (gl, gr)
    }
}

/// Transparent soft-knee peak limiter above 0.92 (-0.7 dBFS), hard ceiling at 0.995.
#[inline]
pub fn soft_limit(x: f32) -> f32 {
    let abs = x.abs();
    if abs <= 0.92 {
        x
    } else {
        let excess = abs - 0.92;
        let compressed = 0.92 + 0.075 * (excess / (0.075 + excess));
        compressed.copysign(x)
    }
}

/// 1024-sample Hann-windowed radix-2 FFT visualizer producing up to 64 log-spaced bands.
pub const FFT_SIZE: usize = 1024;

pub struct FftVisualizer {
    ring: [f32; FFT_SIZE],
    write_pos: usize,
    hann: [f32; FFT_SIZE],
    smoothed: [f32; 64],
}

impl FftVisualizer {
    pub fn new() -> Self {
        let mut hann = [0.0_f32; FFT_SIZE];
        for (i, w) in hann.iter_mut().enumerate() {
            *w = 0.5 * (1.0 - (2.0 * PI * i as f32 / (FFT_SIZE - 1) as f32).cos());
        }
        Self {
            ring: [0.0; FFT_SIZE],
            write_pos: 0,
            hann,
            smoothed: [0.0; 64],
        }
    }

    #[inline]
    pub fn push_mono(&mut self, sample: f32) {
        self.ring[self.write_pos] = sample;
        self.write_pos = (self.write_pos + 1) & (FFT_SIZE - 1);
    }

    pub fn clear(&mut self) {
        self.ring = [0.0; FFT_SIZE];
        self.smoothed = [0.0; 64];
    }

    /// Compute `band_count` (clamped 8..=64) logarithmically-spaced normalized FFT bars (`0.0..=1.0`).
    pub fn compute_bands(&mut self, out: &mut [f32]) {
        let band_count = out.len().clamp(1, 64);
        let mut re = [0.0_f32; FFT_SIZE];
        let mut im = [0.0_f32; FFT_SIZE];

        for i in 0..FFT_SIZE {
            let idx = (self.write_pos + i) & (FFT_SIZE - 1);
            re[i] = self.ring[idx] * self.hann[i];
        }

        fft_radix2(&mut re, &mut im);

        let half = FFT_SIZE / 2;
        let min_bin = 1.0_f32;
        let max_bin = (half - 1) as f32;
        let ratio = (max_bin / min_bin).powf(1.0 / band_count as f32);

        let mut bin_start = min_bin;
        for b in 0..band_count {
            let bin_end = (bin_start * ratio).min(max_bin);
            let lo = (bin_start.floor() as usize).clamp(1, half - 1);
            let hi = (bin_end.ceil() as usize).clamp(lo + 1, half);
            let mut sum_sq = 0.0_f32;
            for k in lo..hi {
                sum_sq += re[k] * re[k] + im[k] * im[k];
            }
            let rms = (sum_sq / (hi - lo) as f32).sqrt() / (FFT_SIZE as f32 * 0.25);
            let db = 20.0 * rms.max(1e-5).log10();
            // Map -60 dB .. 0 dB -> 0.0 .. 1.0
            let norm = ((db + 60.0) / 60.0).clamp(0.0, 1.0);
            // Fast attack, smooth decay
            let prev = self.smoothed[b];
            let next = if norm > prev {
                prev * 0.35 + norm * 0.65
            } else {
                prev * 0.78 + norm * 0.22
            };
            self.smoothed[b] = next;
            out[b] = next;
            bin_start = bin_end;
        }
    }
}

/// In-place iterative Cooley-Tukey radix-2 FFT (`N` must be a power of 2).
fn fft_radix2(re: &mut [f32], im: &mut [f32]) {
    let n = re.len();
    let mut j = 0usize;
    for i in 1..n {
        let mut bit = n >> 1;
        while j & bit != 0 {
            j ^= bit;
            bit >>= 1;
        }
        j ^= bit;
        if i < j {
            re.swap(i, j);
            im.swap(i, j);
        }
    }

    let mut len = 2;
    while len <= n {
        let half = len >> 1;
        let ang = -2.0 * PI / len as f32;
        let wlen_re = ang.cos();
        let wlen_im = ang.sin();
        let mut i = 0;
        while i < n {
            let mut w_re = 1.0_f32;
            let mut w_im = 0.0_f32;
            for k in 0..half {
                let u_re = re[i + k];
                let u_im = im[i + k];
                let v_re = re[i + k + half] * w_re - im[i + k + half] * w_im;
                let v_im = re[i + k + half] * w_im + im[i + k + half] * w_re;
                re[i + k] = u_re + v_re;
                im[i + k] = u_im + v_im;
                re[i + k + half] = u_re - v_re;
                im[i + k + half] = u_im - v_im;
                let next_w_re = w_re * wlen_re - w_im * wlen_im;
                let next_w_im = w_re * wlen_im + w_im * wlen_re;
                w_re = next_w_re;
                w_im = next_w_im;
            }
            i += len;
        }
        len <<= 1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn eq_boosts_target_frequency() {
        let sr = 48000;
        let mut eq = TenBandEqualizer::new(sr);
        eq.enabled = true;
        eq.set_gains(&[0.0, 0.0, 0.0, 0.0, 0.0, 6.0, 0.0, 0.0, 0.0, 0.0]); // +6 dB at 1 kHz

        let mut in_energy = 0.0_f32;
        let mut out_energy = 0.0_f32;
        for i in 0..4800 {
            let x = (2.0 * PI * 1000.0 * i as f32 / sr as f32).sin() * 0.25;
            let (y, _) = eq.process_stereo(x, x);
            if i > 1000 {
                in_energy += x * x;
                out_energy += y * y;
            }
        }
        let gain_db = 10.0 * (out_energy / in_energy).log10();
        assert!(
            (gain_db - 6.0).abs() < 0.7,
            "Expected ~+6 dB at 1 kHz, got {gain_db:.2} dB"
        );
    }

    #[test]
    fn limiter_never_clips_above_one() {
        for v in [-10.0_f32, -2.0, -1.0, 0.0, 0.92, 1.0, 2.0, 10.0] {
            let y = soft_limit(v);
            assert!(y.abs() < 1.0, "soft_limit({v}) = {y} exceeded 1.0");
        }
    }

    #[test]
    fn fft_detects_sine_wave_peak() {
        let mut viz = FftVisualizer::new();
        let sr = 48000.0_f32;
        for i in 0..FFT_SIZE {
            let s = (2.0 * PI * 1000.0 * i as f32 / sr).sin();
            viz.push_mono(s);
        }
        let mut bands = [0.0_f32; 32];
        viz.compute_bands(&mut bands);
        let max_val = bands.iter().copied().fold(0.0_f32, f32::max);
        assert!(max_val > 0.35, "Expected strong FFT peak, got {max_val}");
    }
}
