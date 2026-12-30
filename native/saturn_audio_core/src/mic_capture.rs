//! Cross-platform desktop microphone & system-audio loopback capture (Linux, Windows, macOS)
//! using `cpal`.
//!
//! Captures from a selected or default input device (or output loopback device on Windows WASAPI),
//! downmixes to mono, linearly resamples to 16,000 Hz signed 16-bit little-endian PCM, and tracks
//! normalized RMS amplitude for Shazam-style song recognition.

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
mod imp {
    use cpal::traits::{DeviceTrait, HostTrait, StreamTrait};
    use cpal::SampleFormat;
    use serde::Serialize;
    use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
    use std::sync::{mpsc, Arc, Mutex, OnceLock};
    use std::thread::{self, JoinHandle};
    use std::time::Duration;

    const TARGET_SAMPLE_RATE: f64 = 16_000.0;
    const MAX_PCM_BYTES: usize = 16_000 * 2 * 14; // 14 seconds of 16 kHz mono s16le

    #[derive(Clone, Debug, Serialize)]
    pub struct CaptureDeviceInfo {
        pub id: String,
        pub name: String,
        #[serde(rename = "isOutput")]
        pub is_output: bool,
        #[serde(rename = "isDefault")]
        pub is_default: bool,
    }

    pub fn list_devices() -> Vec<CaptureDeviceInfo> {
        let host = cpal::default_host();
        let mut out = Vec::new();

        let default_in_name = host
            .default_input_device()
            .and_then(|d| d.description().ok())
            .map(|d| d.name().to_string());

        if let Ok(devices) = host.input_devices() {
            for dev in devices {
                if let Ok(desc) = dev.description() {
                    let name = desc.name().to_string();
                    if name.is_empty() || out.iter().any(|d: &CaptureDeviceInfo| !d.is_output && d.id == name) {
                        continue;
                    }
                    let is_default = default_in_name.as_deref() == Some(name.as_str());
                    out.push(CaptureDeviceInfo {
                        id: name.clone(),
                        name,
                        is_output: false,
                        is_default,
                    });
                }
            }
        }

        // On Windows (WASAPI), cpal supports native loopback capture directly on output devices.
        #[cfg(target_os = "windows")]
        {
            let default_out_name = host
                .default_output_device()
                .and_then(|d| d.description().ok())
                .map(|d| d.name().to_string());

            if let Ok(devices) = host.output_devices() {
                for dev in devices {
                    if let Ok(desc) = dev.description() {
                        let name = desc.name().to_string();
                        if name.is_empty() || out.iter().any(|d: &CaptureDeviceInfo| d.is_output && d.id == name) {
                            continue;
                        }
                        let is_default = default_out_name.as_deref() == Some(name.as_str());
                        out.push(CaptureDeviceInfo {
                            id: name.clone(),
                            name,
                            is_output: true,
                            is_default,
                        });
                    }
                }
            }
        }

        out
    }

    struct ResamplerState {
        src_rate: f64,
        channels: usize,
        phase: f64,
        last_sample: f32,
        has_last: bool,
    }

    impl ResamplerState {
        fn new(src_rate: u32, channels: u16) -> Self {
            Self {
                src_rate: src_rate.max(1) as f64,
                channels: (channels as usize).max(1),
                phase: 0.0,
                last_sample: 0.0,
                has_last: false,
            }
        }

