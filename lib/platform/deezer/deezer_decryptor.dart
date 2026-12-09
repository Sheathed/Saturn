import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';

import '../../service/audio_engine/saturn_audio_core_ffi.dart';

class DeezerDecryptor {
  /// Decrypts a Deezer file by decrypting every 3rd 2048-byte chunk using
  /// native Rust Blowfish-CBC (`saturn_audio_core`), eliminating `dart_blowfish`.
  static Future<void> decryptFile(
    String trackId,
    String inputFilename,
    String outputFilename,
  ) async {
    final key = await getKey(trackId);
    final ffi = SaturnAudioCoreFfi.tryLoad();
    if (ffi != null) {
      final ok = ffi.decryptDeezerFile(key, inputFilename, outputFilename);
      if (ok) return;
    }

    // Fallback streaming path using chunk decryptor if direct file call unavailable
    final inputFile = File(inputFilename);
    final outputFile = File(outputFilename);
    final inputStream = inputFile.openRead();
    final outputSink = outputFile.openWrite();

    final buffer = <int>[];
    int chunkCounter = 0;
    final decryptor = DeezerChunkDecryptor(key);

    await for (final chunk in inputStream) {
      buffer.addAll(chunk);
      while (buffer.length >= 2048) {
        final chunkData = buffer.sublist(0, 2048);
        buffer.removeRange(0, 2048);
        if (chunkCounter % 3 == 0) {
          outputSink.add(decryptor.decrypt(chunkData));
        } else {
          outputSink.add(chunkData);
        }
        chunkCounter++;
      }
    }

    if (buffer.isNotEmpty) {
      outputSink.add(buffer);
    }
    await outputSink.close();
  }

  /// Converts a byte array to a hexadecimal string.
  static String bytesToHex(List<int> bytes) {
    return bytes
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join('')
        .toUpperCase();
  }

  static String? _cachedSecret;

  static Future<String> _fetchSecret() async {
    if (_cachedSecret != null) return _cachedSecret!;

    try {
      final htmlClient = HttpClient();
      final htmlReq = await htmlClient.getUrl(
        Uri.parse('https://www.deezer.com/en/channels/explore'),
      );
      final htmlRes = await htmlReq.close();
      final htmlStr = await htmlRes.transform(utf8.decoder).join();

      final jsUrlMatch = RegExp(
        r'src="([^"]*app-web[^"]*)"',
      ).firstMatch(htmlStr);
      if (jsUrlMatch == null) throw Exception('Could not find app-web.js url');

      String jsUrl = jsUrlMatch.group(1)!;
      if (!jsUrl.startsWith('http')) {
        jsUrl = 'https:${jsUrl.startsWith('//') ? jsUrl : '//$jsUrl'}';
      }

      final jsReq = await htmlClient.getUrl(Uri.parse(jsUrl));
      final jsRes = await jsReq.close();
      final jsStr = await jsRes.transform(utf8.decoder).join();

      final hexRegex = RegExp(
        r'%5B0x[0-9a-fA-F]{1,2}(?:%2C0x[0-9a-fA-F]{1,2}){7}%5D',
      );
      final matches = hexRegex.allMatches(jsStr).toList();

      if (matches.length < 2) {
        throw Exception('Could not find enough arrays in app-web.js');
      }

      final List<int> combinedHex = [];
      for (int i = 0; i < 2; i++) {
        final matchStr = matches[i].group(0)!;
        final decoded = Uri.decodeComponent(matchStr);
        final hexValues =
            decoded.replaceAll('[', '').replaceAll(']', '').split(',');
        for (final hex in hexValues) {
          combinedHex.add(
            int.parse(hex.trim().replaceFirst('0x', ''), radix: 16),
          );
        }
      }

      if (combinedHex.length != 16) {
        throw Exception('Invalid array length extracted');
      }

      const unscrambleIdx = [
        7,
        15,
        6,
        14,
        5,
        13,
        4,
        12,
        3,
        11,
        2,
        10,
        1,
        9,
        0,
        8,
      ];
      final unscrambled = List<int>.filled(16, 0);
      for (int i = 0; i < 16; i++) {
        unscrambled[i] = combinedHex[unscrambleIdx[i]];
      }

      _cachedSecret = String.fromCharCodes(unscrambled);
    } catch (_) {
      _cachedSecret = utf8.decode(base64.decode('ZzRlbDU4d2MwenZmOW5hMQ=='));
    }
    return _cachedSecret!;
  }

  /// Generates the 16-byte Deezer track decryption key.
  static Future<List<int>> getKey(String id) async {
    final secretStr = await _fetchSecret();
    final md5Hash = md5.convert(utf8.encode(id));
    final idmd5 = bytesToHex(md5Hash.bytes).toLowerCase();

    final keyBuffer = StringBuffer();
    for (int i = 0; i < 16; i++) {
      final s0 = idmd5.codeUnitAt(i);
      final s1 = idmd5.codeUnitAt(i + 16);
      final s2 = secretStr.codeUnitAt(i);
      keyBuffer.writeCharCode(s0 ^ s1 ^ s2);
    }

    return utf8.encode(keyBuffer.toString());
  }

  /// Decrypts a 2048-byte chunk using native Rust Blowfish-CBC.
  static List<int> decryptChunk(List<int> key, List<int> data) {
    return DeezerChunkDecryptor(key).decrypt(data);
  }
}

/// Native Rust Blowfish-CBC stripe decryptor wrapper.
class DeezerChunkDecryptor {
  final List<int> _key;

  DeezerChunkDecryptor(List<int> key) : _key = List<int>.unmodifiable(key);

  Uint8List decrypt(List<int> data) {
    final ffi = SaturnAudioCoreFfi.tryLoad();
    if (ffi == null) {
      throw StateError(
        'saturn_audio_core native library is required for Deezer decryption',
      );
    }
    return ffi.decryptDeezerChunk(_key, data);
  }
}
