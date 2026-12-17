import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;
import 'package:universal_io/io.dart';
import 'package:youtube_explode_dart/js_challenge.dart';

import '../../utils/web_backend.dart';
import 'js_runtime_bridge.dart';

Future<String> _buildJavaScriptCallOffThread(
  String playerScript,
  Map<JSChallengeType, List<String>> requests,
  bool isPreprocessed,
) async {
  if (kIsWeb) {
    return EJSBuilder.buildJSCall(
      playerScript,
      requests,
      isPreprocessed: isPreprocessed,
    );
  }
  // Avoid isolate startup/transfer overhead for the small cached solver.
  // The cold YouTube player script is several MB and is the expensive case.
  if (playerScript.length < 64 * 1024) {
    return EJSBuilder.buildJSCall(
      playerScript,
      requests,
      isPreprocessed: isPreprocessed,
    );
  }
  final sendableRequests = <String, List<String>>{
    for (final entry in requests.entries) entry.key.name: entry.value,
  };
  try {
    return await Isolate.run(() {
      final workerRequests = <JSChallengeType, List<String>>{
        for (final entry in sendableRequests.entries)
          JSChallengeType.values.byName(entry.key): entry.value,
      };
      return EJSBuilder.buildJSCall(
        playerScript,
        workerRequests,
        isPreprocessed: isPreprocessed,
      );
    });
  } catch (_) {
    // Preserve stream resolution if the worker isolate cannot be started.
    return EJSBuilder.buildJSCall(
      playerScript,
      requests,
      isPreprocessed: isPreprocessed,
    );
  }
}

Future<Map<String, dynamic>> _decodeJavaScriptResultOffThread(
  String resultJson,
) async {
  if (kIsWeb) return jsonDecode(resultJson) as Map<String, dynamic>;
  if (resultJson.length < 64 * 1024) {
    return jsonDecode(resultJson) as Map<String, dynamic>;
  }
  try {
    return await Isolate.run(
      () => jsonDecode(resultJson) as Map<String, dynamic>,
    );
  } catch (_) {
    // Result parsing is an optimization; keep the original solve path usable.
    return jsonDecode(resultJson) as Map<String, dynamic>;
  }
}

Future<String> _jsonEncodeOffThread(String source) async {
  if (kIsWeb || source.length < 64 * 1024) return jsonEncode(source);
  try {
    return await Isolate.run(() => jsonEncode(source));
  } catch (_) {
    // Keep the original Rust QuickJS execution path available on failure.
    return jsonEncode(source);
  }
}

Future<String> _decodePlayerScriptOffThread(Uint8List bytes) async {
  if (kIsWeb || bytes.length < 256 * 1024) return utf8.decode(bytes);
  try {
    return await Isolate.run(() => utf8.decode(bytes));
  } catch (_) {
    return utf8.decode(bytes);
  }
}

bool _hasCompleteChallengeResults(
  Map<String, dynamic> data,
  Map<JSChallengeType, List<String>> requests,
) {
  if (data['type'] != 'result') return false;
  final responses = data['responses'];
  if (responses is! List) return false;
  final expected = requests.values.fold<int>(
    0,
    (n, values) => n + values.length,
  );
  var solved = 0;
  for (final response in responses) {
    if (response is! Map || response['type'] != 'result') return false;
    final responseData = response['data'];
    if (responseData is! Map) return false;
    for (final value in responseData.values) {
      if (value is! String || value.isEmpty) return false;
      solved++;
    }
  }
  return solved == expected;
}

/// Solves YouTube signature and `n`-parameter challenges using Saturn's embedded
/// QuickJS-NG runtime (via `saturn_audio_core` FFI on native platforms) or the
/// browser's JS engine on Web.
///
/// The large `base.js` preprocessing pass runs in native QuickJS-NG first on
/// mobile, with the one-shot WebView JIT retained as a compatibility fallback.
/// Its extracted `preprocessed_player` is cached per `playerUrl`, so later
/// challenge solves stay in the fast QuickJS-NG path.
class YouTubeMusicSignatureSolver extends BaseEJSSolver {
  YouTubeMusicSignatureSolver({this.executeOnRootIsolate});

  /// Optional legacy executor hook for callers running on background isolates.
  final Future<String> Function(String jsCode)? executeOnRootIsolate;
  final _runtime = PlatformJsRuntime();
  final _memPreprocessed = <String, String>{};
  final _memPlayer = <String, String>{};
  final _memSigCache = <(String, String, JSChallengeType), String>{};
  Future<void>? _ready;
  Timer? _idleDisposeTimer;

  void _touchIdleTimer() {
    _idleDisposeTimer?.cancel();
    _idleDisposeTimer = Timer(const Duration(minutes: 3), () {
      _ready = null;
      _memPreprocessed.clear();
      _memPlayer.clear();
      if (_memSigCache.length > 256) {
        _memSigCache.clear();
      }
      unawaited(_runtime.close());
    });
  }

