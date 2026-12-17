import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;
import 'package:universal_io/io.dart';
import 'package:youtube_explode_dart/js_challenge.dart';

import '../../utils/web_backend.dart';
import 'js_runtime_bridge.dart';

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
    final initialized = await _runtime.initModules(modules);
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
      // Fast path: run tiny preprocessed solver directly in QuickJS-NG (~5 ms)
      // on the persistent background worker isolate (0 ms UI-thread work).
      final jsCall = await _runtime.buildJSCall(
        preprocessed,
        uncachedRequests,
        isPreprocessed: true,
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
        playerScript = _memPlayer[playerUrl] = await _runtime.decodeUtf8(
          playerBytes,
        );
      }
      final jsCall = await _runtime.buildJSCall(
        playerScript,
        uncachedRequests,
        isPreprocessed: false,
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

    var data = await _runtime.decodeJsonObject(resultJson);
    if (preprocessed == null &&
        quickJsFirst &&
        !_hasCompleteChallengeResults(data, uncachedRequests)) {
      final modules = coldStartModules!;
      final jsCall = coldStartJsCall!;
      final fallback = await _runtime.evalHeavyJit(modules, jsCall);
      if (fallback != null && fallback.isNotEmpty) {
        resultJson = fallback;
        data = await _runtime.decodeJsonObject(resultJson);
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
      final result = await _runtime.evalWrapped(jsCode);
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
