//! Saturn unified native audio core (`saturn_audio_core`).
//!
//! Exposes a clean C ABI (`extern "C"`) consumed directly by Dart via `dart:ffi`
//! on Linux, Windows, macOS, and Android.

pub mod blowfish;
pub mod decoder;
pub mod discord_ipc;
pub mod dsp;
pub mod js_runtime;
pub mod mic_capture;
pub mod mixer;
pub mod opus_decoder;
pub mod os_controls;
pub mod sink;

use crate::decoder::{DecodedDeck, TrackSpec};
use crate::dsp::FftVisualizer;
use crate::mixer::AudioMixer;
use crate::os_controls::{OsControlCode, OsMediaControls};
use crate::sink::{list_output_devices, start_audio_sink, AudioSinkHandle};
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_int};
use std::path::Path;
use std::ptr;
use std::slice;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;

enum SinkCmd {
    EnsurePlaying {
        exclusive: bool,
        preferred_sr: Option<u32>,
        output_device: Option<String>,
    },
    Reopen {
        exclusive: bool,
        preferred_sr: Option<u32>,
        output_device: Option<String>,
    },
    Close,
    Shutdown,
}

fn spawn_sink_worker(
    mixer: Arc<Mutex<AudioMixer>>,
    sink_sr: Arc<AtomicU32>,
    sink_exclusive_active: Arc<AtomicBool>,
) -> mpsc::Sender<SinkCmd> {
    let (tx, rx) = mpsc::channel::<SinkCmd>();
    let _ = thread::Builder::new()
        .name("saturn-sink-worker".into())
        .spawn(move || {
            let mut sink: Option<AudioSinkHandle> = None;
            while let Ok(mut cmd) = rx.recv() {
                // Coalesce burst commands (e.g. rapid pause/play or slider drags)
                // so only the latest desired sink state is applied.
                while let Ok(next) = rx.try_recv() {
                    cmd = next;
                }
                match cmd {
                    SinkCmd::EnsurePlaying {
                        exclusive,
                        preferred_sr,
                        output_device,
                    } => {
                        let resumed = sink.as_ref().map(|s| s.resume()).unwrap_or(false);
                        if !resumed {
                            sink = None;
                            sink_sr.store(0, Ordering::Relaxed);
                            sink_exclusive_active.store(false, Ordering::Relaxed);
                            if let Ok(handle) = start_audio_sink(
                                Arc::clone(&mixer),
                                exclusive,
                                preferred_sr,
                                output_device.as_deref(),
                            ) {
                                sink_sr.store(handle.sample_rate, Ordering::Relaxed);
                                sink_exclusive_active
                                    .store(handle.exclusive_active, Ordering::Relaxed);
                                sink = Some(handle);
                            }
                        }
                    }
                    SinkCmd::Reopen {
                        exclusive,
                        preferred_sr,
                        output_device,
                    } => {
                        let was_exclusive =
                            sink.as_ref().map(|s| s.exclusive_active).unwrap_or(false);
                        #[cfg(target_os = "linux")]
                        let prev_card_index = sink.as_ref().and_then(|s| s.exclusive_card_index);
                        sink = None;
                        sink_sr.store(0, Ordering::Relaxed);
                        sink_exclusive_active.store(false, Ordering::Relaxed);
                        // Wait for WirePlumber/PipeWire to reclaim the released ALSA card
                        // before opening a shared PipeWire sink.
                        #[cfg(target_os = "linux")]
                        if was_exclusive && !exclusive {
                            if let Some(card_idx) = prev_card_index {
                                crate::sink::wait_for_linux_pipewire_reclaim(card_idx);
                            } else {
                                thread::sleep(std::time::Duration::from_millis(250));
                            }
                        }
                        let _ = was_exclusive;
                        let is_playing = mixer.lock().map(|g| g.playing).unwrap_or(false);
                        if is_playing {
                            if let Ok(handle) = start_audio_sink(
                                Arc::clone(&mixer),
                                exclusive,
                                preferred_sr,
                                output_device.as_deref(),
                            ) {
                                sink_sr.store(handle.sample_rate, Ordering::Relaxed);
                                sink_exclusive_active
                                    .store(handle.exclusive_active, Ordering::Relaxed);
                                sink = Some(handle);
                            }
                        }
                    }
                    SinkCmd::Close => {
                        sink = None;
                        sink_sr.store(0, Ordering::Relaxed);
                        sink_exclusive_active.store(false, Ordering::Relaxed);
                    }
                    SinkCmd::Shutdown => {
                        drop(sink);
                        sink_sr.store(0, Ordering::Relaxed);
                        sink_exclusive_active.store(false, Ordering::Relaxed);
                        break;
                    }
                }
            }
        });
    tx
}

pub struct SaturnEngineHandle {
    mixer: Arc<Mutex<AudioMixer>>,
    visualizer: Arc<Mutex<FftVisualizer>>,
    visualizer_timing: Arc<dsp::VisualizerTiming>,
    visualizer_active_countdown: Arc<AtomicU32>,
    callback_seq: Arc<AtomicU64>,
    sink_needs_reopen: Arc<AtomicBool>,
    sink_tx: mpsc::Sender<SinkCmd>,
    sink_sample_rate: Arc<AtomicU32>,
    sink_exclusive_active: Arc<AtomicBool>,
    os_controls: Option<OsMediaControls>,
    last_error_cache: Mutex<Option<CString>>,
    last_rate_switch_attempt: u32,
    idle_since: Option<std::time::Instant>,
    last_callback_seq: u64,
    last_callback_progress: std::time::Instant,
    last_reopen_attempt: Option<std::time::Instant>,
    last_viz_callback_seq: u64,
    last_viz_progress: std::time::Instant,
}

