//! Dual-deck real-time PCM mixer with:
//! - True gapless track transitions
//! - Equal-power crossfade (`cos` / `sin`)
//! - Loudness normalization + soft-knee limiter
//! - 10-band EQ
//! - Bit-perfect bypass mode
//! - Lock-free 60fps FFT visualizer tap

use crate::decoder::DecodedDeck;
use crate::dsp::{FftVisualizer, LoudnessNormalizer, TenBandEqualizer, VisualizerTiming};
use std::f32::consts::FRAC_PI_2;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

/// Matches `AudioProcessingState` in Dart (`saturn_audio_models.dart`).
#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProcessingState {
    Idle = 0,
    Loading = 1,
    Buffering = 2,
    Ready = 3,
    Completed = 4,
    Error = 5,
}

pub struct MixerStateSnapshot {
    pub processing_state: ProcessingState,
    pub playing: bool,
    pub position_ms: u64,
    pub buffered_ms: u64,
    pub duration_ms: u64,
    pub sample_rate: u32,
    pub track_completed_seq: u64,
    pub next_transition_seq: u64,
    pub error_seq: u64,
    pub last_error: Option<String>,
}

pub struct AudioMixer {
    pub sample_rate: u32,
    pub playing: bool,
    pub volume: f32,
    pub speed: f32,
    pub crossfade_sec: f32,
    pub bit_perfect: bool,
    pub exclusive_mode: bool,
    pub output_device: Option<String>,

    deck_a: Option<DecodedDeck>,
    deck_b: Option<DecodedDeck>,

    /// Crossfade progress `0.0..=1.0` when actively fading A -> B.
    crossfade_active: bool,
    crossfade_elapsed_frames: u64,
    crossfade_total_frames: u64,
    /// Reusable stereo scratch buffer for batch-popping Deck B during crossfade
    /// (zero allocations and single mutex lock per audio callback).
    crossfade_scratch: Vec<f32>,

    /// Fractional playback-speed linear interpolation state (active when
    /// `!bit_perfect && (speed - 1.0).abs() > 1e-4`).
    speed_phase: f64,
    speed_prev: [f32; 2],
    speed_curr: [f32; 2],
    speed_primed: bool,
    /// Reusable stereo scratch buffer for batch-popping Deck A during
    /// variable-speed playback (zero allocations on the audio callback thread).
    speed_scratch: Vec<f32>,

    pub eq: TenBandEqualizer,
    pub normalizer: LoudnessNormalizer,
    pub visualizer: Arc<Mutex<FftVisualizer>>,
    pub visualizer_timing: Arc<VisualizerTiming>,
    /// Countdown of audio callbacks during which visualizer samples are pushed.
    /// Reset to ~60 whenever `saturn_engine_get_visualizer_bands` is polled;
    /// auto-idles to 0 when no visualizer is visible or screen is off.
    pub visualizer_active_countdown: Arc<AtomicU32>,
    /// Monotonic counter incremented on every OS audio callback (`render_stereo`).
    /// Used by the sink watchdog to detect silent PipeWire/WASAPI/AAudio stalls
    /// and prevent the visualizer from freezing on stale samples.
    pub callback_seq: Arc<AtomicU64>,
    /// Set by audio sink error callbacks (e.g. `cpal` stream error on device switch)
    /// so `saturn_engine_get_state` immediately triggers `SinkCmd::Reopen`.
    pub sink_needs_reopen: Arc<AtomicBool>,

    /// 5ms linear de-click fade-in gain (`0.0..=1.0`) reset on play/seek/track start.
    fade_gain: f32,

    pub track_completed_seq: u64,
    pub next_transition_seq: u64,
    pub error_seq: u64,
    pub last_error: Option<String>,
    processing_state: ProcessingState,
}

impl AudioMixer {
    pub fn new(sample_rate: u32) -> Self {
        let sr = sample_rate.max(8000);
        Self {
            sample_rate: sr,
            playing: false,
            volume: 1.0,
            speed: 1.0,
            crossfade_sec: 0.0,
            bit_perfect: false,
            exclusive_mode: false,
            output_device: None,
            deck_a: None,
            deck_b: None,
            crossfade_active: false,
            crossfade_elapsed_frames: 0,
            crossfade_total_frames: 0,
            crossfade_scratch: Vec::with_capacity(4096),
            speed_phase: 0.0,
            speed_prev: [0.0, 0.0],
            speed_curr: [0.0, 0.0],
            speed_primed: false,
            speed_scratch: Vec::with_capacity(8192),
            eq: TenBandEqualizer::new(sr),
            normalizer: LoudnessNormalizer::new(),
            visualizer: Arc::new(Mutex::new(FftVisualizer::new())),
            visualizer_timing: Arc::new(VisualizerTiming::new()),
            visualizer_active_countdown: Arc::new(AtomicU32::new(0)),
            callback_seq: Arc::new(AtomicU64::new(0)),
            sink_needs_reopen: Arc::new(AtomicBool::new(false)),
            fade_gain: 0.0,
            track_completed_seq: 0,
            next_transition_seq: 0,
            error_seq: 0,
            last_error: None,
            processing_state: ProcessingState::Idle,
        }
    }

