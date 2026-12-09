import 'dart:js_interop';

@JS('eval')
external JSAny? _jsEval(JSString code);

/// Browser JavaScript runtime for Flutter Web.
///
/// Evaluates solver scripts directly in the browser's JS engine inside an
/// isolated scope without spawning a WebView.
class PlatformJsRuntime {
  bool _closed = false;

  Future<String> eval(String code) async {
    if (_closed) throw StateError('JavaScript runtime is closed');
    final result = _jsEval(code.toJS);
    if (result == null) return '';
    return result.dartify()?.toString() ?? '';
  }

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
