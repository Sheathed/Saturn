package s.s.saturn;

import android.annotation.SuppressLint;
import android.media.AudioFormat;
import android.media.AudioRecord;
import android.media.MediaRecorder;

import java.io.ByteArrayOutputStream;

/**
 * Captures 16 kHz mono 16-bit little-endian PCM microphone audio for song
 * recognition, tracking live RMS amplitude for UI feedback and supporting
 * mid-recording PCM snapshots so recognition can match early.
 */
final class SaturnMicRecorder {
    private static final int SAMPLE_RATE = 16000;
    private static final int MAX_BYTES = SAMPLE_RATE * 2 * 14; // 14s safety cap

    private final Object lock = new Object();
    private AudioRecord recorder;
    private Thread readerThread;
    private ByteArrayOutputStream pcmBuffer;
    private volatile boolean running = false;
    private volatile double amplitude = 0.0;

    @SuppressLint("MissingPermission")
    void start() {
        stop();
        int minBuf = AudioRecord.getMinBufferSize(
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT
        );
        if (minBuf <= 0) {
            minBuf = 4096;
        }
        int bufSize = Math.max(minBuf * 2, 4096);
        AudioRecord ar = new AudioRecord(
                MediaRecorder.AudioSource.MIC,
                SAMPLE_RATE,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                bufSize
        );
        if (ar.getState() != AudioRecord.STATE_INITIALIZED) {
            ar.release();
            throw new IllegalStateException("AudioRecord failed to initialize");
        }

        ByteArrayOutputStream out = new ByteArrayOutputStream(SAMPLE_RATE * 2 * 6);
        synchronized (lock) {
            recorder = ar;
            pcmBuffer = out;
            amplitude = 0.0;
            running = true;
        }
        ar.startRecording();

        Thread t = new Thread(() -> {
            byte[] chunk = new byte[2048];
            while (running) {
                int read = ar.read(chunk, 0, chunk.length);
                if (read > 0) {
                    // Compute normalized RMS amplitude from 16-bit LE samples
                    double sumSq = 0.0;
                    int samples = read / 2;
                    for (int i = 0; i + 1 < read; i += 2) {
                        short s = (short) ((chunk[i] & 0xff) | (chunk[i + 1] << 8));
                        double norm = s / 32768.0;
                        sumSq += norm * norm;
                    }
                    if (samples > 0) {
                        double rms = Math.sqrt(sumSq / samples);
                        amplitude = Math.min(1.0, rms * 4.5);
                    }
                    synchronized (lock) {
                        if (pcmBuffer != null && pcmBuffer.size() < MAX_BYTES) {
                            pcmBuffer.write(chunk, 0, read);
                        }
                    }
                } else if (read < 0) {
                    break;
                }
            }
        }, "SaturnMicRecorder");
        synchronized (lock) {
            readerThread = t;
        }
        t.start();
    }

    byte[] snapshot() {
        synchronized (lock) {
            if (pcmBuffer == null) return new byte[0];
            return pcmBuffer.toByteArray();
        }
    }

    double getAmplitude() {
        return running ? amplitude : 0.0;
    }

    byte[] stop() {
        running = false;
        AudioRecord ar;
        Thread t;
        synchronized (lock) {
            ar = recorder;
            t = readerThread;
            recorder = null;
            readerThread = null;
        }
        if (ar != null) {
            try {
                if (ar.getRecordingState() == AudioRecord.RECORDSTATE_RECORDING) {
                    ar.stop();
                }
            } catch (Throwable ignored) {}
            try {
                ar.release();
            } catch (Throwable ignored) {}
        }
        if (t != null) {
            try {
                t.join(500);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
        amplitude = 0.0;
        synchronized (lock) {
            byte[] data = pcmBuffer != null ? pcmBuffer.toByteArray() : new byte[0];
            pcmBuffer = null;
            return data;
        }
    }
}
