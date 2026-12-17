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
    /// Latest audible in-band ICY `StreamTitle` (updated when `front_frame` reaches it).
    audible_icy_title: Arc<Mutex<Option<String>>>,
    pub icy_title_seq: Arc<AtomicU64>,
    pub icy_transition_seq: Arc<AtomicU64>,
    pub icy_transition_pos_ms: Arc<AtomicU64>,
    icy_seen_initial: Arc<AtomicBool>,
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
    /// Frame-locked in-band ICY `StreamTitle` markers `(frame_index, title)`.
    icy_markers: VecDeque<(u64, String)>,
}

// Keep a lean 15s decoded stereo PCM ring buffer (~5.7 MiB at 48 kHz f32)
// ahead of the audio sink while `HttpMediaSource` proactively prefetches up to
// 48–64 MiB of compressed bytes in RAM (enough for an entire FLAC or MP3/AAC
// track on mobile or desktop with minimal RAM footprint).
const MAX_BUFFER_FRAMES: usize = 48_000 * 15;

impl DecodedDeck {
    pub fn spawn(spec: TrackSpec, target_sample_rate: u32, bit_perfect: bool) -> Self {
        let spec_initial_pos_ms = spec.initial_position_ms;
        let buffer = Arc::new((
            Mutex::new(DeckBuffer {
                samples: VecDeque::with_capacity(48_000 * 4),
                front_frame: (spec.initial_position_ms * target_sample_rate.max(8000) as u64) / 1000,
                decoded_frames: 0,
                pcm_sample_rate: target_sample_rate.max(8000),
                icy_markers: VecDeque::new(),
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
            audible_icy_title: Arc::new(Mutex::new(None)),
            icy_title_seq: Arc::new(AtomicU64::new(0)),
            icy_transition_seq: Arc::new(AtomicU64::new(0)),
            icy_transition_pos_ms: Arc::new(AtomicU64::new(0)),
            icy_seen_initial: Arc::new(AtomicBool::new(false)),
        }
    }

    pub fn icy_state(&self) -> (Option<String>, u64, u64, u64) {
        let title = self.audible_icy_title.try_lock().ok().and_then(|g| g.clone());
        (
            title,
            self.icy_title_seq.load(Ordering::Acquire),
            self.icy_transition_seq.load(Ordering::Acquire),
            self.icy_transition_pos_ms.load(Ordering::Relaxed),
        )
    }

    #[inline]
    fn advance_icy_markers(&self, guard: &mut DeckBuffer) {
        while let Some((frame, _)) = guard.icy_markers.front() {
            if *frame > guard.front_frame {
                break;
            }
            let (marker_frame, title) = guard.icy_markers.pop_front().unwrap();
            if let Ok(mut slot) = self.audible_icy_title.try_lock() {
                *slot = Some(title);
            }
            self.icy_title_seq.fetch_add(1, Ordering::Release);
            if self.icy_seen_initial.swap(true, Ordering::AcqRel) {
                let sr = guard.pcm_sample_rate.max(8000) as u64;
                self.icy_transition_pos_ms
                    .store((marker_frame * 1000) / sr, Ordering::Relaxed);
                self.icy_transition_seq.fetch_add(1, Ordering::Release);
            }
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
        self.seek_gen.fetch_add(1, Ordering::AcqRel);
        *self.seek_request_ms.lock().unwrap() = Some(position_ms);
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

    /// True if this deck reads from an HTTP/HTTPS network stream.
    pub fn is_network_stream(&self) -> bool {
        self.spec.uri.starts_with("http://") || self.spec.uri.starts_with("https://")
    }

    /// True for HTTP/HTTPS streams with unknown duration (Icecast, AzuraCast,
    /// live HLS radio).
    pub fn is_live_stream(&self) -> bool {
        self.is_network_stream() && self.duration_ms.load(Ordering::Relaxed) == 0
    }

    /// Milliseconds of decoded PCM currently sitting ahead of the playhead.
    pub fn buffered_ahead_ms(&self) -> u64 {
        let (lock, _) = &*self.buffer;
        if let Ok(guard) = lock.try_lock() {
            let sr = guard.pcm_sample_rate.max(8000) as u64;
            let frames = (guard.samples.len() / 2) as u64;
            return (frames * 1000) / sr;
        }
        0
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
        if !guard.icy_markers.is_empty() {
            self.advance_icy_markers(&mut guard);
        }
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
        if !guard.icy_markers.is_empty() {
            self.advance_icy_markers(&mut guard);
        }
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

impl Drop for DecodedDeck {
    fn drop(&mut self) {
        self.cancel();
        // Detach thread if it's blocked on network I/O so Drop never stalls the UI/audio thread.
        let _ = self.thread.take();
    }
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
    let icy_pending_titles: Arc<Mutex<VecDeque<String>>> = Arc::new(Mutex::new(VecDeque::new()));
    let (source, ext_hint, readahead) = open_media_source(
        spec,
        cancel,
        seek_gen,
        &active_seek_gen,
        Arc::clone(&icy_pending_titles),
    )?;
    let mss = MediaSourceStream::new(source, Default::default());
    let mut hint = Hint::new();
    if let Some(ext) = ext_hint {
        hint.with_extension(&ext);
    }

    let mut probed = symphonia::default::get_probe()
        .format(
            &hint,
            mss,
            &FormatOptions {
                enable_gapless: true,
                ..Default::default()
            },
            &MetadataOptions::default(),
        )
        .map_err(|e| format!("Unsupported or invalid audio stream: {e}"))?;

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

    if let (Some(n_frames), Some(sr)) = (codec_params.n_frames, codec_params.sample_rate) {
        if sr > 0 {
            let dur_ms = (n_frames * 1000) / sr as u64;
            duration_ms_out.store(dur_ms, Ordering::Relaxed);
        }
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

    loop {
        if cancel.load(Ordering::Acquire) {
            return Ok(());
        }

        // Handle pending seek request: use Coarse first on HTTP streams so
        // seeking/rewinding MP3/Opus/WebM doesn't linearly download & decode
        // megabytes from the start/keyframe over the network.
        if let Some(seek_ms) = seek_request_ms.lock().unwrap().take() {
            let gen = seek_gen.load(Ordering::Acquire);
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
        // For livestreams, cap at 6s (instead of 15s) via backpressure — never
        // draining the front of actively playing audio.
        loop {
            if let Some(ref ra) = readahead {
                ra.pump();
            }
            let (lock, cvar) = &**buffer;
            let guard = lock.lock().unwrap();
            let is_live = is_http && duration_ms_out.load(Ordering::Relaxed) == 0;
            let cap_frames = if is_live {
                (guard.pcm_sample_rate.max(8000) as usize) * 6
            } else {
                MAX_BUFFER_FRAMES
            };
            if guard.samples.len() < cap_frames * 2
                || cancel.load(Ordering::Acquire)
                || seek_request_ms.lock().unwrap().is_some()
            {
                break;
            }
            let _ = cvar.wait_timeout(guard, Duration::from_millis(50)).unwrap();
        }
        if cancel.load(Ordering::Acquire) {
            return Ok(());
        }

        let packet = match format.next_packet() {
            Ok(p) => p,
            Err(SymphoniaError::IoError(e)) if e.kind() == io::ErrorKind::UnexpectedEof => {
                eof_out.store(true, Ordering::Release);
                if wait_for_seek_or_cancel(buffer, cancel, seek_request_ms) {
                    return Ok(());
                }
                continue;
            }
            Err(SymphoniaError::ResetRequired) => {
                decoder.reset();
                continue;
            }
            Err(SymphoniaError::IoError(e)) if e.kind() == io::ErrorKind::Interrupted => {
                // Superseded by a newer seek or cancellation; loop immediately.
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
                // the end of a finite track. On livestreams (is_http && dur_ms == 0),
                // surface the error so the player can reconnect instead of stopping
                // as "Completed".
                let dur_ms = duration_ms_out.load(Ordering::Relaxed);
                let buf_ms = buffered_ms_out.load(Ordering::Relaxed);
                let near_end = (!is_http && dur_ms == 0) || (dur_ms > 0 && buf_ms + 3000 >= dur_ms);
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
            Ok(d) => d,
            Err(SymphoniaError::DecodeError(_)) => continue,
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
            let packet_start_frame = guard.decoded_frames;
            guard.samples.extend(stereo_out.iter().copied());
            guard.decoded_frames += (stereo_out.len() / 2) as u64;
            if let Ok(mut pending) = icy_pending_titles.try_lock() {
                while let Some(title) = pending.pop_front() {
                    guard.icy_markers.push_back((packet_start_frame, title));
                }
            }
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
        let (g, _) = cvar.wait_timeout(guard, Duration::from_millis(80)).unwrap();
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
    let mut playlist_text = fetch_text(&agent, &spec.uri, &spec.headers)?;
    let is_live_hls = !playlist_text.contains("#EXT-X-ENDLIST");
    let (mut segments, init_segment, total_dur_ms) =
        parse_m3u8_segments(&agent, &spec.uri, &playlist_text, &spec.headers)?;
    if !is_live_hls && total_dur_ms > 0 {
        duration_ms_out.store(total_dur_ms, Ordering::Relaxed);
    }

    let init_bytes = if let Some(init_url) = init_segment {
        fetch_bytes(&agent, &init_url, &spec.headers).ok()
    } else {
        None
    };

    let mut resampler = LinearStereoResampler::new();
    let mut mp3_decoder: Option<Box<dyn Decoder>> = None;
    let seek_ms = if is_live_hls { 0 } else { spec.initial_position_ms };
    let target_segment = segments.iter().position(|s|
        s.start_ms.saturating_add(s.duration_ms) > seek_ms
    ).unwrap_or(segments.len().saturating_sub(1));
    // Decode the previous segment for MP3 reservoir warmup, but do not emit it.
    let start_segment = if seek_ms > 0 { target_segment.saturating_sub(1) } else { 0 };
    let mut seen_urls: VecDeque<String> = VecDeque::with_capacity(64);
    let mut first_pass = true;

    loop {
        let iter_segments: Vec<HlsSegment> = if first_pass {
            first_pass = false;
            segments.drain(start_segment..).collect()
        } else {
            segments.drain(..).collect()
        };

        let mut decoded_any_in_pass = false;
        for segment in iter_segments {
            let seg_url = segment.url;
            if cancel.load(Ordering::Acquire) {
                return Ok(());
            }
            if is_live_hls {
                if seen_urls.iter().any(|u| u == &seg_url) {
                    continue;
                }
                if seen_urls.len() >= 64 {
                    seen_urls.pop_front();
                }
                seen_urls.push_back(seg_url.clone());
            }
            let seg_bytes = match fetch_bytes(&agent, &seg_url, &spec.headers) {
                Ok(b) => b,
                Err(_) => continue,
            };
            let combined = if let Some(ref init) = init_bytes {
                let mut v = Vec::with_capacity(init.len() + seg_bytes.len());
                v.extend_from_slice(init);
                v.extend_from_slice(&seg_bytes);
                v
            } else {
                seg_bytes
            };

            let cursor = Cursor::new(combined);
            let mss = MediaSourceStream::new(Box::new(cursor), Default::default());
            let mut hint = Hint::new();
            if let Some(ext) = guess_ext_from_uri(&seg_url) {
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
                decoded_any_in_pass = true;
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
                let trim_frames = seek_frames.saturating_sub(segment_output_frames).min(output_frames);
                segment_output_frames += output_frames;
                let samples = &stereo_out[(trim_frames * 2) as usize..];
                if samples.is_empty() { continue; }

                let (lock, cvar) = &**buffer;
                let mut guard = lock.lock().unwrap();
                while guard.samples.len() >= MAX_BUFFER_FRAMES * 2 && !cancel.load(Ordering::Acquire) {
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
        }

        if !is_live_hls || cancel.load(Ordering::Acquire) {
            break;
        }
        // Live HLS: wait briefly before polling the media playlist for new segments.
        let poll_ms = if decoded_any_in_pass { 1000 } else { 1500 };
        for _ in 0..(poll_ms / 100) {
            if cancel.load(Ordering::Acquire) {
                return Ok(());
            }
            thread::sleep(Duration::from_millis(100));
        }
        match fetch_text(&agent, &spec.uri, &spec.headers) {
            Ok(refreshed) => {
                playlist_text = refreshed;
                if let Ok((next_segs, _, _)) =
                    parse_m3u8_segments(&agent, &spec.uri, &playlist_text, &spec.headers)
                {
                    segments = next_segs;
                }
                if playlist_text.contains("#EXT-X-ENDLIST") {
                    break;
                }
            }
            Err(_) => {
                // Transient poll failure on a live HLS stream; retry on next tick.
                continue;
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
        // Use per-read idle timeout (not total `timeout_recv_body`), so
        // continuous livestreams can stay open indefinitely while a genuinely
        // stalled socket still aborts after 20s with no incoming bytes.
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

fn parse_m3u8_segments(
    agent: &ureq::Agent,
    base_url: &str,
    text: &str,
    headers: &[(String, String)],
) -> Result<(Vec<HlsSegment>, Option<String>, u64), String> {
    // Handle master playlist by selecting the first variant stream
    if text.contains("#EXT-X-STREAM-INF") {
        for line in text.lines() {
            let trimmed = line.trim();
            if !trimmed.is_empty() && !trimmed.starts_with('#') {
                let variant_url = resolve_relative_url(base_url, trimmed);
                let sub = fetch_text(agent, &variant_url, headers)?;
                return parse_m3u8_segments(agent, &variant_url, &sub, headers);
            }
        }
    }

    let mut segments = Vec::new();
    let mut init_segment = None;
    let mut total_secs = 0.0_f64;
    let mut segment_secs = 0.0_f64;

    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if let Some(rest) = trimmed.strip_prefix("#EXTINF:") {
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

    Ok((segments, init_segment, (total_secs * 1000.0) as u64))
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
    icy_pending_titles: Arc<Mutex<VecDeque<String>>>,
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
        icy_pending_titles,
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
const MAX_CACHED_BLOCKS: usize = 192; // Up to 48 MiB compressed block cache on mobile (full FLAC / long MP3)
#[cfg(not(any(target_os = "android", target_os = "ios")))]
const MAX_CACHED_BLOCKS: usize = 256; // Up to 64 MiB compressed block cache on desktop
#[cfg(any(target_os = "android", target_os = "ios"))]
const MAX_PREFETCH_AHEAD_BLOCKS: u64 = 160; // 40 MiB forward read-ahead (keeps 8 MiB back-seek headroom)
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
    fn pump(&self) {
        let interrupted = self.cancel.load(Ordering::Acquire)
            || self.seek_gen.load(Ordering::Acquire) != self.active_seek_gen.load(Ordering::Acquire);
        if interrupted {
            return;
        }
        let current_gen = self.seek_gen.load(Ordering::Acquire);
        let Ok(mut cache) = self.cache.lock() else {
            return;
        };
        cache.poll_prefetch(current_gen, false);
        let anchor = cache.last_read_block;
        let Some((next, start, end)) = cache.next_prefetch_block(anchor) else {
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
    icy_pending_titles: Arc<Mutex<VecDeque<String>>>,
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

/// Strips in-band Icecast/Shoutcast ICY metadata blocks every `metaint` audio
/// bytes before Symphonia decodes the stream, pushing each changed
/// `StreamTitle` into `pending_titles` so `decode_loop` can lock it to the
/// exact PCM frame.
struct IcyMetadataReader {
    inner: Box<dyn Read + Send + Sync>,
    metaint: usize,
    bytes_until_meta: usize,
    pending_titles: Arc<Mutex<VecDeque<String>>>,
    last_title: Option<String>,
}

impl IcyMetadataReader {
    fn new(
        inner: Box<dyn Read + Send + Sync>,
        metaint: usize,
        pending_titles: Arc<Mutex<VecDeque<String>>>,
    ) -> Self {
        Self {
            inner,
            metaint,
            bytes_until_meta: metaint,
            pending_titles,
            last_title: None,
        }
    }
}

fn parse_icy_stream_title(meta: &[u8]) -> Option<String> {
    let text = String::from_utf8_lossy(meta);
    let trimmed = text.trim_end_matches('\0');
    let marker = "StreamTitle='";
    let start = trimmed.find(marker)? + marker.len();
    let rest = &trimmed[start..];
    let end = rest
        .find("';")
        .or_else(|| rest.rfind('\''))
        .unwrap_or(rest.len());
    let title = rest[..end].trim();
    if title.is_empty() {
        None
    } else {
        Some(title.to_string())
    }
}

impl Read for IcyMetadataReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        if self.bytes_until_meta == 0 {
            let mut len_byte = [0u8; 1];
            match self.inner.read_exact(&mut len_byte) {
                Ok(()) => {}
                Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(0),
                Err(e) => return Err(e),
            }
            let meta_len = (len_byte[0] as usize) * 16;
            if meta_len > 0 {
                let mut meta_buf = vec![0u8; meta_len];
                match self.inner.read_exact(&mut meta_buf) {
                    Ok(()) => {
                        if let Some(title) = parse_icy_stream_title(&meta_buf) {
                            if self.last_title.as_deref() != Some(title.as_str()) {
                                self.last_title = Some(title.clone());
                                if let Ok(mut q) = self.pending_titles.lock() {
                                    q.push_back(title);
                                }
                            }
                        }
                    }
                    Err(e) if e.kind() == io::ErrorKind::UnexpectedEof => return Ok(0),
                    Err(e) => return Err(e),
                }
            }
            self.bytes_until_meta = self.metaint;
        }
        let want = buf.len().min(self.bytes_until_meta);
        let n = self.inner.read(&mut buf[..want])?;
        self.bytes_until_meta -= n;
        Ok(n)
    }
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
                        Err(io::Error::new(io::ErrorKind::Interrupted, "stale prefetch"))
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
            return Err(io::Error::new(io::ErrorKind::Interrupted, "stale prefetch"));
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
                    return Err(io::Error::new(io::ErrorKind::Interrupted, "stale prefetch"));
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
        icy_pending_titles: Arc<Mutex<VecDeque<String>>>,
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
            icy_pending_titles,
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

        // Icecast / AzuraCast / Shoutcast servers fake `206 Partial Content` with
        // a dummy 1 GiB / 2 GiB Content-Range total (for Safari compatibility) and
        // ignore byte offsets — serving a fresh ~4s live burst on every Range
        // request. Detect them via `icy-*`/`ice-*` headers or dummy totals and
        // immediately switch to a single continuous un-ranged HTTP stream.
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
            // Drop the initial Range probe response and open an unbounded 200
            // stream with `Icy-MetaData: 1` for frame-locked song transitions.
            drop(resp);
            self.connect_at(0)?;
            self.total_len = None;
            return Ok(());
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
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "superseded by newer seek",
            ));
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
                return Err(io::Error::new(
                    io::ErrorKind::Interrupted,
                    "superseded by newer seek",
                ));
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
        } else if !self.range_supported && self.total_len.is_none() {
            // Request in-band ICY StreamTitle metadata on continuous live streams
            // so song transitions can be locked to the exact audible PCM frame.
            req = req.header("Icy-MetaData", "1");
        }
        let resp = req
            .call()
            .map_err(|e| format!("HTTP stream open failed: {e}"))?;

        let icy_metaint = resp
            .headers()
            .get("icy-metaint")
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.trim().parse::<usize>().ok())
            .filter(|&n| n > 0);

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
        let raw_reader: Box<dyn Read + Send + Sync> = if let Some(metaint) = icy_metaint {
            Box::new(IcyMetadataReader::new(
                raw_reader,
                metaint,
                Arc::clone(&self.icy_pending_titles),
            ))
        } else {
            raw_reader
        };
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
            return Err(io::Error::new(
                io::ErrorKind::Interrupted,
                "superseded by newer seek",
            ));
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
                        return Err(io::Error::new(
                            io::ErrorKind::Interrupted,
                            "superseded by newer seek",
                        ));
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
                    let premature_eof = self
                        .total_len
                        .map(|len| self.pos < len)
                        .unwrap_or(false);
                    if (premature_eof || is_live_continuous) && attempt == 0 {
                        // Idle TCP connection closed by remote CDN/Icecast before EOF:
                        // reconnect at 0 for continuous livestreams or at `self.pos` for Range,
                        // preserving `self.pos` so we never replay `header_cache`.
                        let saved_pos = self.pos;
                        if is_live_continuous {
                            log::warn!("Live HTTP stream hit EOF at byte {saved_pos}; reconnecting");
                        }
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
                    // Socket reset / broken pipe / timeout after idle pause:
                    // reconnect cleanly (offset 0 for continuous livestreams, `self.pos` for Range),
                    // preserving `self.pos` so we never replay `header_cache`.
                    let saved_pos = self.pos;
                    if is_live_continuous {
                        log::warn!("Live HTTP stream read error at byte {saved_pos}: {e}; reconnecting");
                    }
                    self.reader = None;
                    let reconnect_offset = if is_live_continuous { 0 } else { saved_pos };
                    self.connect_at(reconnect_offset).map_err(|conn_err| {
                        io::Error::new(
                            io::ErrorKind::ConnectionAborted,
                            format!("{e} (reconnect failed: {conn_err})"),
                        )
                    })?;
                    if is_live_continuous {
                        self.pos = saved_pos;
                        self.stream_pos = saved_pos;
                    }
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
        if in_frames == 0 {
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
    fn icy_stream_title_parsing_handles_apostrophes_and_padding() {
        assert_eq!(
            parse_icy_stream_title(b"StreamTitle='Neuro - Don't Stop';\0\0\0"),
            Some("Neuro - Don't Stop".to_string())
        );
        assert_eq!(
            parse_icy_stream_title(b"StreamTitle='Artist - Song';StreamUrl='https://x';\0"),
            Some("Artist - Song".to_string())
        );
        assert_eq!(parse_icy_stream_title(b"StreamTitle='';\0\0"), None);
        assert_eq!(parse_icy_stream_title(b"\0\0\0\0"), None);
    }

    #[test]
    fn icy_metadata_reader_strips_blocks_across_arbitrary_chunk_sizes() {
        fn encode_meta(text: &str) -> Vec<u8> {
            if text.is_empty() {
                return vec![0];
            }
            let bytes = text.as_bytes();
            let blocks = (bytes.len() + 15) / 16;
            let mut out = Vec::with_capacity(1 + blocks * 16);
            out.push(blocks as u8);
            out.extend_from_slice(bytes);
            out.resize(1 + blocks * 16, 0);
            out
        }

        let metaint = 10usize;
        let audio_chunks: Vec<Vec<u8>> = vec![
            (0u8..10).collect(),
            (10u8..20).collect(),
            (20u8..30).collect(),
            (30u8..37).collect(),
        ];
        let mut wire = Vec::new();
        wire.extend_from_slice(&audio_chunks[0]);
        wire.extend_from_slice(&encode_meta("StreamTitle='Neuro - Song A';"));
        wire.extend_from_slice(&audio_chunks[1]);
        wire.extend_from_slice(&encode_meta("")); // empty keep-alive block
        wire.extend_from_slice(&audio_chunks[2]);
        wire.extend_from_slice(&encode_meta("StreamTitle='Evil - Song B';"));
        wire.extend_from_slice(&audio_chunks[3]);

        let expected_audio: Vec<u8> = (0u8..37).collect();
        let pending = Arc::new(Mutex::new(VecDeque::new()));
        let mut reader = IcyMetadataReader::new(
            Box::new(std::io::Cursor::new(wire)),
            metaint,
            Arc::clone(&pending),
        );

        // Read with an odd chunk size (3 bytes) that crosses metaint boundaries.
        let mut decoded = Vec::new();
        let mut buf = [0u8; 3];
        loop {
            let n = reader.read(&mut buf).unwrap();
            if n == 0 {
                break;
            }
            decoded.extend_from_slice(&buf[..n]);
        }

        assert_eq!(decoded, expected_audio);
        let titles: Vec<String> = pending.lock().unwrap().iter().cloned().collect();
        assert_eq!(
            titles,
            vec!["Neuro - Song A".to_string(), "Evil - Song B".to_string()]
        );
    }
}
