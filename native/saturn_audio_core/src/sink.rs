//! Cross-platform audio output sink with exclusive / bit-perfect & device selection support:
//! - Default: `cpal` (Linux PipeWire/PulseAudio/ALSA, Windows WASAPI shared, macOS CoreAudio)
//! - Linux Exclusive: direct `alsa` (`hw:<card>,<dev>`) with Freedesktop D-Bus
//!   `org.freedesktop.ReserveDevice1.Audio<card>` reservation (releases card from PipeWire/WirePlumber
//!   while playing and hands it back automatically on pause/stop) + multi-format negotiation
//! - Windows Exclusive: `wasapi` (`ShareMode::Exclusive` event-driven) with device selection
//! - Android: direct AAudio (`Exclusive` + `LowLatency` when exclusive is requested, falling back
//!   to `Shared` + `PowerSaving` + allocated `session_id` for Poweramp EQ / Wavelet / JamesDSP)

use crate::mixer::AudioMixer;
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use serde::Serialize;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
#[cfg(any(target_os = "linux", target_os = "windows"))]
use std::thread;
use std::thread::JoinHandle;

#[derive(Clone, Debug, Serialize)]
pub struct OutputDeviceInfo {
    pub id: String,
    pub name: String,
}

/// Enumerate selectable hardware audio output devices for the current platform.
pub fn list_output_devices() -> Vec<OutputDeviceInfo> {
    #[cfg(target_os = "linux")]
    {
        list_linux_alsa_devices()
    }

    #[cfg(any(target_os = "windows", target_os = "macos"))]
    {
        let host = cpal::default_host();
        let Ok(devices) = host.output_devices() else {
            return Vec::new();
        };
        let mut out = Vec::new();
        for dev in devices {
            if let Ok(desc) = dev.description() {
                let name = desc.name().to_string();
                if !name.is_empty() && !out.iter().any(|d: &OutputDeviceInfo| d.id == name) {
                    out.push(OutputDeviceInfo {
                        id: name.clone(),
                        name,
                    });
                }
            }
        }
        out
    }

    #[cfg(not(any(target_os = "linux", target_os = "windows", target_os = "macos")))]
    {
        Vec::new()
    }
}

#[cfg(target_os = "linux")]
fn list_linux_alsa_devices() -> Vec<OutputDeviceInfo> {
    use std::collections::HashMap;
    use std::fs;

    // Map ALSA card index -> friendly card name via alsa::card::Iter.
    let mut card_names: HashMap<u32, String> = HashMap::new();
    for card in alsa::card::Iter::new().flatten() {
        let idx = card.get_index();
        if idx >= 0 {
            let name = card
                .get_name()
                .ok()
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| format!("Card {idx}"));
            card_names.insert(idx as u32, name);
        }
    }

    // Parse `/proc/asound/pcm` for playback hardware devices.
    // Format: "00-00: USB Audio : USB Audio : playback 1 : capture 1"
    let mut out = Vec::new();
    if let Ok(pcm_text) = fs::read_to_string("/proc/asound/pcm") {
        for line in pcm_text.lines() {
            if !line.contains("playback") {
                continue;
            }
            let Some((ids_part, rest)) = line.split_once(':') else {
                continue;
            };
            let Some((card_str, dev_str)) = ids_part.trim().split_once('-') else {
                continue;
            };
            let (Ok(card), Ok(dev)) = (card_str.parse::<u32>(), dev_str.parse::<u32>()) else {
                continue;
            };
            let pcm_name = rest
                .split(':')
                .next()
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .unwrap_or("PCM");
            let card_name = card_names
                .get(&card)
                .cloned()
                .unwrap_or_else(|| format!("Card {card}"));
            let hw_id = format!("hw:{card},{dev}");
            let display_name = format!("{card_name} — {pcm_name} ({hw_id})");
            out.push(OutputDeviceInfo {
                id: hw_id,
                name: display_name,
            });
        }
    }
    out
}

#[cfg(target_os = "linux")]
struct AlsaReservation {
    conn: dbus::blocking::Connection,
    bus_name: String,
    card_index: u32,
}

#[cfg(target_os = "linux")]
impl Drop for AlsaReservation {
    fn drop(&mut self) {
        let _ = self.conn.release_name(&self.bus_name);
        self.conn.channel().flush();
    }
}

/// Wait until WirePlumber / PulseAudio has re-acquired `org.freedesktop.ReserveDevice1.Audio<card>`
/// after Saturn released it, so a subsequent shared PipeWire stream routes to the restored sink.
#[cfg(target_os = "linux")]
pub fn wait_for_linux_pipewire_reclaim(card_index: u32) {
    use std::time::Duration;
    let Ok(conn) = dbus::blocking::Connection::new_session() else {
        thread::sleep(Duration::from_millis(300));
        return;
    };
    let bus_name = format!("org.freedesktop.ReserveDevice1.Audio{card_index}");
    let proxy = conn.with_proxy(
        "org.freedesktop.DBus",
        "/org/freedesktop/DBus",
        Duration::from_millis(300),
    );
    for _ in 0..35 {
        if let Ok((has_owner,)) = proxy.method_call::<(bool,), _, _, _>(
            "org.freedesktop.DBus",
            "NameHasOwner",
            (&bus_name,),
        ) {
            if has_owner {
                // WirePlumber reclaimed the bus name; give it a moment to finish
                // recreating the PipeWire sink node before cpal connects.
                thread::sleep(Duration::from_millis(150));
                return;
            }
        }
        thread::sleep(Duration::from_millis(30));
    }
}