#[repr(C)]
pub struct SaturnEngineStateC {
    pub processing_state: u32,
    pub playing: u8,
    pub position_ms: u64,
    pub buffered_ms: u64,
    pub duration_ms: u64,
    pub sample_rate: u32,
    pub track_completed_seq: u64,
    pub next_transition_seq: u64,
    pub error_seq: u64,
}

#[repr(C)]
pub struct SaturnOsControlEventC {
    pub code: u32,
    pub seek_ms: i64,
}

fn cstr_to_string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .ok()
        .map(|s| s.to_string())
}

fn parse_headers_json(headers_json: *const c_char) -> Vec<(String, String)> {
    let Some(raw) = cstr_to_string(headers_json) else {
        return Vec::new();
    };
    if raw.is_empty() {
        return Vec::new();
    }
    serde_json::from_str::<std::collections::HashMap<String, String>>(&raw)
        .map(|m| m.into_iter().collect())
        .unwrap_or_default()
}

/// Tracks the currently active engine handle pointer so a Flutter Hot Restart
/// (which resets Dart state without calling `dispose()`) cleanly stops and tears
/// down any orphaned previous engine before starting a new one.
static ACTIVE_ENGINE_PTR: Mutex<usize> = Mutex::new(0);

/// Initializes `ndk-context` with the Android `JavaVM` and application `Context`
/// so `cpal` / `oboe` can query `AudioManager` and open AAudio/Oboe output streams.
#[cfg(target_os = "android")]
#[no_mangle]
pub unsafe extern "system" fn Java_s_s_saturn_MainActivity_nativeInitAndroidContext(
    env: jni::JNIEnv,
    _class: jni::objects::JClass,
    context: jni::objects::JObject,
) {
    static INIT: std::sync::Once = std::sync::Once::new();
    INIT.call_once(|| {
        if let Ok(vm) = env.get_java_vm() {
            if let Ok(global_ref) = env.new_global_ref(context) {
                let vm_ptr = vm.get_java_vm_pointer() as *mut std::ffi::c_void;
                let ctx_ptr = global_ref.as_raw() as *mut std::ffi::c_void;
                std::mem::forget(global_ref);
                ndk_context::initialize_android_context(vm_ptr, ctx_ptr);
            }
        }
    });
}

/// Create a new Saturn audio engine instance and start the default output sink.
#[no_mangle]
pub extern "C" fn saturn_engine_create() -> *mut SaturnEngineHandle {
    let prev_ptr = {
        let mut guard = ACTIVE_ENGINE_PTR.lock().unwrap();
        let old = *guard;
        *guard = 0;
        old
    };
    if prev_ptr != 0 {
        unsafe {
            let mut old_box = Box::from_raw(prev_ptr as *mut SaturnEngineHandle);
            if let Ok(mut m) = old_box.mixer.lock() {
                m.stop();
            }
            let _ = old_box.sink_tx.send(SinkCmd::Shutdown);
            old_box.os_controls = None;
        }
    }

    let mixer_inner = AudioMixer::new(48000);
    let visualizer = Arc::clone(&mixer_inner.visualizer);
    let visualizer_timing = Arc::clone(&mixer_inner.visualizer_timing);
    let visualizer_active_countdown = Arc::clone(&mixer_inner.visualizer_active_countdown);
    let callback_seq = Arc::clone(&mixer_inner.callback_seq);
    let sink_needs_reopen = Arc::clone(&mixer_inner.sink_needs_reopen);
    let mixer = Arc::new(Mutex::new(mixer_inner));
    let sink_sample_rate = Arc::new(AtomicU32::new(0));
    let sink_exclusive_active = Arc::new(AtomicBool::new(false));
    let sink_tx = spawn_sink_worker(
        Arc::clone(&mixer),
        Arc::clone(&sink_sample_rate),
        Arc::clone(&sink_exclusive_active),
    );
    let now = std::time::Instant::now();
    let handle = Box::new(SaturnEngineHandle {
        mixer,
        visualizer,
        visualizer_timing,
        visualizer_active_countdown,
        callback_seq,
        sink_needs_reopen,
        sink_tx,
        sink_sample_rate,
        sink_exclusive_active,
        os_controls: None,
        last_error_cache: Mutex::new(None),
        last_rate_switch_attempt: 0,
        idle_since: None,
        last_callback_seq: 0,
        last_callback_progress: now,
        last_reopen_attempt: None,
        last_viz_callback_seq: 0,
        last_viz_progress: now,
    });
    let raw = Box::into_raw(handle);
    *ACTIVE_ENGINE_PTR.lock().unwrap() = raw as usize;
    raw
}

/// Destroy an engine instance and cleanly stop all threads & audio sinks.
#[no_mangle]
pub unsafe extern "C" fn saturn_engine_destroy(handle: *mut SaturnEngineHandle) {
    if handle.is_null() {
        return;
    }
    {
        let mut guard = ACTIVE_ENGINE_PTR.lock().unwrap();
        if *guard == handle as usize {
            *guard = 0;
        }
    }
    let mut boxed = Box::from_raw(handle);
    if let Ok(mut guard) = boxed.mixer.lock() {
        guard.stop();
    }
    let _ = boxed.sink_tx.send(SinkCmd::Shutdown);
    boxed.os_controls = None;
}

