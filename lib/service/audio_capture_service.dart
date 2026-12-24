import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:universal_io/io.dart';

import '../platform/song_recognition.dart';

/// Cross-platform 16 kHz mono signed 16-bit LE PCM microphone capture for
/// song recognition.
class AudioCaptureService {
  static const _micChannel = MethodChannel('s.s.saturn/mic_capture');
  static const int sampleRate = 16000;

  Process? _linuxProcess;
  StreamSubscription<List<int>>? _linuxSub;
  final BytesBuilder _linuxBuffer = BytesBuilder(copy: false);
  double _linuxAmplitude = 0.0;
  bool _capturing = false;

  bool get isCapturing => _capturing;

  static bool get isSupported {
    if (kIsWeb) return false;
    return Platform.isAndroid || Platform.isLinux;
  }

  /// Request microphone permission (on mobile) and begin capturing 16 kHz mono PCM.
  Future<void> start() async {
    await stop();
    if (kIsWeb) {
      throw const SongRecognitionException(
        'Microphone song recognition is not supported in the web browser yet.',
      );
    }

    if (Platform.isAndroid) {
      final status = await Permission.microphone.request();
      if (!status.isGranted) {
        throw const SongRecognitionException(
          'Microphone permission is required to recognize songs.',
        );
      }
      try {
        await _micChannel.invokeMethod('start');
        _capturing = true;
        return;
      } on PlatformException catch (e) {
        throw SongRecognitionException(
          e.message ?? 'Could not access microphone.',
        );
      }
    }

    if (Platform.isLinux) {
      _linuxBuffer.clear();
      _linuxAmplitude = 0.0;
      const candidates = <(String, List<String>)>[
        ('pw-record', ['--format=s16', '--rate=16000', '--channels=1', '-']),
        ('parec', ['--format=s16le', '--rate=16000', '--channels=1']),
        ('arecord', ['-q', '-f', 'S16_LE', '-r', '16000', '-c', '1', '-t', 'raw', '-']),
      ];

      Process? proc;
      for (final (cmd, args) in candidates) {
        try {
          proc = await Process.start(cmd, args);
          break;
        } catch (_) {}
      }
      if (proc == null) {
        throw const SongRecognitionException(
          'No Linux audio recorder found (install pipewire, pulseaudio-utils, or alsa-utils).',
        );
      }
      _linuxProcess = proc;
      _capturing = true;
      const maxBytes = sampleRate * 2 * 14;
      _linuxSub = proc.stdout.listen((chunk) {
        if (!_capturing || chunk.isEmpty) return;
        if (_linuxBuffer.length < maxBytes) {
          _linuxBuffer.add(chunk);
        }
        double sumSq = 0.0;
        final samples = chunk.length ~/ 2;
        for (int i = 0; i + 1 < chunk.length; i += 2) {
          int s = (chunk[i] & 0xff) | ((chunk[i + 1] & 0xff) << 8);
          if (s >= 0x8000) s -= 0x10000;
          final norm = s / 32768.0;
          sumSq += norm * norm;
        }
        if (samples > 0) {
          _linuxAmplitude = (math.sqrt(sumSq / samples) * 4.5).clamp(0.0, 1.0);
        }
      });
      return;
    }

    throw const SongRecognitionException(
      'Microphone song recognition is not supported on this platform yet.',
    );
  }

  /// Current normalized microphone amplitude in `[0.0, 1.0]` for UI feedback.
  Future<double> getAmplitude() async {
    if (!_capturing) return 0.0;
    if (Platform.isAndroid) {
      try {
        final raw = await _micChannel.invokeMethod<dynamic>('getAmplitude');
        if (raw is num && raw.isFinite) return raw.toDouble().clamp(0.0, 1.0);
      } catch (_) {}
      return 0.0;
    }
    if (Platform.isLinux) {
      return _linuxAmplitude;
    }
    return 0.0;
  }

  /// Returns a snapshot of PCM captured so far without stopping the microphone.
  Future<Uint8List> snapshot() async {
    if (!_capturing) return Uint8List(0);
    if (Platform.isAndroid) {
      try {
        final raw = await _micChannel.invokeMethod<Uint8List>('snapshot');
        return raw ?? Uint8List(0);
      } catch (_) {
        return Uint8List(0);
      }
    }
    if (Platform.isLinux) {
      final bytes = _linuxBuffer.toBytes();
      final evenLen = bytes.length & ~1;
      return evenLen == bytes.length ? bytes : bytes.sublist(0, evenLen);
    }
    return Uint8List(0);
  }

  /// Stops capturing and returns the full recorded 16 kHz mono 16-bit LE PCM.
  Future<Uint8List> stop() async {
    final wasCapturing = _capturing;
    _capturing = false;
    if (Platform.isAndroid) {
      if (!wasCapturing) return Uint8List(0);
      try {
        final raw = await _micChannel.invokeMethod<Uint8List>('stop');
        return raw ?? Uint8List(0);
      } catch (_) {
        return Uint8List(0);
      }
    }
    if (Platform.isLinux) {
      await _linuxSub?.cancel();
      _linuxSub = null;
      _linuxProcess?.kill();
      _linuxProcess = null;
      _linuxAmplitude = 0.0;
      final bytes = _linuxBuffer.takeBytes();
      final evenLen = bytes.length & ~1;
      return evenLen == bytes.length ? bytes : bytes.sublist(0, evenLen);
    }
    return Uint8List(0);
  }
}