pub struct AudioSinkHandle {
    cpal_stream: Option<cpal::Stream>,
    #[cfg(target_os = "android")]
    aaudio_stream: Option<ndk::audio::AudioStream>,
    #[cfg(target_os = "android")]
    android_session_id: i32,
    stop_flag: Option<Arc<AtomicBool>>,
    worker: Option<JoinHandle<()>>,
    /// Held for the lifetime of a Linux exclusive ALSA sink so PipeWire/WirePlumber
    /// does not reclaim the card mid-playback. Dropped AFTER `worker` joins (PCM closes).
    #[cfg(target_os = "linux")]
    alsa_reservation: Option<AlsaReservation>,
    pub sample_rate: u32,
    pub exclusive_active: bool,
    #[cfg(target_os = "linux")]
    pub exclusive_card_index: Option<u32>,
}

impl AudioSinkHandle {
    pub fn pause(&self) {
        if let Some(ref s) = self.cpal_stream {
            let _ = s.pause();
        }
        #[cfg(target_os = "android")]
        if let Some(ref s) = self.aaudio_stream {
            let _ = s.request_pause();
        }
    }

    /// Resumes an existing audio output stream. Returns `false` if the stream
    /// is disconnected or failed to start and must be reopened.
    pub fn resume(&self) -> bool {
        if let Some(ref s) = self.cpal_stream {
            return s.play().is_ok();
        }
        #[cfg(target_os = "android")]
        if let Some(ref s) = self.aaudio_stream {
            use ndk::audio::AudioStreamState;
            match s.state() {
                AudioStreamState::Started | AudioStreamState::Starting => return true,
                AudioStreamState::Open
                | AudioStreamState::Paused
                | AudioStreamState::Pausing
                | AudioStreamState::Stopped
                | AudioStreamState::Stopping
                | AudioStreamState::Flushed
                | AudioStreamState::Flushing => return s.request_start().is_ok(),
                _ => return false,
            }
        }
        true
    }
}

impl Drop for AudioSinkHandle {
    fn drop(&mut self) {
        if let Some(ref flag) = self.stop_flag {
            flag.store(true, Ordering::Release);
        }
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
        self.cpal_stream = None;
        #[cfg(target_os = "linux")]
        {
            // Give the kernel ALSA / USB-Audio driver a brief moment to finish closing
            // the PCM fd and resetting USB altset before notifying WirePlumber via D-Bus.
            if self.alsa_reservation.is_some() {
                thread::sleep(std::time::Duration::from_millis(50));
            }
            // Release D-Bus ReserveDevice1 reservation AFTER the ALSA PCM thread has
            // exited and closed the hardware fd, so PipeWire/WirePlumber reclaims it cleanly.
            self.alsa_reservation = None;
        }
        #[cfg(target_os = "android")]
        {
            if let Some(s) = self.aaudio_stream.take() {
                let _ = s.request_stop();
                drop(s);
            }
            if self.android_session_id > 0 {
                notify_android_audio_session(self.android_session_id, false);
                self.android_session_id = 0;
            }
        }
    }
}

/// Start the audio output sink. If `exclusive` is true and the platform supports
/// an exclusive hardware sink, tries exclusive mode first and falls back gracefully
/// to `cpal` if the hardware device is busy or unavailable.
pub fn start_audio_sink(
    mixer: Arc<Mutex<AudioMixer>>,
    exclusive: bool,
    preferred_sample_rate: Option<u32>,
    output_device: Option<&str>,
) -> Result<AudioSinkHandle, String> {
    #[cfg(target_os = "android")]
    {
        let _ = output_device;
        if let Ok(handle) =
            start_android_aaudio_sink(Arc::clone(&mixer), exclusive, preferred_sample_rate)
        {
            return Ok(handle);
        }
    }

    #[cfg(target_os = "linux")]
    if exclusive {
        match start_linux_alsa_exclusive(Arc::clone(&mixer), preferred_sample_rate, output_device) {
            Ok(handle) => return Ok(handle),
            Err(e) => {
                log::warn!(
                    "Linux ALSA exclusive mode failed ({e}); falling back to shared system mixer"
                );
            }
        }
    }

    #[cfg(target_os = "windows")]
    if exclusive {
        match start_windows_wasapi_exclusive(
            Arc::clone(&mixer),
            preferred_sample_rate,
            output_device,
        ) {
            Ok(handle) => return Ok(handle),
            Err(e) => {
                log::warn!(
                    "Windows WASAPI exclusive mode failed ({e}); falling back to shared mixer"
                );
            }
        }
    }

    let _ = exclusive;
    start_cpal_sink(mixer, preferred_sample_rate, output_device)
}

