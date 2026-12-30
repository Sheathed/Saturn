//! Streaming audio source reader & `symphonia` decoder for Saturn.
//!
//! Supports:
//! - Local filesystem paths (`file://` or raw path)
//! - HTTP / HTTPS progressive streams (including `http://127.0.0.1` proxy URLs)
//! - Inline Deezer Blowfish-CBC stripe decryption (no local HTTP proxy needed)
//! - HLS (`.m3u8`) playlists (master + media playlists + `#EXT-X-MAP` init segment)
//! - All `symphonia` codecs (FLAC, MP3, AAC/M4A, Vorbis/Ogg, Opus/WebM/MKV, WAV, ALAC)

use crate::blowfish::{BlowfishStripeDecryptingReader, BLOWFISH_STRIPE_SIZE};
use std::collections::VecDeque;
use std::fs::File;
use std::io::{self, Cursor, Read, Seek, SeekFrom};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::Duration;
use symphonia::core::audio::SampleBuffer;
use symphonia::core::codecs::{CodecParameters, Decoder, DecoderOptions, CODEC_TYPE_MP3, CODEC_TYPE_NULL};
use symphonia::core::errors::Error as SymphoniaError;
use symphonia::core::formats::{FormatOptions, SeekMode, SeekTo};
use symphonia::core::io::{MediaSource, MediaSourceStream};
use symphonia::core::meta::MetadataOptions;
use symphonia::core::probe::Hint;
use symphonia::core::units::Time;

/// Configuration for a single track loaded into a decoder deck.
#[derive(Clone, Debug)]
pub struct TrackSpec {
    pub uri: String,
    pub headers: Vec<(String, String)>,
    pub blowfish_stripe_key: Option<Vec<u8>>,
    pub loudness_db: Option<f32>,
    pub initial_position_ms: u64,
    pub is_hls: bool,
}

/// Shared PCM buffer between the background decode thread and the real-time mixer.
pub struct DecodedDeck {
    pub spec: TrackSpec,
    buffer: Arc<(Mutex<DeckBuffer>, Condvar)>,
    cancel: Arc<AtomicBool>,
    seek_request_ms: Arc<Mutex<Option<u64>>>,
    seek_gen: Arc<AtomicU64>,
    pub sample_rate: Arc<AtomicU32>,
    pub duration_ms: Arc<AtomicU64>,
    pub buffered_ms: Arc<AtomicU64>,
    pub ready: Arc<AtomicBool>,
    pub eof: Arc<AtomicBool>,
    pub failed: Arc<Mutex<Option<String>>>,
    /// Optional loudness (LUFS) parsed from embedded ReplayGain / R128 tags.
    pub detected_loudness_db: Arc<Mutex<Option<f32>>>,
    target_sample_rate: Arc<AtomicU32>,
    bit_perfect: Arc<AtomicBool>,
    thread: Option<JoinHandle<()>>,
    /// Last successfully read position so a contended lock doesn't report 0.
    last_position_ms: AtomicU64,
}

struct DeckBuffer {
    /// Interleaved stereo `f32` samples (L, R, L, R, ...) at `output_sample_rate`.
    samples: VecDeque<f32>,
    /// Current playback frame offset corresponding to the front of `samples`.
    front_frame: u64,
    /// Total frames decoded so far (for `buffered_ms`).
    decoded_frames: u64,
    /// Sample rate of the PCM currently stored in `samples`.
    pcm_sample_rate: u32,
}

// Keep a lean decoded stereo PCM ring buffer ahead of the audio sink while
// `HttpMediaSource` proactively prefetches compressed bytes in RAM.
#[cfg(any(target_os = "android", target_os = "ios"))]
const MAX_BUFFER_FRAMES: usize = 48_000 * 8; // ~3.0 MiB at 48 kHz f32 per deck
#[cfg(not(any(target_os = "android", target_os = "ios")))]
const MAX_BUFFER_FRAMES: usize = 48_000 * 15; // ~5.7 MiB at 48 kHz f32 per deck

impl DecodedDeck {
    pub fn spawn(spec: TrackSpec, target_sample_rate: u32, bit_perfect: bool) -> Self {
        let spec_initial_pos_ms = spec.initial_position_ms;
        let buffer = Arc::new((
            Mutex::new(DeckBuffer {
                samples: VecDeque::with_capacity(48_000 * 4),
                front_frame: (spec.initial_position_ms * target_sample_rate.max(8000) as u64) / 1000,
                decoded_frames: 0,
                pcm_sample_rate: target_sample_rate.max(8000),
            }),
            Condvar::new(),
        ));
        let cancel = Arc::new(AtomicBool::new(false));
        let seek_request_ms = Arc::new(Mutex::new(None));
        let seek_gen = Arc::new(AtomicU64::new(0));
        let sample_rate = Arc::new(AtomicU32::new(target_sample_rate.max(8000)));
        let duration_ms = Arc::new(AtomicU64::new(0));
        let buffered_ms = Arc::new(AtomicU64::new(0));
        let ready = Arc::new(AtomicBool::new(false));
        let eof = Arc::new(AtomicBool::new(false));
        let failed = Arc::new(Mutex::new(None));
        let detected_loudness_db = Arc::new(Mutex::new(None));
        let target_sr = Arc::new(AtomicU32::new(target_sample_rate.max(8000)));
        let bp = Arc::new(AtomicBool::new(bit_perfect));

        let t_spec = spec.clone();
        let t_buf = Arc::clone(&buffer);
        let t_cancel = Arc::clone(&cancel);
        let t_seek = Arc::clone(&seek_request_ms);
        let t_seek_gen = Arc::clone(&seek_gen);
        let t_sr = Arc::clone(&sample_rate);
        let t_dur = Arc::clone(&duration_ms);
        let t_buffered = Arc::clone(&buffered_ms);
        let t_ready = Arc::clone(&ready);
        let t_eof = Arc::clone(&eof);
        let t_failed = Arc::clone(&failed);
        let t_detected_loudness = Arc::clone(&detected_loudness_db);
        let t_target_sr = Arc::clone(&target_sr);
        let t_bp = Arc::clone(&bp);

        let handle = thread::Builder::new()
            .name("saturn-decoder".into())
            .spawn(move || {
                // A panic here (e.g. inside a codec during rapid seeking) used to
                // kill the thread silently and leave the player buffering
                // forever. Convert it into a normal decode failure instead.
                let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    decode_loop(
                        &t_spec,
                        &t_buf,
                        &t_cancel,
                        &t_seek,
                        &t_seek_gen,
                        &t_sr,
                        &t_dur,
                        &t_buffered,
                        &t_ready,
                        &t_eof,
                        &t_detected_loudness,
                        &t_target_sr,
                        &t_bp,
                    )
                }))
                .unwrap_or_else(|_| Err("Audio decoder crashed".to_string()));
                if let Err(err) = res {
                    if !t_cancel.load(Ordering::Relaxed) {
                        *t_failed.lock().unwrap() = Some(err);
                        t_eof.store(true, Ordering::Release);
                    }
                }
                // Return freed HTTP block-cache and decoder buffers to the OS
                // on glibc Linux instead of leaving them parked in malloc arenas.
                trim_native_heap();
            })
            .ok();

        Self {
            spec,
            buffer,
            cancel,
            seek_request_ms,
            seek_gen,
            sample_rate,
            duration_ms,
            buffered_ms,
            ready,
            eof,
            failed,
            detected_loudness_db,
            target_sample_rate: target_sr,
            bit_perfect: bp,
            thread: handle,
            last_position_ms: AtomicU64::new(spec_initial_pos_ms),
        }
    }

    pub fn set_target_sample_rate(&self, sr: u32, bit_perfect: bool) {
        let clamped = sr.max(8000);
        let prev = self.target_sample_rate.swap(clamped, Ordering::Relaxed);
        self.bit_perfect.store(bit_perfect, Ordering::Relaxed);
        if prev != clamped {
            // Flush any PCM already buffered at the previous sample rate so it
            // isn't played back at the wrong pitch/speed (e.g. 48kHz PCM on a
            // 44.1kHz bit-perfect AAudio stream).
            let cur_ms = self.position_ms();
            self.request_seek(cur_ms);
        }
    }

    pub fn effective_loudness_db(&self) -> Option<f32> {
        if let Some(db) = self.spec.loudness_db {
            return Some(db);
        }
        self.detected_loudness_db.try_lock().ok().and_then(|g| *g)
    }

    pub fn request_seek(&self, position_ms: u64) {
        {
            let mut req = self.seek_request_ms.lock().unwrap();
            *req = Some(position_ms);
            self.seek_gen.fetch_add(1, Ordering::AcqRel);
        }
        self.eof.store(false, Ordering::Release);
        self.ready.store(false, Ordering::Release);
        let (lock, cvar) = &*self.buffer;
        if let Ok(mut guard) = lock.lock() {
            guard.samples.clear();
            let sr = guard.pcm_sample_rate.max(8000) as u64;
            guard.front_frame = (position_ms * sr) / 1000;
            cvar.notify_all();
        }
    }

    pub fn position_ms(&self) -> u64 {
        let (lock, _) = &*self.buffer;
        if let Ok(guard) = lock.try_lock() {
            let sr = guard.pcm_sample_rate.max(8000) as u64;
            let ms = (guard.front_frame * 1000) / sr;
            self.last_position_ms.store(ms, Ordering::Relaxed);
            return ms;
        }
        self.last_position_ms.load(Ordering::Relaxed)
    }

    pub fn remaining_ms(&self) -> Option<u64> {
        let dur = self.duration_ms.load(Ordering::Relaxed);
        if dur == 0 {
            return None;
        }
        let pos = self.position_ms();
        Some(dur.saturating_sub(pos))
    }

    /// Pop one stereo frame `(l, r)` for the audio mixer. Returns `None` if buffering or EOF.
    pub fn pop_stereo_frame(&self) -> Option<(f32, f32)> {
        let (lock, cvar) = &*self.buffer;
        let mut guard = lock.lock().ok()?;
        if guard.samples.len() < 2 {
            return None;
        }
        let l = guard.samples.pop_front()?;
        let r = guard.samples.pop_front()?;
        guard.front_frame += 1;
        if guard.samples.len() < MAX_BUFFER_FRAMES {
            cvar.notify_one();
        }
        Some((l, r))
    }

    /// Pop up to `out.len() / 2` stereo frames under a single mutex lock,
    /// avoiding per-sample `try_lock` contention dropouts in the audio callback.
    pub fn pop_stereo_frames(&self, out: &mut [f32]) -> usize {
        let max_frames = out.len() / 2;
        if max_frames == 0 {
            return 0;
        }
        let (lock, cvar) = &*self.buffer;
        let mut guard = match lock.try_lock() {
            Ok(g) => g,
            Err(_) => return 0,
        };
        let avail_frames = guard.samples.len() / 2;
        let take_frames = avail_frames.min(max_frames);
        if take_frames == 0 {
            return 0;
        }
        for i in 0..(take_frames * 2) {
            out[i] = guard.samples.pop_front().unwrap_or(0.0);
        }
        guard.front_frame += take_frames as u64;
        if guard.samples.len() < MAX_BUFFER_FRAMES {
            cvar.notify_one();
        }
        take_frames
    }

    pub fn is_buffer_empty(&self) -> bool {
        let (lock, _) = &*self.buffer;
        lock.try_lock().map(|g| g.samples.len() < 2).unwrap_or(false)
    }

    pub fn cancel(&self) {
        self.cancel.store(true, Ordering::Release);
        let (_, cvar) = &*self.buffer;
        cvar.notify_all();
    }
}

#[cfg(all(target_os = "linux", target_env = "gnu"))]
fn trim_native_heap() {
    extern "C" {
        fn malloc_trim(pad: usize) -> std::ffi::c_int;
    }
    // SAFETY: `malloc_trim(0)` is a thread-safe glibc hint to release unused
    // heap pages back to the OS.
    unsafe {
        let _ = malloc_trim(0);
    }
}

#[cfg(not(all(target_os = "linux", target_env = "gnu")))]
#[inline]
fn trim_native_heap() {}

impl Drop for DecodedDeck {
    fn drop(&mut self) {
        self.cancel();
        // Detach thread if it's blocked on network I/O so Drop never stalls the UI/audio thread.
        let _ = self.thread.take();
    }
}

const SUPERSEDED_IO_ERR_MSG: &str = "saturn: superseded by newer seek or cancel";

#[inline]
fn superseded_io_error() -> io::Error {
    // Never use `io::ErrorKind::Interrupted` here: Rust's `std::io::Read` helpers
    // and Symphonia's `MediaSourceStream::read_buf_exact` treat `Interrupted` as
    // POSIX `EINTR` and retry `read()` forever in a tight 100% CPU loop while the
    // cancel/seek flag remains set.
    io::Error::new(io::ErrorKind::Other, SUPERSEDED_IO_ERR_MSG)
}