    pub fn set_output_sample_rate(&mut self, sr: u32) {
        let sr = sr.max(8000);
        self.sample_rate = sr;
        self.eq.set_sample_rate(sr);
        if let Some(ref a) = self.deck_a {
            a.set_target_sample_rate(sr, self.bit_perfect);
        }
        if let Some(ref b) = self.deck_b {
            b.set_target_sample_rate(sr, self.bit_perfect);
        }
    }

    pub fn swap_track(&mut self, deck: DecodedDeck, auto_play: bool) -> Option<DecodedDeck> {
        if let Ok(mut viz) = self.visualizer.try_lock() { viz.clear(); }
        self.crossfade_active = false;
        self.crossfade_elapsed_frames = 0;
        self.crossfade_total_frames = 0;
        self.reset_speed_resampler();
        let old = self.deck_a.replace(deck);
        self.normalizer.reset_for_new_track();
        self.eq.reset();
        self.fade_gain = 0.0;
        self.playing = auto_play;
        self.processing_state = ProcessingState::Loading;
        self.last_error = None;
        old
    }

    pub fn swap_next_track(&mut self, deck: Option<DecodedDeck>) -> Option<DecodedDeck> {
        // Never abort or swap Deck B while an equal-power crossfade is actively
        // in progress (e.g. user toggles shuffle or reorders the queue mid-fade).
        // Let the current fade finish smoothly; once Deck B promotes to Deck A,
        // Dart's `nextTrackTransitionStream` immediately syncs the new next deck.
        if self.crossfade_active {
            return deck;
        }
        std::mem::replace(&mut self.deck_b, deck)
    }

    pub fn is_crossfade_active(&self) -> bool {
        self.crossfade_active
    }

    pub fn play(&mut self) {
        if !self.playing {
            self.fade_gain = 0.0;
        }
        self.playing = true;
        if self.deck_a.is_some() && self.processing_state == ProcessingState::Completed {
            if let Some(ref a) = self.deck_a {
                a.request_seek(0);
            }
            self.processing_state = ProcessingState::Buffering;
        }
    }

    pub fn pause(&mut self) {
        self.playing = false;
        self.fade_gain = 0.0;
    }

    pub fn stop(&mut self) {
        self.playing = false;
        self.fade_gain = 0.0;
        self.crossfade_active = false;
        self.reset_speed_resampler();
        self.deck_a = None;
        self.deck_b = None;
        if let Ok(mut viz) = self.visualizer.try_lock() {
            viz.clear();
        }
        self.processing_state = ProcessingState::Idle;
    }

    pub fn seek_ms(&mut self, position_ms: u64) {
        if let Ok(mut viz) = self.visualizer.try_lock() { viz.clear(); }
        self.crossfade_active = false;
        self.crossfade_elapsed_frames = 0;
        self.fade_gain = 0.0;
        self.reset_speed_resampler();
        if let Some(ref a) = self.deck_a {
            a.request_seek(position_ms);
            self.processing_state = ProcessingState::Buffering;
        }
    }

    pub fn active_source_sample_rate(&self) -> Option<u32> {
        self.deck_a
            .as_ref()
            .map(|a| a.sample_rate.load(Ordering::Relaxed))
    }

    pub fn set_active_track_loudness(&mut self, loudness_db: Option<f32>) {
        if let Some(ref mut a) = self.deck_a {
            a.spec.loudness_db = loudness_db;
            if let Ok(mut guard) = a.detected_loudness_db.lock() {
                *guard = loudness_db;
            }
        }
    }