fn start_cpal_sink(
    mixer: Arc<Mutex<AudioMixer>>,
    preferred_sample_rate: Option<u32>,
    output_device: Option<&str>,
) -> Result<AudioSinkHandle, String> {
    let host = cpal::default_host();
    // On Linux, `hw:X,Y` / `plughw:X,Y` device IDs are direct ALSA hardware IDs
    // intended ONLY for exclusive mode. Never match them in shared `cpal` mode,
    // otherwise toggling Exclusive OFF would keep bypassing PipeWire!
    #[cfg(target_os = "linux")]
    let cpal_device_filter = output_device
        .filter(|id| !id.is_empty() && !id.starts_with("hw:") && !id.starts_with("plughw:"));
    #[cfg(not(target_os = "linux"))]
    let cpal_device_filter = output_device.filter(|id| !id.is_empty());

    let device = cpal_device_filter
        .and_then(|wanted| {
            host.output_devices().ok()?.find(|d| {
                d.description()
                    .map(|desc| {
                        let n = desc.name();
                        n == wanted || n.contains(wanted)
                    })
                    .unwrap_or(false)
            })
        })
        .or_else(|| host.default_output_device())
        .ok_or_else(|| "No audio output device found".to_string())?;

    let default_config = device
        .default_output_config()
        .map_err(|e| format!("Failed to get default output config: {e}"))?;

    let mut config: cpal::StreamConfig = default_config.clone().into();
    if let Some(pref_sr) = preferred_sample_rate {
        if let Ok(ranges) = device.supported_output_configs() {
            for r in ranges {
                if r.channels() >= 2
                    && pref_sr >= r.min_sample_rate()
                    && pref_sr <= r.max_sample_rate()
                {
                    config.sample_rate = pref_sr;
                    break;
                }
            }
        }
    }

    let sample_rate = config.sample_rate;
    let channels = config.channels as usize;
    if let Ok(mut guard) = mixer.lock() {
        guard.set_output_sample_rate(sample_rate);
    }

    let sink_needs_reopen = mixer
        .lock()
        .map(|g| Arc::clone(&g.sink_needs_reopen))
        .unwrap_or_else(|_| Arc::new(AtomicBool::new(false)));
    let err_fn = move |err| {
        log::error!("cpal output stream error: {err}");
        sink_needs_reopen.store(true, Ordering::Relaxed);
    };

    let stream = match default_config.sample_format() {
        cpal::SampleFormat::F32 => {
            let m = Arc::clone(&mixer);
            let mut scratch = Vec::<f32>::with_capacity(4096);
            device.build_output_stream(
                &config,
                move |data: &mut [f32], info| render_to_channels(&m, data, channels, &mut scratch, info),
                err_fn,
                None,
            )
        }
        cpal::SampleFormat::I16 => {
            let m = Arc::clone(&mixer);
            let mut tmp = Vec::<f32>::with_capacity(4096);
            device.build_output_stream(
                &config,
                move |data: &mut [i16], info| {
                    let frames = data.len() / channels.max(1);
                    let needed = frames * 2;
                    if tmp.len() < needed {
                        tmp.resize(needed, 0.0);
                    }
                    let slice = &mut tmp[..needed];
                    if let Ok(mut guard) = m.lock() {
                        record_cpal_visualizer_timing(&guard, info, frames);
                        guard.render_stereo(slice);
                    } else {
                        slice.fill(0.0);
                    }
                    for f in 0..frames {
                        let l = (slice[f * 2].clamp(-1.0, 1.0) * i16::MAX as f32) as i16;
                        let r = (slice[f * 2 + 1].clamp(-1.0, 1.0) * i16::MAX as f32) as i16;
                        for ch in 0..channels {
                            data[f * channels + ch] = if ch == 0 { l } else { r };
                        }
                    }
                },
                err_fn,
                None,
            )
        }
        cpal::SampleFormat::U16 => {
            let m = Arc::clone(&mixer);
            let mut tmp = Vec::<f32>::with_capacity(4096);
            device.build_output_stream(
                &config,
                move |data: &mut [u16], info| {
                    let frames = data.len() / channels.max(1);
                    let needed = frames * 2;
                    if tmp.len() < needed {
                        tmp.resize(needed, 0.0);
                    }
                    let slice = &mut tmp[..needed];
                    if let Ok(mut guard) = m.lock() {
                        record_cpal_visualizer_timing(&guard, info, frames);
                        guard.render_stereo(slice);
                    } else {
                        slice.fill(0.0);
                    }
                    for f in 0..frames {
                        let l = ((slice[f * 2].clamp(-1.0, 1.0) * 0.5 + 0.5) * u16::MAX as f32)
                            as u16;
                        let r = ((slice[f * 2 + 1].clamp(-1.0, 1.0) * 0.5 + 0.5) * u16::MAX as f32)
                            as u16;
                        for ch in 0..channels {
                            data[f * channels + ch] = if ch == 0 { l } else { r };
                        }
                    }
                },
                err_fn,
                None,
            )
        }
        other => return Err(format!("Unsupported cpal sample format: {other:?}")),
    }
    .map_err(|e| format!("Failed to build cpal output stream: {e}"))?;

    // Start paused until audio actually plays (0% audio thread CPU when idle!)
    let is_playing = mixer.lock().map(|g| g.playing).unwrap_or(false);
    if is_playing {
        stream
            .play()
            .map_err(|e| format!("Failed to start cpal output stream: {e}"))?;
    }

    Ok(AudioSinkHandle {
        cpal_stream: Some(stream),
        #[cfg(target_os = "android")]
        aaudio_stream: None,
        #[cfg(target_os = "android")]
        android_session_id: 0,
        stop_flag: None,
        worker: None,
        #[cfg(target_os = "linux")]
        alsa_reservation: None,
        sample_rate,
        exclusive_active: false,
        #[cfg(target_os = "linux")]
        exclusive_card_index: None,
    })
}

#[cfg(target_os = "android")]
fn notify_android_audio_session(session_id: i32, opened: bool) {
    if session_id <= 0 {
        return;
    }
    let ctx = ndk_context::android_context();
    let vm_ptr = ctx.vm();
    if vm_ptr.is_null() {
        return;
    }
    let Ok(vm) = (unsafe { jni::JavaVM::from_raw(vm_ptr.cast()) }) else {
        return;
    };
    let Ok(mut env) = vm.attach_current_thread() else {
        return;
    };
    let app_ctx = unsafe { jni::objects::JObject::from_raw(ctx.context().cast()) };
    let _ = (|| -> jni::errors::Result<()> {
        let loader = env
            .call_method(&app_ctx, "getClassLoader", "()Ljava/lang/ClassLoader;", &[])?
            .l()?;
        let class_name = env.new_string("s.s.saturn.SaturnMediaSessionService")?;
        let cls_obj = env
            .call_method(
                &loader,
                "loadClass",
                "(Ljava/lang/String;)Ljava/lang/Class;",
                &[jni::objects::JValue::Object(&class_name)],
            )?
            .l()?;
        let cls = jni::objects::JClass::from(cls_obj);
        env.call_static_method(
            cls,
            "onAudioSessionChanged",
            "(IZ)V",
            &[
                jni::objects::JValue::Int(session_id),
                jni::objects::JValue::Bool(if opened { 1 } else { 0 }),
            ],
        )?;
        Ok(())
    })();
    std::mem::forget(app_ctx);
}