#[inline]
fn is_superseded_io_error(err: &io::Error) -> bool {
    err.kind() == io::ErrorKind::Other
        && err
            .get_ref()
            .map(|inner| inner.to_string() == SUPERSEDED_IO_ERR_MSG)
            .unwrap_or(false)
}

/// Compute track duration in milliseconds using `codec_params.time_base` when
/// available (e.g. Matroska/WebM stores `n_frames` in `timestamp_scale` ticks,
/// typically 1 ms, rather than audio samples at `sample_rate`).
fn duration_ms_from_codec_params(
    codec_params: &symphonia::core::codecs::CodecParameters,
) -> u64 {
    if let (Some(n_frames), Some(tb)) = (codec_params.n_frames, codec_params.time_base) {
        let t = tb.calc_time(n_frames);
        return t
            .seconds
            .saturating_mul(1000)
            .saturating_add((t.frac * 1000.0).round() as u64);
    }
    if let (Some(n_frames), Some(sr)) = (codec_params.n_frames, codec_params.sample_rate) {
        if sr > 0 {
            return (n_frames.saturating_mul(1000)) / sr as u64;
        }
    }
    0
}

#[allow(clippy::too_many_arguments)]
fn decode_loop(
    spec: &TrackSpec,
    buffer: &Arc<(Mutex<DeckBuffer>, Condvar)>,
    cancel: &Arc<AtomicBool>,
    seek_request_ms: &Arc<Mutex<Option<u64>>>,
    seek_gen: &Arc<AtomicU64>,
    sample_rate_out: &Arc<AtomicU32>,
    duration_ms_out: &Arc<AtomicU64>,
    buffered_ms_out: &Arc<AtomicU64>,
    ready_out: &Arc<AtomicBool>,
    eof_out: &Arc<AtomicBool>,
    detected_loudness_out: &Arc<Mutex<Option<f32>>>,
    target_sr_atomic: &Arc<AtomicU32>,
    bit_perfect_atomic: &Arc<AtomicBool>,
) -> Result<(), String> {
    if spec.is_hls || spec.uri.to_ascii_lowercase().contains(".m3u8") {
        return decode_hls_playlist(
            spec,
            buffer,
            cancel,
            sample_rate_out,
            duration_ms_out,
            buffered_ms_out,
            ready_out,
            eof_out,
            target_sr_atomic,
            bit_perfect_atomic,
        );
    }

    let active_seek_gen = Arc::new(AtomicU64::new(seek_gen.load(Ordering::Acquire)));
    let (source, ext_hint, readahead) = open_media_source(spec, cancel, seek_gen, &active_seek_gen)?;
    let mss = MediaSourceStream::new(source, Default::default());
    let mut hint = Hint::new();
    if let Some(ext) = ext_hint {
        hint.with_extension(&ext);
    }

    let mut probed = match symphonia::default::get_probe().format(
        &hint,
        mss,
        &FormatOptions {
            enable_gapless: true,
            ..Default::default()
        },
        &MetadataOptions::default(),
    ) {
        Ok(p) => p,
        Err(_) if cancel.load(Ordering::Acquire) => return Ok(()),
        Err(e) => return Err(format!("Unsupported or invalid audio stream: {e}")),
    };

    // Extract ReplayGain / R128 loudness tags from container metadata if present
    if spec.loudness_db.is_none() {
        let mut tag_lufs = probed
            .metadata
            .get()
            .and_then(|m| m.current().and_then(extract_replaygain_lufs));
        if tag_lufs.is_none() {
            tag_lufs = probed
                .format
                .metadata()
                .current()
                .and_then(extract_replaygain_lufs);
        }
        if let Some(lufs) = tag_lufs {
            *detected_loudness_out.lock().unwrap() = Some(lufs);
        }
    }

    let mut format = probed.format;
    let track = format
        .tracks()
        .iter()
        .find(|t| t.codec_params.codec != CODEC_TYPE_NULL)
        .ok_or_else(|| "No playable audio track found".to_string())?;
    let track_id = track.id;
    let codec_params = track.codec_params.clone();
    let src_sr = codec_params.sample_rate.unwrap_or(44100);
    sample_rate_out.store(src_sr, Ordering::Relaxed);

    let dur_ms = duration_ms_from_codec_params(&codec_params);
    if dur_ms > 0 {
        duration_ms_out.store(dur_ms, Ordering::Relaxed);
    }

    let codec_registry = crate::opus_decoder::build_codec_registry();
    let mut decoder = codec_registry
        .make(&codec_params, &DecoderOptions::default())
        .map_err(|e| format!("Failed to initialize codec decoder: {e}"))?;

    let is_http = spec.uri.starts_with("http://") || spec.uri.starts_with("https://");

    if spec.initial_position_ms > 0 {
        let secs = spec.initial_position_ms / 1000;
        let frac = (spec.initial_position_ms % 1000) as f64 / 1000.0;
        let make_target = || SeekTo::Time {
            time: Time::new(secs, frac),
            track_id: Some(track_id),
        };
        let (primary, fallback) = if is_http {
            (SeekMode::Coarse, SeekMode::Accurate)
        } else {
            (SeekMode::Accurate, SeekMode::Coarse)
        };
        let _ = format
            .seek(primary, make_target())
            .or_else(|_| format.seek(fallback, make_target()));
        decoder.reset();
    }

    let mut resampler = LinearStereoResampler::new();
    let mut sample_buf: Option<(symphonia::core::audio::SignalSpec, SampleBuffer<f32>)> = None;
    let mut has_decoded_any = false;
    let mut consecutive_resets: u32 = 0;
    let mut consecutive_decode_errors: u32 = 0;

    loop {
        if cancel.load(Ordering::Acquire) {
            return Ok(());
        }

        // Handle pending seek request: read seek_request_ms and seek_gen under
        // the same lock as request_seek() so active_seek_gen can never lag
        // behind seek_gen with seek_request_ms == None.
        let pending_seek = {
            let mut req = seek_request_ms.lock().unwrap();
            req.take().map(|ms| (ms, seek_gen.load(Ordering::Acquire)))
        };
        if let Some((seek_ms, gen)) = pending_seek {
            active_seek_gen.store(gen, Ordering::Release);
            let secs = seek_ms / 1000;
            let frac = (seek_ms % 1000) as f64 / 1000.0;
            let make_target = || SeekTo::Time {
                time: Time::new(secs, frac),
                track_id: Some(track_id),
            };
            let (primary, fallback) = if is_http {
                (SeekMode::Coarse, SeekMode::Accurate)
            } else {
                (SeekMode::Accurate, SeekMode::Coarse)
            };
            let seek_res = format.seek(primary, make_target()).or_else(|e| {
                // If superseded by a newer seek, abort immediately instead of
                // running a second fallback seek pass.
                if seek_gen.load(Ordering::Acquire) != gen || cancel.load(Ordering::Acquire) {
                    Err(e)
                } else {
                    format.seek(fallback, make_target())
                }
            });
            // If a newer seek arrived while this seek was in flight, loop
            // immediately to execute only the latest target.
            if cancel.load(Ordering::Acquire) {
                return Ok(());
            }
            if seek_gen.load(Ordering::Acquire) != gen {
                continue;
            }
            match seek_res {
                Ok(_) => {
                    decoder.reset();
                    resampler.reset();
                    eof_out.store(false, Ordering::Release);
                    let (lock, _) = &**buffer;
                    if let Ok(mut guard) = lock.lock() {
                        guard.samples.clear();
                        let out_sr =
                            effective_output_sr(src_sr, target_sr_atomic, bit_perfect_atomic);
                        guard.pcm_sample_rate = out_sr;
                        guard.front_frame = (seek_ms * out_sr as u64) / 1000;
                        guard.decoded_frames = guard.front_frame;
                    }
                }
                Err(e) => {
                    let dur_ms = duration_ms_out.load(Ordering::Relaxed);
                    let at_end = matches!(
                        e,
                        SymphoniaError::SeekError(symphonia::core::errors::SeekErrorKind::OutOfRange)
                    ) || (dur_ms > 0 && seek_ms + 500 >= dur_ms);
                    if at_end {
                        eof_out.store(true, Ordering::Release);
                        if wait_for_seek_or_cancel(buffer, cancel, seek_request_ms) {
                            return Ok(());
                        }
                        continue;
                    } else if has_decoded_any {
                        // Stream rejected seek (e.g. non-seekable); resume decoding
                        // instead of staying stuck in Buffering forever.
                        ready_out.store(true, Ordering::Release);
                    } else {
                        return Err(format!("Seek failed: {e}"));
                    }
                }
            }
        }

        // Backpressure: wait if ring buffer already has enough decoded PCM,
        // while continuing to pump compressed HTTP read-ahead blocks in RAM.
        loop {
            let prefetch_active = readahead.as_ref().map(|ra| ra.pump()).unwrap_or(false);
            let (lock, cvar) = &**buffer;
            let guard = lock.lock().unwrap();
            if guard.samples.len() < MAX_BUFFER_FRAMES * 2
                || cancel.load(Ordering::Acquire)
                || seek_request_ms.lock().unwrap().is_some()
            {
                break;
            }
            let wait_ms = if prefetch_active { 50 } else { 250 };
            let _ = cvar.wait_timeout(guard, Duration::from_millis(wait_ms)).unwrap();
        }
        if cancel.load(Ordering::Acquire) {
            return Ok(());
        }

        let packet = match format.next_packet() {
            Ok(p) => {
                consecutive_resets = 0;
                p
            }
            Err(SymphoniaError::IoError(e)) if e.kind() == io::ErrorKind::UnexpectedEof => {
                eof_out.store(true, Ordering::Release);
                if wait_for_seek_or_cancel(buffer, cancel, seek_request_ms) {
                    return Ok(());
                }
                continue;
            }
            Err(SymphoniaError::ResetRequired) => {
                consecutive_resets += 1;
                if consecutive_resets > 64 {
                    return Err("Decoder stuck in repeated reset loop".to_string());
                }
                decoder.reset();
                continue;
            }
            Err(SymphoniaError::IoError(e)) if is_superseded_io_error(&e) => {
                if cancel.load(Ordering::Acquire) {
                    return Ok(());
                }
                // Sync active_seek_gen if no seek is queued so we can never
                // busy-spin on a stale seek_gen mismatch.
                let req = seek_request_ms.lock().unwrap();
                if req.is_none() {
                    active_seek_gen.store(seek_gen.load(Ordering::Acquire), Ordering::Release);
                }
                continue;
            }
            Err(SymphoniaError::IoError(e)) if e.kind() == io::ErrorKind::ConnectionAborted => {
                // Mid-stream HTTP reconnect failed (e.g. expired signed CDN URL).
                // Report as an error so Dart can refresh the URL and resume instead
                // of silently skipping to the next track.
                return Err(format!("Stream connection expired: {e}"));
            }
            Err(e) => {
                // Only treat trailing errors as normal EOF if we are actually near
                // the end of the track (or duration is unknown). Mid-track errors
                // should surface so Dart can re-resolve a fresh URL.
                let dur_ms = duration_ms_out.load(Ordering::Relaxed);
                let buf_ms = buffered_ms_out.load(Ordering::Relaxed);
                let near_end = dur_ms == 0 || buf_ms + 3000 >= dur_ms;
                if has_decoded_any && near_end {
                    eof_out.store(true, Ordering::Release);
                    if wait_for_seek_or_cancel(buffer, cancel, seek_request_ms) {
                        return Ok(());
                    }
                    continue;
                }
                return Err(format!("Packet read error: {e}"));
            }
        };

        if packet.track_id() != track_id {
            continue;
        }

        let decoded = match decoder.decode(&packet) {
            Ok(d) => {
                consecutive_decode_errors = 0;
                d
            }
            Err(SymphoniaError::DecodeError(_)) => {
                consecutive_decode_errors += 1;
                if consecutive_decode_errors > 256 {
                    return Err("Too many consecutive audio decode errors".to_string());
                }
                continue;
            }
            Err(SymphoniaError::IoError(e)) if e.kind() == io::ErrorKind::UnexpectedEof => {
                eof_out.store(true, Ordering::Release);
                if wait_for_seek_or_cancel(buffer, cancel, seek_request_ms) {
                    return Ok(());
                }
                continue;
            }
            Err(e) => return Err(format!("Decode error: {e}")),
        };

        let pkt_spec = *decoded.spec();
        let pkt_sr = pkt_spec.rate;
        let channels = pkt_spec.channels.count().max(1);
        sample_rate_out.store(pkt_sr, Ordering::Relaxed);

        let need_new_buf = match sample_buf {
            Some((ref prev_spec, ref buf)) => {
                *prev_spec != pkt_spec || buf.capacity() < decoded.frames() * channels
            }
            None => true,
        };
        if need_new_buf {
            sample_buf = Some((
                pkt_spec,
                SampleBuffer::<f32>::new(decoded.capacity() as u64, pkt_spec),
            ));
        }
        let (_, ref mut buf) = sample_buf.as_mut().unwrap();
        buf.copy_interleaved_ref(decoded);
        let interleaved = buf.samples();

        let out_sr = effective_output_sr(pkt_sr, target_sr_atomic, bit_perfect_atomic);
        let stereo_out = resampler.process(interleaved, channels, pkt_sr, out_sr);

        {
            let (lock, _) = &**buffer;
            let mut guard = lock.lock().unwrap();
            guard.pcm_sample_rate = out_sr;
            guard.samples.extend(stereo_out.iter().copied());
            guard.decoded_frames += (stereo_out.len() / 2) as u64;
            let buffered = (guard.decoded_frames * 1000) / out_sr.max(8000) as u64;
            buffered_ms_out.store(buffered, Ordering::Relaxed);
        }
        has_decoded_any = true;
        ready_out.store(true, Ordering::Release);
    }
}

