import 'dart:typed_data';

import 'package:youtube_explode_dart/js_challenge.dart';

/// Fallback stub for unsupported platforms.
class PlatformJsRuntime {
  Future<String> eval(String code) async {
    throw UnsupportedError('No JavaScript runtime available on this platform');
  }

  Future<String> initModules(String modules) => eval(modules);

  Future<String> evalWrapped(String jsCode) => eval(jsCode);

  Future<String> buildJSCall(
    String playerScript,
    Map<JSChallengeType, List<String>> requests, {
    required bool isPreprocessed,
  }) async {
    throw UnsupportedError('No JavaScript runtime available on this platform');
  }

  Future<Map<String, dynamic>> decodeJsonObject(String raw) async {
    throw UnsupportedError('No JavaScript runtime available on this platform');
  }

  Future<String> decodeUtf8(Uint8List bytes) async {
    throw UnsupportedError('No JavaScript runtime available on this platform');
  }

  /// Runs a one-shot heavy AST preprocessing script in a JIT engine when
  /// available, returning `null` to fall back to [eval].
  Future<String?> evalHeavyJit(String modules, String jsCode) async => null;

  Future<String?> loadCachedPreprocessedPlayer(String playerUrl) async => null;

  Future<void> saveCachedPreprocessedPlayer(
    String playerUrl,
    String preprocessed,
  ) async {}

  Future<void> reset() async {}

  Future<void> close() async {}
}
