/// Fallback stub for unsupported platforms.
class PlatformJsRuntime {
  Future<String> eval(String code) async {
    throw UnsupportedError('No JavaScript runtime available on this platform');
  }

  Future<void> reset() async {}

  Future<void> close() async {}
}