/// Park the decoder thread at EOF until either `cancel` is set (returns `true`)
/// or a new `seek_request_ms` arrives (returns `false`) so seeking into an
/// already-decoded or completed track works without respawning the stream.
fn wait_for_seek_or_cancel(
    buffer: &Arc<(Mutex<DeckBuffer>, Condvar)>,
    cancel: &Arc<AtomicBool>,
    seek_request_ms: &Arc<Mutex<Option<u64>>>,
) -> bool {
    let (lock, cvar) = &**buffer;
    let mut guard = lock.lock().unwrap();
    while !cancel.load(Ordering::Acquire) {
        if seek_request_ms.lock().unwrap().is_some() {
            return false;
        }
        let (g, _) = cvar.wait_timeout(guard, Duration::from_millis(500)).unwrap();
        guard = g;
    }
    true
}

/// Always match the active audio sink's sample rate so playback speed is always
/// exact 1.0x. When `bit_perfect` is enabled, the sink itself switches its hardware
/// sample rate to `src_sr`; once `sink_sr == src_sr`, `LinearStereoResampler` takes
/// its zero-modification passthrough fast path.
fn effective_output_sr(
    _src_sr: u32,
    target_sr_atomic: &Arc<AtomicU32>,
    _bit_perfect_atomic: &Arc<AtomicBool>,
) -> u32 {
    target_sr_atomic.load(Ordering::Relaxed).max(8000)
}

/// Extract track integrated loudness (LUFS) from container metadata tags:
/// - `REPLAYGAIN_TRACK_GAIN` (relative to -18 LUFS, e.g. `"-6.42 dB"` -> `-11.58 LUFS`)
/// - `R128_TRACK_GAIN` (Opus/Ogg Q7.8 fixed-point dB relative to -23 LUFS)
fn extract_replaygain_lufs(rev: &symphonia::core::meta::MetadataRevision) -> Option<f32> {
    for tag in rev.tags() {
        let key = tag.key.to_ascii_uppercase();
        let val_str = tag.value.to_string();
        if key == "REPLAYGAIN_TRACK_GAIN" {
            let num_str = val_str
                .trim()
                .trim_end_matches("dB")
                .trim_end_matches("db")
                .trim_end_matches("DB")
                .trim();
            if let Ok(gain_db) = num_str.parse::<f32>() {
                if gain_db.is_finite() {
                    // ReplayGain reference is -18.0 LUFS: track_lufs = -18.0 - gain_db
                    return Some(-18.0 - gain_db);
                }
            }
        } else if key == "R128_TRACK_GAIN" {
            if let Ok(q78) = val_str.trim().parse::<i32>() {
                let gain_db = q78 as f32 / 256.0;
                // Opus R128 reference is -23.0 LUFS
                return Some(-23.0 - gain_db);
            }
        }
    }
    None
}

/// Basic HLS `.m3u8` playlist reader for non-DRM SoundCloud / live radio streams.
#[allow(clippy::too_many_arguments)]
fn decode_hls_playlist(
    spec: &TrackSpec,
    buffer: &Arc<(Mutex<DeckBuffer>, Condvar)>,
    cancel: &Arc<AtomicBool>,
    sample_rate_out: &Arc<AtomicU32>,
    duration_ms_out: &Arc<AtomicU64>,
    buffered_ms_out: &Arc<AtomicU64>,
    ready_out: &Arc<AtomicBool>,
    eof_out: &Arc<AtomicBool>,
    target_sr_atomic: &Arc<AtomicU32>,
    bit_perfect_atomic: &Arc<AtomicBool>,
) -> Result<(), String> {
    let agent = build_http_agent_for(&spec.uri);
    let initial_text = fetch_text(&agent, &spec.uri, &spec.headers)?;
    let (media_url, first_playlist) =
        resolve_hls_media_playlist(&agent, &spec.uri, &initial_text, &spec.headers)?;

    let is_live = first_playlist.is_live;
    if !is_live && first_playlist.total_duration_ms > 0 {
        duration_ms_out.store(first_playlist.total_duration_ms, Ordering::Relaxed);
    }

    let mut cached_init_url: Option<String> = None;
    let mut cached_init_bytes: Option<Vec<u8>> = None;
    let mut resampler = LinearStereoResampler::new();
    let mut mp3_decoder: Option<Box<dyn Decoder>> = None;

    let seek_ms = if is_live { 0 } else { spec.initial_position_ms };
    let mut current_playlist = first_playlist;
    let mut last_played_seq: Option<u64> = None;
    let mut consecutive_refresh_errors = 0_u32;

    loop {
        if cancel.load(Ordering::Acquire) {
            return Ok(());
        }

        if current_playlist.init_segment != cached_init_url {
            cached_init_url = current_playlist.init_segment.clone();
            cached_init_bytes = cached_init_url
                .as_deref()
                .and_then(|u| fetch_bytes(&agent, u, &spec.headers).ok());
        }

        let segments = std::mem::take(&mut current_playlist.segments);
        let to_play: Vec<(u64, HlsSegment)> = if is_live {
            match last_played_seq {
                None => {
                    // Start near the live edge (last 3 segments) so live radio
                    // starts quickly without replaying an entire DVR window.
                    let len = segments.len();
                    let skip = len.saturating_sub(3);
                    segments
                        .into_iter()
                        .enumerate()
                        .skip(skip)
                        .map(|(i, s)| (current_playlist.media_sequence + i as u64, s))
                        .collect()
                }
                Some(last_seq) => segments
                    .into_iter()
                    .enumerate()
                    .filter_map(|(i, s)| {
                        let seq = current_playlist.media_sequence + i as u64;
                        if seq > last_seq {
                            Some((seq, s))
                        } else {
                            None
                        }
                    })
                    .collect(),
            }
        } else {
            let target_segment = segments
                .iter()
                .position(|s| s.start_ms.saturating_add(s.duration_ms) > seek_ms)
                .unwrap_or(segments.len().saturating_sub(1));
            // Decode the previous segment for MP3 reservoir warmup, but do not emit it.
            let start_segment = if seek_ms > 0 {
                target_segment.saturating_sub(1)
            } else {
                0
            };
            segments
                .into_iter()
                .enumerate()
                .skip(start_segment)
                .map(|(i, s)| (current_playlist.media_sequence + i as u64, s))
                .collect()
        };

        for (seq, segment) in to_play {
            if cancel.load(Ordering::Acquire) {
                return Ok(());
            }
            let seg_url = segment.url;
            let seg_bytes = match fetch_bytes(&agent, &seg_url, &spec.headers) {
                Ok(b) => b,
                Err(_) => continue,
            };
            let combined = if let Some(ref init) = cached_init_bytes {
                let mut v = Vec::with_capacity(init.len() + seg_bytes.len());
                v.extend_from_slice(init);
                v.extend_from_slice(&seg_bytes);
                v
            } else {
                seg_bytes
            };

            // YouTube live HLS delivers MPEG-TS (.ts) segments containing ADTS AAC
            // (or MP3) audio. Symphonia doesn't have an MPEG-TS demuxer, so strip
            // the TS/PES framing into raw elementary audio frames first.
            let (payload_bytes, ext_hint) = if is_mpegts(&combined) {
                match extract_mpegts_audio(&combined) {
                    Some((audio, ext)) if !audio.is_empty() => (audio, Some(ext.to_string())),
                    _ => continue,
                }
            } else {
                (combined, guess_ext_from_uri(&seg_url))
            };

            let cursor = Cursor::new(payload_bytes);
            let mss = MediaSourceStream::new(Box::new(cursor), Default::default());
            let mut hint = Hint::new();
            if let Some(ext) = ext_hint {
                hint.with_extension(&ext);
            }
            let probed = match symphonia::default::get_probe().format(
                &hint,
                mss,
                &FormatOptions::default(),
                &MetadataOptions::default(),
            ) {
                Ok(p) => p,
                Err(_) => continue,
            };
            let mut format = probed.format;
            let Some(track) = format
                .tracks()
                .iter()
                .find(|t| t.codec_params.codec != CODEC_TYPE_NULL)
            else {
                continue;
            };
            let track_id = track.id;
            // MP3 frames can reference the previous segment's bit reservoir.
            // Recreating the decoder at each HLS boundary loses those frames.
            let Ok(mut decoder) = hls_segment_decoder(&track.codec_params, &mut mp3_decoder)
            else {
                continue;
            };
            let keep_mp3_state = track.codec_params.codec == CODEC_TYPE_MP3;

            let mut sample_buf: Option<SampleBuffer<f32>> = None;
            let mut segment_output_frames = 0_u64;
            while !cancel.load(Ordering::Acquire) {
                let packet = match format.next_packet() {
                    Ok(p) => p,
                    Err(_) => break,
                };
                if packet.track_id() != track_id {
                    continue;
                }
                let Ok(decoded) = decoder.decode(&packet) else {
                    continue;
                };
                let pkt_sr = decoded.spec().rate;
                let channels = decoded.spec().channels.count().max(1);
                sample_rate_out.store(pkt_sr, Ordering::Relaxed);

                let buf = sample_buf.get_or_insert_with(|| {
                    SampleBuffer::<f32>::new(decoded.capacity() as u64, *decoded.spec())
                });
                if buf.capacity() < decoded.frames() * channels {
                    *buf = SampleBuffer::<f32>::new(decoded.capacity() as u64, *decoded.spec());
                }
                buf.copy_interleaved_ref(decoded);
                let out_sr = effective_output_sr(pkt_sr, target_sr_atomic, bit_perfect_atomic);
                let stereo_out = resampler.process(buf.samples(), channels, pkt_sr, out_sr);
                let output_frames = (stereo_out.len() / 2) as u64;
                let seek_frames = seek_ms.saturating_sub(segment.start_ms) * out_sr as u64 / 1000;
                let trim_frames = seek_frames
                    .saturating_sub(segment_output_frames)
                    .min(output_frames);
                segment_output_frames += output_frames;
                let samples = &stereo_out[(trim_frames * 2) as usize..];
                if samples.is_empty() {
                    continue;
                }

                let (lock, cvar) = &**buffer;
                let mut guard = lock.lock().unwrap();
                while guard.samples.len() >= MAX_BUFFER_FRAMES * 2
                    && !cancel.load(Ordering::Acquire)
                {
                    let (g, _) = cvar.wait_timeout(guard, Duration::from_millis(50)).unwrap();
                    guard = g;
                }
                guard.pcm_sample_rate = out_sr;
                if !ready_out.load(Ordering::Acquire) {
                    guard.front_frame = seek_ms * out_sr as u64 / 1000;
                    guard.decoded_frames = guard.front_frame;
                }
                guard.samples.extend(samples.iter().copied());
                guard.decoded_frames += (samples.len() / 2) as u64;
                buffered_ms_out.store(
                    (guard.decoded_frames * 1000) / out_sr.max(8000) as u64,
                    Ordering::Relaxed,
                );
                ready_out.store(true, Ordering::Release);
            }
            if keep_mp3_state {
                mp3_decoder = Some(decoder);
            }
            last_played_seq = Some(seq);
        }

        if !is_live || !current_playlist.is_live {
            break;
        }

        // Wait briefly before refreshing the live sliding-window playlist.
        let wait_ms = ((current_playlist.target_duration_secs * 500.0) as u64).clamp(1200, 3500);
        let mut waited = 0_u64;
        while waited < wait_ms {
            if cancel.load(Ordering::Acquire) {
                return Ok(());
            }
            std::thread::sleep(Duration::from_millis(100));
            waited += 100;
        }

        match fetch_text(&agent, &media_url, &spec.headers) {
            Ok(refreshed) => {
                consecutive_refresh_errors = 0;
                current_playlist = parse_m3u8_media_playlist(&media_url, &refreshed);
            }
            Err(_) => {
                consecutive_refresh_errors += 1;
                if consecutive_refresh_errors >= 5 {
                    break;
                }
            }
        }
    }

    eof_out.store(true, Ordering::Release);
    Ok(())
}