/// Initialize desktop OS media controls (MPRIS / SMTC / NowPlaying).
#[no_mangle]
pub unsafe extern "C" fn saturn_engine_os_controls_init(
    handle: *mut SaturnEngineHandle,
    dbus_name: *const c_char,
    display_name: *const c_char,
) -> c_int {
    let Some(engine) = handle.as_mut() else {
        return 0;
    };
    let d_name = cstr_to_string(dbus_name).unwrap_or_else(|| "s.s.saturn".to_string());
    let title = cstr_to_string(display_name).unwrap_or_else(|| "Saturn".to_string());
    match OsMediaControls::new(&d_name, &title) {
        Ok(ctrl) => {
            engine.os_controls = Some(ctrl);
            1
        }
        Err(_) => 0,
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_os_controls_set_metadata(
    handle: *mut SaturnEngineHandle,
    title: *const c_char,
    artist: *const c_char,
    album: *const c_char,
    cover_url: *const c_char,
    duration_ms: u64,
) {
    let Some(engine) = handle.as_mut() else {
        return;
    };
    let Some(ctrl) = engine.os_controls.as_mut() else {
        return;
    };
    let t = cstr_to_string(title);
    let ar = cstr_to_string(artist);
    let al = cstr_to_string(album);
    let cov = cstr_to_string(cover_url);
    ctrl.set_metadata(
        t.as_deref(),
        ar.as_deref(),
        al.as_deref(),
        cov.as_deref(),
        duration_ms,
    );
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_os_controls_set_playback(
    handle: *mut SaturnEngineHandle,
    playing: u8,
    position_ms: u64,
) {
    let Some(engine) = handle.as_mut() else {
        return;
    };
    if let Some(ctrl) = engine.os_controls.as_mut() {
        ctrl.set_playback(playing != 0, position_ms);
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_os_controls_set_modes(
    handle: *mut SaturnEngineHandle,
    shuffle: u8,
    repeat_mode: u32,
    volume: f64,
) {
    let Some(engine) = handle.as_mut() else {
        return;
    };
    if let Some(ctrl) = engine.os_controls.as_mut() {
        ctrl.set_shuffle_repeat_volume(shuffle != 0, repeat_mode, volume);
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_os_controls_poll_event(
    handle: *mut SaturnEngineHandle,
    out_event: *mut SaturnOsControlEventC,
) -> c_int {
    let (Some(engine), Some(out)) = (handle.as_ref(), out_event.as_mut()) else {
        return 0;
    };
    if let Some(ctrl) = engine.os_controls.as_ref() {
        if let Some(ev) = ctrl.poll_event() {
            out.code = ev.code as u32;
            out.seek_ms = ev.value;
            return 1;
        }
    }
    out.code = OsControlCode::None as u32;
    out.seek_ms = 0;
    0
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_set_track(
    handle: *mut SaturnEngineHandle,
    uri: *const c_char,
    headers_json: *const c_char,
    blowfish_key_ptr: *const u8,
    blowfish_key_len: usize,
    loudness_db: f32,
    has_loudness: u8,
    initial_position_ms: u64,
    is_hls: u8,
    auto_play: u8,
) -> c_int {
    let Some(engine) = handle.as_mut() else {
        return 0;
    };
    let Some(uri_str) = cstr_to_string(uri) else {
        return 0;
    };
    let headers = parse_headers_json(headers_json);
    let blowfish_stripe_key = if !blowfish_key_ptr.is_null() && blowfish_key_len > 0 {
        Some(slice::from_raw_parts(blowfish_key_ptr, blowfish_key_len).to_vec())
    } else {
        None
    };

    let spec = TrackSpec {
        uri: uri_str,
        headers,
        blowfish_stripe_key,
        loudness_db: if has_loudness != 0 {
            Some(loudness_db)
        } else {
            None
        },
        initial_position_ms,
        is_hls: is_hls != 0,
    };

    let (sr, bit_perfect, exclusive, output_device) = if let Ok(guard) = engine.mixer.lock() {
        (
            guard.sample_rate,
            guard.bit_perfect,
            guard.exclusive_mode,
            guard.output_device.clone(),
        )
    } else {
        return 0;
    };
    // Spawn decoder thread & allocate its ring buffer OUTSIDE mixer.lock().
    let deck = DecodedDeck::spawn(spec, sr, bit_perfect);
    let old_deck = if let Ok(mut guard) = engine.mixer.lock() {
        guard.swap_track(deck, auto_play != 0)
    } else {
        return 0;
    };
    drop(old_deck);
    if auto_play != 0 {
        let _ = engine.sink_tx.send(SinkCmd::EnsurePlaying {
            exclusive,
            preferred_sr: None,
            output_device,
        });
    } else {
        let _ = engine.sink_tx.send(SinkCmd::Close);
    }
    1
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_set_next_track(
    handle: *mut SaturnEngineHandle,
    uri: *const c_char,
    headers_json: *const c_char,
    blowfish_key_ptr: *const u8,
    blowfish_key_len: usize,
    loudness_db: f32,
    has_loudness: u8,
    is_hls: u8,
) -> c_int {
    let Some(engine) = handle.as_mut() else {
        return 0;
    };
    let spec = cstr_to_string(uri).filter(|s| !s.is_empty()).map(|uri_str| {
        let headers = parse_headers_json(headers_json);
        let blowfish_stripe_key = if !blowfish_key_ptr.is_null() && blowfish_key_len > 0 {
            Some(slice::from_raw_parts(blowfish_key_ptr, blowfish_key_len).to_vec())
        } else {
            None
        };
        TrackSpec {
            uri: uri_str,
            headers,
            blowfish_stripe_key,
            loudness_db: if has_loudness != 0 {
                Some(loudness_db)
            } else {
                None
            },
            initial_position_ms: 0,
            is_hls: is_hls != 0,
        }
    });

    let (sr, bit_perfect, crossfading) = if let Ok(guard) = engine.mixer.lock() {
        (guard.sample_rate, guard.bit_perfect, guard.is_crossfade_active())
    } else {
        return 0;
    };
    if crossfading {
        // Return 2 so Dart knows Deck B was NOT replaced (crossfade in progress)
        // and keeps its `_preloadedNextTrackId` matched to the active Deck B.
        return 2;
    }
    // Spawn Deck B outside mixer.lock() and drop old Deck B outside mixer.lock().
    let next_deck = spec.map(|s| DecodedDeck::spawn(s, sr, bit_perfect));
    let old_deck = if let Ok(mut guard) = engine.mixer.lock() {
        guard.swap_next_track(next_deck)
    } else {
        return 0;
    };
    drop(old_deck);
    1
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_play(handle: *mut SaturnEngineHandle) {
    if let Some(engine) = handle.as_mut() {
        let (exclusive, output_device) = if let Ok(mut guard) = engine.mixer.lock() {
            guard.play();
            (guard.exclusive_mode, guard.output_device.clone())
        } else {
            (false, None)
        };
        let _ = engine.sink_tx.send(SinkCmd::EnsurePlaying {
            exclusive,
            preferred_sr: None,
            output_device,
        });
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_pause(handle: *mut SaturnEngineHandle) {
    if let Some(engine) = handle.as_mut() {
        if let Ok(mut guard) = engine.mixer.lock() {
            guard.pause();
        }
        // Close the output stream asynchronously on the sink worker thread so
        // PipeWire/ALSA flushes cleanly with 0% CPU and zero UI-thread stall.
        let _ = engine.sink_tx.send(SinkCmd::Close);
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_stop(handle: *mut SaturnEngineHandle) {
    if let Some(engine) = handle.as_mut() {
        if let Ok(mut guard) = engine.mixer.lock() {
            guard.stop();
        }
        let _ = engine.sink_tx.send(SinkCmd::Close);
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_seek_ms(handle: *mut SaturnEngineHandle, position_ms: u64) {
    if let Some(engine) = handle.as_mut() {
        let (is_playing, exclusive, output_device) = if let Ok(mut guard) = engine.mixer.lock() {
            guard.seek_ms(position_ms);
            (
                guard.playing,
                guard.exclusive_mode,
                guard.output_device.clone(),
            )
        } else {
            (false, false, None)
        };
        if is_playing && engine.sink_sample_rate.load(Ordering::Relaxed) == 0 {
            let _ = engine.sink_tx.send(SinkCmd::EnsurePlaying {
                exclusive,
                preferred_sr: None,
                output_device,
            });
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_set_volume(handle: *mut SaturnEngineHandle, volume: f32) {
    if let Some(engine) = handle.as_mut() {
        if let Ok(mut guard) = engine.mixer.lock() {
            guard.volume = volume.clamp(0.0, 1.0);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_set_speed(handle: *mut SaturnEngineHandle, speed: f32) {
    if let Some(engine) = handle.as_mut() {
        if let Ok(mut guard) = engine.mixer.lock() {
            guard.speed = speed.clamp(0.25, 4.0);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_set_crossfade_sec(
    handle: *mut SaturnEngineHandle,
    seconds: f32,
) {
    if let Some(engine) = handle.as_mut() {
        if let Ok(mut guard) = engine.mixer.lock() {
            guard.crossfade_sec = seconds.clamp(0.0, 12.0);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_set_normalization(
    handle: *mut SaturnEngineHandle,
    enabled: u8,
    target_lufs: f32,
) {
    if let Some(engine) = handle.as_mut() {
        if let Ok(mut guard) = engine.mixer.lock() {
            guard.normalizer.enabled = enabled != 0;
            guard.normalizer.target_lufs = target_lufs.clamp(-24.0, -6.0);
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_set_active_track_loudness(
    handle: *mut SaturnEngineHandle,
    loudness_db: f32,
    has_loudness: u8,
) {
    if let Some(engine) = handle.as_mut() {
        if let Ok(mut guard) = engine.mixer.lock() {
            guard.set_active_track_loudness(if has_loudness != 0 {
                Some(loudness_db)
            } else {
                None
            });
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_set_equalizer(
    handle: *mut SaturnEngineHandle,
    enabled: u8,
    gains_ptr: *const f32,
    gains_len: usize,
) {
    if let Some(engine) = handle.as_mut() {
        if let Ok(mut guard) = engine.mixer.lock() {
            guard.eq.enabled = enabled != 0;
            if !gains_ptr.is_null() && gains_len > 0 {
                let gains = slice::from_raw_parts(gains_ptr, gains_len);
                guard.eq.set_gains(gains);
            }
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_set_exclusive_mode(
    handle: *mut SaturnEngineHandle,
    enabled: u8,
) -> c_int {
    let Some(engine) = handle.as_mut() else {
        return 0;
    };
    let want_excl = enabled != 0;
    let (changed, pref_sr, output_device) = {
        let Ok(mut guard) = engine.mixer.lock() else {
            return 0;
        };
        if guard.exclusive_mode == want_excl {
            return 1;
        }
        guard.exclusive_mode = want_excl;
        let sr = if guard.bit_perfect {
            guard.active_source_sample_rate()
        } else {
            None
        };
        (true, sr, guard.output_device.clone())
    };
    if changed {
        let _ = engine.sink_tx.send(SinkCmd::Reopen {
            exclusive: want_excl,
            preferred_sr: pref_sr,
            output_device,
        });
    }
    1
}

/// Enumerate selectable hardware audio output devices as a UTF-8 JSON array:
/// `[{"id":"hw:0,0","name":"..."}]`. Returns the number of bytes written (excluding NUL).
#[no_mangle]
pub unsafe extern "C" fn saturn_engine_list_output_devices(
    out_buf: *mut c_char,
    out_buf_len: usize,
) -> usize {
    if out_buf.is_null() || out_buf_len == 0 {
        return 0;
    }
    let devices = list_output_devices();
    let json = serde_json::to_string(&devices).unwrap_or_else(|_| "[]".to_string());
    let bytes = json.as_bytes();
    let to_copy = bytes.len().min(out_buf_len - 1);
    ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf as *mut u8, to_copy);
    *out_buf.add(to_copy) = 0;
    to_copy
}

/// Select a specific hardware audio output device (pass NULL or empty string for System Default).
#[no_mangle]
pub unsafe extern "C" fn saturn_engine_set_output_device(
    handle: *mut SaturnEngineHandle,
    device_id: *const c_char,
) -> c_int {
    let Some(engine) = handle.as_mut() else {
        return 0;
    };
    let wanted = cstr_to_string(device_id).filter(|s| !s.is_empty());
    let (changed, exclusive, pref_sr) = {
        let Ok(mut guard) = engine.mixer.lock() else {
            return 0;
        };
        if guard.output_device == wanted {
            return 1;
        }
        guard.output_device = wanted.clone();
        let sr = if guard.bit_perfect {
            guard.active_source_sample_rate()
        } else {
            None
        };
        (true, guard.exclusive_mode, sr)
    };
    if changed {
        let _ = engine.sink_tx.send(SinkCmd::Reopen {
            exclusive,
            preferred_sr: pref_sr,
            output_device: wanted,
        });
    }
    1
}

/// Returns `1` if the currently active output sink is actually running in hardware exclusive mode,
/// or `0` if using the shared system mixer or idle.
#[no_mangle]
pub unsafe extern "C" fn saturn_engine_is_exclusive_active(
    handle: *mut SaturnEngineHandle,
) -> c_int {
    let Some(engine) = handle.as_ref() else {
        return 0;
    };
    if engine.sink_exclusive_active.load(Ordering::Relaxed) {
        1
    } else {
        0
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_set_bit_perfect_mode(
    handle: *mut SaturnEngineHandle,
    enabled: u8,
) {
    if let Some(engine) = handle.as_mut() {
        if let Ok(mut guard) = engine.mixer.lock() {
            guard.bit_perfect = enabled != 0;
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_get_state(
    handle: *mut SaturnEngineHandle,
    out_state: *mut SaturnEngineStateC,
) -> c_int {
    let (Some(engine), Some(out)) = (handle.as_mut(), out_state.as_mut()) else {
        return 0;
    };
    let (snap, want_rate_switch, sink_cfg) = {
        let Ok(guard) = engine.mixer.lock() else {
            return 0;
        };
        let snap = guard.snapshot();
        let sink_sr = engine.sink_sample_rate.load(Ordering::Relaxed);
        let cfg = (guard.exclusive_mode, guard.output_device.clone());
        let switch_target = if guard.bit_perfect
            && snap.playing
            && snap.sample_rate >= 8000
            && snap.sample_rate != sink_sr
            && engine.last_rate_switch_attempt != snap.sample_rate
        {
            Some((
                guard.exclusive_mode,
                snap.sample_rate,
                guard.output_device.clone(),
            ))
        } else {
            None
        };
        (snap, switch_target, cfg)
    };
    let now = std::time::Instant::now();
    let cb_seq = engine.callback_seq.load(Ordering::Relaxed);
    if cb_seq != engine.last_callback_seq {
        engine.last_callback_seq = cb_seq;
        engine.last_callback_progress = now;
    }
    let sink_sr = engine.sink_sample_rate.load(Ordering::Relaxed);
    if !snap.playing && sink_sr != 0 {
        // Keep the OS audio sink warm during brief pauses (e.g. track-switch
        // URL resolution over a high-latency proxy) so Windows WASAPI isn't
        // torn down and cold-reopened on every skip. Release after 3s idle or
        // immediately on a fatal Error state.
        let since = *engine.idle_since.get_or_insert(now);
        let should_close = snap.processing_state == mixer::ProcessingState::Error
            || now.duration_since(since) >= std::time::Duration::from_secs(3);
        if should_close {
            engine.idle_since = None;
            let _ = engine.sink_tx.send(SinkCmd::Close);
        }
        engine.last_callback_progress = now;
    } else if snap.playing {
        engine.idle_since = None;
        let errored = engine.sink_needs_reopen.swap(false, Ordering::Relaxed);
        let stalled = sink_sr != 0
            && now.duration_since(engine.last_callback_progress)
                >= std::time::Duration::from_millis(1200);
        let can_reopen = engine
            .last_reopen_attempt
            .map(|t| now.duration_since(t) >= std::time::Duration::from_millis(800))
            .unwrap_or(true);
        if (sink_sr == 0 || errored || stalled) && can_reopen {
            engine.last_reopen_attempt = Some(now);
            engine.last_callback_progress = now;
            let (exclusive, output_device) = sink_cfg;
            if sink_sr == 0 && !errored {
                let _ = engine.sink_tx.send(SinkCmd::EnsurePlaying {
                    exclusive,
                    preferred_sr: None,
                    output_device,
                });
            } else {
                log::warn!(
                    "Audio sink watchdog reopening stream (sink_sr={sink_sr}, errored={errored}, stalled={stalled})"
                );
                let _ = engine.sink_tx.send(SinkCmd::Reopen {
                    exclusive,
                    preferred_sr: None,
                    output_device,
                });
            }
        } else if let Some((exclusive, desired_sr, output_device)) = want_rate_switch {
            engine.last_rate_switch_attempt = desired_sr;
            let _ = engine.sink_tx.send(SinkCmd::Reopen {
                exclusive,
                preferred_sr: Some(desired_sr),
                output_device,
            });
        }
    } else {
        engine.idle_since = None;
        engine.last_callback_progress = now;
    }
    out.processing_state = snap.processing_state as u32;
    out.playing = if snap.playing { 1 } else { 0 };
    out.position_ms = snap.position_ms;
    out.buffered_ms = snap.buffered_ms;
    out.duration_ms = snap.duration_ms;
    out.sample_rate = snap.sample_rate;
    out.track_completed_seq = snap.track_completed_seq;
    out.next_transition_seq = snap.next_transition_seq;
    out.error_seq = snap.error_seq;
    if let Some(err) = snap.last_error {
        if let Ok(cs) = CString::new(err) {
            *engine.last_error_cache.lock().unwrap() = Some(cs);
        }
    }
    1
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_get_last_error(
    handle: *mut SaturnEngineHandle,
) -> *const c_char {
    let Some(engine) = handle.as_ref() else {
        return ptr::null();
    };
    let guard = engine.last_error_cache.lock().unwrap();
    guard.as_ref().map(|c| c.as_ptr()).unwrap_or(ptr::null())
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_set_visualizer_active(
    handle: *mut SaturnEngineHandle, active: u8,
) {
    if let Some(engine) = handle.as_ref() {
        let previous = engine.visualizer_active_countdown.swap(if active != 0 { 60 } else { 0 }, Ordering::Relaxed);
        if active != 0 && previous == 0 {
            if let Ok(mut viz) = engine.visualizer.try_lock() { viz.clear(); }
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_engine_get_visualizer_bands(
    handle: *mut SaturnEngineHandle,
    out_bands: *mut f32,
    band_count: usize,
) -> c_int {
    if handle.is_null() || out_bands.is_null() || band_count == 0 {
        return 0;
    }
    let engine = &mut *handle;
    // Mark visualizer active for the next ~60 audio callbacks (~1.2s).
    engine
        .visualizer_active_countdown
        .store(60, Ordering::Relaxed);
    let now = std::time::Instant::now();
    let cb_seq = engine.callback_seq.load(Ordering::Relaxed);
    if cb_seq != engine.last_viz_callback_seq {
        engine.last_viz_callback_seq = cb_seq;
        engine.last_viz_progress = now;
    }
    let Ok(mut viz) = engine.visualizer.try_lock() else {
        return 0;
    };
    // Do not advance PCM history artificially while the output is stalled.
    // Let queued Bluetooth audio drain first, then release stale energy.
    let delay_frames = engine.visualizer_timing.delay_frames();
    if delay_frames == 0 && now.duration_since(engine.last_viz_progress)
        >= std::time::Duration::from_millis(200) {
        viz.clear();
    }
    let out_slice = slice::from_raw_parts_mut(out_bands, band_count.min(64));
    viz.compute_bands_delayed(out_slice, delay_frames);
    1
}

/// Pull-PCM export for Android 14+ `MIXER_BEHAVIOR_BIT_PERFECT` `AudioTrack`.
#[no_mangle]
pub unsafe extern "C" fn saturn_engine_render_pcm(
    handle: *mut SaturnEngineHandle,
    out_stereo_f32: *mut f32,
    frames: usize,
) -> c_int {
    if handle.is_null() || out_stereo_f32.is_null() || frames == 0 {
        return 0;
    }
    let engine = &*handle;
    let out = slice::from_raw_parts_mut(out_stereo_f32, frames * 2);
    if let Ok(mut guard) = engine.mixer.lock() {
        guard.render_stereo(out);
        1
    } else {
        out.fill(0.0);
        0
    }
}

// ============================================================================
// Native Blowfish-CBC Stripe Decryptor C ABI
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn saturn_blowfish_stripe_decrypt_chunk(
    key_ptr: *const u8,
    key_len: usize,
    data_ptr: *const u8,
    data_len: usize,
    out_ptr: *mut u8,
) -> c_int {
    if key_ptr.is_null() || data_ptr.is_null() || out_ptr.is_null() || data_len == 0 {
        return 0;
    }
    let key = slice::from_raw_parts(key_ptr, key_len);
    let data = slice::from_raw_parts(data_ptr, data_len);
    let out = slice::from_raw_parts_mut(out_ptr, data_len);
    out.copy_from_slice(data);
    if blowfish::decrypt_stripe_in_place(key, out).is_ok() {
        1
    } else {
        0
    }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_blowfish_stripe_decrypt_file(
    key_ptr: *const u8,
    key_len: usize,
    input_path: *const c_char,
    output_path: *const c_char,
) -> c_int {
    if key_ptr.is_null() || input_path.is_null() || output_path.is_null() {
        return 0;
    }
    let key = slice::from_raw_parts(key_ptr, key_len);
    let (Some(inp), Some(outp)) = (cstr_to_string(input_path), cstr_to_string(output_path)) else {
        return 0;
    };
    if blowfish::decrypt_stripe_file(key, Path::new(&inp), Path::new(&outp)).is_ok() {
        1
    } else {
        0
    }
}

// ============================================================================
// Native Desktop Discord IPC C ABI
// ============================================================================

#[no_mangle]
pub unsafe extern "C" fn saturn_discord_connect(app_id: *const c_char) -> c_int {
    let Some(id) = cstr_to_string(app_id) else {
        return 0;
    };
    if discord_ipc::global_connect(&id) { 1 } else { 0 }
}

#[no_mangle]
pub extern "C" fn saturn_discord_is_connected() -> c_int {
    if discord_ipc::global_is_connected() { 1 } else { 0 }
}

#[no_mangle]
pub unsafe extern "C" fn saturn_discord_set_activity(activity_json: *const c_char) -> c_int {
    let Some(json) = cstr_to_string(activity_json) else {
        return 0;
    };
    if discord_ipc::global_set_activity(&json) { 1 } else { 0 }
}

#[no_mangle]
pub extern "C" fn saturn_discord_clear_activity() -> c_int {
    if discord_ipc::global_clear_activity() { 1 } else { 0 }
}

#[no_mangle]
pub extern "C" fn saturn_discord_disconnect() {
    discord_ipc::global_disconnect();
}

/// Polls the next Discord `ACTIVITY_JOIN` secret received via IPC (if any).
/// Copies UTF-8 bytes + null terminator into `out_buf` and returns byte length (0 if none).
#[no_mangle]
pub unsafe extern "C" fn saturn_discord_poll_join_secret(
    out_buf: *mut c_char,
    max_len: usize,
) -> usize {
    let Some(secret) = discord_ipc::global_poll_join_secret() else {
        return 0;
    };
    let bytes = secret.as_bytes();
    if out_buf.is_null() || max_len == 0 {
        return bytes.len();
    }
    let copy_len = bytes.len().min(max_len.saturating_sub(1));
    ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf as *mut u8, copy_len);
    *(out_buf.add(copy_len)) = 0;
    copy_len
}

/// Polls the next Discord `ACTIVITY_JOIN_REQUEST` user JSON received via IPC (if any).
#[no_mangle]
pub unsafe extern "C" fn saturn_discord_poll_join_request(
    out_buf: *mut c_char,
    max_len: usize,
) -> usize {
    let Some(req_json) = discord_ipc::global_poll_join_request() else {
        return 0;
    };
    let bytes = req_json.as_bytes();
    if out_buf.is_null() || max_len == 0 {
        return bytes.len();
    }
    let copy_len = bytes.len().min(max_len.saturating_sub(1));
    ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf as *mut u8, copy_len);
    *(out_buf.add(copy_len)) = 0;
    copy_len
}

/// Accepts an `ACTIVITY_JOIN_REQUEST` by sending `SEND_ACTIVITY_JOIN_INVITE` to Discord.
#[no_mangle]
pub unsafe extern "C" fn saturn_discord_send_join_invite(user_id: *const c_char) -> c_int {
    if user_id.is_null() {
        return 0;
    }
    let Ok(uid) = CStr::from_ptr(user_id).to_str() else {
        return 0;
    };
    if discord_ipc::global_send_join_invite(uid) { 1 } else { 0 }
}

/// Declines an `ACTIVITY_JOIN_REQUEST` by sending `CLOSE_ACTIVITY_REQUEST` to Discord.
#[no_mangle]
pub unsafe extern "C" fn saturn_discord_close_join_request(user_id: *const c_char) -> c_int {
    if user_id.is_null() {
        return 0;
    }
    let Ok(uid) = CStr::from_ptr(user_id).to_str() else {
        return 0;
    };
    if discord_ipc::global_close_join_request(uid) { 1 } else { 0 }
}

// ============================================================================
// Embedded ES2023 JavaScript Runtime (QuickJS-NG) C ABI
// ============================================================================

/// Creates a new isolated QuickJS-NG runtime with web-standard `URL` / `console`
/// globals pre-installed. Returns NULL on failure.
#[no_mangle]
pub extern "C" fn saturn_js_create() -> *mut std::ffi::c_void {
    match js_runtime::SaturnJsRuntime::new() {
        Ok(rt) => Box::into_raw(Box::new(rt)) as *mut std::ffi::c_void,
        Err(_) => ptr::null_mut(),
    }
}

/// Evaluates `code` (UTF-8 C string) in the given JS runtime.
///
/// On success, writes a newly allocated UTF-8 C string into `*out_result` (caller
/// must free with `saturn_js_free_string`) and returns `1`.
/// On failure, writes an error string into `*out_error` (caller must free with
/// `saturn_js_free_string`) and returns `0`.
#[no_mangle]
pub unsafe extern "C" fn saturn_js_eval(
    handle: *mut std::ffi::c_void,
    code: *const c_char,
    out_result: *mut *mut c_char,
    out_error: *mut *mut c_char,
) -> c_int {
    if !out_result.is_null() {
        *out_result = ptr::null_mut();
    }
    if !out_error.is_null() {
        *out_error = ptr::null_mut();
    }
    if handle.is_null() || code.is_null() {
        if !out_error.is_null() {
            if let Ok(c) = CString::new("Null JS runtime handle or code pointer") {
                *out_error = c.into_raw();
            }
        }
        return 0;
    }
    let Some(code_str) = cstr_to_string(code) else {
        if !out_error.is_null() {
            if let Ok(c) = CString::new("Invalid UTF-8 in JS code") {
                *out_error = c.into_raw();
            }
        }
        return 0;
    };
    let rt = &*(handle as *const js_runtime::SaturnJsRuntime);
    match rt.eval(&code_str) {
        Ok(res) => {
            if !out_result.is_null() {
                let sanitized = res.replace('\0', "");
                if let Ok(c) = CString::new(sanitized) {
                    *out_result = c.into_raw();
                }
            }
            1
        }
        Err(err) => {
            if !out_error.is_null() {
                let sanitized = err.replace('\0', "");
                if let Ok(c) = CString::new(sanitized) {
                    *out_error = c.into_raw();
                }
            }
            0
        }
    }
}

/// Frees a C string returned by `saturn_js_eval`.
#[no_mangle]
pub unsafe extern "C" fn saturn_js_free_string(ptr: *mut c_char) {
    if !ptr.is_null() {
        let _ = CString::from_raw(ptr);
    }
}

/// Destroys a JS runtime previously created by `saturn_js_create`.
#[no_mangle]
pub unsafe extern "C" fn saturn_js_destroy(handle: *mut std::ffi::c_void) {
    if !handle.is_null() {
        let _ = Box::from_raw(handle as *mut js_runtime::SaturnJsRuntime);
    }
}

/// Configures (or clears when null/empty) the HTTP proxy URL used by
/// `saturn_audio_core` for all non-loopback audio stream and HLS fetches.
#[no_mangle]
pub unsafe extern "C" fn saturn_set_relay_bypass_host(host: *const c_char) {
    decoder::set_relay_bypass_host(cstr_to_string(host));
}

#[no_mangle]
pub unsafe extern "C" fn saturn_set_http_proxy(proxy_url: *const c_char) {
    if proxy_url.is_null() {
        decoder::set_http_proxy(None);
        return;
    }
    match CStr::from_ptr(proxy_url).to_str() {
        Ok(s) if !s.trim().is_empty() => decoder::set_http_proxy(Some(s.to_string())),
        _ => decoder::set_http_proxy(None),
    }
}

/// Starts capturing 16 kHz mono signed 16-bit LE PCM from the default desktop microphone.
/// Returns `0` on success, negative on error.
#[no_mangle]
pub unsafe extern "C" fn saturn_mic_start() -> c_int {
    mic_capture::start() as c_int
}

/// Starts capturing 16 kHz mono signed 16-bit LE PCM from a specific desktop audio input
/// or output loopback device (when `is_output != 0`). Pass null/empty `device_id` for default.
#[no_mangle]
pub unsafe extern "C" fn saturn_mic_start_device(device_id: *const c_char, is_output: u8) -> c_int {
    let id = cstr_to_string(device_id).filter(|s| !s.trim().is_empty());
    mic_capture::start_device(id, is_output != 0) as c_int
}

/// Writes a JSON array of selectable desktop audio capture devices (inputs + output loopback
/// devices where supported) into `out_buf` (UTF-8, null-terminated). Returns byte length written.
#[no_mangle]
pub unsafe extern "C" fn saturn_mic_list_devices(out_buf: *mut c_char, max_len: usize) -> usize {
    let devices = mic_capture::list_devices();
    let json = serde_json::to_string(&devices).unwrap_or_else(|_| "[]".to_string());
    let bytes = json.as_bytes();
    if out_buf.is_null() || max_len == 0 {
        return bytes.len();
    }
    let copy_len = bytes.len().min(max_len.saturating_sub(1));
    ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf as *mut u8, copy_len);
    *(out_buf.add(copy_len)) = 0;
    copy_len
}

/// Returns current normalized microphone RMS amplitude in `[0.0, 1.0]`.
#[no_mangle]
pub unsafe extern "C" fn saturn_mic_get_amplitude() -> f32 {
    mic_capture::get_amplitude()
}

/// Copies captured 16 kHz mono s16le PCM bytes into `out_ptr` (up to `max_len`).
/// If `out_ptr` is null or `max_len == 0`, returns the currently available byte count.
#[no_mangle]
pub unsafe extern "C" fn saturn_mic_snapshot(out_ptr: *mut u8, max_len: usize) -> usize {
    if out_ptr.is_null() || max_len == 0 {
        return mic_capture::snapshot(None);
    }
    let dst = slice::from_raw_parts_mut(out_ptr, max_len);
    mic_capture::snapshot(Some(dst))
}

/// Stops microphone capture and returns the total captured PCM byte length.
/// Call `saturn_mic_snapshot` to read the buffer and `saturn_mic_clear` to release it.
#[no_mangle]
pub unsafe extern "C" fn saturn_mic_stop() -> usize {
    mic_capture::stop()
}

/// Clears the captured microphone PCM buffer.
#[no_mangle]
pub unsafe extern "C" fn saturn_mic_clear() {
    mic_capture::clear();
}