#[cfg(target_os = "android")]
fn open_android_aaudio_stream(
    mixer: Arc<Mutex<AudioMixer>>,
    exclusive: bool,
    preferred_sample_rate: Option<u32>,
) -> Result<(ndk::audio::AudioStream, bool), String> {
    use ndk::audio::{
        AudioCallbackResult, AudioContentType, AudioDirection, AudioFormat, AudioPerformanceMode,
        AudioSharingMode, AudioStreamBuilder, AudioUsage,
    };

    let mut builder = AudioStreamBuilder::new()
        .map_err(|e| format!("Failed to create AAudioStreamBuilder: {e:?}"))?
        .direction(AudioDirection::Output)
        .channel_count(2)
        .format(AudioFormat::PCM_Float)
        .usage(AudioUsage::Media)
        .content_type(AudioContentType::Music);

    if exclusive {
        // AAudio Exclusive mode requires LowLatency (PowerSaving forces Shared) and
        // cannot be combined with an AudioEffect session ID.
        builder = builder
            .performance_mode(AudioPerformanceMode::LowLatency)
            .sharing_mode(AudioSharingMode::Exclusive);
    } else {
        // Shared mode: allocate a real Android AudioEffect session ID so Poweramp EQ /
        // Wavelet / JamesDSP attach cleanly.
        builder = builder
            .performance_mode(AudioPerformanceMode::PowerSaving)
            .sharing_mode(AudioSharingMode::Shared)
            .session_id(None);
    }

    if let Some(sr) = preferred_sample_rate {
        if sr >= 8000 && sr <= 384_000 {
            builder = builder.sample_rate(sr as i32);
        }
    }

    let sink_needs_reopen = mixer
        .lock()
        .map(|g| Arc::clone(&g.sink_needs_reopen))
        .unwrap_or_else(|_| Arc::new(AtomicBool::new(false)));

    let mixer_cb = Arc::clone(&mixer);
    let stream = builder
        .data_callback(Box::new(move |stream, audio_data, num_frames| {
            let frames = num_frames.max(0) as usize;
            if frames > 0 && !audio_data.is_null() {
                let out = unsafe {
                    std::slice::from_raw_parts_mut(audio_data as *mut f32, frames * 2)
                };
                if let Ok(mut guard) = mixer_cb.lock() {
                    if guard.visualizer_active_countdown.load(Ordering::Relaxed) != 0 {
                    let queued = stream.frames_written().saturating_sub(stream.frames_read()).max(0) as u64;
                    let sr = guard.sample_rate.max(8000);
                    guard.visualizer_timing.record_output(
                        std::time::Duration::from_nanos(queued.saturating_mul(1_000_000_000) / sr as u64),
                        frames, sr,
                    );
                    }
                    guard.render_stereo(out);
                } else {
                    out.fill(0.0);
                }
            }
            AudioCallbackResult::Continue
        }))
        .error_callback(Box::new(move |_stream, err| {
            log::error!("Android AAudio output stream error: {err:?}");
            sink_needs_reopen.store(true, Ordering::Relaxed);
        }))
        .open_stream()
        .map_err(|e| format!("Failed to open Android AAudio stream: {e:?}"))?;

    let is_exclusive =
        stream.sharing_mode() == AudioSharingMode::Exclusive;
    Ok((stream, is_exclusive))
}

#[cfg(target_os = "android")]
fn start_android_aaudio_sink(
    mixer: Arc<Mutex<AudioMixer>>,
    exclusive: bool,
    preferred_sample_rate: Option<u32>,
) -> Result<AudioSinkHandle, String> {
    use ndk::audio::SessionId;

    let (stream, exclusive_active) = if exclusive {
        match open_android_aaudio_stream(Arc::clone(&mixer), true, preferred_sample_rate) {
            Ok(pair) => pair,
            Err(_) => open_android_aaudio_stream(Arc::clone(&mixer), false, preferred_sample_rate)?,
        }
    } else {
        open_android_aaudio_stream(Arc::clone(&mixer), false, preferred_sample_rate)?
    };

    let actual_sr = stream.sample_rate().max(8000) as u32;
    let session_id = match stream.session_id() {
        SessionId::Allocated(id) => id.get(),
        SessionId::None => 0,
    };

    if let Ok(mut guard) = mixer.lock() {
        guard.set_output_sample_rate(actual_sr);
    }

    stream
        .request_start()
        .map_err(|e| format!("Failed to start Android AAudio stream: {e:?}"))?;

    if session_id > 0 {
        notify_android_audio_session(session_id, true);
    }

    Ok(AudioSinkHandle {
        cpal_stream: None,
        aaudio_stream: Some(stream),
        android_session_id: session_id,
        stop_flag: None,
        worker: None,
        sample_rate: actual_sr,
        exclusive_active,
    })
}

fn record_cpal_visualizer_timing(mixer: &AudioMixer, info: &cpal::OutputCallbackInfo, frames: usize) {
    if mixer.visualizer_active_countdown.load(Ordering::Relaxed) == 0 { return; }
    let stamp = info.timestamp();
    let delay = stamp.playback.duration_since(&stamp.callback).unwrap_or_default();
    mixer.visualizer_timing.record_output(delay, frames, mixer.sample_rate);
}