fn hls_segment_decoder(
    params: &CodecParameters,
    cached_mp3: &mut Option<Box<dyn Decoder>>,
) -> Result<Box<dyn Decoder>, SymphoniaError> {
    if params.codec == CODEC_TYPE_MP3 {
        if let Some(decoder) = cached_mp3.take() {
            if decoder.codec_params().sample_rate == params.sample_rate
                && decoder.codec_params().channels == params.channels
            {
                return Ok(decoder);
            }
        }
    }
    crate::opus_decoder::build_codec_registry().make(params, &DecoderOptions::default())
}

static HTTP_PROXY: OnceLock<Mutex<Option<String>>> = OnceLock::new();
static RELAY_BYPASS_HOST: OnceLock<Mutex<Option<String>>> = OnceLock::new();
pub fn set_relay_bypass_host(host: Option<String>) {
    if let Ok(mut guard) = RELAY_BYPASS_HOST.get_or_init(|| Mutex::new(None)).lock() {
        *guard = host.filter(|s| !s.is_empty());
    }
}
fn bypass_proxy(url: &str) -> bool {
    if is_loopback_url(url) { return true; }
    let authority = url.split("://").nth(1).unwrap_or("").split('/').next().unwrap_or("");
    let host = authority.split(':').next().unwrap_or("");
    RELAY_BYPASS_HOST.get_or_init(|| Mutex::new(None)).lock()
        .map(|h| h.as_ref().is_some_and(|h| host.eq_ignore_ascii_case(h))).unwrap_or(false)
}

/// Configure (or clear with `None`) the HTTP proxy URL used by `saturn_audio_core`
/// for all non-loopback audio stream & HLS requests (e.g. `http://host:port` or
/// `http://user:pass@host:port`).
pub fn set_http_proxy(proxy_url: Option<String>) {
    let cleaned = proxy_url
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let lock = HTTP_PROXY.get_or_init(|| Mutex::new(None));
    if let Ok(mut guard) = lock.lock() {
        *guard = cleaned;
    }
}

fn current_http_proxy() -> Option<String> {
    HTTP_PROXY
        .get()
        .and_then(|m| m.lock().ok())
        .and_then(|g| g.clone())
}

fn is_loopback_url(url: &str) -> bool {
    let rest = url
        .strip_prefix("http://")
        .or_else(|| url.strip_prefix("https://"))
        .unwrap_or(url);
    let authority = rest.split('/').next().unwrap_or("");
    let host_port = authority.rsplit('@').next().unwrap_or(authority);
    let host = if host_port.starts_with('[') {
        host_port
            .trim_start_matches('[')
            .split(']')
            .next()
            .unwrap_or("")
    } else {
        host_port.split(':').next().unwrap_or("")
    };
    host.eq_ignore_ascii_case("localhost")
        || host.ends_with(".localhost")
        || host == "127.0.0.1"
        || host == "::1"
}

fn proxy_basic_auth_header(target_url: &str) -> Option<String> {
    // ureq 2.x sends Proxy-Authorization automatically for HTTPS CONNECT tunnels,
    // but omits it on plain http:// proxy requests; attach it explicitly there.
    if !target_url.starts_with("http://") || bypass_proxy(target_url) {
        return None;
    }
    let proxy_url = current_http_proxy()?;
    let rest = proxy_url
        .strip_prefix("http://")
        .or_else(|| proxy_url.strip_prefix("https://"))?;
    let authority = rest.split('/').next()?;
    let (user_info, _) = authority.rsplit_once('@')?;
    let (raw_user, raw_pass) = user_info.split_once(':').unwrap_or((user_info, ""));
    let creds = format!("{}:{}", percent_decode(raw_user), percent_decode(raw_pass));
    Some(format!("Basic {}", base64_encode(creds.as_bytes())))
}

fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] =
        b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((input.len() + 2) / 3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let n = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((n >> 18) & 63) as usize] as char);
        out.push(TABLE[((n >> 12) & 63) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((n >> 6) & 63) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(n & 63) as usize] as char
        } else {
            '='
        });
    }
    out
}

fn parse_http_proxy(proxy_url: &str) -> Result<ureq::Proxy, String> {
    let rest = proxy_url
        .strip_prefix("http://")
        .or_else(|| proxy_url.strip_prefix("https://"))
        .unwrap_or(proxy_url);
    let authority = rest.split('/').next().unwrap_or(rest);
    let (creds, host_port) = match authority.rsplit_once('@') {
        Some((u, hp)) => (Some(u), hp),
        None => (None, authority),
    };
    let (host, port) = if host_port.starts_with('[') {
        let end = host_port
            .find(']')
            .ok_or_else(|| "invalid IPv6 proxy host".to_string())?;
        let h = &host_port[1..end];
        let p = host_port[end + 1..]
            .strip_prefix(':')
            .and_then(|s| s.parse::<u16>().ok())
            .unwrap_or(80);
        (h, p)
    } else {
        match host_port.rsplit_once(':') {
            Some((h, p)) => (
                h,
                p.parse::<u16>()
                    .map_err(|_| "invalid proxy port".to_string())?,
            ),
            None => (host_port, 80),
        }
    };
    let mut pb = ureq::Proxy::builder(ureq::ProxyProtocol::Http)
        .host(host)
        .port(port);
    if let Some(user_info) = creds {
        let (raw_user, raw_pass) = user_info.split_once(':').unwrap_or((user_info, ""));
        pb = pb
            .username(&percent_decode(raw_user))
            .password(&percent_decode(raw_pass));
    }
    pb.build().map_err(|e| e.to_string())
}

