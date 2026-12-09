import 'dart:js_interop';

@JS('eval')
external JSAny? _jsEval(JSString code);

/// Browser JavaScript runtime for Flutter Web.
///
/// The browser already runs a JIT JS engine (V8/SpiderMonkey/JSC), so both
/// preprocessing and solving execute directly in-process.
class PlatformJsRuntime {
  bool _closed = false;

  Future<String> eval(String code) async {
    if (_closed) throw StateError('JavaScript runtime is closed');
    final result = _jsEval(code.toJS);
    if (result == null) return '';
    return result.dartify()?.toString() ?? '';
  }

  Future<String?> evalHeavyJit(String modules, String jsCode) async => null;

  Future<String?> loadCachedPreprocessedPlayer(String playerUrl) async => null;

  Future<void> saveCachedPreprocessedPlayer(
    String playerUrl,
    String preprocessed,
  ) async {}

  Future<void> reset() async {
    try {
      _jsEval('delete globalThis.saturnSolveYouTube;'.toJS);
    } catch (_) {}
  }

  Future<void> close() async {
    _closed = true;
    await reset();
  }
}
