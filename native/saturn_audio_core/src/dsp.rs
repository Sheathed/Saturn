//! Real-time DSP pipeline for Saturn:
//! - 10-band Peaking Equalizer (stereo biquads)
//! - Loudness Normalization (track metadata dB + running EBU R128/RMS fallback + soft-knee limiter)
//! - Lock-free 60fps FFT spectrum analyzer (1024-sample Hann-windowed radix-2 FFT)

use std::f32::consts::PI;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::OnceLock;
use std::time::{Duration, Instant};

fn monotonic_nanos() -> u64 {
    static EPOCH: OnceLock<Instant> = OnceLock::new();
    EPOCH.get_or_init(Instant::now).elapsed().as_nanos() as u64
}

/// End-of-buffer presentation deadline, updated by the output callback.
/// Reading advances through the submitted buffer rather than using a fixed lag.
pub struct VisualizerTiming {
    end_ns: AtomicU64,
    sample_rate: AtomicU32,
}

impl VisualizerTiming {
    pub fn new() -> Self {
        let _ = monotonic_nanos();
        Self { end_ns: AtomicU64::new(0), sample_rate: AtomicU32::new(48000) }
    }

    pub fn record_output(&self, queue_delay: Duration, frames: usize, sample_rate: u32) {
        let sr = sample_rate.max(8000);
        self.sample_rate.store(sr, Ordering::Relaxed);
        let duration_ns = (frames as u64 * 1_000_000_000) / sr as u64;
        self.end_ns.store(monotonic_nanos().saturating_add(
            queue_delay.as_nanos().min(2_000_000_000) as u64 + duration_ns,
        ), Ordering::Release);
    }

    fn delay_frames_at(&self, now_ns: u64) -> usize {
        let deadline = self.end_ns.load(Ordering::Acquire);
        let remaining = deadline.saturating_sub(now_ns);
        (remaining.saturating_mul(self.sample_rate.load(Ordering::Relaxed) as u64)
            / 1_000_000_000) as usize
    }

    pub fn delay_frames(&self) -> usize {
        self.delay_frames_at(monotonic_nanos())
    }

}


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

/// Static per-track loudness normalizer (ReplayGain / EBU R128 style) + safety peak limiter.
///
/// Never rides volume up and down dynamically during a song: applies ONE constant
/// gain per track derived from platform loudness metadata (`loudnessDb` / `gain` /
/// `inputI`) or embedded ReplayGain / R128 tags. Tracks without loudness metadata
/// use -14 LUFS as a reference, so the user adjustment applies without
/// estimating or riding gain from live audio.
pub struct LoudnessNormalizer {
    pub enabled: bool,
    pub target_lufs: f32,
    current_gain: f32,
}

impl LoudnessNormalizer {
    pub fn new() -> Self {
        Self {
            enabled: false,
            target_lufs: -14.0,
            current_gain: 1.0,
        }
    }

    pub fn reset_for_new_track(&mut self) {
        // Let current_gain smoothly ramp to the new track's constant target gain
        // over ~20ms on track boundary to avoid clicks.
    }

    /// Snap `current_gain` directly to a pre-applied track gain (used when
    /// crossfade already normalized Deck B independently before promotion).
    #[inline]
    pub fn set_current_gain(&mut self, gain: f32) {
        if gain.is_finite() && gain > 0.0 {
            self.current_gain = gain;
        }
    }

    /// Compute constant linear gain from per-track loudness metadata (`track_loudness_db`).
    /// - If `None`, applies only the user's target offset relative to -14 LUFS.
    /// - If `<= -5.0`, treated as absolute integrated loudness in LUFS (e.g. `-11.2 LUFS` or ReplayGain-derived LUFS).
    /// - If `> -5.0`, treated as YouTube-style offset relative to `-14.0 LUFS` (e.g. `+3.2 dB` louder than -14).
    #[inline]
    pub fn compute_static_gain(&self, track_loudness_db: Option<f32>) -> f32 {
        if !self.enabled {
            return 1.0;
        }
        let track_db = track_loudness_db
            .filter(|value| value.is_finite())
            .unwrap_or(-14.0);
        let diff_db = if track_db <= -5.0 {
            self.target_lufs - track_db
        } else {
            (self.target_lufs - (-14.0)) - track_db
        };
        10.0_f32.powf(diff_db.clamp(-18.0, 12.0) / 20.0)
    }