fn build_http_agent_for(target_url: &str) -> ureq::Agent {
    static RUSTLS_INIT: std::sync::Once = std::sync::Once::new();
    RUSTLS_INIT.call_once(|| {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
    let mut builder = ureq::Agent::config_builder()
        .timeout_connect(Some(Duration::from_secs(15)))
        .timeout_recv_response(Some(Duration::from_secs(30)))
        // Use per-read timeout (not total body deadline) so long tracks and
        // unbounded livestreams never get killed after 20s while still catching
        // stalled sockets.
        .timeout_per_read(Some(Duration::from_secs(20)));
    if bypass_proxy(target_url) {
        builder = builder.proxy(None);
    } else {
        if let Some(proxy_url) = current_http_proxy() {
            match parse_http_proxy(&proxy_url) {
                Ok(proxy) => {
                    builder = builder.proxy(Some(proxy));
                }
                Err(e) => {
                    log::warn!("Ignoring invalid Rust HTTP proxy URL: {e}");
                }
            }
        }
    }
    builder.build().into()
}

fn fetch_text(agent: &ureq::Agent, url: &str, headers: &[(String, String)]) -> Result<String, String> {
    let mut req = agent.get(url);
    if let Some(auth) = proxy_basic_auth_header(url) {
        req = req.header("Proxy-Authorization", &auth);
    }
    for (k, v) in headers {
        req = req.header(k.as_str(), v.as_str());
    }
    let mut resp = req.call().map_err(|e| format!("HTTP GET failed: {e}"))?;
    resp.body_mut()
        .read_to_string()
        .map_err(|e| format!("HTTP read failed: {e}"))
}

fn fetch_bytes(agent: &ureq::Agent, url: &str, headers: &[(String, String)]) -> Result<Vec<u8>, String> {
    let mut req = agent.get(url);
    if let Some(auth) = proxy_basic_auth_header(url) {
        req = req.header("Proxy-Authorization", &auth);
    }
    for (k, v) in headers {
        req = req.header(k.as_str(), v.as_str());
    }
    let mut resp = req.call().map_err(|e| format!("HTTP GET failed: {e}"))?;
    let mut buf = Vec::new();
    resp.body_mut()
        .as_reader()
        .read_to_end(&mut buf)
        .map_err(|e| format!("HTTP body read failed: {e}"))?;
    Ok(buf)
}

struct HlsSegment {
    url: String,
    start_ms: u64,
    duration_ms: u64,
}

struct HlsMediaPlaylist {
    segments: Vec<HlsSegment>,
    init_segment: Option<String>,
    total_duration_ms: u64,
    media_sequence: u64,
    target_duration_secs: f64,
    is_live: bool,
}

fn resolve_hls_media_playlist(
    agent: &ureq::Agent,
    base_url: &str,
    text: &str,
    headers: &[(String, String)],
) -> Result<(String, HlsMediaPlaylist), String> {
    if text.contains("#EXT-X-STREAM-INF") {
        // Parse all variants; prefer the lowest-bandwidth AAC-LC (mp4a.40.2)
        // stream so we get clean 128kbps audio without downloading 1080p video.
        let mut variants: Vec<(u64, bool, String)> = Vec::new();
        let mut pending_bw: Option<u64> = None;
        let mut pending_aac_lc = false;
        for line in text.lines() {
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            if let Some(attrs) = trimmed.strip_prefix("#EXT-X-STREAM-INF:") {
                pending_bw = attrs
                    .split(',')
                    .find_map(|kv| kv.trim().strip_prefix("BANDWIDTH="))
                    .and_then(|v| v.trim().parse::<u64>().ok())
                    .or(Some(u64::MAX));
                pending_aac_lc = attrs.contains("mp4a.40.2");
            } else if !trimmed.starts_with('#') {
                let url = resolve_relative_url(base_url, trimmed);
                variants.push((pending_bw.unwrap_or(u64::MAX), pending_aac_lc, url));
                pending_bw = None;
                pending_aac_lc = false;
            }
        }
        let chosen = variants
            .iter()
            .filter(|(_, aac_lc, _)| *aac_lc)
            .min_by_key(|(bw, _, _)| *bw)
            .or_else(|| variants.first())
            .map(|(_, _, url)| url.clone());
        if let Some(variant_url) = chosen {
            let sub = fetch_text(agent, &variant_url, headers)?;
            return resolve_hls_media_playlist(agent, &variant_url, &sub, headers);
        }
    }

    Ok((
        base_url.to_string(),
        parse_m3u8_media_playlist(base_url, text),
    ))
}

fn parse_m3u8_media_playlist(base_url: &str, text: &str) -> HlsMediaPlaylist {
    let mut segments = Vec::new();
    let mut init_segment = None;
    let mut total_secs = 0.0_f64;
    let mut segment_secs = 0.0_f64;
    let mut media_sequence = 0_u64;
    let mut target_duration_secs = 5.0_f64;
    let mut has_endlist = false;

    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if trimmed == "#EXT-X-ENDLIST" {
            has_endlist = true;
        } else if let Some(rest) = trimmed.strip_prefix("#EXT-X-MEDIA-SEQUENCE:") {
            if let Ok(seq) = rest.trim().parse::<u64>() {
                media_sequence = seq;
            }
        } else if let Some(rest) = trimmed.strip_prefix("#EXT-X-TARGETDURATION:") {
            if let Ok(sec) = rest.trim().parse::<f64>() {
                if sec > 0.0 {
                    target_duration_secs = sec;
                }
            }
        } else if let Some(rest) = trimmed.strip_prefix("#EXTINF:") {
            if let Some(num) = rest.split(',').next() {
                if let Ok(sec) = num.trim().parse::<f64>() {
                    segment_secs = sec.max(0.0);
                }
            }
        } else if trimmed.starts_with("#EXT-X-MAP:") {
            if let Some(start) = trimmed.find("URI=\"") {
                let rest = &trimmed[start + 5..];
                if let Some(end) = rest.find('"') {
                    init_segment = Some(resolve_relative_url(base_url, &rest[..end]));
                }
            }
        } else if !trimmed.starts_with('#') {
            segments.push(HlsSegment {
                url: resolve_relative_url(base_url, trimmed),
                start_ms: (total_secs * 1000.0) as u64,
                duration_ms: (segment_secs * 1000.0) as u64,
            });
            total_secs += segment_secs;
            segment_secs = 0.0;
        }
    }

    HlsMediaPlaylist {
        segments,
        init_segment,
        total_duration_ms: (total_secs * 1000.0) as u64,
        media_sequence,
        target_duration_secs,
        is_live: !has_endlist,
    }
}

fn is_mpegts(data: &[u8]) -> bool {
    data.len() >= 188 && data[0] == 0x47 && (data.len() < 376 || data[188] == 0x47)
}

/// Extracts the primary audio elementary stream (ADTS AAC or MPEG/MP3) from an
/// MPEG-TS segment (188-byte packets) so Symphonia can decode YouTube live HLS.
fn extract_mpegts_audio(data: &[u8]) -> Option<(Vec<u8>, &'static str)> {
    const PACKET_SIZE: usize = 188;
    let mut pmt_pid: Option<u16> = None;
    let mut audio_pid: Option<u16> = None;
    let mut audio_ext: &'static str = "aac";

    // Pass 1: discover PMT PID (from PAT, PID 0) and audio elementary PID.
    for pkt in data.chunks_exact(PACKET_SIZE) {
        if pkt[0] != 0x47 {
            continue;
        }
        let pusi = (pkt[1] & 0x40) != 0;
        let pid = (((pkt[1] & 0x1F) as u16) << 8) | (pkt[2] as u16);
        let afc = (pkt[3] >> 4) & 0x03;
        if afc == 0 || afc == 2 {
            continue;
        }
        let mut off = 4;
        if afc == 3 {
            let afl = pkt[4] as usize;
            off = 5 + afl;
        }
        if off >= PACKET_SIZE {
            continue;
        }
        let payload = &pkt[off..];

        if pid == 0x0000 && pusi && pmt_pid.is_none() {
            let pointer = payload[0] as usize;
            let sec_start = 1 + pointer;
            if sec_start + 8 <= payload.len() && payload[sec_start] == 0x00 {
                let sec_len = ((((payload[sec_start + 1] & 0x0F) as usize) << 8)
                    | (payload[sec_start + 2] as usize))
                    .min(payload.len().saturating_sub(sec_start + 3));
                let mut pos = sec_start + 8;
                let end = (sec_start + 3 + sec_len).saturating_sub(4);
                while pos + 4 <= end {
                    let prog_num = ((payload[pos] as u16) << 8) | (payload[pos + 1] as u16);
                    let prog_pid = (((payload[pos + 2] & 0x1F) as u16) << 8) | (payload[pos + 3] as u16);
                    if prog_num != 0 {
                        pmt_pid = Some(prog_pid);
                        break;
                    }
                    pos += 4;
                }
            }
        } else if Some(pid) == pmt_pid && pusi && audio_pid.is_none() {
            let pointer = payload[0] as usize;
            let sec_start = 1 + pointer;
            if sec_start + 12 <= payload.len() && payload[sec_start] == 0x02 {
                let sec_len = ((((payload[sec_start + 1] & 0x0F) as usize) << 8)
                    | (payload[sec_start + 2] as usize))
                    .min(payload.len().saturating_sub(sec_start + 3));
                let prog_info_len = (((payload[sec_start + 10] & 0x0F) as usize) << 8)
                    | (payload[sec_start + 11] as usize);
                let mut pos = sec_start + 12 + prog_info_len;
                let end = (sec_start + 3 + sec_len).saturating_sub(4);
                while pos + 5 <= end {
                    let stream_type = payload[pos];
                    let elem_pid = (((payload[pos + 1] & 0x1F) as u16) << 8) | (payload[pos + 2] as u16);
                    let es_info_len = (((payload[pos + 3] & 0x0F) as usize) << 8)
                        | (payload[pos + 4] as usize);
                    match stream_type {
                        0x0F => {
                            audio_pid = Some(elem_pid);
                            audio_ext = "aac";
                            break;
                        }
                        0x03 | 0x04 => {
                            audio_pid = Some(elem_pid);
                            audio_ext = "mp3";
                            break;
                        }
                        _ => {}
                    }
                    pos += 5 + es_info_len;
                }
            }
        }
        if audio_pid.is_some() {
            break;
        }
    }

    let target_pid = audio_pid?;
    let mut out = Vec::with_capacity(data.len() / 4);

    // Pass 2: collect PES elementary stream payloads for the audio PID.
    for pkt in data.chunks_exact(PACKET_SIZE) {
        if pkt[0] != 0x47 {
            continue;
        }
        let pid = (((pkt[1] & 0x1F) as u16) << 8) | (pkt[2] as u16);
        if pid != target_pid {
            continue;
        }
        let pusi = (pkt[1] & 0x40) != 0;
        let afc = (pkt[3] >> 4) & 0x03;
        if afc == 0 || afc == 2 {
            continue;
        }
        let mut off = 4;
        if afc == 3 {
            let afl = pkt[4] as usize;
            off = 5 + afl;
        }
        if off >= PACKET_SIZE {
            continue;
        }
        let mut payload = &pkt[off..];
        if pusi && payload.len() >= 9 && payload[0] == 0x00 && payload[1] == 0x00 && payload[2] == 0x01 {
            let pes_hdr_len = payload[8] as usize;
            let skip = 9 + pes_hdr_len;
            if skip >= payload.len() {
                continue;
            }
            payload = &payload[skip..];
        }
        out.extend_from_slice(payload);
    }

    Some((out, audio_ext))
}

fn resolve_relative_url(base: &str, rel: &str) -> String {
    if rel.starts_with("http://") || rel.starts_with("https://") {
        return rel.to_string();
    }
    if rel.starts_with('/') {
        if let Some(scheme_end) = base.find("://") {
            let after_scheme = &base[scheme_end + 3..];
            if let Some(path_start) = after_scheme.find('/') {
                return format!("{}{}", &base[..scheme_end + 3 + path_start], rel);
            }
        }
    }
    match base.rfind('/') {
        Some(idx) => format!("{}/{}", &base[..idx], rel),
        None => rel.to_string(),
    }
}

fn open_media_source(
    spec: &TrackSpec,
    cancel: &Arc<AtomicBool>,
    seek_gen: &Arc<AtomicU64>,
    active_seek_gen: &Arc<AtomicU64>,
) -> Result<(Box<dyn MediaSource>, Option<String>, Option<HttpReadaheadHandle>), String> {
    let ext = guess_ext_from_uri(&spec.uri);
    if let Some(path) = spec.uri.strip_prefix("file://") {
        let decoded_path = percent_decode(path);
        // Dart's Uri.file emits `file:///C:/...` on Windows. Stripping the
        // scheme leaves `/C:/...`, which is not a valid Windows drive path.
        let decoded_path = if cfg!(windows)
            && is_windows_drive_uri_path(&decoded_path)
        {
            &decoded_path[1..]
        } else {
            decoded_path.as_str()
        };
        let file = File::open(decoded_path)
            .map_err(|e| format!("Cannot open local file {decoded_path}: {e}"))?;
        return Ok((Box::new(file), ext, None));
    }
    if !spec.uri.starts_with("http://") && !spec.uri.starts_with("https://") {
        let file = File::open(&spec.uri)
            .map_err(|e| format!("Cannot open local file {}: {e}", spec.uri))?;
        return Ok((Box::new(file), ext, None));
    }

    let (http_src, readahead) = HttpMediaSource::open(
        spec.uri.clone(),
        spec.headers.clone(),
        spec.blowfish_stripe_key.clone(),
        Arc::clone(cancel),
        Arc::clone(seek_gen),
        Arc::clone(active_seek_gen),
    )?;
    Ok((Box::new(http_src), ext, Some(readahead)))
}

fn is_windows_drive_uri_path(path: &str) -> bool {
    let bytes = path.as_bytes();
    bytes.len() >= 3
        && bytes[0] == b'/'
        && bytes[1].is_ascii_alphabetic()
        && bytes[2] == b':'
}

fn guess_ext_from_uri(uri: &str) -> Option<String> {
    let clean = uri.split('?').next().unwrap_or(uri);
    let dot = clean.rfind('.')?;
    let ext = clean[dot + 1..].to_ascii_lowercase();
    match ext.as_str() {
        "flac" | "mp3" | "m4a" | "aac" | "ogg" | "opus" | "webm" | "mkv" | "wav" | "mp4" => {
            Some(ext)
        }
        _ => None,
    }
}

fn percent_decode(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let Ok(hex_str) = std::str::from_utf8(&bytes[i + 1..i + 3]) {
                if let Ok(val) = u8::from_str_radix(hex_str, 16) {
                    out.push(val);
                    i += 3;
                    continue;
                }
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

const HEADER_CACHE_LIMIT: usize = 256 * 1024; // 256 KB in-RAM header cache
const MAX_FORWARD_SKIP: u64 = 64 * 1024; // Skip small forward seeks in-place without reconnecting
const RANGE_BLOCK_SIZE: u64 = 256 * 1024; // 256 KB (128 x 2048B Blowfish stripes)
#[cfg(any(target_os = "android", target_os = "ios"))]
const MAX_CACHED_BLOCKS: usize = 128; // Up to 32 MiB compressed block cache on mobile (full FLAC / long MP3)
#[cfg(not(any(target_os = "android", target_os = "ios")))]
const MAX_CACHED_BLOCKS: usize = 256; // Up to 64 MiB compressed block cache on desktop
#[cfg(any(target_os = "android", target_os = "ios"))]
const MAX_PREFETCH_AHEAD_BLOCKS: u64 = 96; // 24 MiB forward read-ahead (keeps 8 MiB back-seek headroom)
#[cfg(not(any(target_os = "android", target_os = "ios")))]
const MAX_PREFETCH_AHEAD_BLOCKS: u64 = 224; // 56 MiB forward read-ahead (keeps 8 MiB back-seek headroom)

struct HttpBlockCache {
    blocks: std::collections::HashMap<u64, Vec<u8>>,
    block_lru: VecDeque<u64>,
    /// In-flight background fetch: (block index, seek generation, result).
    prefetch: Option<(
        u64,
        u64,
        Mutex<std::sync::mpsc::Receiver<(u64, u64, io::Result<Vec<u8>>)>>,
    )>,
    last_read_block: u64,
    total_len: Option<u64>,
    range_supported: bool,
    eof_reached: bool,
}

impl HttpBlockCache {
    fn new() -> Self {
        Self {
            blocks: std::collections::HashMap::new(),
            block_lru: VecDeque::new(),
            prefetch: None,
            last_read_block: 0,
            total_len: None,
            range_supported: false,
            eof_reached: false,
        }
    }

    fn insert_block(&mut self, block_idx: u64, data: Vec<u8>) {
        if (data.len() as u64) < RANGE_BLOCK_SIZE {
            self.eof_reached = true;
            if self.total_len.is_none() {
                self.total_len = Some(block_idx * RANGE_BLOCK_SIZE + data.len() as u64);
            }
        }
        if self.blocks.contains_key(&block_idx) {
            self.blocks.insert(block_idx, data);
            return;
        }
        if self.blocks.len() >= MAX_CACHED_BLOCKS {
            // Never evict block 0 (container header / seek table).
            while let Some(oldest) = self.block_lru.pop_front() {
                if oldest == 0 {
                    continue;
                }
                if self.blocks.remove(&oldest).is_some() {
                    break;
                }
            }
        }
        self.blocks.insert(block_idx, data);
        if block_idx != 0 {
            self.block_lru.push_back(block_idx);
        }
    }

    fn poll_prefetch(&mut self, current_seek_gen: u64, interrupted: bool) {
        let done = match &self.prefetch {
            Some((idx, generation, rx)) => match rx.lock().unwrap().try_recv() {
                Ok(res) => Some((*idx, *generation, Some(res))),
                Err(std::sync::mpsc::TryRecvError::Empty) => None,
                Err(_) => Some((*idx, *generation, None)),
            },
            None => None,
        };
        if let Some((idx, generation, res)) = done {
            self.prefetch = None;
            if generation == current_seek_gen && !interrupted {
                if let Some((result_idx, result_generation, Ok(data))) = res {
                    if result_idx == idx
                        && result_generation == generation
                        && !self.blocks.contains_key(&idx)
                    {
                        self.insert_block(idx, data);
                    }
                }
            }
        }
    }

    fn next_prefetch_block(&self, anchor_block: u64) -> Option<(u64, u64, u64)> {
        if self.prefetch.is_some() || !self.range_supported {
            return None;
        }
        let max_block = anchor_block.saturating_add(MAX_PREFETCH_AHEAD_BLOCKS);
        let mut candidate = anchor_block + 1;
        while candidate <= max_block {
            let start = candidate * RANGE_BLOCK_SIZE;
            if let Some(len) = self.total_len {
                if start >= len {
                    return None;
                }
            } else if self.eof_reached {
                return None;
            }
            if !self.blocks.contains_key(&candidate) {
                let end = match self.total_len {
                    Some(len) => (start + RANGE_BLOCK_SIZE - 1).min(len.saturating_sub(1)),
                    None => start + RANGE_BLOCK_SIZE - 1,
                };
                return Some((candidate, start, end));
            }
            candidate += 1;
        }
        None
    }
}

struct HttpReadaheadHandle {
    cache: Arc<Mutex<HttpBlockCache>>,
    agent: ureq::Agent,
    url: String,
    headers: Vec<(String, String)>,
    blowfish_stripe_key: Option<Vec<u8>>,
    cancel: Arc<AtomicBool>,
    seek_gen: Arc<AtomicU64>,
    active_seek_gen: Arc<AtomicU64>,
}

impl HttpReadaheadHandle {
    fn pump(&self) -> bool {
        let interrupted = self.cancel.load(Ordering::Acquire)
            || self.seek_gen.load(Ordering::Acquire) != self.active_seek_gen.load(Ordering::Acquire);
        if interrupted {
            return false;
        }
        let current_gen = self.seek_gen.load(Ordering::Acquire);
        let Ok(mut cache) = self.cache.lock() else {
            return false;
        };
        cache.poll_prefetch(current_gen, false);
        let anchor = cache.last_read_block;
        let Some((next, start, end)) = cache.next_prefetch_block(anchor) else {
            return cache.prefetch.is_some();
        };
        let (result_tx, result_rx) = std::sync::mpsc::channel();
        let task = RangePrefetchTask {
            block_idx: next,
            generation: current_gen,
            agent: self.agent.clone(),
            url: self.url.clone(),
            headers: self.headers.clone(),
            key: self.blowfish_stripe_key.clone(),
            start,
            end,
            cancel: Arc::clone(&self.cancel),
            seek_gen: Arc::clone(&self.seek_gen),
            result_tx,
        };
        if range_prefetch_workers().try_send(task).is_ok() {
            cache.prefetch = Some((next, current_gen, Mutex::new(result_rx)));
            return true;
        }
        cache.prefetch.is_some()
    }
}

/// Seekable HTTP/HTTPS `MediaSource` with:
/// - Optional inline Deezer Blowfish stripe decryption
/// - Bounded 256 KB HTTP Range block fetches so `ureq` reuses the warm
///   keep-alive TCP+TLS(+proxy CONNECT) socket across seeks instead of doing a
///   fresh handshake on every Symphonia seek probe
/// - Proactive 48–64 MiB compressed block read-ahead cache (block 0 pinned) so
///   the entire track buffers into RAM quickly and survives mobile network drops
/// - Transparent fallback to streaming reads if a server ignores `Range`
struct HttpMediaSource {
    agent: ureq::Agent,
    url: String,
    headers: Vec<(String, String)>,
    blowfish_stripe_key: Option<Vec<u8>>,
    total_len: Option<u64>,
    pos: u64,
    stream_pos: u64,
    header_cache: Vec<u8>,
    reader: Option<Box<dyn Read + Send + Sync>>,
    range_supported: bool,
    cache: Arc<Mutex<HttpBlockCache>>,
    cancel: Arc<AtomicBool>,
    seek_gen: Arc<AtomicU64>,
    active_seek_gen: Arc<AtomicU64>,
}

struct RangePrefetchTask {
    block_idx: u64,
    generation: u64,
    agent: ureq::Agent,
    url: String,
    headers: Vec<(String, String)>,
    key: Option<Vec<u8>>,
    start: u64,
    end: u64,
    cancel: Arc<AtomicBool>,
    seek_gen: Arc<AtomicU64>,
    result_tx: std::sync::mpsc::Sender<(u64, u64, io::Result<Vec<u8>>)>,
}

/// Checks cancellation between network chunks so an obsolete decoder can stop
/// filling a range block as soon as its current socket read returns.
struct CancellableReader {
    inner: Box<dyn Read + Send + Sync>,
    cancel: Arc<AtomicBool>,
    seek_gen: Arc<AtomicU64>,
    generation: Option<u64>,
}

impl CancellableReader {
    fn new(
        inner: Box<dyn Read + Send + Sync>,
        cancel: Arc<AtomicBool>,
        seek_gen: Arc<AtomicU64>,
        generation: Option<u64>,
    ) -> Self {
        Self {
            inner,
            cancel,
            seek_gen,
            generation,
        }
    }
}

impl Read for CancellableReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.cancel.load(Ordering::Acquire)
            || matches!(
                self.generation,
                Some(generation) if self.seek_gen.load(Ordering::Acquire) != generation
            )
        {
            // Report EOF here: BlowfishStripeDecryptingReader retries
            // Interrupted reads, which would spin forever while this
            // cancellation condition remains true. The range fetcher checks
            // the cancellation generation again before accepting the result.
            return Ok(0);
        }
        self.inner.read(buf)
    }
}

/// Keep a small, fixed number of network workers instead of creating one OS
/// thread for every 256 KB block. These workers spend most of their time
/// blocked on network reads, so the steady-state CPU cost is negligible.
fn range_prefetch_workers() -> &'static std::sync::mpsc::SyncSender<RangePrefetchTask> {
    static WORKERS: OnceLock<std::sync::mpsc::SyncSender<RangePrefetchTask>> = OnceLock::new();
    WORKERS.get_or_init(|| {
        let (tx, rx) = std::sync::mpsc::sync_channel::<RangePrefetchTask>(4);
        let rx = Arc::new(Mutex::new(rx));
        for index in 0..2 {
            let rx = Arc::clone(&rx);
            thread::Builder::new()
                .name(format!("saturn-range-prefetch-{index}"))
                .spawn(move || loop {
                    let task = rx.lock().unwrap().recv();
                    let Ok(task) = task else { return };
                    let result = if task.cancel.load(Ordering::Acquire)
                        || task.seek_gen.load(Ordering::Acquire) != task.generation
                    {
                        Err(superseded_io_error())
                    } else {
                        fetch_range_block_bytes(
                            task.agent,
                            task.url,
                            task.headers,
                            task.key,
                            task.start,
                            task.end,
                            &task.cancel,
                            &task.seek_gen,
                            task.generation,
                        )
                    };
                    let _ = task.result_tx.send((task.block_idx, task.generation, result));
                })
                .expect("failed to start range prefetch worker");
        }
        tx
    })
}