fn render_to_channels(
    mixer: &Arc<Mutex<AudioMixer>>,
    data: &mut [f32],
    channels: usize,
    scratch: &mut Vec<f32>,
    info: &cpal::OutputCallbackInfo,
) {
    if channels == 2 {
        if let Ok(mut guard) = mixer.lock() {
            record_cpal_visualizer_timing(&guard, info, data.len() / 2);
            guard.render_stereo(data);
        } else {
            data.fill(0.0);
        }
        return;
    }
    let ch = channels.max(1);
    let frames = data.len() / ch;
    let needed = frames * 2;
    if scratch.len() < needed {
        scratch.resize(needed, 0.0);
    }
    let slice = &mut scratch[..needed];
    if let Ok(mut guard) = mixer.lock() {
        record_cpal_visualizer_timing(&guard, info, frames);
        guard.render_stereo(slice);
    } else {
        slice.fill(0.0);
    }
    for f in 0..frames {
        let l = slice[f * 2];
        let r = slice[f * 2 + 1];
        for c in 0..ch {
            data[f * ch + c] = if c == 0 {
                l
            } else if c == 1 {
                r
            } else {
                0.0
            };
        }
    }
}

/// Request exclusive ownership of ALSA card `card_index` from PipeWire / WirePlumber /
/// PulseAudio via the Freedesktop `org.freedesktop.ReserveDevice1` D-Bus protocol.
/// Keeping the returned `Connection` alive holds the bus name until dropped.
#[cfg(target_os = "linux")]
fn reserve_linux_alsa_card(card_index: u32) -> Option<AlsaReservation> {
    use dbus::blocking::stdintf::org_freedesktop_dbus::RequestNameReply;
    use std::time::Duration;

    let conn = dbus::blocking::Connection::new_session().ok()?;
    let bus_name = format!("org.freedesktop.ReserveDevice1.Audio{card_index}");
    let obj_path = format!("/org/freedesktop/ReserveDevice1/Audio{card_index}");

    // Spec-compliant ReserveDevice1 handshake (avoids racing NameLost against RequestRelease):
    // 1. Try acquiring without replacing (`replace_existing = false, do_not_queue = true`).
    match conn.request_name(&bus_name, true, false, true) {
        Ok(RequestNameReply::PrimaryOwner) | Ok(RequestNameReply::AlreadyOwner) => {
            conn.channel().flush();
            return Some(AlsaReservation {
                conn,
                bus_name,
                card_index,
            });
        }
        _ => {}
    }

    // 2. Someone (WirePlumber / PulseAudio) owns the card — ask them politely to release it.
    let proxy = conn.with_proxy(&bus_name, &obj_path, Duration::from_millis(500));
    let released = proxy
        .method_call::<(bool,), _, _, _>(
            "org.freedesktop.ReserveDevice1",
            "RequestRelease",
            (10_i32,),
        )
        .map(|(ok,)| ok)
        .unwrap_or(false);

    if released {
        // 3. Wait briefly for WirePlumber to finish tearing down its ALSA node and
        // release the bus name cleanly, instead of forcibly stealing mid-teardown.
        for _ in 0..20 {
            if let Ok(RequestNameReply::PrimaryOwner | RequestNameReply::AlreadyOwner) =
                conn.request_name(&bus_name, true, false, true)
            {
                conn.channel().flush();
                return Some(AlsaReservation {
                    conn,
                    bus_name,
                    card_index,
                });
            }
            thread::sleep(Duration::from_millis(20));
        }
    }

    // Fallback: take ownership cleanly with `do_not_queue = true`.
    let _ = conn.request_name(&bus_name, true, true, true);
    conn.channel().flush();
    Some(AlsaReservation {
        conn,
        bus_name,
        card_index,
    })
}

#[cfg(target_os = "linux")]
fn parse_alsa_card_index(hw_device: &str) -> Option<u32> {
    let stripped = hw_device
        .strip_prefix("plughw:")
        .or_else(|| hw_device.strip_prefix("hw:"))?;
    let card_part = stripped.split(',').next()?;
    card_part.parse::<u32>().ok()
}

#[cfg(target_os = "linux")]
fn recover_alsa_write_error(
    pcm: &alsa::pcm::PCM,
    error: alsa::Error,
    consecutive_errors: &mut u32,
) {
    *consecutive_errors = consecutive_errors.saturating_add(1);
    if let Err(recovery_error) = pcm.try_recover(error, true) {
        log::warn!("ALSA playback recovery failed: {recovery_error}");
    }

    // A removed or wedged output device can make writei/recover fail
    // immediately forever. Let the device/stop signal make progress instead
    // of spinning the exclusive sink thread at full CPU.
    if *consecutive_errors >= 3 {
        let backoff_ms = (1_u64 << (*consecutive_errors - 3).min(7)).min(100);
        thread::sleep(std::time::Duration::from_millis(backoff_ms));
    }
}

#[cfg(target_os = "linux")]
#[derive(Clone, Copy, Debug)]
enum AlsaSampleFmt {
    F32,
    S32,
    S24_3LE,
    S16,
}

