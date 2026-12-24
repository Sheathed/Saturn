import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import '../platform/song_recognition.dart';

extension type _SaturnWebMicBridge(JSObject _) implements JSObject {
  external bool isSupported();
  external JSPromise<JSAny?> start();
  external num getAmplitude();
  external JSUint8Array snapshot();
  external JSUint8Array stop();
}

_SaturnWebMicBridge? _getWebMicBridge() {
  final raw = web.window.getProperty('saturnWebMic'.toJS);
  if (raw == null || raw.isUndefinedOrNull) return null;
  return raw as _SaturnWebMicBridge;
}

/// Web browser 16 kHz mono signed 16-bit LE PCM microphone capture backed by
/// `web/saturn_web_mic.js` (`getUserMedia` + Web Audio API).
class AudioCaptureService {
  static const int sampleRate = 16000;

  bool _capturing = false;

  bool get isCapturing => _capturing;

  static bool get isSupported {
    final bridge = _getWebMicBridge();
    if (bridge == null) return false;
    try {
      return bridge.isSupported();
    } catch (_) {
      return false;
    }
  }

  /// Request browser microphone permission and start capturing 16 kHz mono PCM.
  Future<void> start() async {
    await stop();
    final bridge = _getWebMicBridge();
    if (bridge == null || !bridge.isSupported()) {
      throw const SongRecognitionException(
        'Microphone capture requires a browser supporting getUserMedia over HTTPS or localhost.',
      );
    }
    try {
      await bridge.start().toDart;
      _capturing = true;
    } catch (e) {
      _capturing = false;
      final msg = e.toString();
      if (msg.contains('NotAllowedError') ||
          msg.contains('PermissionDeniedError')) {
        throw const SongRecognitionException(
          'Microphone permission is required to recognize songs.',
        );
      }
      if (msg.contains('NotFoundError')) {
        throw const SongRecognitionException(
          'No microphone input device found.',
        );
      }
      throw SongRecognitionException(
        'Could not access microphone: $msg',
      );
    }
  }

  /// Current normalized microphone amplitude in `[0.0, 1.0]` for UI feedback.
  Future<double> getAmplitude() async {
    if (!_capturing) return 0.0;
    final bridge = _getWebMicBridge();
    if (bridge == null) return 0.0;
    try {
      final raw = bridge.getAmplitude().toDouble();
      return raw.isFinite ? raw.clamp(0.0, 1.0) : 0.0;
    } catch (_) {
      return 0.0;
    }
  }

  /// Returns a snapshot of PCM captured so far without stopping the microphone.
  Future<Uint8List> snapshot() async {
    if (!_capturing) return Uint8List(0);
    final bridge = _getWebMicBridge();
    if (bridge == null) return Uint8List(0);
    try {
      return bridge.snapshot().toDart;
    } catch (_) {
      return Uint8List(0);
    }
  }

  /// Stops capturing and returns the full recorded 16 kHz mono 16-bit LE PCM.
  Future<Uint8List> stop() async {
    final wasCapturing = _capturing;
    _capturing = false;
    if (!wasCapturing) return Uint8List(0);
    final bridge = _getWebMicBridge();
    if (bridge == null) return Uint8List(0);
    try {
      return bridge.stop().toDart;
    } catch (_) {
      return Uint8List(0);
    }
  }
}