/// Fetches one Range block over the shared keep-alive pool. Runs on a
/// background thread so sequential playback never blocks on the network.
fn fetch_range_block_bytes(
    agent: ureq::Agent,
    url: String,
    headers: Vec<(String, String)>,
    key: Option<Vec<u8>>,
    start: u64,
    end: u64,
    cancel: &Arc<AtomicBool>,
    seek_gen: &Arc<AtomicU64>,
    generation: u64,
) -> io::Result<Vec<u8>> {
    let mut last_err = io::Error::new(io::ErrorKind::Other, "prefetch failed");
    for _ in 0..2 {
        if cancel.load(Ordering::Acquire) || seek_gen.load(Ordering::Acquire) != generation {
            return Err(superseded_io_error());
        }
        let mut req = agent.get(&url);
        if let Some(auth) = proxy_basic_auth_header(&url) {
            req = req.header("Proxy-Authorization", &auth);
        }
        for (k, v) in &headers {
            req = req.header(k.as_str(), v.as_str());
        }
        req = req.header("Range", &format!("bytes={start}-{end}"));
        let resp = match req.call() {
            Ok(r) => r,
            Err(e) => {
                last_err = io::Error::new(io::ErrorKind::ConnectionAborted, e.to_string());
                continue;
            }
        };
        if resp.status().as_u16() != 206 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("Range prefetch expected HTTP 206, got {}", resp.status()),
            ));
        }
        if let Some(content_range) = resp
            .headers()
            .get("Content-Range")
            .and_then(|value| value.to_str().ok())
        {
            if !content_range.starts_with(&format!("bytes {start}-")) {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("Unexpected Content-Range for prefetch: {content_range}"),
                ));
            }
        }
        let raw: Box<dyn Read + Send + Sync> = Box::new(resp.into_body().into_reader());
        let reader: Box<dyn Read + Send + Sync> = if let Some(ref k) = key {
            Box::new(BlowfishStripeDecryptingReader::new(raw, k.clone(), start))
        } else {
            raw
        };
        let mut reader = CancellableReader::new(
            reader,
            Arc::clone(cancel),
            Arc::clone(seek_gen),
            Some(generation),
        );
        let mut block = Vec::with_capacity((end - start + 1) as usize);
        match reader.read_to_end(&mut block) {
            Ok(_) => {
                if cancel.load(Ordering::Acquire)
                    || seek_gen.load(Ordering::Acquire) != generation
                {
                    return Err(superseded_io_error());
                }
                return Ok(block);
            }
            Err(e) => last_err = e,
        }
    }
    Err(last_err)
}

impl HttpMediaSource {
    /// Moves a finished prefetch into the block cache (non-blocking).
    fn poll_prefetch(&mut self) {
        let current_gen = self.seek_gen.load(Ordering::Acquire);
        let interrupted = self.is_interrupted();
        let mut cache = self.cache.lock().unwrap();
        cache.poll_prefetch(current_gen, interrupted);
        if self.total_len.is_none() && cache.total_len.is_some() {
            self.total_len = cache.total_len;
        }
    }

    /// Waits for an in-flight prefetch of `block_idx` (if any) so we don't
    /// issue a duplicate request for the same bytes.
    fn wait_prefetch(&mut self, block_idx: u64) {
        loop {
            self.poll_prefetch();
            let pending = {
                let cache = self.cache.lock().unwrap();
                matches!(&cache.prefetch, Some((idx, _, _)) if *idx == block_idx)
            };
            if !pending || self.is_interrupted() {
                return;
            }
            thread::sleep(Duration::from_millis(5));
        }
    }

    fn maybe_prefetch_next(&mut self, block_idx: u64) {
        let current_gen = self.seek_gen.load(Ordering::Acquire);
        let mut cache = self.cache.lock().unwrap();
        cache.last_read_block = block_idx;
        let Some((next, start, end)) = cache.next_prefetch_block(block_idx) else {
            return;
        };
        let (result_tx, result_rx) = std::sync::mpsc::channel();
        let task = RangePrefetchTask {
            block_idx: next,
            generation: current_gen,
            agent: self.agent.clone(),
            url: self.url.clone(),
            headers: self.headers.clone(),
            key: self.blowfish_stripe_key.clone(),
            start,
            end,
            cancel: Arc::clone(&self.cancel),
            seek_gen: Arc::clone(&self.seek_gen),
            result_tx,
        };
        if range_prefetch_workers().try_send(task).is_ok() {
            cache.prefetch = Some((next, current_gen, Mutex::new(result_rx)));
        }
    }

    #[inline]
    fn is_interrupted(&self) -> bool {
        self.cancel.load(Ordering::Acquire)
            || self.seek_gen.load(Ordering::Acquire) != self.active_seek_gen.load(Ordering::Acquire)
    }

    fn open(
        url: String,
        headers: Vec<(String, String)>,
        blowfish_stripe_key: Option<Vec<u8>>,
        cancel: Arc<AtomicBool>,
        seek_gen: Arc<AtomicU64>,
        active_seek_gen: Arc<AtomicU64>,
    ) -> Result<(Self, HttpReadaheadHandle), String> {
        let agent = build_http_agent_for(&url);
        let cache = Arc::new(Mutex::new(HttpBlockCache::new()));
        let handle = HttpReadaheadHandle {
            cache: Arc::clone(&cache),
            agent: agent.clone(),
            url: url.clone(),
            headers: headers.clone(),
            blowfish_stripe_key: blowfish_stripe_key.clone(),
            cancel: Arc::clone(&cancel),
            seek_gen: Arc::clone(&seek_gen),
            active_seek_gen: Arc::clone(&active_seek_gen),
        };
        let mut src = Self {
            agent,
            url,
            headers,
            blowfish_stripe_key,
            total_len: None,
            pos: 0,
            stream_pos: 0,
            header_cache: Vec::with_capacity(64 * 1024),
            reader: None,
            range_supported: false,
            cache,
            cancel,
            seek_gen,
            active_seek_gen,
        };
        src.open_initial()?;
        Ok((src, handle))
    }

    /// Issue a bounded Range request for block 0 so Range-capable CDNs keep the
    /// TCP+TLS(+proxy CONNECT) socket alive in `ureq`'s pool from the very first
    /// request. Falls back to streaming if the server replies 200 OK instead of 206.
    fn open_initial(&mut self) -> Result<(), String> {
        let mut req = self.agent.get(&self.url);
        if let Some(auth) = proxy_basic_auth_header(&self.url) {
            req = req.header("Proxy-Authorization", &auth);
        }
        for (k, v) in &self.headers {
            req = req.header(k.as_str(), v.as_str());
        }
        req = req.header("Range", &format!("bytes=0-{}", RANGE_BLOCK_SIZE - 1));
        let resp = req
            .call()
            .map_err(|e| format!("HTTP stream open failed: {e}"))?;

        let status = resp.status().as_u16();
        let has_icy_headers = resp.headers().keys().any(|k| {
            let name = k.as_str();
            name.len() >= 4
                && (name[..4].eq_ignore_ascii_case("icy-")
                    || name[..4].eq_ignore_ascii_case("ice-"))
        });

        let mut parsed_total_len: Option<u64> = None;
        if let Some(cr) = resp
            .headers()
            .get("Content-Range")
            .and_then(|v| v.to_str().ok())
        {
            if let Some(total) = cr.split('/').nth(1).and_then(|s| s.parse::<u64>().ok()) {
                parsed_total_len = Some(total);
            }
        } else if let Some(cl) = resp
            .headers()
            .get("Content-Length")
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.parse::<u64>().ok())
        {
            if status == 200 {
                parsed_total_len = Some(cl);
            }
        }

        // Icecast / AzuraCast fake HTTP 206 with a dummy 1 GiB / 2 GiB total
        // and serve a fresh burst on every Range request. Switch immediately to
        // a single continuous un-ranged stream.
        let is_fake_range_live = has_icy_headers
            || matches!(parsed_total_len, Some(1_073_741_823) | Some(2_147_483_647));

