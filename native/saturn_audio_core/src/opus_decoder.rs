//! Native Opus decoder adapter for `symphonia` (`CODEC_TYPE_OPUS`).
//!
//! `symphonia 0.5` demuxes WebM/MKV, Ogg, and MP4 Opus streams but does not
//! ship a built-in Opus codec decoder. This adapter registers `CODEC_TYPE_OPUS`
//! backed by `libopus` so YouTube Music (WebM/Opus `itag=251`), SoundCloud, and
//! NeuroKaraoke Opus streams decode natively with full DSP, crossfade, and seek.

use opus::{Channels, Decoder as LibOpusDecoder};
use std::sync::Mutex;
use symphonia::core::audio::{AudioBuffer, AudioBufferRef, Channels as SymChannels, Signal, SignalSpec};
use symphonia::core::codecs::{
    CodecDescriptor, CodecParameters, CodecRegistry, Decoder, DecoderOptions, FinalizeResult,
    CODEC_TYPE_OPUS,
};
use symphonia::core::errors::{Error, Result};
use symphonia::core::formats::Packet;
use symphonia::core::support_codec;

const OPUS_SAMPLE_RATE: u32 = 48_000;
const OPUS_MAX_FRAME_SAMPLES: usize = 5760; // 120 ms at 48 kHz

pub struct OpusSymphoniaDecoder {
    params: CodecParameters,
    decoder: Mutex<LibOpusDecoder>,
    channel_count: usize,
    pcm_interleaved: Vec<f32>,
    audio_buf: AudioBuffer<f32>,
}

impl Decoder for OpusSymphoniaDecoder {
    fn try_new(params: &CodecParameters, _options: &DecoderOptions) -> Result<Self> {
        let channel_count = params
            .channels
            .map(|c| c.count())
            .or_else(|| {
                // OpusHead extradata byte 9 holds channel count
                params
                    .extra_data
                    .as_ref()
                    .and_then(|d| d.get(9).copied())
                    .map(|c| c as usize)
            })
            .unwrap_or(2)
            .clamp(1, 2);

        let opus_channels = if channel_count == 1 {
            Channels::Mono
        } else {
            Channels::Stereo
        };
        let decoder = LibOpusDecoder::new(OPUS_SAMPLE_RATE, opus_channels)
            .map_err(|_| Error::Unsupported("Failed to initialize libopus decoder"))?;

        let sym_channels = if channel_count == 1 {
            SymChannels::FRONT_LEFT
        } else {
            SymChannels::FRONT_LEFT | SymChannels::FRONT_RIGHT
        };
        let spec = SignalSpec::new(OPUS_SAMPLE_RATE, sym_channels);
        let audio_buf = AudioBuffer::<f32>::new(OPUS_MAX_FRAME_SAMPLES as u64, spec);

        Ok(Self {
            params: params.clone(),
            decoder: Mutex::new(decoder),
            channel_count,
            pcm_interleaved: vec![0.0_f32; OPUS_MAX_FRAME_SAMPLES * channel_count],
            audio_buf,
        })
    }

    fn supported_codecs() -> &'static [CodecDescriptor] {
        &[support_codec!(
            CODEC_TYPE_OPUS,
            "opus",
            "Opus (libopus)"
        )]
    }

    fn reset(&mut self) {
        if let Ok(mut dec) = self.decoder.lock() {
            let _ = dec.reset_state();
        }
    }

    fn codec_params(&self) -> &CodecParameters {
        &self.params
    }

    fn decode(&mut self, packet: &Packet) -> Result<AudioBufferRef<'_>> {
        let frames = self
            .decoder
            .lock()
            .map_err(|_| Error::DecodeError("libopus lock poisoned"))?
            .decode_float(packet.buf(), &mut self.pcm_interleaved, false)
            .map_err(|_| Error::DecodeError("libopus decode failed"))?;

        self.audio_buf.clear();
        self.audio_buf.render_reserved(Some(frames));
        if self.channel_count == 1 {
            let dst = self.audio_buf.chan_mut(0);
            dst[..frames].copy_from_slice(&self.pcm_interleaved[..frames]);
        } else {
            let (left, right) = self.audio_buf.chan_pair_mut(0, 1);
            for i in 0..frames {
                left[i] = self.pcm_interleaved[i * 2];
                right[i] = self.pcm_interleaved[i * 2 + 1];
            }
        }
        Ok(AudioBufferRef::F32(std::borrow::Cow::Borrowed(&self.audio_buf)))
    }

    fn finalize(&mut self) -> FinalizeResult {
        FinalizeResult::default()
    }

    fn last_decoded(&self) -> AudioBufferRef<'_> {
        AudioBufferRef::F32(std::borrow::Cow::Borrowed(&self.audio_buf))
    }
}

/// Build a `CodecRegistry` with all default `symphonia` codecs PLUS native Opus.
pub fn build_codec_registry() -> CodecRegistry {
    let mut registry = CodecRegistry::new();
    symphonia::default::register_enabled_codecs(&mut registry);
    registry.register_all::<OpusSymphoniaDecoder>();
    registry
}
