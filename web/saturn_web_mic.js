// Saturn Web microphone capture bridge for Shazam-style song recognition.
// Captures audio via navigator.mediaDevices.getUserMedia + Web Audio API,
// downmixes to mono, linearly resamples to 16 kHz signed 16-bit LE PCM,
// and exposes normalized RMS amplitude + mid-recording snapshots.
(function () {
  'use strict';

  const TARGET_SAMPLE_RATE = 16000;
  const MAX_PCM_BYTES = TARGET_SAMPLE_RATE * 2 * 14; // 14s of 16 kHz mono s16le

  let mediaStream = null;
  let audioCtx = null;
  let sourceNode = null;
  let processorNode = null;
  let muteGain = null;
  let capturing = false;
  let amplitude = 0.0;

  let chunks = [];
  let totalBytes = 0;

  // Stateful linear resampler
  let resamplePhase = 0.0;
  let lastSample = 0.0;
  let hasLast = false;

  function isSupported() {
    return !!(
      typeof navigator !== 'undefined' &&
      navigator.mediaDevices &&
      typeof navigator.mediaDevices.getUserMedia === 'function' &&
      (typeof window.AudioContext === 'function' ||
        typeof window.webkitAudioContext === 'function')
    );
  }

  function resetBuffers() {
    chunks = [];
    totalBytes = 0;
    amplitude = 0.0;
    resamplePhase = 0.0;
    lastSample = 0.0;
    hasLast = false;
  }

  function concatChunks() {
    const evenLen = totalBytes & ~1;
    const out = new Uint8Array(evenLen);
    let offset = 0;
    for (let i = 0; i < chunks.length && offset < evenLen; i++) {
      const c = chunks[i];
      const take = Math.min(c.byteLength, evenLen - offset);
      out.set(c.subarray(0, take), offset);
      offset += take;
    }
    return out;
  }

  function teardown() {
    capturing = false;
    amplitude = 0.0;
    if (processorNode) {
      try {
        processorNode.disconnect();
      } catch (_) {}
      processorNode.onaudioprocess = null;
      processorNode = null;
    }
    if (muteGain) {
      try {
        muteGain.disconnect();
      } catch (_) {}
      muteGain = null;
    }
    if (sourceNode) {
      try {
        sourceNode.disconnect();
      } catch (_) {}
      sourceNode = null;
    }
    if (mediaStream) {
      try {
        mediaStream.getTracks().forEach((t) => t.stop());
      } catch (_) {}
      mediaStream = null;
    }
    if (audioCtx) {
      try {
        audioCtx.close();
      } catch (_) {}
      audioCtx = null;
    }
  }

  async function start() {
    teardown();
    resetBuffers();

    if (!isSupported()) {
      throw new Error(
        'Microphone capture requires a browser supporting getUserMedia over HTTPS or localhost.'
      );
    }

    mediaStream = await navigator.mediaDevices.getUserMedia({
      audio: {
        channelCount: 1,
        echoCancellation: false,
        noiseSuppression: false,
        autoGainControl: false,
      },
      video: false,
    });

    const AudioCtx = window.AudioContext || window.webkitAudioContext;
    audioCtx = new AudioCtx();
    if (audioCtx.state === 'suspended') {
      await audioCtx.resume();
    }

    const srcRate = audioCtx.sampleRate || 48000;
    const step = srcRate / TARGET_SAMPLE_RATE;

    sourceNode = audioCtx.createMediaStreamSource(mediaStream);
    // ScriptProcessorNode works reliably across all browsers (including Safari & Firefox)
    // without needing separate AudioWorklet module fetches.
    processorNode = audioCtx.createScriptProcessor(4096, 1, 1);
    muteGain = audioCtx.createGain();
    muteGain.gain.value = 0.0;

    capturing = true;

    processorNode.onaudioprocess = function (event) {
      if (!capturing) return;
      const input = event.inputBuffer.getChannelData(0);
      const len = input.length;
      if (len === 0) return;

      let sumSq = 0.0;
      for (let i = 0; i < len; i++) {
        const s = input[i];
        sumSq += s * s;
      }
      const rms = Math.sqrt(sumSq / len);
      amplitude = Math.min(1.0, Math.max(0.0, rms * 4.5));

      if (totalBytes >= MAX_PCM_BYTES) return;

      const maxOutSamples = Math.min(
        Math.ceil(len / step) + 2,
        Math.floor((MAX_PCM_BYTES - totalBytes) / 2)
      );
      if (maxOutSamples <= 0) return;

      const outBytes = new Uint8Array(maxOutSamples * 2);
      const view = new DataView(outBytes.buffer);
      let outIdx = 0;
      let pos = resamplePhase;

      while (pos < len && outIdx < maxOutSamples) {
        const idx = Math.floor(pos);
        const frac = pos - idx;
        const s0 = idx < 0 ? (hasLast ? lastSample : input[0]) : input[idx];
        const s1 = idx + 1 < len ? input[Math.max(0, idx + 1)] : input[len - 1];
        const interp = Math.max(-1.0, Math.min(1.0, s0 + (s1 - s0) * frac));
        const i16 = Math.max(-32768, Math.min(32767, Math.round(interp * 32767)));
        view.setInt16(outIdx * 2, i16, true);
        outIdx++;
        pos += step;
      }

      resamplePhase = pos - len;
      lastSample = input[len - 1];
      hasLast = true;

      if (outIdx > 0) {
        const slice = outBytes.subarray(0, outIdx * 2);
        chunks.push(slice);
        totalBytes += slice.byteLength;
      }
    };

    sourceNode.connect(processorNode);
    processorNode.connect(muteGain);
    muteGain.connect(audioCtx.destination);
    return true;
  }

  function getAmplitude() {
    return capturing ? amplitude : 0.0;
  }

  function snapshot() {
    if (!capturing || totalBytes === 0) return new Uint8Array(0);
    return concatChunks();
  }

  function stop() {
    const result = totalBytes > 0 ? concatChunks() : new Uint8Array(0);
    teardown();
    resetBuffers();
    return result;
  }

  window.saturnWebMic = {
    isSupported,
    start,
    getAmplitude,
    snapshot,
    stop,
  };
})();