        if is_fake_range_live {
            self.total_len = None;
            self.range_supported = false;
            {
                let mut cache = self.cache.lock().unwrap();
                cache.range_supported = false;
                cache.total_len = None;
            }
            if status == 206 {
                drop(resp);
                self.connect_at(0)?;
                self.total_len = None;
                return Ok(());
            }
        } else {
            self.total_len = parsed_total_len;
        }

        let raw_reader: Box<dyn Read + Send + Sync> = Box::new(resp.into_body().into_reader());
        let reader: Box<dyn Read + Send + Sync> = if let Some(ref key) = self.blowfish_stripe_key
        {
            Box::new(BlowfishStripeDecryptingReader::new(raw_reader, key.clone(), 0))
        } else {
            raw_reader
        };
        let mut reader = CancellableReader::new(
            reader,
            Arc::clone(&self.cancel),
            Arc::clone(&self.seek_gen),
            None,
        );

        if status == 206 {
            let mut block = Vec::with_capacity(RANGE_BLOCK_SIZE as usize);
            reader
                .read_to_end(&mut block)
                .map_err(|e| format!("Failed reading initial HTTP range block: {e}"))?;
            if self.total_len.is_none() && (block.len() as u64) < RANGE_BLOCK_SIZE {
                self.total_len = Some(block.len() as u64);
            }
            self.range_supported = true;
            {
                let mut cache = self.cache.lock().unwrap();
                cache.range_supported = true;
                cache.total_len = self.total_len;
                cache.insert_block(0, block);
            }
            self.pos = 0;
            self.stream_pos = 0;
            return Ok(());
        }

        // Server ignored Range (returned 200 OK): fall back to streaming mode.
        self.range_supported = false;
        self.cache.lock().unwrap().range_supported = false;
        self.pos = 0;
        self.stream_pos = 0;
        reader.generation = Some(self.active_seek_gen.load(Ordering::Acquire));
        self.reader = Some(Box::new(reader));
        Ok(())
    }

    fn insert_block(&mut self, block_idx: u64, data: Vec<u8>) {
        let mut cache = self.cache.lock().unwrap();
        if self.total_len.is_some() && cache.total_len.is_none() {
            cache.total_len = self.total_len;
        }
        cache.insert_block(block_idx, data);
        if self.total_len.is_none() && cache.total_len.is_some() {
            self.total_len = cache.total_len;
        }
    }

    fn fetch_block(&mut self, block_idx: u64) -> io::Result<()> {
        if self.is_interrupted() {
            return Err(superseded_io_error());
        }
        let start = block_idx * RANGE_BLOCK_SIZE;
        if let Some(len) = self.total_len {
            if start >= len {
                self.insert_block(block_idx, Vec::new());
                return Ok(());
            }
        }
        let end = match self.total_len {
            Some(len) => (start + RANGE_BLOCK_SIZE - 1).min(len.saturating_sub(1)),
            None => start + RANGE_BLOCK_SIZE - 1,
        };
        let generation = self.active_seek_gen.load(Ordering::Acquire);

        for attempt in 0..2 {
            if self.is_interrupted() {
                return Err(superseded_io_error());
            }
            let mut req = self.agent.get(&self.url);
            if let Some(auth) = proxy_basic_auth_header(&self.url) {
                req = req.header("Proxy-Authorization", &auth);
            }
            for (k, v) in &self.headers {
                req = req.header(k.as_str(), v.as_str());
            }
            req = req.header("Range", &format!("bytes={start}-{end}"));

            let resp = match req.call() {
                Ok(r) => r,
                Err(_) if attempt == 0 => continue,
                Err(e) => {
                    return Err(io::Error::new(
                        io::ErrorKind::ConnectionAborted,
                        format!("HTTP range fetch failed: {e}"),
                    ));
                }
            };

            if resp.status().as_u16() != 206 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    format!("Range fetch expected HTTP 206, got {}", resp.status()),
                ));
            }
            if let Some(content_range) = resp
                .headers()
                .get("Content-Range")
                .and_then(|value| value.to_str().ok())
            {
                if !content_range.starts_with(&format!("bytes {start}-")) {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        format!("Unexpected Content-Range for block fetch: {content_range}"),
                    ));
                }
            }

            if self.total_len.is_none() {
                if let Some(cr) = resp
                    .headers()
                    .get("Content-Range")
                    .and_then(|v| v.to_str().ok())
                {
                    if let Some(total) = cr.split('/').nth(1).and_then(|s| s.parse::<u64>().ok()) {
                        self.total_len = Some(total);
                    }
                }
            }

            let raw_reader: Box<dyn Read + Send + Sync> = Box::new(resp.into_body().into_reader());
            let reader: Box<dyn Read + Send + Sync> =
                if let Some(ref key) = self.blowfish_stripe_key {
                    Box::new(BlowfishStripeDecryptingReader::new(
                        raw_reader,
                        key.clone(),
                        start,
                    ))
                } else {
                    raw_reader
                };
            let mut reader = CancellableReader::new(
                reader,
                Arc::clone(&self.cancel),
                Arc::clone(&self.seek_gen),
                Some(generation),
            );

            let mut block = Vec::with_capacity((end - start + 1) as usize);
            match reader.read_to_end(&mut block) {
                Ok(_) => {
                    if self.is_interrupted() {
                        return Err(superseded_io_error());
                    }
                    self.insert_block(block_idx, block);
                    return Ok(());
                }
                Err(e) if attempt == 0 => {
                    let _ = e;
                    continue;
                }
                Err(e) => {
                    return Err(io::Error::new(io::ErrorKind::ConnectionAborted, e));
                }
            }
        }
        Ok(())
    }

    fn connect_at(&mut self, offset: u64) -> Result<(), String> {
        // For Deezer Blowfish streams, align range requests down to a 2048-byte stripe boundary
        let aligned_offset = if self.blowfish_stripe_key.is_some() {
            (offset / BLOWFISH_STRIPE_SIZE as u64) * BLOWFISH_STRIPE_SIZE as u64
        } else {
            offset
        };
        let skip_bytes = (offset - aligned_offset) as usize;
        let generation = self.active_seek_gen.load(Ordering::Acquire);

        let mut req = self.agent.get(&self.url);
        if let Some(auth) = proxy_basic_auth_header(&self.url) {
            req = req.header("Proxy-Authorization", &auth);
        }
        for (k, v) in &self.headers {
            req = req.header(k.as_str(), v.as_str());
        }
        if aligned_offset > 0 {
            req = req.header("Range", &format!("bytes={aligned_offset}-"));
        }
        let resp = req
            .call()
            .map_err(|e| format!("HTTP stream open failed: {e}"))?;

        if self.total_len.is_none() {
            if let Some(cr) = resp.headers().get("Content-Range").and_then(|v| v.to_str().ok()) {
                if let Some(total) = cr.split('/').nth(1).and_then(|s| s.parse::<u64>().ok()) {
                    self.total_len = Some(total);
                }
            } else if let Some(cl) = resp
                .headers()
                .get("Content-Length")
                .and_then(|v| v.to_str().ok())
                .and_then(|s| s.parse::<u64>().ok())
            {
                self.total_len = Some(aligned_offset + cl);
            }
        }

        let raw_reader: Box<dyn Read + Send + Sync> = Box::new(resp.into_body().into_reader());
        let reader: Box<dyn Read + Send + Sync> = if let Some(ref key) = self.blowfish_stripe_key {
            Box::new(BlowfishStripeDecryptingReader::new(
                raw_reader,
                key.clone(),
                aligned_offset,
            ))
        } else {
            raw_reader
        };
        let mut reader = CancellableReader::new(
            reader,
            Arc::clone(&self.cancel),
            Arc::clone(&self.seek_gen),
            Some(generation),
        );

        if skip_bytes > 0 {
            let mut discard = vec![0u8; skip_bytes];
            reader
                .read_exact(&mut discard)
                .map_err(|e| format!("Failed to align seek stream: {e}"))?;
        }

        self.pos = offset;
        self.stream_pos = offset;
        self.reader = Some(Box::new(reader));
        Ok(())
    }
}

impl Read for HttpMediaSource {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if self.is_interrupted() {
            return Err(superseded_io_error());
        }
        if buf.is_empty() {
            return Ok(0);
        }
        // Never issue an HTTP Range request at or past EOF (which causes 416).
        if let Some(len) = self.total_len {
            if self.pos >= len {
                return Ok(0);
            }
        }
        // Fast path: bounded 256 KB block-cached HTTP Range mode (reuses keep-alive
        // sockets and serves repeated/nearby seeks directly from RAM in <1 µs).
        if self.range_supported {
            let block_idx = self.pos / RANGE_BLOCK_SIZE;
            let in_block = (self.pos % RANGE_BLOCK_SIZE) as usize;
            self.poll_prefetch();
            let has_block = self.cache.lock().unwrap().blocks.contains_key(&block_idx);
            if !has_block {
                self.wait_prefetch(block_idx);
            }
            let has_block = self.cache.lock().unwrap().blocks.contains_key(&block_idx);
            if !has_block {
                self.fetch_block(block_idx)?;
            }
            // Keep prefetching compressed blocks ahead so the whole song
            // buffers into RAM even while the PCM ring buffer is full.
            self.maybe_prefetch_next(block_idx);
            let n = {
                let cache = self.cache.lock().unwrap();
                let Some(block) = cache.blocks.get(&block_idx) else {
                    return Ok(0);
                };
                if in_block >= block.len() {
                    return Ok(0);
                }
                let avail = block.len() - in_block;
                let take = avail.min(buf.len());
                buf[..take].copy_from_slice(&block[in_block..in_block + take]);
                take
            };
            self.pos += n as u64;
            return Ok(n);
        }
        // Serve directly from in-RAM header cache whenever `pos` is inside cached prefix
        if (self.pos as usize) < self.header_cache.len() {
            let start = self.pos as usize;
            let avail = self.header_cache.len() - start;
            let n = avail.min(buf.len());
            buf[..n].copy_from_slice(&self.header_cache[start..start + n]);
            self.pos += n as u64;
            return Ok(n);
        }
        // If `pos` diverged from the active network stream, reconnect (or skip forward in-place)
        if self.reader.is_none() || self.pos != self.stream_pos {
            if self.reader.is_some()
                && self.pos > self.stream_pos
                && self.pos - self.stream_pos <= MAX_FORWARD_SKIP
            {
                let mut to_skip = (self.pos - self.stream_pos) as usize;
                let mut tmp = [0u8; 4096];
                while to_skip > 0 {
                    if self.is_interrupted() {
                        return Err(superseded_io_error());
                    }
                    let want = to_skip.min(tmp.len());
                    let n = self.reader.as_mut().unwrap().read(&mut tmp[..want])?;
                    if n == 0 {
                        break;
                    }
                    if self.stream_pos as usize == self.header_cache.len()
                        && self.header_cache.len() < HEADER_CACHE_LIMIT
                    {
                        let room = HEADER_CACHE_LIMIT - self.header_cache.len();
                        self.header_cache.extend_from_slice(&tmp[..n.min(room)]);
                    }
                    self.stream_pos += n as u64;
                    to_skip -= n;
                }
            } else {
                self.connect_at(self.pos)
                    .map_err(|e| io::Error::new(io::ErrorKind::Other, e))?;
            }
        }
        let is_live_continuous = self.total_len.is_none() && !self.range_supported;
        for attempt in 0..2 {
            let read_res = self.reader.as_mut().unwrap().read(buf);
            match read_res {
                Ok(0) => {
                    if self.is_interrupted() {
                        return Err(superseded_io_error());
                    }
                    let premature_eof = self
                        .total_len
                        .map(|len| self.pos < len)
                        .unwrap_or(false);
                    if (premature_eof || is_live_continuous) && attempt == 0 {
                        // Idle TCP connection closed by remote CDN/Icecast before EOF:
                        // transparently reconnect while preserving `self.pos` on live
                        // streams so we never replay `header_cache`.
                        let saved_pos = self.pos;
                        self.reader = None;
                        let reconnect_offset = if is_live_continuous { 0 } else { saved_pos };
                        self.connect_at(reconnect_offset)
                            .map_err(|e| io::Error::new(io::ErrorKind::ConnectionAborted, e))?;
                        if is_live_continuous {
                            self.pos = saved_pos;
                            self.stream_pos = saved_pos;
                        }
                        continue;
                    }
                    if premature_eof {
                        return Err(io::Error::new(
                            io::ErrorKind::ConnectionAborted,
                            "HTTP stream ended prematurely before Content-Length",
                        ));
                    }
                    return Ok(0);
                }
                Ok(n) => {
                    if self.stream_pos as usize == self.header_cache.len()
                        && self.header_cache.len() < HEADER_CACHE_LIMIT
                    {
                        let room = HEADER_CACHE_LIMIT - self.header_cache.len();
                        self.header_cache.extend_from_slice(&buf[..n.min(room)]);
                    }
                    self.stream_pos += n as u64;
                    self.pos += n as u64;
                    return Ok(n);
                }
                Err(e) if attempt == 0 => {
                    if self.is_interrupted() {
                        return Err(superseded_io_error());
                    }
                    // Socket reset / broken pipe / timeout after idle pause:
                    // transparently reconnect with HTTP Range at `self.pos`.
                    self.reader = None;
                    self.connect_at(self.pos).map_err(|conn_err| {
                        io::Error::new(
                            io::ErrorKind::ConnectionAborted,
                            format!("{e} (reconnect failed: {conn_err})"),
                        )
                    })?;
                }
                Err(e) => {
                    return Err(io::Error::new(io::ErrorKind::ConnectionAborted, e));
                }
            }
        }
        Ok(0)
    }
}

