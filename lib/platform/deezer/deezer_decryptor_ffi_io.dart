import 'dart:typed_data';

import '../../service/audio_engine/saturn_audio_core_ffi.dart';

bool tryDecryptDeezerFileNative(
  List<int> key,
  String inputFilename,
  String outputFilename,
) {
  final ffi = SaturnAudioCoreFfi.tryLoad();
  if (ffi == null) return false;
  return ffi.decryptBlowfishStripeFile(key, inputFilename, outputFilename);
}

Uint8List decryptDeezerChunkNative(List<int> key, List<int> data) {
  final ffi = SaturnAudioCoreFfi.tryLoad();
  if (ffi == null) {
    throw StateError(
      'saturn_audio_core native library is required for Deezer decryption',
    );
  }
  return ffi.decryptBlowfishStripe(key, data);
}