    #[inline]
    pub fn process_stereo(
        &mut self,
        l: f32,
        r: f32,
        track_loudness_db: Option<f32>,
    ) -> (f32, f32) {
        let target_gain = self.compute_static_gain(track_loudness_db);

        // Smooth slew ONLY when target_gain changes (track transition or user toggle),
        // snapping cleanly once within 1e-4 so steady-state gain is 100% constant.
        let delta = target_gain - self.current_gain;
        if delta.abs() < 1e-4 {
            self.current_gain = target_gain;
        } else {
            self.current_gain += delta * 0.005;
        }

        if (self.current_gain - 1.0).abs() < 1e-5 {
            return (l, r);
        }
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
// One bounded mono history (~1 MiB), allocated at engine creation, never in a callback.
const FFT_HISTORY_SIZE: usize = 262144;

pub struct FftVisualizer {
    ring: Vec<f32>,
    write_pos: usize,
    valid_samples: usize,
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
            ring: vec![0.0; FFT_HISTORY_SIZE],
            write_pos: 0,
            valid_samples: 0,
            hann,
            smoothed: [0.0; 64],
        }
    }

    #[inline]
    pub fn push_mono(&mut self, sample: f32) {
        self.valid_samples = (self.valid_samples + 1).min(FFT_HISTORY_SIZE);
        self.ring[self.write_pos] = sample;
        self.write_pos = (self.write_pos + 1) & (FFT_HISTORY_SIZE - 1);
    }

    pub fn clear(&mut self) {
        self.valid_samples = 0;
        self.smoothed = [0.0; 64];
    }

    /// Compute `band_count` (clamped 8..=64) logarithmically-spaced normalized FFT bars (`0.0..=1.0`).
    #[cfg(test)]
    pub fn compute_bands(&mut self, out: &mut [f32]) {
        self.compute_bands_delayed(out, 0);
    }