impl Seek for HttpMediaSource {
    fn seek(&mut self, style: SeekFrom) -> io::Result<u64> {
        let target = match style {
            SeekFrom::Start(n) => n as i64,
            SeekFrom::Current(delta) => self.pos as i64 + delta,
            SeekFrom::End(delta) => {
                let len = self.total_len.ok_or_else(|| {
                    io::Error::new(io::ErrorKind::Unsupported, "Stream length unknown")
                })?;
                len as i64 + delta
            }
        };
        if target < 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Negative seek position",
            ));
        }
        // Defer any actual HTTP reconnect until `read()` so multiple probe seeks
        // or seeks within the 256 KB header cache make ZERO extra HTTP requests!
        self.pos = target as u64;
        Ok(self.pos)
    }
}

impl MediaSource for HttpMediaSource {
    fn is_seekable(&self) -> bool {
        self.total_len.is_some()
    }

    fn byte_len(&self) -> Option<u64> {
        self.total_len
    }
}

/// Fast stereo linear-interpolation resampler with continuous phase across packets.
struct LinearStereoResampler {
    phase: f64,
    prev_l: f32,
    prev_r: f32,
    initialized: bool,
}

impl LinearStereoResampler {
    fn new() -> Self {
        Self {
            phase: 0.0,
            prev_l: 0.0,
            prev_r: 0.0,
            initialized: false,
        }
    }

    fn reset(&mut self) {
        self.phase = 0.0;
        self.prev_l = 0.0;
        self.prev_r = 0.0;
        self.initialized = false;
    }

    fn process(&mut self, input: &[f32], channels: usize, in_sr: u32, out_sr: u32) -> Vec<f32> {
        let in_frames = input.len() / channels;
        if in_frames == 0 || in_sr == 0 || out_sr == 0 {
            return Vec::new();
        }
        if in_sr == out_sr {
            let mut out = Vec::with_capacity(in_frames * 2);
            for f in 0..in_frames {
                let l = input[f * channels];
                let r = if channels >= 2 {
                    input[f * channels + 1]
                } else {
                    l
                };
                out.push(l);
                out.push(r);
            }
            return out;
        }

        let step = in_sr as f64 / out_sr as f64;
        let est_out = ((in_frames as f64) / step).ceil() as usize + 4;
        let mut out = Vec::with_capacity(est_out * 2);

        if !self.initialized {
            self.prev_l = input[0];
            self.prev_r = if channels >= 2 { input[1] } else { input[0] };
            self.initialized = true;
        }

        while self.phase < in_frames as f64 {
            let idx = self.phase.floor() as isize;
            let frac = (self.phase - idx as f64) as f32;

            let (l0, r0) = if idx <= 0 {
                (self.prev_l, self.prev_r)
            } else {
                let i = (idx as usize - 1).min(in_frames - 1);
                let l = input[i * channels];
                let r = if channels >= 2 {
                    input[i * channels + 1]
                } else {
                    l
                };
                (l, r)
            };
            let i1 = (idx.max(0) as usize).min(in_frames - 1);
            let l1 = input[i1 * channels];
            let r1 = if channels >= 2 {
                input[i1 * channels + 1]
            } else {
                l1
            };

            out.push(l0 + (l1 - l0) * frac);
            out.push(r0 + (r1 - r0) * frac);
            self.phase += step;
        }

        self.phase -= in_frames as f64;
        let last = in_frames - 1;
        self.prev_l = input[last * channels];
        self.prev_r = if channels >= 2 {
            input[last * channels + 1]
        } else {
            self.prev_l
        };
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::net::{TcpListener, TcpStream};

    static PROXY_TEST_LOCK: Mutex<()> = Mutex::new(());

    fn read_http_headers(stream: &mut TcpStream) -> String {
        let mut data = Vec::new();
        let mut buf = [0u8; 1024];
        while !data.windows(4).any(|w| w == b"\r\n\r\n") {
            let n = stream.read(&mut buf).unwrap();
            if n == 0 {
                break;
            }
            data.extend_from_slice(&buf[..n]);
        }
        String::from_utf8_lossy(&data).to_string()
    }

    #[test]
    fn hls_initial_position_skips_old_segments_and_trims_the_target() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let worker = std::thread::spawn(move || {
            let mut requested = Vec::new();
            for _ in 0..4 {
                let (mut socket, _) = listener.accept().unwrap();
                let headers = read_http_headers(&mut socket);
                let path = headers.split_whitespace().nth(1).unwrap().to_string();
                let body = if path == "/playlist.m3u8" {
                    b"#EXTM3U\n#EXTINF:0.5,\nseg0.mp3\n#EXTINF:0.5,\nseg1.mp3\n#EXTINF:0.5,\nseg2.mp3\n#EXTINF:0.5,\nseg3.mp3\n#EXT-X-ENDLIST\n".as_slice()
                } else {
                    include_bytes!("../tests/fixtures/hls_mp3_1.mp3").as_slice()
                };
                write!(socket, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len()).unwrap();
                socket.write_all(body).unwrap();
                requested.push(path);
            }
            requested
        });
        let deck = DecodedDeck::spawn(TrackSpec {
            uri: format!("{base}/playlist.m3u8"), headers: vec![], blowfish_stripe_key: None,
            loudness_db: None, initial_position_ms: 1250, is_hls: true,
        }, 44100, false);
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        while !deck.eof.load(Ordering::Acquire) {
            assert!(std::time::Instant::now() < deadline, "HLS seek did not finish decoding");
            assert!(deck.failed.lock().unwrap().is_none());
            std::thread::sleep(Duration::from_millis(1));
        }
        assert_eq!(deck.position_ms(), 1250);
        assert!(deck.ready.load(Ordering::Acquire));
        let buffered = deck.buffered_ms.load(Ordering::Relaxed);
        assert!(buffered > 1800 && buffered < 2100, "Unexpected buffered end: {buffered}");
        assert_eq!(worker.join().unwrap(), ["/playlist.m3u8", "/seg1.mp3", "/seg2.mp3", "/seg3.mp3"]);
    }

    #[test]
    fn hls_mp3_preserves_bit_reservoir_between_segments() {
        // Synthetic 440Hz sine encoded once, split at MPEG frame boundaries.
        // ffmpeg -f lavfi -i sine=frequency=440:duration=2 -ac 2 -ar 44100
        // -c:a libmp3lame -b:a 128k -f segment -segment_time .5
        // -segment_format mp3 -segment_format_options write_xing=0:id3v2_version=0
        let first = include_bytes!("../tests/fixtures/hls_mp3_0.mp3").as_slice();
        let second = include_bytes!("../tests/fixtures/hls_mp3_1.mp3").as_slice();
        fn decode(parts: &[&[u8]], retain: bool) -> Vec<f32> {
            let mut cached = None;
            let mut samples = Vec::new();
            for bytes in parts {
                let mss = MediaSourceStream::new(Box::new(Cursor::new(bytes.to_vec())), Default::default());
                let mut hint = Hint::new(); hint.with_extension("mp3");
                let mut format = symphonia::default::get_probe().format(
                    &hint, mss, &FormatOptions::default(), &MetadataOptions::default(),
                ).unwrap().format;
                let params = format.default_track().unwrap().codec_params.clone();
                let mut decoder = hls_segment_decoder(&params, &mut cached).unwrap();
                while let Ok(packet) = format.next_packet() {
                    if let Ok(decoded) = decoder.decode(&packet) {
                        let mut buf = SampleBuffer::<f32>::new(decoded.capacity() as u64, *decoded.spec());
                        buf.copy_interleaved_ref(decoded);
                        samples.extend_from_slice(buf.samples());
                    }
                }
                if retain { cached = Some(decoder); }
            }
            samples
        }
        let joined = [first, second].concat();
        let reference = decode(&[&joined], true);
        let retained = decode(&[first, second], true);
        let recreated = decode(&[first, second], false);
        assert_eq!(retained, reference, "HLS audio must match a continuous MP3 stream");
        assert_ne!(recreated, reference, "Fixture must expose the old decoder reset bug");
    }

    #[test]
    fn http_proxy_routes_non_loopback_with_basic_auth_and_bypasses_loopback() {
        let _guard = PROXY_TEST_LOCK.lock().unwrap();
        assert!(is_loopback_url("http://127.0.0.1:8080/stream"));
        assert!(is_loopback_url("http://localhost:8080/stream"));
        assert!(is_loopback_url("http://[::1]:8080/stream"));
        assert!(!is_loopback_url("https://cdn.example.com/audio.flac"));

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let first_req = read_http_headers(&mut stream);
            if first_req.starts_with("CONNECT ") {
                stream
                    .write_all(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                    .unwrap();
                let inner_req = read_http_headers(&mut stream);
                assert!(
                    inner_req.starts_with("GET /track.mp3 HTTP/1.1"),
                    "unexpected tunneled request: {inner_req}"
                );
            }
            let resp = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK";
            stream.write_all(resp.as_bytes()).unwrap();
            first_req
        });

        set_http_proxy(Some(format!("http://alice:s3cr3t@{addr}")));
        let agent = build_http_agent_for("http://saturn-proxy-test.invalid/track.mp3");
        let body = fetch_text(&agent, "http://saturn-proxy-test.invalid/track.mp3", &[]).unwrap();
        set_http_proxy(None);

        let captured_req = handle.join().unwrap();
        assert_eq!(body, "OK");
        assert!(
            captured_req.starts_with("CONNECT saturn-proxy-test.invalid:80 HTTP/1.1")
                || captured_req.starts_with("GET http://saturn-proxy-test.invalid/track.mp3 HTTP/1.1"),
            "unexpected proxy request: {captured_req}"
        );
        // Basic base64("alice:s3cr3t") == "YWxpY2U6czNjcjN0"
        assert!(
            captured_req.contains("Proxy-Authorization: Basic YWxpY2U6czNjcjN0"),
            "missing canonical Proxy-Authorization header in: {captured_req}"
        );
    }

    #[test]
    fn https_connect_proxy_sends_canonical_basic_auth_and_decodes_special_chars() {
        let _guard = PROXY_TEST_LOCK.lock().unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let handle = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let req = read_http_headers(&mut stream);
            let resp = "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            stream.write_all(resp.as_bytes()).unwrap();
            req
        });

        // Password "p@ss!word$%" percent-encoded as Dart's Uri.encodeComponent does
        set_http_proxy(Some(format!("http://proxyuser:p%40ss%21word%24%25@{addr}")));
        let agent = build_http_agent_for("https://f-cdnt-stream.dzcdn.net/track.mp3");
        let _ = agent.get("https://f-cdnt-stream.dzcdn.net/track.mp3").call();
        set_http_proxy(None);

        let captured_req = handle.join().unwrap();
        assert!(
            captured_req.starts_with("CONNECT f-cdnt-stream.dzcdn.net:443 HTTP/1.1"),
            "unexpected CONNECT request: {captured_req}"
        );
        // Must use canonical "Basic" (capital B) and decoded "proxyuser:p@ss!word$%"
        let expected_b64 = base64_encode(b"proxyuser:p@ss!word$%");
        let expected_header = format!("Proxy-Authorization: Basic {expected_b64}");
        assert!(
            captured_req.contains(&expected_header),
            "expected `{expected_header}` in CONNECT request:\n{captured_req}"
        );
    }

    #[test]
    fn duration_ms_respects_matroska_millisecond_time_base() {
        let mut mkv_params = symphonia::core::codecs::CodecParameters::new();
        mkv_params
            .with_sample_rate(48_000)
            .with_time_base(symphonia::core::units::TimeBase::new(
                1_000_000,
                1_000_000_000,
            ))
            .with_n_frames(180_500);
        assert_eq!(duration_ms_from_codec_params(&mkv_params), 180_500);

        let mut pcm_params = symphonia::core::codecs::CodecParameters::new();
        pcm_params
            .with_sample_rate(44_100)
            .with_n_frames(44_100 * 180);
        assert_eq!(duration_ms_from_codec_params(&pcm_params), 180_000);
    }
}