    pub fn snapshot(&self) -> MixerStateSnapshot {
        let (pos, buf, dur, sr, effective_state) = if let Some(ref a) = self.deck_a {
            let mut st = self.processing_state;
            if st == ProcessingState::Loading || st == ProcessingState::Buffering {
                if a.failed.try_lock().map(|g| g.is_some()).unwrap_or(false) {
                    st = ProcessingState::Error;
                } else if a.ready.load(Ordering::Acquire) && !a.is_buffer_empty() {
                    st = ProcessingState::Ready;
                }
            }
            (
                a.position_ms(),
                a.buffered_ms.load(Ordering::Relaxed),
                a.duration_ms.load(Ordering::Relaxed),
                a.sample_rate.load(Ordering::Relaxed),
                st,
            )
        } else {
            (0, 0, 0, self.sample_rate, self.processing_state)
        };
        MixerStateSnapshot {
            processing_state: effective_state,
            playing: self.playing,
            position_ms: pos,
            buffered_ms: buf,
            duration_ms: dur,
            sample_rate: sr,
            track_completed_seq: self.track_completed_seq,
            next_transition_seq: self.next_transition_seq,
            error_seq: self.error_seq,
            last_error: self.last_error.clone(),
        }
    }

    #[inline]
    fn should_push_visualizer(&self) -> bool {
        let prev = self.visualizer_active_countdown.load(Ordering::Relaxed);
        if prev == 0 {
            return false;
        }
        let _ = self.visualizer_active_countdown.compare_exchange(
            prev,
            prev - 1,
            Ordering::Relaxed,
            Ordering::Relaxed,
        );
        true
    }