    pub fn compute_bands_delayed(&mut self, out: &mut [f32], delay_frames: usize) {
        let band_count = out.len().clamp(1, 64);
        let mut re = [0.0_f32; FFT_SIZE];
        let mut im = [0.0_f32; FFT_SIZE];

        let delay = delay_frames.min(FFT_HISTORY_SIZE - FFT_SIZE);
        let start = self.write_pos.wrapping_sub(FFT_SIZE + delay);
        for i in 0..FFT_SIZE {
            let idx = start.wrapping_add(i) & (FFT_HISTORY_SIZE - 1);
            if FFT_SIZE + delay - i <= self.valid_samples {
                re[i] = self.ring[idx] * self.hann[i];
            }
        }

        fft_radix2(&mut re, &mut im);

        let half = FFT_SIZE / 2;
        let mut energy = [0.0_f32; FFT_SIZE / 2];
        for k in 1..half {
            energy[k] = re[k] * re[k] + im[k] * im[k];
        }

        let sample_energy = |f: f32| -> f32 {
            let k = f as usize;
            if k >= half - 1 {
                energy[half - 1]
            } else {
                let t = f - k as f32;
                (1.0 - t) * energy[k] + t * energy[k + 1]
            }
        };

        let min_bin = 1.0_f32;
        let max_bin = (half - 1) as f32;
        let ratio = (max_bin / min_bin).powf(1.0 / band_count as f32);

        let mut bin_start = min_bin;
        for b in 0..band_count {
            let bin_end = (bin_start * ratio).min(max_bin);
            let ka = bin_start as usize;
            let kb = bin_end as usize;

            let avg_sq = if ka == kb {
                0.5 * (sample_energy(bin_start) + sample_energy(bin_end))
            } else {
                let wa = (ka + 1) as f32 - bin_start;
                let val_a = sample_energy(bin_start);
                let val_ka1 = energy[(ka + 1).min(half - 1)];
                let mut total = wa * 0.5 * (val_a + val_ka1);

                for k in (ka + 1)..kb {
                    total += 0.5 * (energy[k] + energy[(k + 1).min(half - 1)]);
                }

                let wb = bin_end - kb as f32;
                let val_kb = energy[kb.min(half - 1)];
                let val_b = sample_energy(bin_end);
                total += wb * 0.5 * (val_kb + val_b);

                total / (bin_end - bin_start).max(1e-5)
            };

            let rms = avg_sq.max(0.0).sqrt() / (FFT_SIZE as f32 * 0.25);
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
    fn spectrum_waits_for_presentation_and_advances_between_callbacks() {
        let mut viz = FftVisualizer::new();
        // An output callback submits three windows together, ahead of playback.
        for i in 0..FFT_SIZE * 3 {
            let frequency = if i < FFT_SIZE { 400.0 } else { 6000.0 };
            viz.push_mono((2.0 * PI * frequency * i as f32 / 48000.0).sin());
        }
        let mut before_playback = [0.0; 32];
        viz.compute_bands_delayed(&mut before_playback, FFT_SIZE * 3);
        assert!(before_playback.iter().all(|x| *x == 0.0));
        let mut first_window = [0.0; 32];
        viz.compute_bands_delayed(&mut first_window, FFT_SIZE * 2);
        let mut later_window = [0.0; 32];
        viz.compute_bands_delayed(&mut later_window, 0);
        let peak = |bands: &[f32]| bands.iter().enumerate()
            .max_by(|a, b| a.1.total_cmp(b.1)).unwrap().0;
        assert!(peak(&later_window) > peak(&first_window));
        // No additional samples were pushed between these FFTs.
        viz.clear();
        let mut cleared = [0.0; 32];
        viz.compute_bands_delayed(&mut cleared, FFT_SIZE);
        assert!(cleared.iter().all(|x| *x == 0.0));
    }

    #[test]
    fn output_clock_advances_without_another_audio_callback() {
        let clock = VisualizerTiming::new();
        clock.sample_rate.store(48000, Ordering::Relaxed);
        clock.end_ns.store(1_000_000_000, Ordering::Release);
        assert_eq!(clock.delay_frames_at(900_000_000), 4800);
        assert_eq!(clock.delay_frames_at(950_000_000), 2400);
        assert_eq!(clock.delay_frames_at(1_100_000_000), 0);
    }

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
    fn normalizer_is_constant_per_track_with_no_pumping() {
        let mut norm = LoudnessNormalizer::new();
        norm.enabled = true;
        norm.target_lufs = -14.0;

        // Without metadata: strictly unity gain regardless of quiet/loud passages
        let (q_l, _) = norm.process_stereo(0.01, 0.01, None);
        let (loud_l, _) = norm.process_stereo(0.8, 0.8, None);
        assert!((q_l - 0.01).abs() < 1e-6);
        assert!((loud_l - 0.8).abs() < 1e-6);

        // With LUFS metadata (-8 LUFS -> -6 dB attenuation -> ~0.501x):
        for _ in 0..3000 {
            norm.process_stereo(0.5, 0.5, Some(-8.0));
        }
        let (quiet_out, _) = norm.process_stereo(0.02, 0.02, Some(-8.0));
        let (loud_out, _) = norm.process_stereo(0.5, 0.5, Some(-8.0));
        let ratio_quiet = quiet_out / 0.02;
        let ratio_loud = loud_out / 0.5;
        assert!(
            (ratio_quiet - ratio_loud).abs() < 1e-4,
            "Gain must stay constant across quiet and loud passages ({ratio_quiet} vs {ratio_loud})"
        );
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

    #[test]
    fn sub_bass_bars_are_distinct_with_fractional_binning() {
        let mut viz = FftVisualizer::new();
        let sr = 48000.0_f32;
        for i in 0..FFT_SIZE {
            let s = (2.0 * PI * 43.0 * i as f32 / sr).sin();
            viz.push_mono(s);
        }
        let mut bands = [0.0_f32; 48];
        viz.compute_bands(&mut bands);

        let b0 = bands[0];
        let b1 = bands[1];
        let b2 = bands[2];
        let b3 = bands[3];
        assert!(
            b0 > 0.0 && b1 > 0.0 && b2 > 0.0,
            "Expected sub-bass energy to register in low bands: b0={b0}, b1={b1}, b2={b2}"
        );
        assert!(
            (b0 - b1).abs() > 0.001 && (b1 - b2).abs() > 0.001,
            "Low bands must be distinct rather than identical: b0={b0}, b1={b1}, b2={b2}, b3={b3}"
        );
    }
}
