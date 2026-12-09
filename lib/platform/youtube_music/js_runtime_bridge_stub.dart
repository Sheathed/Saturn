/// Fallback stub for unsupported platforms.
class PlatformJsRuntime {
  Future<String> eval(String code) async {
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
