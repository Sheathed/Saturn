import 'dart:typed_data';

import '../platform/song_recognition.dart';

/// Web stub for [AudioCaptureService] — song recognition is disabled on Web.
class AudioCaptureService {
  static const int sampleRate = 16000;

  bool get isCapturing => false;

  static bool get isSupported => false;

  Future<void> start() async {
    throw const SongRecognitionException(
      'Song recognition is not supported on Web.',
    );
  }

  Future<double> getAmplitude() async => 0.0;

  Future<Uint8List> snapshot() async => Uint8List(0);

  Future<Uint8List> stop() async => Uint8List(0);
}