    /// Render interleaved stereo `f32` PCM frames into `out`.
    /// Called by the OS audio sink callback (`cpal` / `alsa` / `wasapi` / Android `AudioTrack`).
    pub fn render_stereo(&mut self, out: &mut [f32]) {
        self.callback_seq.fetch_add(1, Ordering::Relaxed);
        let frames = out.len() / 2;
        if !self.playing || self.deck_a.is_none() {
            out.fill(0.0);
            if !self.playing && self.should_push_visualizer() {
                // Gently decay visualizer while paused (non-blocking try_lock)
                if let Ok(mut viz) = self.visualizer.try_lock() {
                    for _ in 0..frames.min(128) {
                        viz.push_mono(0.0);
                    }
                }
            }
            return;
        }

        // Check for decode failure on Deck A
        if let Some(ref a) = self.deck_a {
            if let Ok(mut err_guard) = a.failed.try_lock() {
                if let Some(err) = err_guard.take() {
                    self.last_error = Some(err);
                    self.error_seq += 1;
                    self.processing_state = ProcessingState::Error;
                    self.playing = false;
                    out.fill(0.0);
                    return;
                }
            }
        }

        let crossfade_enabled = !self.bit_perfect && self.crossfade_sec > 0.05;
        let fade_step = 1.0_f32 / ((self.sample_rate as f32 * 0.005).max(1.0));

        // Check ONCE per callback whether we should start crossfading into Deck B
        // (instead of locking the ring buffer on every single sample).
        if crossfade_enabled && !self.crossfade_active && self.deck_b.is_some() {
            let should_start_fade = self
                .deck_a
                .as_ref()
                .map(|a| {
                    if !a.ready.load(Ordering::Acquire) {
                        return false;
                    }
                    let dur_ms = a.duration_ms.load(Ordering::Relaxed);
                    let fade_ms = (self.crossfade_sec * 1000.0) as u64;
                    // Never crossfade a track with unknown/tiny duration or shorter than 2x fade.
                    if dur_ms < fade_ms.saturating_mul(2).max(10_000) {
                        return false;
                    }
                    let pos_ms = a.position_ms();
                    // Never trigger crossfade near the start of a song (must be past 2s and past midpoint).
                    if pos_ms < 2_000 || pos_ms < dur_ms / 2 {
                        return false;
                    }
                    let rem = dur_ms.saturating_sub(pos_ms);
                    rem <= fade_ms && rem > 100
                })
                .unwrap_or(false);

            let b_ready = self
                .deck_b
                .as_ref()
                .map(|b| b.ready.load(Ordering::Acquire))
                .unwrap_or(false);

            if should_start_fade && b_ready {
                self.crossfade_active = true;
                self.crossfade_elapsed_frames = 0;
                self.crossfade_total_frames =
                    ((self.crossfade_sec * self.sample_rate as f32) as u64).max(1);
            }
        }

        // Variable-speed path: when playback speed != 1.0 (e.g. Club drift
        // micro-nudging or podcast speed) and not bit-perfect / crossfading,
        // resample Deck A using allocation-free linear interpolation.
        let variable_speed = !self.bit_perfect && (self.speed - 1.0).abs() > 1e-4;
        if !self.crossfade_active && variable_speed {
            self.render_stereo_variable_speed(out, fade_step);
            return;
        }
        if self.speed_primed {
            self.reset_speed_resampler();
        }

        // Fast-path: when not actively crossfading (even if crossfade is enabled
        // for track end!), batch-pop Deck A under a single mutex lock per callback.
        if !self.crossfade_active {
            let popped = self
                .deck_a
                .as_ref()
                .map(|a| a.pop_stereo_frames(out))
                .unwrap_or(0);
            if popped == frames {
                self.processing_state = ProcessingState::Ready;
                if !self.bit_perfect {
                    let volume_gain = perceptual_volume_gain(self.volume);
                    let track_loudness =
                        self.deck_a.as_ref().and_then(|a| a.effective_loudness_db());
                    for f in 0..frames {
                        let mut l = out[f * 2];
                        let mut r = out[f * 2 + 1];
                        (l, r) = self.normalizer.process_stereo(l, r, track_loudness);
                        (l, r) = self.eq.process_stereo(l, r);
                        let g = if self.fade_gain < 1.0 {
                            self.fade_gain = (self.fade_gain + fade_step).min(1.0);
                            self.fade_gain
                        } else {
                            1.0
                        };
                        l *= volume_gain * g;
                        r *= volume_gain * g;
                        out[f * 2] = l;
                        out[f * 2 + 1] = r;
                    }
                }
                if self.should_push_visualizer() {
                    if let Ok(mut viz) = self.visualizer.try_lock() {
                        for f in 0..frames {
                            viz.push_mono(0.5 * (out[f * 2] + out[f * 2 + 1]));
                        }
                    }
                }
                return;
            }
            // Partial pop: process the popped prefix, then handle the remaining
            // frames (EOF promotion / buffering) in the per-frame loop below.
            let volume_gain = perceptual_volume_gain(self.volume);
            if popped > 0 {
                self.processing_state = ProcessingState::Ready;
                if !self.bit_perfect {
                    let track_loudness =
                        self.deck_a.as_ref().and_then(|a| a.effective_loudness_db());
                    for f in 0..popped {
                        let mut l = out[f * 2];
                        let mut r = out[f * 2 + 1];
                        (l, r) = self.normalizer.process_stereo(l, r, track_loudness);
                        (l, r) = self.eq.process_stereo(l, r);
                        let g = if self.fade_gain < 1.0 {
                            self.fade_gain = (self.fade_gain + fade_step).min(1.0);
                            self.fade_gain
                        } else {
                            1.0
                        };
                        l *= volume_gain * g;
                        r *= volume_gain * g;
                        out[f * 2] = l;
                        out[f * 2 + 1] = r;
                    }
                }
            }
            let mut rendered = popped;
            for f in popped..frames {
                let frame_a = self.deck_a.as_ref().and_then(|a| a.pop_stereo_frame());
                let (mut l, mut r) = match frame_a {
                    Some((la, ra)) => {
                        self.processing_state = ProcessingState::Ready;
                        (la, ra)
                    }
                    None => {
                        let a_eof = self
                            .deck_a
                            .as_ref()
                            .map(|a| a.eof.load(Ordering::Acquire) && a.is_buffer_empty())
                            .unwrap_or(true);
                        if a_eof {
                            // If Deck A ended far before its known duration (e.g. a
                            // preloaded CDN/relay stream dropped mid-song), do NOT
                            // promote Deck B and skip the track; emit track_completed
                            // so Dart's premature-EOF recovery can refresh the URL and
                            // resume at the current position.
                            let a_premature_eof = self
                                .deck_a
                                .as_ref()
                                .map(|a| {
                                    let dur = a.duration_ms.load(Ordering::Relaxed);
                                    let pos = a.position_ms();
                                    dur >= 15_000 && pos.saturating_add(8_000) < dur
                                })
                                .unwrap_or(false);
                            if self.deck_b.is_some() && !a_premature_eof {
                                self.promote_deck_b();
                                self.deck_a
                                    .as_ref()
                                    .and_then(|a| a.pop_stereo_frame())
                                    .unwrap_or((0.0, 0.0))
                            } else {
                                self.processing_state = ProcessingState::Completed;
                                self.playing = false;
                                self.track_completed_seq += 1;
                                out[f * 2..].fill(0.0);
                                break;
                            }
                        } else {
                            self.processing_state = ProcessingState::Buffering;
                            (0.0, 0.0)
                        }
                    }
                };
                if !self.bit_perfect {
                    let track_loudness =
                        self.deck_a.as_ref().and_then(|a| a.effective_loudness_db());
                    (l, r) = self.normalizer.process_stereo(l, r, track_loudness);
                    (l, r) = self.eq.process_stereo(l, r);
                    let g = if self.fade_gain < 1.0 {
                        self.fade_gain = (self.fade_gain + fade_step).min(1.0);
                        self.fade_gain
                    } else {
                        1.0
                    };
                    l *= volume_gain * g;
                    r *= volume_gain * g;
                }
                out[f * 2] = l;
                out[f * 2 + 1] = r;
                rendered = f + 1;
            }
            if self.should_push_visualizer() {
                if let Ok(mut viz) = self.visualizer.try_lock() {
                    for f in 0..rendered {
                        viz.push_mono(0.5 * (out[f * 2] + out[f * 2 + 1]));
                    }
                }
            }
            return;
        }

        // Active crossfade path: batch-pop Deck A (into `out`) and Deck B (into
        // `self.crossfade_scratch`) under one mutex lock each, then apply equal-power
        // gains with zero per-sample lock contention.
        let popped_a = self
            .deck_a
            .as_ref()
            .map(|a| a.pop_stereo_frames(out))
            .unwrap_or(0);
        let needed_samples = frames * 2;
        if self.crossfade_scratch.len() < needed_samples {
            self.crossfade_scratch.resize(needed_samples, 0.0);
        }
        let scratch_slice = &mut self.crossfade_scratch[..needed_samples];
        let popped_b = self
            .deck_b
            .as_ref()
            .map(|b| b.pop_stereo_frames(scratch_slice))
            .unwrap_or(0);
        if popped_b < frames {
            scratch_slice[popped_b * 2..].fill(0.0);
        }

        // Normalize Deck A and Deck B independently BEFORE mixing so Deck B
        // fades in at its own target LUFS instead of inheriting Deck A's gain
        // and then dropping in volume when Deck B is promoted.
        let loudness_a = self.deck_a.as_ref().and_then(|a| a.effective_loudness_db());
        let loudness_b = self.deck_b.as_ref().and_then(|b| b.effective_loudness_db());
        let norm_a = if self.bit_perfect {
            1.0
        } else {
            self.normalizer.compute_static_gain(loudness_a)
        };
        let norm_b = if self.bit_perfect {
            1.0
        } else {
            self.normalizer.compute_static_gain(loudness_b)
        };
        let mut rendered = 0usize;
        for f in 0..frames {
            let (mut l, mut r) = if f < popped_a {
                self.processing_state = ProcessingState::Ready;
                let la = out[f * 2] * norm_a;
                let ra = out[f * 2 + 1] * norm_a;
                if self.crossfade_active {
                    let t = (self.crossfade_elapsed_frames as f32
                        / self.crossfade_total_frames.max(1) as f32)
                        .clamp(0.0, 1.0);
                    let (gain_a, gain_b) = equal_power_gains(t);
                    let lb = self.crossfade_scratch[f * 2] * norm_b;
                    let rb = self.crossfade_scratch[f * 2 + 1] * norm_b;
                    self.crossfade_elapsed_frames += 1;
                    if self.crossfade_elapsed_frames >= self.crossfade_total_frames {
                        self.promote_deck_b();
                        self.normalizer.set_current_gain(norm_b);
                    }
                    (la * gain_a + lb * gain_b, ra * gain_a + rb * gain_b)
                } else {
                    // Crossfade finished mid-buffer: remaining frames come from
                    // Deck B (now promoted to Deck A) already popped into scratch.
                    (
                        self.crossfade_scratch[f * 2] * norm_b,
                        self.crossfade_scratch[f * 2 + 1] * norm_b,
                    )
                }
            } else {
                // Deck A ran dry mid-crossfade (EOF or buffering)
                let a_eof = self
                    .deck_a
                    .as_ref()
                    .map(|a| a.eof.load(Ordering::Acquire) && a.is_buffer_empty())
                    .unwrap_or(true);
                if a_eof {
                    if self.deck_b.is_some() {
                        self.promote_deck_b();
                        self.normalizer.set_current_gain(norm_b);
                        (
                            self.crossfade_scratch[f * 2] * norm_b,
                            self.crossfade_scratch[f * 2 + 1] * norm_b,
                        )
                    } else if f < popped_b {
                        (
                            self.crossfade_scratch[f * 2] * norm_b,
                            self.crossfade_scratch[f * 2 + 1] * norm_b,
                        )
                    } else {
                        self.processing_state = ProcessingState::Completed;
                        self.playing = false;
                        self.track_completed_seq += 1;
                        out[f * 2..].fill(0.0);
                        break;
                    }
                } else {
                    // Keep Deck B audible smoothly if Deck A momentarily buffers
                    (
                        self.crossfade_scratch[f * 2] * norm_b,
                        self.crossfade_scratch[f * 2 + 1] * norm_b,
                    )
                }
            };

            if !self.bit_perfect {
                let volume_gain = perceptual_volume_gain(self.volume);
                l = crate::dsp::soft_limit(l);
                r = crate::dsp::soft_limit(r);
                (l, r) = self.eq.process_stereo(l, r);
                let g = if self.fade_gain < 1.0 {
                    self.fade_gain = (self.fade_gain + fade_step).min(1.0);
                    self.fade_gain
                } else {
                    1.0
                };
                l *= volume_gain * g;
                r *= volume_gain * g;
            }

            out[f * 2] = l;
            out[f * 2 + 1] = r;
            rendered = f + 1;
        }
        if self.should_push_visualizer() {
            if let Ok(mut viz) = self.visualizer.try_lock() {
                for f in 0..rendered {
                    viz.push_mono(0.5 * (out[f * 2] + out[f * 2 + 1]));
                }
            }
        }
    }