#[cfg(target_os = "linux")]
fn start_linux_alsa_exclusive(
    mixer: Arc<Mutex<AudioMixer>>,
    preferred_sample_rate: Option<u32>,
    output_device: Option<&str>,
) -> Result<AudioSinkHandle, String> {
    use alsa::pcm::{Access, Format, HwParams, PCM};
    use alsa::{Direction, ValueOr};
    use std::time::Duration;

    let target_sr = preferred_sample_rate.unwrap_or(48000);
    let hw_dev = output_device
        .filter(|s| s.starts_with("hw:") || s.starts_with("plughw:"))
        .map(|s| s.to_string())
        .or_else(|| list_linux_alsa_devices().into_iter().next().map(|d| d.id))
        .unwrap_or_else(|| "hw:0,0".to_string());

    // Ask PipeWire / WirePlumber / PulseAudio to release this ALSA card via D-Bus.
    let reservation = parse_alsa_card_index(&hw_dev).and_then(reserve_linux_alsa_card);

    // PipeWire closes the ALSA fd asynchronously after RequestRelease; retry briefly.
    let mut pcm_opt = None;
    let mut last_open_err = String::new();
    for attempt in 0..25 {
        match PCM::new(&hw_dev, Direction::Playback, false) {
            Ok(p) => {
                pcm_opt = Some(p);
                break;
            }
            Err(e) => {
                last_open_err = format!("{e}");
                if attempt < 24 {
                    thread::sleep(Duration::from_millis(20));
                }
            }
        }
    }
    let pcm = pcm_opt.ok_or_else(|| {
        format!("ALSA exclusive open failed on {hw_dev}: {last_open_err}")
    })?;

    let (actual_sr, chosen_fmt) = {
        let hwp = HwParams::any(&pcm).map_err(|e| format!("ALSA HwParams failed: {e}"))?;
        hwp.set_access(Access::RWInterleaved)
            .map_err(|e| format!("ALSA access failed: {e}"))?;
        hwp.set_channels(2)
            .map_err(|e| format!("ALSA channels failed: {e}"))?;

        let chosen_fmt = if hwp.set_format(Format::float()).is_ok() {
            AlsaSampleFmt::F32
        } else if hwp.set_format(Format::s32()).is_ok() {
            AlsaSampleFmt::S32
        } else if hwp.set_format(Format::S243LE).is_ok() {
            AlsaSampleFmt::S24_3LE
        } else if hwp.set_format(Format::s16()).is_ok() {
            AlsaSampleFmt::S16
        } else {
            return Err(format!(
                "ALSA device {hw_dev} does not support F32, S32, S24_3LE, or S16 playback"
            ));
        };

        let sr = hwp
            .set_rate_near(target_sr, ValueOr::Nearest)
            .map_err(|e| format!("ALSA rate failed: {e}"))?;
        let _ = hwp.set_period_size_near(1024, ValueOr::Nearest);
        let _ = hwp.set_buffer_size_near(4096);
        pcm.hw_params(&hwp)
            .map_err(|e| format!("ALSA apply params failed: {e}"))?;
        (sr, chosen_fmt)
    };

    log::info!(
        "Linux ALSA exclusive sink opened on {hw_dev} @ {actual_sr} Hz ({chosen_fmt:?})"
    );

    if let Ok(mut guard) = mixer.lock() {
        guard.set_output_sample_rate(actual_sr);
    }

    let stop_flag = Arc::new(AtomicBool::new(false));
    let t_stop = Arc::clone(&stop_flag);
    let worker = thread::Builder::new()
        .name("saturn-alsa-exclusive".into())
        .spawn(move || {
            let frames = 1024;
            let mut f32_buf = vec![0.0_f32; frames * 2];
            let mut consecutive_write_errors = 0;
            match chosen_fmt {
                AlsaSampleFmt::F32 => {
                    let Ok(io) = pcm.io_f32() else {
                        return;
                    };
                    while !t_stop.load(Ordering::Acquire) {
                        if let Ok(mut guard) = mixer.lock() {
                            guard.render_stereo(&mut f32_buf);
                        } else {
                            f32_buf.fill(0.0);
                        }
                        if let Err(err) = io.writei(&f32_buf) {
                            recover_alsa_write_error(&pcm, err, &mut consecutive_write_errors);
                        } else {
                            consecutive_write_errors = 0;
                        }
                    }
                }
                AlsaSampleFmt::S32 => {
                    let Ok(io) = pcm.io_i32() else {
                        return;
                    };
                    let mut i32_buf = vec![0_i32; frames * 2];
                    while !t_stop.load(Ordering::Acquire) {
                        if let Ok(mut guard) = mixer.lock() {
                            guard.render_stereo(&mut f32_buf);
                        } else {
                            f32_buf.fill(0.0);
                        }
                        for (dst, src) in i32_buf.iter_mut().zip(f32_buf.iter()) {
                            *dst = (src.clamp(-1.0, 1.0) * (i32::MAX as f64) as f32) as i32;
                        }
                        if let Err(err) = io.writei(&i32_buf) {
                            recover_alsa_write_error(&pcm, err, &mut consecutive_write_errors);
                        } else {
                            consecutive_write_errors = 0;
                        }
                    }
                }
                AlsaSampleFmt::S24_3LE => {
                    let io = pcm.io_bytes();
                    let mut byte_buf = vec![0_u8; frames * 2 * 3];
                    while !t_stop.load(Ordering::Acquire) {
                        if let Ok(mut guard) = mixer.lock() {
                            guard.render_stereo(&mut f32_buf);
                        } else {
                            f32_buf.fill(0.0);
                        }
                        for (i, &src) in f32_buf.iter().enumerate() {
                            let v = (src.clamp(-1.0, 1.0) * 8_388_607.0) as i32;
                            let off = i * 3;
                            byte_buf[off] = (v & 0xFF) as u8;
                            byte_buf[off + 1] = ((v >> 8) & 0xFF) as u8;
                            byte_buf[off + 2] = ((v >> 16) & 0xFF) as u8;
                        }
                        if let Err(err) = io.writei(&byte_buf) {
                            recover_alsa_write_error(&pcm, err, &mut consecutive_write_errors);
                        } else {
                            consecutive_write_errors = 0;
                        }
                    }
                }
                AlsaSampleFmt::S16 => {
                    let Ok(io) = pcm.io_i16() else {
                        return;
                    };
                    let mut i16_buf = vec![0_i16; frames * 2];
                    while !t_stop.load(Ordering::Acquire) {
                        if let Ok(mut guard) = mixer.lock() {
                            guard.render_stereo(&mut f32_buf);
                        } else {
                            f32_buf.fill(0.0);
                        }
                        for (dst, src) in i16_buf.iter_mut().zip(f32_buf.iter()) {
                            *dst = (src.clamp(-1.0, 1.0) * i16::MAX as f32) as i16;
                        }
                        if let Err(err) = io.writei(&i16_buf) {
                            recover_alsa_write_error(&pcm, err, &mut consecutive_write_errors);
                        } else {
                            consecutive_write_errors = 0;
                        }
                    }
                }
            }
            let _ = pcm.drop();
        })
        .map_err(|e| format!("Failed to spawn ALSA exclusive thread: {e}"))?;

    let card_index = reservation.as_ref().map(|r| r.card_index);
    Ok(AudioSinkHandle {
        cpal_stream: None,
        stop_flag: Some(stop_flag),
        worker: Some(worker),
        alsa_reservation: reservation,
        sample_rate: actual_sr,
        exclusive_active: true,
        exclusive_card_index: card_index,
    })
}