        fn push_interleaved_f32(
            &mut self,
            samples: &[f32],
            pcm_out: &Arc<Mutex<Vec<u8>>>,
            amp_bits: &Arc<AtomicU32>,
        ) {
            if samples.is_empty() {
                return;
            }
            let ch = self.channels;
            let frame_count = samples.len() / ch;
            if frame_count == 0 {
                return;
            }

            let mut mono = Vec::with_capacity(frame_count);
            let mut sum_sq: f64 = 0.0;
            for f in 0..frame_count {
                let mut acc: f32 = 0.0;
                let base = f * ch;
                for c in 0..ch {
                    acc += samples[base + c];
                }
                let s = (acc / ch as f32).clamp(-1.0, 1.0);
                mono.push(s);
                sum_sq += (s as f64) * (s as f64);
            }

            let rms = (sum_sq / frame_count as f64).sqrt() as f32;
            let normalized = (rms * 4.5).clamp(0.0, 1.0);
            amp_bits.store(normalized.to_bits(), Ordering::Relaxed);

            let Ok(mut out) = pcm_out.lock() else {
                return;
            };
            if out.len() >= MAX_PCM_BYTES {
                return;
            }

            let step = self.src_rate / TARGET_SAMPLE_RATE;
            let mut pos = self.phase;
            let total = mono.len() as f64;

            while pos < total {
                if out.len() + 2 > MAX_PCM_BYTES {
                    break;
                }
                let idx = pos.floor() as isize;
                let frac = (pos - idx as f64) as f32;
                let s0 = if idx < 0 {
                    if self.has_last {
                        self.last_sample
                    } else {
                        mono[0]
                    }
                } else {
                    mono[idx as usize]
                };
                let s1 = if (idx + 1) < mono.len() as isize {
                    mono[(idx + 1).max(0) as usize]
                } else {
                    mono[mono.len() - 1]
                };
                let interp = (s0 + (s1 - s0) * frac).clamp(-1.0, 1.0);
                let i16_sample = (interp * 32767.0).round().clamp(-32768.0, 32767.0) as i16;
                out.extend_from_slice(&i16_sample.to_le_bytes());
                pos += step;
            }

            self.phase = pos - total;
            self.last_sample = mono[mono.len() - 1];
            self.has_last = true;
        }
    }

    struct MicCaptureManager {
        stop_flag: Option<Arc<AtomicBool>>,
        worker: Option<JoinHandle<()>>,
        pcm: Arc<Mutex<Vec<u8>>>,
        amplitude_bits: Arc<AtomicU32>,
    }

    impl MicCaptureManager {
        fn new() -> Self {
            Self {
                stop_flag: None,
                worker: None,
                pcm: Arc::new(Mutex::new(Vec::new())),
                amplitude_bits: Arc::new(AtomicU32::new(0.0f32.to_bits())),
            }
        }

        fn stop_worker(&mut self) {
            if let Some(flag) = self.stop_flag.take() {
                flag.store(true, Ordering::Relaxed);
            }
            if let Some(handle) = self.worker.take() {
                let _ = handle.join();
            }
            self.amplitude_bits
                .store(0.0f32.to_bits(), Ordering::Relaxed);
        }