    fn reset_speed_resampler(&mut self) {
        self.speed_phase = 0.0;
        self.speed_prev = [0.0, 0.0];
        self.speed_curr = [0.0, 0.0];
        self.speed_primed = false;
    }

    /// Renders `out` by resampling Deck A at `self.speed` using linear
    /// interpolation. Computes the exact number of source frames needed so
    /// Deck A is batch-popped under a single lock with zero dropped frames and
    /// zero heap allocations on the audio callback thread.
    fn render_stereo_variable_speed(&mut self, out: &mut [f32], fade_step: f32) {
        let frames = out.len() / 2;
        if frames == 0 {
            return;
        }
        let rate = (self.speed as f64).clamp(0.25, 4.0);

        // Compute exact number of source frames needed for `frames` output
        // frames using the same recurrence as the interpolation loop below.
        let mut sim_phase = if self.speed_primed {
            self.speed_phase
        } else {
            0.0
        };
        let mut needed_frames: usize = if self.speed_primed { 0 } else { 2 };
        for _ in 0..frames {
            sim_phase += rate;
            let adv = sim_phase.floor() as usize;
            sim_phase -= adv as f64;
            needed_frames += adv;
        }

        let needed_samples = needed_frames * 2;
        if self.speed_scratch.len() < needed_samples {
            self.speed_scratch.resize(needed_samples, 0.0);
        }
        let popped = if needed_frames > 0 {
            let scratch_slice = &mut self.speed_scratch[..needed_samples];
            self.deck_a
                .as_ref()
                .map(|a| a.pop_stereo_frames(scratch_slice))
                .unwrap_or(0)
        } else {
            0
        };

        let mut src_idx: usize = 0;
        let volume_gain = perceptual_volume_gain(self.volume);
        let mut track_loudness =
            self.deck_a.as_ref().and_then(|a| a.effective_loudness_db());
        let mut rendered = 0usize;

        for f in 0..frames {
            // Prime prev/curr on first callback or right after Deck B promotion.
            while !self.speed_primed {
                let first = if src_idx < popped {
                    let s = [
                        self.speed_scratch[src_idx * 2],
                        self.speed_scratch[src_idx * 2 + 1],
                    ];
                    src_idx += 1;
                    Some(s)
                } else {
                    self.deck_a
                        .as_ref()
                        .and_then(|a| a.pop_stereo_frame())
                        .map(|(l, r)| [l, r])
                };
                let Some(s0) = first else {
                    if !self.handle_deck_a_empty_for_speed() {
                        out[f * 2..].fill(0.0);
                        if self.should_push_visualizer() {
                            if let Ok(mut viz) = self.visualizer.try_lock() {
                                for i in 0..rendered {
                                    viz.push_mono(0.5 * (out[i * 2] + out[i * 2 + 1]));
                                }
                            }
                        }
                        return;
                    }
                    track_loudness = self
                        .deck_a
                        .as_ref()
                        .and_then(|a| a.effective_loudness_db());
                    continue;
                };
                let second = if src_idx < popped {
                    let s = [
                        self.speed_scratch[src_idx * 2],
                        self.speed_scratch[src_idx * 2 + 1],
                    ];
                    src_idx += 1;
                    Some(s)
                } else {
                    self.deck_a
                        .as_ref()
                        .and_then(|a| a.pop_stereo_frame())
                        .map(|(l, r)| [l, r])
                };
                let s1 = second.unwrap_or(s0);
                self.speed_prev = s0;
                self.speed_curr = s1;
                self.speed_phase = 0.0;
                self.speed_primed = true;
            }

            self.processing_state = ProcessingState::Ready;
            let t = self.speed_phase as f32;
            let mut l = self.speed_prev[0] + (self.speed_curr[0] - self.speed_prev[0]) * t;
            let mut r = self.speed_prev[1] + (self.speed_curr[1] - self.speed_prev[1]) * t;

            (l, r) = self.normalizer.process_stereo(l, r, track_loudness);
            (l, r) = self.eq.process_stereo(l, r);
            let g = if self.fade_gain < 1.0 {
                self.fade_gain = (self.fade_gain + fade_step).min(1.0);
                self.fade_gain
            } else {
                1.0
            };
            out[f * 2] = l * volume_gain * g;
            out[f * 2 + 1] = r * volume_gain * g;
            rendered = f + 1;

            // Advance fractional source cursor.
            self.speed_phase += rate;
            let adv = self.speed_phase.floor() as usize;
            self.speed_phase -= adv as f64;
            for _ in 0..adv {
                let next = if src_idx < popped {
                    let s = [
                        self.speed_scratch[src_idx * 2],
                        self.speed_scratch[src_idx * 2 + 1],
                    ];
                    src_idx += 1;
                    Some(s)
                } else {
                    self.deck_a
                        .as_ref()
                        .and_then(|a| a.pop_stereo_frame())
                        .map(|(la, ra)| [la, ra])
                };
                match next {
                    Some(s) => {
                        self.speed_prev = self.speed_curr;
                        self.speed_curr = s;
                    }
                    None => {
                        if self.handle_deck_a_empty_for_speed() {
                            // Deck B was promoted to Deck A; refresh loudness and re-prime on next output frame.
                            track_loudness = self
                                .deck_a
                                .as_ref()
                                .and_then(|a| a.effective_loudness_db());
                            break;
                        } else {
                            // Completed or buffering: zero remaining output frames.
                            if rendered < frames {
                                out[rendered * 2..].fill(0.0);
                            }
                            if self.should_push_visualizer() {
                                if let Ok(mut viz) = self.visualizer.try_lock() {
                                    for i in 0..rendered {
                                        viz.push_mono(0.5 * (out[i * 2] + out[i * 2 + 1]));
                                    }
                                }
                            }
                            return;
                        }
                    }
                }
            }
        }

        if self.should_push_visualizer() {
            if let Ok(mut viz) = self.visualizer.try_lock() {
                for i in 0..rendered {
                    viz.push_mono(0.5 * (out[i * 2] + out[i * 2 + 1]));
                }
            }
        }
    }