#[cfg(target_os = "windows")]
fn start_windows_wasapi_exclusive(
    mixer: Arc<Mutex<AudioMixer>>,
    preferred_sample_rate: Option<u32>,
    output_device: Option<&str>,
) -> Result<AudioSinkHandle, String> {
    use std::sync::mpsc;
    use wasapi::{DeviceCollection, Direction, SampleType, ShareMode, WaveFormat};

    let target_sr = preferred_sample_rate.unwrap_or(48000);
    let wanted_device = output_device
        .filter(|id| !id.is_empty())
        .map(str::to_owned);
    let stop_flag = Arc::new(AtomicBool::new(false));
    let t_stop = Arc::clone(&stop_flag);
    let (ready_tx, ready_rx) = mpsc::sync_channel::<Result<u32, String>>(1);

    // Initialize WASAPI COM objects (`AudioClient`, `AudioRenderClient`, `Handle`)
    // directly inside the worker thread because Win32 `HANDLE` / COM pointers are `!Send`.
    let worker = thread::Builder::new()
        .name("saturn-wasapi-exclusive".into())
        .spawn(move || {
            let _ = wasapi::initialize_mta();
            let device = match wanted_device
                .as_deref()
                .and_then(|wanted| {
                    let coll = DeviceCollection::new(&Direction::Render).ok()?;
                    let count = coll.get_nbr_devices().ok()?;
                    for i in 0..count {
                        if let Ok(dev) = coll.get_device_at_index(i) {
                            if let Ok(name) = dev.get_friendlyname() {
                                if name == wanted || name.contains(wanted) {
                                    return Some(dev);
                                }
                            }
                        }
                    }
                    None
                })
                .map(Ok)
                .unwrap_or_else(|| wasapi::get_default_device(&Direction::Render))
            {
                Ok(dev) => dev,
                Err(e) => {
                    let _ = ready_tx.send(Err(format!("WASAPI render device failed: {e}")));
                    return;
                }
            };

            let mut audio_client = match device.get_iaudioclient() {
                Ok(c) => c,
                Err(e) => {
                    let _ = ready_tx.send(Err(format!("WASAPI IAudioClient failed: {e}")));
                    return;
                }
            };

            // Negotiate the best exclusive hardware format supported by this DAC.
            // Most Windows DACs / Realtek / USB audio drivers reject 32-bit float
            // in exclusive mode and expect 32-bit int, 24-in-32 int, 24-bit packed,
            // or 16-bit int.
            let mut candidate_rates = Vec::with_capacity(4);
            for sr in [target_sr, 48000, 44100, 96000] {
                if !candidate_rates.contains(&sr) {
                    candidate_rates.push(sr);
                }
            }
            let format_specs: &[(usize, usize, SampleType)] = &[
                (32, 32, SampleType::Float),
                (32, 32, SampleType::Int),
                (32, 24, SampleType::Int),
                (24, 24, SampleType::Int),
                (16, 16, SampleType::Int),
            ];
            let mut negotiated: Option<WaveFormat> = None;
            'probe: for &sr in &candidate_rates {
                for &(store_bits, valid_bits, ref stype) in format_specs {
                    let cand = WaveFormat::new(store_bits, valid_bits, stype, sr as usize, 2, None);
                    if let Ok(fmt) = audio_client.is_supported_exclusive_with_quirks(&cand) {
                        negotiated = Some(fmt);
                        break 'probe;
                    }
                }
            }
            let actual_fmt = match negotiated {
                Some(fmt) => fmt,
                None => {
                    let _ = ready_tx.send(Err(format!(
                        "No supported WASAPI exclusive format found (preferred {target_sr} Hz)"
                    )));
                    return;
                }
            };
            let actual_sr = actual_fmt.get_samplespersec();
            let (def_time, min_time) = match audio_client.get_periods() {
                Ok(p) => p,
                Err(e) => {
                    let _ = ready_tx.send(Err(format!("WASAPI periods failed: {e}")));
                    return;
                }
            };

            // `convert` MUST be `false` in `ShareMode::Exclusive` (wasapi 0.16 rejects `true`).
            // Many Windows HDA/USB drivers return `AUDCLNT_E_BUFFER_SIZE_NOT_ALIGNED`
            // on the first Initialize call and require reading `GetBufferSize()`,
            // computing the aligned 100ns period, and re-initializing a fresh IAudioClient.
            let mut init_res = audio_client.initialize_client(
                &actual_fmt,
                def_time,
                &Direction::Render,
                &ShareMode::Exclusive,
                false,
            );
            if init_res.is_err() {
                let aligned_hns = audio_client
                    .get_bufferframecount()
                    .ok()
                    .filter(|&frames| frames > 0)
                    .map(|frames| {
                        ((10_000_000.0 * frames as f64) / actual_sr as f64 + 0.5) as i64
                    })
                    .unwrap_or(min_time);
                if let Ok(fresh_client) = device.get_iaudioclient() {
                    audio_client = fresh_client;
                    init_res = audio_client.initialize_client(
                        &actual_fmt,
                        aligned_hns,
                        &Direction::Render,
                        &ShareMode::Exclusive,
                        false,
                    );
                }
            }
            if let Err(e) = init_res {
                let _ = ready_tx.send(Err(format!("WASAPI exclusive init failed: {e}")));
                return;
            }

            if let Ok(mut guard) = mixer.lock() {
                guard.set_output_sample_rate(actual_sr);
            }

            let h_event = match audio_client.set_get_eventhandle() {
                Ok(h) => h,
                Err(e) => {
                    let _ = ready_tx.send(Err(format!("WASAPI event handle failed: {e}")));
                    return;
                }
            };
            let render_client = match audio_client.get_audiorenderclient() {
                Ok(r) => r,
                Err(e) => {
                    let _ = ready_tx.send(Err(format!("WASAPI render client failed: {e}")));
                    return;
                }
            };
            let buffer_frames = match audio_client.get_bufferframecount() {
                Ok(n) => n as usize,
                Err(e) => {
                    let _ = ready_tx.send(Err(format!("WASAPI buffer frame count failed: {e}")));
                    return;
                }
            };

            let bits = actual_fmt.get_bitspersample();
            let subfmt = actual_fmt.get_subformat().unwrap_or(SampleType::Int);
            let bytes_per_sample = (bits as usize) / 8;
            let mut f32_buf = vec![0.0_f32; buffer_frames * 2];
            let mut out_bytes = vec![0_u8; buffer_frames * 2 * bytes_per_sample];

            // Pre-fill one silent buffer before starting the exclusive stream.
            let _ = render_client.write_to_device(buffer_frames, &out_bytes, None);

            if let Err(e) = audio_client.start_stream() {
                let _ = ready_tx.send(Err(format!("WASAPI start_stream failed: {e}")));
                return;
            }

            eprintln!(
                "[saturn_audio_core] Windows WASAPI exclusive active: {} Hz, {}-bit {:?}, {} frames",
                actual_sr, bits, subfmt, buffer_frames
            );
            let _ = ready_tx.send(Ok(actual_sr));

            while !t_stop.load(Ordering::Acquire) {
                if h_event.wait_for_event(100).is_err() {
                    continue;
                }
                if let Ok(mut guard) = mixer.lock() {
                    guard.render_stereo(&mut f32_buf);
                } else {
                    f32_buf.fill(0.0);
                }
                match (subfmt, bits) {
                    (SampleType::Float, 32) => {
                        for (dst, &src) in out_bytes.chunks_exact_mut(4).zip(f32_buf.iter()) {
                            dst.copy_from_slice(&src.to_le_bytes());
                        }
                    }
                    (SampleType::Int, 32) => {
                        for (dst, &src) in out_bytes.chunks_exact_mut(4).zip(f32_buf.iter()) {
                            let s = (src.clamp(-1.0, 1.0) * 2147483647.0) as i32;
                            dst.copy_from_slice(&s.to_le_bytes());
                        }
                    }
                    (SampleType::Int, 24) => {
                        for (dst, &src) in out_bytes.chunks_exact_mut(3).zip(f32_buf.iter()) {
                            let s = (src.clamp(-1.0, 1.0) * 8388607.0) as i32;
                            let b = s.to_le_bytes();
                            dst[0] = b[0];
                            dst[1] = b[1];
                            dst[2] = b[2];
                        }
                    }
                    _ => {
                        for (dst, &src) in out_bytes.chunks_exact_mut(2).zip(f32_buf.iter()) {
                            let s = (src.clamp(-1.0, 1.0) * 32767.0) as i16;
                            dst.copy_from_slice(&s.to_le_bytes());
                        }
                    }
                }
                let _ = render_client.write_to_device(buffer_frames, &out_bytes, None);
            }
            let _ = audio_client.stop_stream();
        })
        .map_err(|e| format!("Failed to spawn WASAPI exclusive thread: {e}"))?;

    match ready_rx.recv() {
        Ok(Ok(actual_sr)) => Ok(AudioSinkHandle {
            cpal_stream: None,
            stop_flag: Some(stop_flag),
            worker: Some(worker),
            sample_rate: actual_sr,
            exclusive_active: true,
        }),
        Ok(Err(e)) => {
            let _ = worker.join();
            Err(e)
        }
        Err(_) => {
            let _ = worker.join();
            Err("WASAPI exclusive worker exited before completing initialization".to_string())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lists_output_devices_without_panicking() {
        let devices = list_output_devices();
        println!("Detected {} output device(s): {:?}", devices.len(), devices);
        #[cfg(target_os = "linux")]
        {
            for d in &devices {
                assert!(d.id.starts_with("hw:"));
                assert!(parse_alsa_card_index(&d.id).is_some());
            }
        }
    }
}
