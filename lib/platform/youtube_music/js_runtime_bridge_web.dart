import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;
import 'package:youtube_explode_dart/js_challenge.dart';

import '../../utils/web_backend.dart';

/// Off-main-thread Web Worker JavaScript runtime for Flutter Web.
///
/// Running YouTube's ~3 MB `base.js` AST preprocessing in a dedicated Web Worker
/// keeps Flutter Web's UI thread completely responsive (0 ms freeze) while still
/// executing at full browser JIT speed (~400 ms once, ~2 ms thereafter).
class PlatformJsRuntime {
  static const String _cacheKey = 'ytm_ejs_preprocessed_v1';

  web.Worker? _worker;
  String? _workerBlobUrl;
  int _nextId = 1;
  final Map<int, Completer<String>> _pending = {};
  bool _closed = false;

  web.Worker _ensureWorker() {
    if (_closed) throw StateError('JavaScript runtime is closed');
    final existing = _worker;
    if (existing != null) return existing;

    const workerScript = r'''
self.onmessage = function(event) {
  const data = event.data;
  const id = data && data.id;
  const code = data && data.code;
  try {
    const result = (0, eval)(code);
    self.postMessage({
      id: id,
      ok: true,
      result: result == null ? '' : String(result),
    });
  } catch (err) {
    self.postMessage({
      id: id,
      ok: false,
      error: (err && (err.stack || err.message)) ? String(err.stack || err.message) : String(err),
    });
  }
};
''';

    final blob = web.Blob(
      <JSAny>[workerScript.toJS].toJS,
      web.BlobPropertyBag(type: 'application/javascript'),
    );
    final url = web.URL.createObjectURL(blob);
    final worker = web.Worker(url.toJS);

    worker.onmessage = ((web.MessageEvent event) {
      final raw = event.data.dartify();
      if (raw is! Map) return;
      final id = (raw['id'] as num?)?.toInt();
      if (id == null) return;
      final completer = _pending.remove(id);
      if (completer == null || completer.isCompleted) return;
      if (raw['ok'] == true) {
        completer.complete(raw['result']?.toString() ?? '');
      } else {
        completer.completeError(
          StateError(raw['error']?.toString() ?? 'Worker JS error'),
        );
      }
    }).toJS;

    worker.onerror = ((web.Event event) {
      final err = StateError('YouTube JS Web Worker failed');
      final pending = Map<int, Completer<String>>.from(_pending);
      _pending.clear();
      for (final c in pending.values) {
        if (!c.isCompleted) c.completeError(err);
      }
      _terminateWorker();
    }).toJS;

    _workerBlobUrl = url;
    _worker = worker;
    return worker;
  }

  void _terminateWorker() {
    final w = _worker;
    _worker = null;
    if (w != null) {
      try {
        w.terminate();
      } catch (_) {}
    }
    final url = _workerBlobUrl;
    _workerBlobUrl = null;
    if (url != null) {
      try {
        web.URL.revokeObjectURL(url);
      } catch (_) {}
    }
  }

  Future<String> eval(String code) async {
    final worker = _ensureWorker();
    final id = _nextId++;
    final completer = Completer<String>();
    _pending[id] = completer;

    final payload = <String, Object>{'id': id, 'code': code}.jsify();
    worker.postMessage(payload);

    return completer.future.timeout(
      const Duration(seconds: 25),
      onTimeout: () {
        _pending.remove(id);
        _terminateWorker();
        throw TimeoutException('YouTube JS Web Worker timed out');
      },
    );
  }

  Future<String> initModules(String modules) {
    final encodedModules = jsonEncode(modules);
    return eval('''
(function(source) {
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
  }

  Future<String> evalWrapped(String jsCode) {
    final encoded = jsonEncode(jsCode);
    return eval(
      '(function(source) { return (function(jsc) { return eval(source); })(globalThis.saturnSolveYouTube); })($encoded);',
    );
  }

  Future<String> buildJSCall(
    String playerScript,
    Map<JSChallengeType, List<String>> requests, {
    required bool isPreprocessed,
  }) async => EJSBuilder.buildJSCall(
    playerScript,
    requests,
    isPreprocessed: isPreprocessed,
  );

  Future<Map<String, dynamic>> decodeJsonObject(String raw) async =>
      jsonDecode(raw) as Map<String, dynamic>;

  Future<String> decodeUtf8(Uint8List bytes) async => utf8.decode(bytes);

  /// On Web, the Worker itself already runs at full browser JIT speed.
  Future<String?> evalHeavyJit(String modules, String jsCode) async => null;

  Future<String?> loadCachedPreprocessedPlayer(String playerUrl) async {
    try {
      final raw = WebBackend.readState(_cacheKey);
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['playerUrl'] == playerUrl) {
        final preprocessed = decoded['preprocessed'];
        if (preprocessed is String && preprocessed.isNotEmpty) {
          return preprocessed;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> saveCachedPreprocessedPlayer(
    String playerUrl,
    String preprocessed,
  ) async {
    try {
      await WebBackend.writeState(
        _cacheKey,
        jsonEncode({'playerUrl': playerUrl, 'preprocessed': preprocessed}),
      );
    } catch (_) {}
  }

  Future<void> reset() async {
    final pending = Map<int, Completer<String>>.from(_pending);
    _pending.clear();
    for (final c in pending.values) {
      if (!c.isCompleted) {
        c.completeError(StateError('JavaScript runtime reset'));
      }
    }
    _terminateWorker();
  }

  Future<void> close() async {
    _closed = true;
    await reset();
  }
}