    /// Handles Deck A running out of frames during variable-speed rendering.
    /// Returns `true` if Deck B was promoted and rendering should continue.
    fn handle_deck_a_empty_for_speed(&mut self) -> bool {
        let a_eof = self
            .deck_a
            .as_ref()
            .map(|a| a.eof.load(Ordering::Acquire) && a.is_buffer_empty())
            .unwrap_or(true);
        if a_eof {
            let a_premature_eof = self
                .deck_a
                .as_ref()
                .map(|a| {
                    let dur = a.duration_ms.load(Ordering::Relaxed);
                    let pos = a.position_ms();
                    dur >= 15_000 && pos.saturating_add(8_000) < dur
                })
                .unwrap_or(false);
            if self.deck_b.is_some() && !a_premature_eof {
                self.promote_deck_b();
                return true;
            }
            self.processing_state = ProcessingState::Completed;
            self.playing = false;
            self.track_completed_seq += 1;
            self.reset_speed_resampler();
            false
        } else {
            self.processing_state = ProcessingState::Buffering;
            false
        }
    }

    fn promote_deck_b(&mut self) {
        self.deck_a = self.deck_b.take();
        self.crossfade_active = false;
        self.crossfade_elapsed_frames = 0;
        self.crossfade_total_frames = 0;
        self.reset_speed_resampler();
        self.normalizer.reset_for_new_track();
        self.next_transition_seq += 1;
    }
}

