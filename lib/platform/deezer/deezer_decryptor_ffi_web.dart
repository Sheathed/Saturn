import 'dart:typed_data';

bool tryDecryptDeezerFileNative(
  List<int> key,
  String inputFilename,
  String outputFilename,
) => false;

Uint8List decryptDeezerChunkNative(List<int> key, List<int> data) {
  throw UnsupportedError(
    'Client-side Deezer chunk decryption is handled by saturn_web_server on Web',
  );
}