  Future<void> _initialize() async {
    final modules = await EJSBuilder.getJSModules().timeout(
      const Duration(seconds: 20),
    );
    final encodedModules = await _jsonEncodeOffThread(modules);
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
  Future<Map<String, String?>> solveBulk(
    String playerUrl,
    Map<JSChallengeType, List<String>> requests,
  ) async {
    final uncachedRequests = <JSChallengeType, List<String>>{};
    final cachedResults = <String, String?>{};

    for (final entry in requests.entries) {
      final type = entry.key;
      final uncached = <String>[];
      for (final challenge in entry.value) {
        final key = (playerUrl, challenge, type);
        if (_memSigCache.containsKey(key)) {
          cachedResults[challenge] = _memSigCache[key]!;
        } else {
          uncached.add(challenge);
        }
      }
      if (uncached.isNotEmpty) {
        uncachedRequests[type] = uncached;
      }
    }

    if (uncachedRequests.isEmpty) {
      return cachedResults;
    }

    // 1. Check in-memory and disk-persisted preprocessed player cache first.
    var preprocessed = _memPreprocessed[playerUrl];
    if (preprocessed == null) {
      preprocessed = await _runtime.loadCachedPreprocessedPlayer(playerUrl);
      if (preprocessed != null) {
        _memPreprocessed[playerUrl] = preprocessed;
      }
    }

    late String resultJson;
    String? coldStartJsCall;
    String? coldStartModules;
    var quickJsFirst = false;
    if (preprocessed != null) {
      // Fast path: run tiny preprocessed solver directly in QuickJS-NG (~5 ms).
      final jsCall = await _buildJavaScriptCallOffThread(
        preprocessed,
        uncachedRequests,
        true,
      );
      resultJson = await executeJavaScript(jsCall);
    } else {
      // Rare path (once per playerUrl rotation): preprocess 3 MB base.js.
      var playerScript = _memPlayer[playerUrl];
      if (playerScript == null) {
        final targetUri = Uri.parse(playerUrl);
        final fetchUri = kIsWeb ? WebBackend.proxyUri(targetUri) : targetUri;
        final resp = await http.get(fetchUri);
        final playerBytes = resp.bodyBytes;
        if (resp.statusCode != 200 || playerBytes.isEmpty) {
          throw StateError(
            'Failed to fetch YouTube player script (HTTP ${resp.statusCode})',
          );
        }
        playerScript = _memPlayer[playerUrl] =
            await _decodePlayerScriptOffThread(playerBytes);
      }
      final jsCall = await _buildJavaScriptCallOffThread(
        playerScript,
        uncachedRequests,
        false,
      );
      final modules = await EJSBuilder.getJSModules().timeout(
        const Duration(seconds: 20),
      );
      coldStartJsCall = jsCall;
      coldStartModules = modules;
      quickJsFirst = !kIsWeb && (Platform.isAndroid || Platform.isIOS);
      if (quickJsFirst) {
        try {
          resultJson = await executeJavaScript(jsCall);
        } catch (_) {
          final fallback = await _runtime.evalHeavyJit(modules, jsCall);
          if (fallback == null || fallback.isEmpty) rethrow;
          resultJson = fallback;
        }
      } else {
        final jitResult = await _runtime.evalHeavyJit(modules, jsCall);
        resultJson = (jitResult != null && jitResult.isNotEmpty)
            ? jitResult
            : await executeJavaScript(jsCall);
      }
    }

    var data = await _decodeJavaScriptResultOffThread(resultJson);
    if (preprocessed == null &&
        quickJsFirst &&
        !_hasCompleteChallengeResults(data, uncachedRequests)) {
      final modules = coldStartModules!;
      final jsCall = coldStartJsCall!;
      final fallback = await _runtime.evalHeavyJit(modules, jsCall);
      if (fallback != null && fallback.isNotEmpty) {
        resultJson = fallback;
        data = await _decodeJavaScriptResultOffThread(resultJson);
      }
    }
    if (data['type'] != 'result') {
      throw StateError('Unexpected EJS response type: ${data['type']}');
    }

    final extracted = data['preprocessed_player'];
    if (extracted is String && extracted.isNotEmpty) {
      _memPreprocessed[playerUrl] = extracted;
      // Release the ~3 MB raw base.js string once preprocessed_player is cached.
      _memPlayer.remove(playerUrl);
      unawaited(_runtime.saveCachedPreprocessedPlayer(playerUrl, extracted));
    }

    final responses = data['responses'] as List;
    for (final response in responses) {
      if (response['type'] != 'result') {
        throw StateError(
          'Unexpected EJS item response type: ${response['type']}',
        );
      }
      final responseData = response['data'] as Map<String, dynamic>;
      for (final entry in responseData.entries) {
        final challenge = entry.key;
        final decoded = entry.value as String?;
        JSChallengeType? challengeType;
        for (final typeEntry in uncachedRequests.entries) {
          if (typeEntry.value.contains(challenge)) {
            challengeType = typeEntry.key;
            break;
          }
        }
        if (challengeType != null) {
          final key = (playerUrl, challenge, challengeType);
          if (decoded != null) {
            _memSigCache[key] = decoded;
            cachedResults[challenge] = decoded;
          } else {
            cachedResults[challenge] = null;
          }
        }
      }
    }

    return cachedResults;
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
      final encodedCode = await _jsonEncodeOffThread(jsCode);
      final result = await _runtime.eval(
        '(function(source) { return (function(jsc) { return eval(source); })(globalThis.saturnSolveYouTube); })($encodedCode);',
      );
      if (result.isEmpty) {
        throw StateError('Invalid YouTube signature result');
      }
      _touchIdleTimer();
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
    _idleDisposeTimer?.cancel();
    _idleDisposeTimer = null;
    _memPreprocessed.clear();
    _memPlayer.clear();
    unawaited(_runtime.close());
    super.dispose();
  }
}