/// Perceptual quadratic volume curve (`gain = v^2` for `v` in `0.0..=1.0`).
/// At 50% this yields -12 dB, at 10% -40 dB, and at 1% -80 dB — much quieter
/// at low percentages than linear (-40 dB at 1%) without dropping into total
/// silence like cubic (-120 dB at 1%), especially when loudness normalization
/// is active.
#[inline]
pub fn perceptual_volume_gain(volume: f32) -> f32 {
    let v = volume.clamp(0.0, 1.0);
    v * v
}

/// Equal-power crossfade gains (`cos(t * pi/2)`, `sin(t * pi/2)`), maintaining
/// constant perceived energy (`gain_a^2 + gain_b^2 == 1.0`) across the entire fade.
#[inline]
pub fn equal_power_gains(t: f32) -> (f32, f32) {
    let clamped = t.clamp(0.0, 1.0);
    let angle = clamped * FRAC_PI_2;
    (angle.cos(), angle.sin())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn perceptual_volume_uses_quadratic_curve() {
        assert_eq!(perceptual_volume_gain(0.0), 0.0);
        assert_eq!(perceptual_volume_gain(1.0), 1.0);
        assert!((perceptual_volume_gain(0.5) - 0.25).abs() < 1e-6);
        assert!((perceptual_volume_gain(0.1) - 0.01).abs() < 1e-6);
        assert!((perceptual_volume_gain(0.01) - 1e-4).abs() < 1e-7);
        assert_eq!(perceptual_volume_gain(-0.5), 0.0);
        assert_eq!(perceptual_volume_gain(1.5), 1.0);
    }

    #[test]
    fn snapshot_does_not_hide_a_decoder_underrun() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/hls_mp3_0.mp3");
        let deck = DecodedDeck::spawn(crate::decoder::TrackSpec {
            uri: path.to_string(), headers: Vec::new(), blowfish_stripe_key: None,
            loudness_db: None, initial_position_ms: 0, is_hls: false,
        }, 44100, false);
        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
        while !deck.eof.load(Ordering::Acquire) {
            assert!(std::time::Instant::now() < deadline);
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        let mut scratch = [0.0; 4096];
        deck.cancel();
        while !deck.is_buffer_empty() {
            deck.pop_stereo_frames(&mut scratch);
            std::thread::yield_now();
        }
        assert!(deck.ready.load(Ordering::Acquire));
        deck.eof.store(false, Ordering::Release); // Simulate a stalled network, not EOF.
        let mut mixer = AudioMixer::new(44100);
        mixer.deck_a = Some(deck);
        mixer.processing_state = ProcessingState::Buffering;
        assert_eq!(mixer.snapshot().processing_state, ProcessingState::Buffering);
    }

    #[test]
    fn equal_power_crossfade_preserves_constant_energy() {
        for i in 0..=100 {
            let t = i as f32 / 100.0;
            let (a, b) = equal_power_gains(t);
            let power = a * a + b * b;
            assert!(
                (power - 1.0).abs() < 1e-5,
                "Equal-power violation at t={t}: a^2+b^2={power}"
            );
        }
    }

    #[test]
    fn variable_speed_advances_position_faster_and_renders_audio() {
        let path = concat!(env!("CARGO_MANIFEST_DIR"), "/tests/fixtures/hls_mp3_0.mp3");
        let spawn_ready = || {
            let deck = DecodedDeck::spawn(
                crate::decoder::TrackSpec {
                    uri: path.to_string(),
                    headers: Vec::new(),
                    blowfish_stripe_key: None,
                    loudness_db: None,
                    initial_position_ms: 0,
                    is_hls: false,
                },
                44100,
                false,
            );
            let deadline = std::time::Instant::now() + std::time::Duration::from_secs(2);
            while !deck.eof.load(Ordering::Acquire) {
                assert!(std::time::Instant::now() < deadline);
                std::thread::sleep(std::time::Duration::from_millis(1));
            }
            deck
        };

        let mut mixer_1x = AudioMixer::new(44100);
        mixer_1x.swap_track(spawn_ready(), true);
        mixer_1x.speed = 1.0;

        let mut mixer_fast = AudioMixer::new(44100);
        mixer_fast.swap_track(spawn_ready(), true);
        mixer_fast.speed = 1.05;

        let mut buf_1x = vec![0.0_f32; 1024 * 2];
        let mut buf_fast = vec![0.0_f32; 1024 * 2];
        let mut energy_fast = 0.0_f32;
        for _ in 0..12 {
            mixer_1x.render_stereo(&mut buf_1x);
            mixer_fast.render_stereo(&mut buf_fast);
            energy_fast += buf_fast.iter().map(|s| s * s).sum::<f32>();
        }

        let pos_1x = mixer_1x.snapshot().position_ms;
        let pos_fast = mixer_fast.snapshot().position_ms;
        assert!(energy_fast > 0.01, "expected non-silent variable-speed audio");
        let ratio = pos_fast as f64 / pos_1x.max(1) as f64;
        assert!(
            (ratio - 1.05).abs() < 0.02,
            "expected ~1.05x position advance, got pos_1x={pos_1x}ms pos_fast={pos_fast}ms (ratio={ratio:.4})"
        );
    }
}