        fn start(&mut self, device_id: Option<String>, is_output: bool) -> Result<(), String> {
            self.stop_worker();
            if let Ok(mut buf) = self.pcm.lock() {
                buf.clear();
            }

            let stop_flag = Arc::new(AtomicBool::new(false));
            let stop_flag_worker = Arc::clone(&stop_flag);
            let pcm_worker = Arc::clone(&self.pcm);
            let amp_worker = Arc::clone(&self.amplitude_bits);
            let (ready_tx, ready_rx) = mpsc::sync_channel::<Result<(), String>>(1);

            let worker = thread::Builder::new()
                .name("saturn-mic-capture".into())
                .spawn(move || {
                    let host = cpal::default_host();

                    let (device, config) = if is_output {
                        let dev = if let Some(ref target) = device_id {
                            host.output_devices()
                                .ok()
                                .and_then(|mut devs| {
                                    devs.find(|d| {
                                        d.description()
                                            .ok()
                                            .map(|desc| desc.name() == target.as_str())
                                            .unwrap_or(false)
                                    })
                                })
                                .or_else(|| host.default_output_device())
                        } else {
                            host.default_output_device()
                        };
                        let Some(dev) = dev else {
                            let _ = ready_tx
                                .send(Err("No audio output device available for loopback".into()));
                            return;
                        };
                        let cfg = match dev.default_output_config() {
                            Ok(c) => c,
                            Err(e) => {
                                let _ = ready_tx
                                    .send(Err(format!("Failed to query output config: {e}")));
                                return;
                            }
                        };
                        (dev, cfg)
                    } else {
                        let dev = if let Some(ref target) = device_id {
                            host.input_devices()
                                .ok()
                                .and_then(|mut devs| {
                                    devs.find(|d| {
                                        d.description()
                                            .ok()
                                            .map(|desc| desc.name() == target.as_str())
                                            .unwrap_or(false)
                                    })
                                })
                                .or_else(|| host.default_input_device())
                        } else {
                            host.default_input_device()
                        };
                        let Some(dev) = dev else {
                            let _ = ready_tx
                                .send(Err("No default microphone input device found".into()));
                            return;
                        };
                        let cfg = match dev.default_input_config() {
                            Ok(c) => c,
                            Err(e) => {
                                let _ = ready_tx
                                    .send(Err(format!("Failed to query input config: {e}")));
                                return;
                            }
                        };
                        (dev, cfg)
                    };

                    let sample_format = config.sample_format();
                    let stream_config: cpal::StreamConfig = config.into();
                    let resampler = Arc::new(Mutex::new(ResamplerState::new(
                        stream_config.sample_rate,
                        stream_config.channels,
                    )));

                    let err_fn = |err| {
                        let _ = err;
                    };

                    let stream_result = match sample_format {
                        SampleFormat::F32 => {
                            let res = Arc::clone(&resampler);
                            let pcm = Arc::clone(&pcm_worker);
                            let amp = Arc::clone(&amp_worker);
                            device.build_input_stream(
                                &stream_config,
                                move |data: &[f32], _: &cpal::InputCallbackInfo| {
                                    if let Ok(mut r) = res.lock() {
                                        r.push_interleaved_f32(data, &pcm, &amp);
                                    }
                                },
                                err_fn,
                                None,
                            )
                        }
                        SampleFormat::I16 => {
                            let res = Arc::clone(&resampler);
                            let pcm = Arc::clone(&pcm_worker);
                            let amp = Arc::clone(&amp_worker);
                            device.build_input_stream(
                                &stream_config,
                                move |data: &[i16], _: &cpal::InputCallbackInfo| {
                                    let f32s: Vec<f32> =
                                        data.iter().map(|&s| s as f32 / 32768.0).collect();
                                    if let Ok(mut r) = res.lock() {
                                        r.push_interleaved_f32(&f32s, &pcm, &amp);
                                    }
                                },
                                err_fn,
                                None,
                            )
                        }
                        SampleFormat::U16 => {
                            let res = Arc::clone(&resampler);
                            let pcm = Arc::clone(&pcm_worker);
                            let amp = Arc::clone(&amp_worker);
                            device.build_input_stream(
                                &stream_config,
                                move |data: &[u16], _: &cpal::InputCallbackInfo| {
                                    let f32s: Vec<f32> = data
                                        .iter()
                                        .map(|&s| (s as f32 - 32768.0) / 32768.0)
                                        .collect();
                                    if let Ok(mut r) = res.lock() {
                                        r.push_interleaved_f32(&f32s, &pcm, &amp);
                                    }
                                },
                                err_fn,
                                None,
                            )
                        }
                        SampleFormat::I32 => {
                            let res = Arc::clone(&resampler);
                            let pcm = Arc::clone(&pcm_worker);
                            let amp = Arc::clone(&amp_worker);
                            device.build_input_stream(
                                &stream_config,
                                move |data: &[i32], _: &cpal::InputCallbackInfo| {
                                    let f32s: Vec<f32> =
                                        data.iter().map(|&s| s as f32 / 2147483648.0).collect();
                                    if let Ok(mut r) = res.lock() {
                                        r.push_interleaved_f32(&f32s, &pcm, &amp);
                                    }
                                },
                                err_fn,
                                None,
                            )
                        }
                        other => {
                            let _ = ready_tx
                                .send(Err(format!("Unsupported input sample format: {other:?}")));
                            return;
                        }
                    };

                    let stream = match stream_result {
                        Ok(s) => s,
                        Err(e) => {
                            let _ =
                                ready_tx.send(Err(format!("Failed to build input stream: {e}")));
                            return;
                        }
                    };

                    if let Err(e) = stream.play() {
                        let _ = ready_tx.send(Err(format!("Failed to start input stream: {e}")));
                        return;
                    }

                    let _ = ready_tx.send(Ok(()));

                    while !stop_flag_worker.load(Ordering::Relaxed) {
                        thread::sleep(Duration::from_millis(20));
                    }

                    drop(stream);
                })
                .map_err(|e| format!("Failed to spawn mic capture thread: {e}"))?;

            match ready_rx.recv_timeout(Duration::from_secs(3)) {
                Ok(Ok(())) => {
                    self.stop_flag = Some(stop_flag);
                    self.worker = Some(worker);
                    Ok(())
                }
                Ok(Err(err)) => {
                    stop_flag.store(true, Ordering::Relaxed);
                    let _ = worker.join();
                    Err(err)
                }
                Err(_) => {
                    stop_flag.store(true, Ordering::Relaxed);
                    let _ = worker.join();
                    Err("Timed out opening microphone input stream".into())
                }
            }
        }
    }

