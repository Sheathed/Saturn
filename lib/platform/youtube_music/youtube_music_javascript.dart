import 'dart:async';
import 'dart:convert';

import 'package:youtube_explode_dart/js_challenge.dart';

import 'js_runtime_bridge.dart';

/// Runs YouTube signature and `n`-parameter challenges in Saturn's embedded
/// QuickJS-NG runtime (via `saturn_audio_core` FFI on native platforms) or the
/// browser's JS engine on Web — replacing the heavyweight offscreen WebView.
class YouTubeMusicSignatureSolver extends BaseEJSSolver {
  YouTubeMusicSignatureSolver({this.executeOnRootIsolate});

  /// Optional legacy executor hook for callers running on background isolates.
  /// Kept for API compatibility; native QuickJS-NG runs on any isolate.
  final Future<String> Function(String jsCode)? executeOnRootIsolate;
  final _runtime = PlatformJsRuntime();
  Future<void>? _ready;

  Future<void> _initialize() async {
    final modules = await EJSBuilder.getJSModules().timeout(
      const Duration(seconds: 20),
    );
    final encodedModules = jsonEncode(modules);
    final initialized = await _runtime.eval('''
(function(source) {
  // Isolate player globals so generated code never mutates host globals
  // (e.g. globalThis.location on Web).
  const NativeFunction = globalThis.Function;
  const realGlobal = globalThis;
  const globals = new Proxy(Object.create(null), {
    get(target, key) {
      if (key in target) return target[key];
      const value = realGlobal[key];
      return typeof value === 'function' &&
          !Object.prototype.hasOwnProperty.call(value, 'prototype')
        ? value.bind(realGlobal) : value;
    },
    set(target, key, value) { target[key] = value; return true; }
  });
  globals.document = Object.create(null);
  globals.navigator = Object.create(null);
  globals.location = new URL('https://www.youtube.com/watch?v=yt-dlp-wins');
  globals.XMLHttpRequest = {prototype: {}};
  globals.window = globals.self = globals.globalThis = globals;
  function PlayerFunction(...parts) {
    const compiled = NativeFunction(
      'globalThis', 'window', 'self', 'document', 'navigator', 'location',
      'XMLHttpRequest', 'Function', ...parts);
    return function(...args) {
      return compiled.call(globals, globals, globals, globals,
        globals.document, globals.navigator, globals.location,
        globals.XMLHttpRequest, PlayerFunction, ...args);
    };
  }
  globals.Function = PlayerFunction;
  globalThis.saturnSolveYouTube = NativeFunction(
    'Function', source + '\\nreturn jsc;')(PlayerFunction);
  return typeof globalThis.saturnSolveYouTube === 'function' ? 'true' : 'false';
})($encodedModules);
''');
    if (initialized != 'true') {
      throw StateError('YouTube JavaScript solver failed to initialize');
    }
  }

  @override
  Future<String> executeJavaScript(String jsCode) async {
    final rootExecutor = executeOnRootIsolate;
    if (rootExecutor != null) return rootExecutor(jsCode);

    final pending = _ready ??= _initialize();
    try {
      await pending;
    } catch (_) {
      if (identical(_ready, pending)) _ready = null;
      rethrow;
    }
    try {
      final encodedCode = jsonEncode(jsCode);
      final result = await _runtime.eval(
        '(function(source) { return (function(jsc) { return eval(source); })(globalThis.saturnSolveYouTube); })($encodedCode);',
      );
      if (result.isEmpty) {
        throw StateError('Invalid YouTube signature result');
      }
      return result;
    } catch (error) {
      _ready = null;
      await _runtime.reset();
      final message = error
          .toString()
          .replaceAll(RegExp(r'https?://[^\s]+'), '[URL]')
          .replaceAll(RegExp(r'[A-Za-z0-9_\-=/+]{64,}'), '[data]');
      throw StateError(
        'Signature JavaScript error: '
        '${message.length > 240 ? message.substring(0, 240) : message}',
      );
    }
  }

  @override
  void dispose() {
    unawaited(_runtime.close());
    super.dispose();
  }
}
