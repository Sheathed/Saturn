//! Cross-platform audio output sink with exclusive / bit-perfect support:
//! - Default: `cpal` (Linux PipeWire/PulseAudio/ALSA, Windows WASAPI shared, macOS CoreAudio, Android Oboe/AAudio)
//! - Linux Exclusive: direct `alsa` (`hw:0,0` / `default`) with hardware sample-rate matching
//! - Windows Exclusive: `wasapi` (`ShareMode::Exclusive` event-driven)

use crate::mixer::AudioMixer;
use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
#[cfg(any(target_os = "linux", target_os = "windows"))]
use std::thread;
use std::thread::JoinHandle;

pub struct AudioSinkHandle {
    cpal_stream: Option<cpal::Stream>,
    #[cfg(target_os = "android")]
    aaudio_stream: Option<ndk::audio::AudioStream>,
    #[cfg(target_os = "android")]
    android_session_id: i32,
    stop_flag: Option<Arc<AtomicBool>>,
    worker: Option<JoinHandle<()>>,
    pub sample_rate: u32,
}

impl AudioSinkHandle {
    pub fn pause(&self) {
        if let Some(ref s) = self.cpal_stream {
            let _ = s.pause();
        }
    }

    pub fn resume(&self) {
        if let Some(ref s) = self.cpal_stream {
            let _ = s.play();
        }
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
) -> Result<AudioSinkHandle, String> {
    #[cfg(target_os = "android")]
    {
        if let Ok(handle) = start_android_aaudio_sink(Arc::clone(&mixer), preferred_sample_rate) {
            return Ok(handle);
        }
    }

    #[cfg(target_os = "linux")]
    if exclusive {
        if let Ok(handle) = start_linux_alsa_exclusive(Arc::clone(&mixer), preferred_sample_rate) {
            return Ok(handle);
        }
    }

    #[cfg(target_os = "windows")]
    if exclusive {
        if let Ok(handle) = start_windows_wasapi_exclusive(Arc::clone(&mixer), preferred_sample_rate)
        {
            return Ok(handle);
        }
    }

    let _ = exclusive;
    start_cpal_sink(mixer, preferred_sample_rate)
}

fn start_cpal_sink(
    mixer: Arc<Mutex<AudioMixer>>,
    preferred_sample_rate: Option<u32>,
) -> Result<AudioSinkHandle, String> {
    let host = cpal::default_host();
    let device = host
        .default_output_device()
        .ok_or_else(|| "No default audio output device found".to_string())?;

    let default_config = device
        .default_output_config()
        .map_err(|e| format!("Failed to get default output config: {e}"))?;

    let mut config: cpal::StreamConfig = default_config.clone().into();
    if let Some(pref_sr) = preferred_sample_rate {
        if let Ok(ranges) = device.supported_output_configs() {
            for r in ranges {
                if r.channels() >= 2
                    && pref_sr >= r.min_sample_rate().0
                    && pref_sr <= r.max_sample_rate().0
                {
                    config.sample_rate = cpal::SampleRate(pref_sr);
                    break;
                }
            }
        }
    }

    let sample_rate = config.sample_rate.0;
    let channels = config.channels as usize;
    if let Ok(mut guard) = mixer.lock() {
        guard.set_output_sample_rate(sample_rate);
    }

    let err_fn = |err| {
        log::error!("cpal output stream error: {err}");
    };

    let stream = match default_config.sample_format() {
        cpal::SampleFormat::F32 => {
            let m = Arc::clone(&mixer);
            let mut scratch = Vec::<f32>::with_capacity(4096);
            device.build_output_stream(
                &config,
                move |data: &mut [f32], _| render_to_channels(&m, data, channels, &mut scratch),
                err_fn,
                None,
            )
        }
        cpal::SampleFormat::I16 => {
            let m = Arc::clone(&mixer);
            let mut tmp = Vec::<f32>::with_capacity(4096);
            device.build_output_stream(
                &config,
                move |data: &mut [i16], _| {
                    let frames = data.len() / channels.max(1);
                    let needed = frames * 2;
                    if tmp.len() < needed {
                        tmp.resize(needed, 0.0);
                    }
                    let slice = &mut tmp[..needed];
                    if let Ok(mut guard) = m.lock() {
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
                move |data: &mut [u16], _| {
                    let frames = data.len() / channels.max(1);
                    let needed = frames * 2;
                    if tmp.len() < needed {
                        tmp.resize(needed, 0.0);
                    }
                    let slice = &mut tmp[..needed];
                    if let Ok(mut guard) = m.lock() {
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
        sample_rate,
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
fn start_android_aaudio_sink(
    mixer: Arc<Mutex<AudioMixer>>,
    preferred_sample_rate: Option<u32>,
) -> Result<AudioSinkHandle, String> {
    use ndk::audio::{
        AudioCallbackResult, AudioContentType, AudioDirection, AudioFormat, AudioPerformanceMode,
        AudioSharingMode, AudioStreamBuilder, AudioUsage, SessionId,
    };

    let mut builder = AudioStreamBuilder::new()
        .map_err(|e| format!("Failed to create AAudioStreamBuilder: {e:?}"))?
        .direction(AudioDirection::Output)
        .channel_count(2)
        .format(AudioFormat::PCM_Float)
        .usage(AudioUsage::Media)
        .content_type(AudioContentType::Music)
        .performance_mode(AudioPerformanceMode::PowerSaving)
        .sharing_mode(AudioSharingMode::Shared)
        // Allocate a real Android AudioEffect session ID so Poweramp EQ / Wavelet / JamesDSP attach cleanly.
        .session_id(None);

    if let Some(sr) = preferred_sample_rate {
        if sr >= 8000 && sr <= 384_000 {
            builder = builder.sample_rate(sr as i32);
        }
    }

    let mixer_cb = Arc::clone(&mixer);
    let stream = builder
        .data_callback(Box::new(move |_stream, audio_data, num_frames| {
            let frames = num_frames.max(0) as usize;
            if frames > 0 && !audio_data.is_null() {
                let out = unsafe {
                    std::slice::from_raw_parts_mut(audio_data as *mut f32, frames * 2)
                };
                if let Ok(mut guard) = mixer_cb.lock() {
                    guard.render_stereo(out);
                } else {
                    out.fill(0.0);
                }
            }
            AudioCallbackResult::Continue
        }))
        .open_stream()
        .map_err(|e| format!("Failed to open Android AAudio stream: {e:?}"))?;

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
    })
}

fn render_to_channels(
    mixer: &Arc<Mutex<AudioMixer>>,
    data: &mut [f32],
    channels: usize,
    scratch: &mut Vec<f32>,
) {
    if channels == 2 {
        if let Ok(mut guard) = mixer.lock() {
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

#[cfg(target_os = "linux")]
fn start_linux_alsa_exclusive(
    mixer: Arc<Mutex<AudioMixer>>,
    preferred_sample_rate: Option<u32>,
) -> Result<AudioSinkHandle, String> {
    use alsa::pcm::{Access, Format, HwParams, PCM};
    use alsa::{Direction, ValueOr};

    let target_sr = preferred_sample_rate.unwrap_or(48000);
    // Try direct hardware device first (`hw:0,0`), then `plughw:0,0`
    let pcm = PCM::new("hw:0,0", Direction::Playback, false)
        .or_else(|_| PCM::new("plughw:0,0", Direction::Playback, false))
        .map_err(|e| format!("ALSA exclusive open failed: {e}"))?;

    let actual_sr = {
        let hwp = HwParams::any(&pcm).map_err(|e| format!("ALSA HwParams failed: {e}"))?;
        hwp.set_channels(2)
            .map_err(|e| format!("ALSA channels failed: {e}"))?;
        let sr = hwp
            .set_rate_near(target_sr, ValueOr::Nearest)
            .map_err(|e| format!("ALSA rate failed: {e}"))?;
        hwp.set_format(Format::s16())
            .map_err(|e| format!("ALSA format failed: {e}"))?;
        hwp.set_access(Access::RWInterleaved)
            .map_err(|e| format!("ALSA access failed: {e}"))?;
        pcm.hw_params(&hwp)
            .map_err(|e| format!("ALSA apply params failed: {e}"))?;
        sr
    };

    if let Ok(mut guard) = mixer.lock() {
        guard.set_output_sample_rate(actual_sr);
    }

    let stop_flag = Arc::new(AtomicBool::new(false));
    let t_stop = Arc::clone(&stop_flag);
    let worker = thread::Builder::new()
        .name("saturn-alsa-exclusive".into())
        .spawn(move || {
            let io = match pcm.io_i16() {
                Ok(io) => io,
                Err(_) => return,
            };
            let frames = 1024;
            let mut f32_buf = vec![0.0_f32; frames * 2];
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
                    let _ = pcm.try_recover(err, true);
                }
            }
        })
        .map_err(|e| format!("Failed to spawn ALSA exclusive thread: {e}"))?;

    Ok(AudioSinkHandle {
        cpal_stream: None,
        stop_flag: Some(stop_flag),
        worker: Some(worker),
        sample_rate: actual_sr,
    })
}

#[cfg(target_os = "windows")]
fn start_windows_wasapi_exclusive(
    mixer: Arc<Mutex<AudioMixer>>,
    preferred_sample_rate: Option<u32>,
) -> Result<AudioSinkHandle, String> {
    use wasapi::{Direction, SampleType, ShareMode, WaveFormat};

    let target_sr = preferred_sample_rate.unwrap_or(48000);
    let stop_flag = Arc::new(AtomicBool::new(false));
    let t_stop = Arc::clone(&stop_flag);

    // Probe device synchronously before spawning thread
    let _ = wasapi::initialize_mta();
    let device = wasapi::get_default_device(&Direction::Render)
        .map_err(|e| format!("WASAPI default device failed: {e}"))?;
    let mut audio_client = device
        .get_iaudioclient()
        .map_err(|e| format!("WASAPI IAudioClient failed: {e}"))?;

    let desired = WaveFormat::new(32, 32, &SampleType::Float, target_sr as usize, 2, None);
    let actual_fmt = match audio_client.is_supported_exclusive_with_quirks(&desired) {
        Ok(fmt) => fmt,
        Err(_) => WaveFormat::new(16, 16, &SampleType::Int, target_sr as usize, 2, None),
    };
    let actual_sr = actual_fmt.get_samplespersec();
    let (def_time, _min_time) = audio_client
        .get_periods()
        .map_err(|e| format!("WASAPI periods failed: {e}"))?;
    audio_client
        .initialize_client(
            &actual_fmt,
            def_time,
            &Direction::Render,
            &ShareMode::Exclusive,
            true,
        )
        .map_err(|e| format!("WASAPI exclusive init failed: {e}"))?;

    if let Ok(mut guard) = mixer.lock() {
        guard.set_output_sample_rate(actual_sr);
    }

    let h_event = audio_client
        .set_get_eventhandle()
        .map_err(|e| format!("WASAPI event handle failed: {e}"))?;
    let render_client = audio_client
        .get_audiorenderclient()
        .map_err(|e| format!("WASAPI render client failed: {e}"))?;
    let buffer_frames = audio_client
        .get_bufferframecount()
        .map_err(|e| format!("WASAPI buffer frame count failed: {e}"))? as usize;
    audio_client
        .start_stream()
        .map_err(|e| format!("WASAPI start_stream failed: {e}"))?;

    let is_float = actual_fmt.get_bitspersample() == 32;
    let worker = thread::Builder::new()
        .name("saturn-wasapi-exclusive".into())
        .spawn(move || {
            let mut f32_buf = vec![0.0_f32; buffer_frames * 2];
            while !t_stop.load(Ordering::Acquire) {
                if h_event.wait_for_event(100).is_err() {
                    continue;
                }
                if let Ok(mut guard) = mixer.lock() {
                    guard.render_stereo(&mut f32_buf);
                } else {
                    f32_buf.fill(0.0);
                }
                if is_float {
                    let bytes: &[u8] = unsafe {
                        std::slice::from_raw_parts(
                            f32_buf.as_ptr() as *const u8,
                            f32_buf.len() * 4,
                        )
                    };
                    let _ = render_client.write_to_device(buffer_frames, bytes, None);
                } else {
                    let mut i16_buf = vec![0_i16; buffer_frames * 2];
                    for (dst, src) in i16_buf.iter_mut().zip(f32_buf.iter()) {
                        *dst = (src.clamp(-1.0, 1.0) * i16::MAX as f32) as i16;
                    }
                    let bytes: &[u8] = unsafe {
                        std::slice::from_raw_parts(
                            i16_buf.as_ptr() as *const u8,
                            i16_buf.len() * 2,
                        )
                    };
                    let _ = render_client.write_to_device(buffer_frames, bytes, None);
                }
            }
            let _ = audio_client.stop_stream();
        })
        .map_err(|e| format!("Failed to spawn WASAPI exclusive thread: {e}"))?;

    Ok(AudioSinkHandle {
        cpal_stream: None,
        stop_flag: Some(stop_flag),
        worker: Some(worker),
        sample_rate: actual_sr,
    })
}