    fn manager() -> &'static Mutex<MicCaptureManager> {
        static INSTANCE: OnceLock<Mutex<MicCaptureManager>> = OnceLock::new();
        INSTANCE.get_or_init(|| Mutex::new(MicCaptureManager::new()))
    }

    pub fn start() -> i32 {
        start_device(None, false)
    }

    pub fn start_device(device_id: Option<String>, is_output: bool) -> i32 {
        let Ok(mut mgr) = manager().lock() else {
            return -1;
        };
        match mgr.start(device_id, is_output) {
            Ok(()) => 0,
            Err(_) => -1,
        }
    }

    pub fn get_amplitude() -> f32 {
        let Ok(mgr) = manager().lock() else {
            return 0.0;
        };
        f32::from_bits(mgr.amplitude_bits.load(Ordering::Relaxed))
    }

    pub fn snapshot(out: Option<&mut [u8]>) -> usize {
        let Ok(mgr) = manager().lock() else {
            return 0;
        };
        let Ok(buf) = mgr.pcm.lock() else {
            return 0;
        };
        let avail = buf.len() & !1;
        match out {
            None => avail,
            Some(dst) => {
                let to_copy = avail.min(dst.len()) & !1;
                dst[..to_copy].copy_from_slice(&buf[..to_copy]);
                to_copy
            }
        }
    }

    pub fn stop() -> usize {
        let Ok(mut mgr) = manager().lock() else {
            return 0;
        };
        mgr.stop_worker();
        let Ok(buf) = mgr.pcm.lock() else {
            return 0;
        };
        buf.len() & !1
    }

    pub fn clear() {
        if let Ok(mgr) = manager().lock() {
            if let Ok(mut buf) = mgr.pcm.lock() {
                buf.clear();
            }
        }
    }
}

#[cfg(not(any(target_os = "linux", target_os = "windows", target_os = "macos")))]
mod imp {
    use serde::Serialize;

    #[derive(Clone, Debug, Serialize)]
    pub struct CaptureDeviceInfo {
        pub id: String,
        pub name: String,
        #[serde(rename = "isOutput")]
        pub is_output: bool,
        #[serde(rename = "isDefault")]
        pub is_default: bool,
    }

    pub fn list_devices() -> Vec<CaptureDeviceInfo> {
        Vec::new()
    }

    pub fn start() -> i32 {
        -1
    }

    pub fn start_device(_device_id: Option<String>, _is_output: bool) -> i32 {
        -1
    }

    pub fn get_amplitude() -> f32 {
        0.0
    }

    pub fn snapshot(_out: Option<&mut [u8]>) -> usize {
        0
    }

    pub fn stop() -> usize {
        0
    }

    pub fn clear() {}
}

pub use imp::{clear, get_amplitude, list_devices, snapshot, start, start_device, stop};
