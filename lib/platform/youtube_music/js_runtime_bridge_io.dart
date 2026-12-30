import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:webview_all/webview_all.dart';
import 'package:youtube_explode_dart/js_challenge.dart';

import '../../service/audio_engine/saturn_audio_core_ffi.dart';
import '../../settings.dart';
import '../../utils/app_config.dart';
import '../../utils/app_webview_proxy.dart';

String? _cachedPreprocessedPlayer(String json, String playerUrl) {
  final decoded = jsonDecode(json);
  if (decoded is Map<String, dynamic>) {
    final hit = decoded[playerUrl];
    if (hit is String && hit.isNotEmpty) return hit;
  }
  return null;
}

String _updatedPreprocessedCache(
  String json,
  String playerUrl,
  String preprocessed,
  int maxCachedPlayers,
) {
  final map = <String, dynamic>{};
  if (json.isNotEmpty) {
    try {
      final existing = jsonDecode(json);
      if (existing is Map<String, dynamic>) map.addAll(existing);
    } catch (_) {}
  }
  map.remove(playerUrl);
  map[playerUrl] = preprocessed;
  while (map.length > maxCachedPlayers) {
    map.remove(map.keys.first);
  }
  return jsonEncode(map);
}

void _jsWorkerEntry(SendPort mainPort) {
  final commandPort = ReceivePort();
  mainPort.send(commandPort.sendPort);
  SaturnAudioCoreFfi? ffi;

  SaturnAudioCoreFfi requireFfi() {
    ffi ??= SaturnAudioCoreFfi.tryLoad();
    if (ffi == null) {
      throw StateError('saturn_audio_core native library is unavailable');
    }
    return ffi!;
  }

  commandPort.listen((message) {
    if (message == null) {
      commandPort.close();
      return;
    }
    final (String op, Object? payload, SendPort replyPort) =
        message as (String, Object?, SendPort);
    try {
      switch (op) {
        case 'eval':
          final (int handleAddress, String code) = payload as (int, String);
          final result = requireFfi().evalJs(
            Pointer<Void>.fromAddress(handleAddress),
            code,
          );
          replyPort.send((true, result));
        case 'evalWrapped':
          final (int handleAddress, String jsCode) = payload as (int, String);
          final encoded = jsonEncode(jsCode);
          final wrapped =
              '(function(source) { return (function(jsc) { return eval(source); })(globalThis.saturnSolveYouTube); })($encoded);';
          final result = requireFfi().evalJs(
            Pointer<Void>.fromAddress(handleAddress),
            wrapped,
          );
          replyPort.send((true, result));
        case 'initModules':
          final (int handleAddress, String modules) = payload as (int, String);
          final encodedModules = jsonEncode(modules);
          final initCode = '''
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
''';
          final result = requireFfi().evalJs(
            Pointer<Void>.fromAddress(handleAddress),
            initCode,
          );
          replyPort.send((true, result));
        case 'buildCall':
          final (
            String playerScript,
            Map<String, List<String>> sendableRequests,
            bool isPreprocessed,
          ) = payload as (String, Map<String, List<String>>, bool);
          final workerRequests = <JSChallengeType, List<String>>{
            for (final entry in sendableRequests.entries)
              JSChallengeType.values.byName(entry.key): entry.value,
          };
          final built = EJSBuilder.buildJSCall(
            playerScript,
            workerRequests,
            isPreprocessed: isPreprocessed,
          );
          replyPort.send((true, built));
        case 'decodeJson':
          final raw = payload as String;
          final decoded = jsonDecode(raw) as Map<String, dynamic>;
          replyPort.send((true, decoded));
        case 'decodeUtf8':
          final bytes = payload as Uint8List;
          replyPort.send((true, utf8.decode(bytes)));
        default:
          replyPort.send((false, 'Unknown JS worker op: $op'));
      }
    } catch (e) {
      replyPort.send((false, e.toString()));
    }
  });
}

/// Single reusable worker isolate for QuickJS-NG FFI calls and heavy JS/JSON
/// prep so YouTube Music challenge solves never block the UI isolate or spawn
/// throwaway isolates per track. Shut down automatically when
/// [PlatformJsRuntime] resets or goes idle.
class _JsEvalWorker {
  Isolate? _isolate;
  SendPort? _sendPort;
  Future<SendPort>? _starting;

  Future<SendPort> _ensureStarted() {
    final existing = _sendPort;
    if (existing != null) return Future.value(existing);
    return _starting ??= _start();
  }

  Future<SendPort> _start() async {
    final readyPort = ReceivePort();
    try {
      _isolate = await Isolate.spawn(
        _jsWorkerEntry,
        readyPort.sendPort,
        debugName: 'saturn-js-worker',
      );
      final port = await readyPort.first as SendPort;
      _sendPort = port;
      return port;
    } catch (_) {
      _starting = null;
      rethrow;
    } finally {
      readyPort.close();
    }
  }

  Future<T> call<T>(String op, Object? payload, Duration timeout) async {
    final port = await _ensureStarted();
    final replyPort = ReceivePort();
    try {
      port.send((op, payload, replyPort.sendPort));
      final (bool ok, Object? result) =
          await replyPort.first.timeout(timeout) as (bool, Object?);
      if (!ok) throw StateError(result?.toString() ?? 'JS worker error');
      return result as T;
    } on TimeoutException {
      dispose();
      rethrow;
    } finally {
      replyPort.close();
    }
  }

  Future<String> eval(int handleAddress, String code, Duration timeout) =>
      call<String>('eval', (handleAddress, code), timeout);

  void dispose() {
    _sendPort?.send(null);
    _sendPort = null;
    _starting = null;
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
  }
}

/// Embedded ES2023 JavaScript runtime backed by QuickJS-NG in `saturn_audio_core`.
///
/// - Executes all preprocessed YouTube challenges in-process via Rust QuickJS-NG
///   (~5 ms, ~3 MB RAM, works on any isolate).
/// - For the rare (~once per 1–2 weeks) 3 MB `base.js` AST preprocessing pass,
///   the caller tries Rust QuickJS-NG first on mobile. This bridge can use a
///   one-shot CLI or short-lived WebView JIT as a compatibility fallback, then
///   persist the extracted `preprocessed_player` for subsequent solves.
class PlatformJsRuntime {
  Pointer<Void>? _handle;
  final _worker = _JsEvalWorker();
  Future<void> _tail = Future.value();
  bool _closed = false;

  static const _cacheFileName = 'ytm_ejs_preprocessed_v1.json';
  static const _maxCachedPlayers = 4;

  Pointer<Void> _ensureHandle() {
    final existing = _handle;
    if (existing != null) return existing;
    final ffi = SaturnAudioCoreFfi.tryLoad();
    if (ffi == null) {
      throw StateError('saturn_audio_core native library is unavailable');
    }
    final created = ffi.jsCreate();
    if (created == nullptr) {
      throw StateError('Failed to initialize embedded QuickJS-NG runtime');
    }
    _handle = created;
    return created;
  }

  Future<String> eval(String code) {
    final result = _tail.then((_) async {
      if (_closed) throw StateError('JavaScript runtime is closed');
      final handle = _ensureHandle();
      final address = handle.address;
      return _worker.eval(address, code, const Duration(seconds: 22));
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<String> initModules(String modules) {
    final result = _tail.then((_) async {
      if (_closed) throw StateError('JavaScript runtime is closed');
      final handle = _ensureHandle();
      return _worker.call<String>(
        'initModules',
        (handle.address, modules),
        const Duration(seconds: 22),
      );
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<String> evalWrapped(String jsCode) {
    final result = _tail.then((_) async {
      if (_closed) throw StateError('JavaScript runtime is closed');
      final handle = _ensureHandle();
      return _worker.call<String>(
        'evalWrapped',
        (handle.address, jsCode),
        const Duration(seconds: 22),
      );
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<String> buildJSCall(
    String playerScript,
    Map<JSChallengeType, List<String>> requests, {
    required bool isPreprocessed,
  }) {
    final sendableRequests = <String, List<String>>{
      for (final entry in requests.entries) entry.key.name: entry.value,
    };
    return _worker.call<String>(
      'buildCall',
      (playerScript, sendableRequests, isPreprocessed),
      const Duration(seconds: 20),
    );
  }

  Future<Map<String, dynamic>> decodeJsonObject(String raw) =>
      _worker.call<Map<String, dynamic>>(
        'decodeJson',
        raw,
        const Duration(seconds: 15),
      );

  Future<String> decodeUtf8(Uint8List bytes) =>
      _worker.call<String>('decodeUtf8', bytes, const Duration(seconds: 15));

  /// Runs a one-shot JIT pass for heavy 3 MB `base.js` AST preprocessing.
  /// Closes any temporary process/WebView immediately after extracting the
  /// result so steady-state RAM stays at ~3 MB.
  Future<String?> evalHeavyJit(String modules, String jsCode) async {
    if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
      final cliResult = await _tryCliJit(modules, jsCode);
      if (cliResult != null && cliResult.isNotEmpty) return cliResult;
    }
    return _tryOneShotWebView(modules, jsCode);
  }

  Future<String?> _tryCliJit(String modules, String jsCode) async {
    final script = '$modules\nconsole.log($jsCode);\n';
    final candidates = <({String exe, List<String> args})>[
      (exe: 'node', args: const []),
      (exe: 'deno', args: const ['run', '--no-prompt', '-']),
    ];

    for (final c in candidates) {
      Process? proc;
      try {
        proc = await Process.start(c.exe, c.args);
        final stdoutFuture = proc.stdout.transform(utf8.decoder).join();
        final stderrFuture = proc.stderr.transform(utf8.decoder).join();
        proc.stdin.write(script);
        await proc.stdin.close();

        final exitCode = await proc.exitCode.timeout(
          const Duration(seconds: 15),
        );
        final out = (await stdoutFuture).trim();
        await stderrFuture;
        if (exitCode == 0 && out.isNotEmpty) {
          return out;
        }
      } catch (_) {
        proc?.kill(ProcessSignal.sigkill);
      }
    }
    return null;
  }

  Future<String?> _tryOneShotWebView(String modules, String jsCode) async {
    OffscreenWebViewSession? session;
    try {
      session = await OffscreenWebViewSession.create();
      final controller = session.controller;
      await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
      final ready = Completer<void>();
      await controller.setNavigationDelegate(
        NavigationDelegate(
          onHttpAuthRequest:
              !AppWebViewProxy.handlesAuthChallenges ||
                  settings.proxyUsername == null
              ? null
              : AppWebViewProxy.handleHttpAuthRequest,
          onPageFinished: (_) {
            if (!ready.isCompleted) ready.complete();
          },
        ),
      );
      await controller.loadHtmlString(
        '<!doctype html><html><head></head><body></body></html>',
        baseUrl: 'https://www.youtube.com/',
      );
      await ready.future.timeout(const Duration(seconds: 15));

      final result = await controller
          .callAsyncJavaScript(
            r'''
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
            const jsc = NativeFunction('Function', modules + '\nreturn jsc;')(PlayerFunction);
            return (function(jsc) { return eval(code); })(jsc);
            ''',
            arguments: {'modules': modules, 'code': jsCode},
            timeout: const Duration(seconds: 20),
          )
          .timeout(const Duration(seconds: 22));
      return result is String && result.isNotEmpty ? result : null;
    } catch (_) {
      return null;
    } finally {
      if (session != null) {
        try {
          await session.close().timeout(const Duration(seconds: 5));
        } catch (_) {}
      }
    }
  }

  Future<File?> _cacheFile() async {
    try {
      final dir = await getFlavorSupportDirectory();
      return File('${dir.path}${Platform.pathSeparator}$_cacheFileName');
    } catch (_) {
      return null;
    }
  }

  Future<String?> loadCachedPreprocessedPlayer(String playerUrl) async {
    try {
      final file = await _cacheFile();
      if (file == null || !await file.exists()) return null;
      final json = await file.readAsString();
      if (json.length < 256 * 1024) {
        return _cachedPreprocessedPlayer(json, playerUrl);
      }
      try {
        return await Isolate.run(
          () => _cachedPreprocessedPlayer(json, playerUrl),
        );
      } catch (_) {
        return _cachedPreprocessedPlayer(json, playerUrl);
      }
    } catch (_) {}
    return null;
  }

  Future<void> saveCachedPreprocessedPlayer(
    String playerUrl,
    String preprocessed,
  ) async {
    try {
      final file = await _cacheFile();
      if (file == null) return;
      final json = await file.exists() ? await file.readAsString() : '';
      late String updatedJson;
      if (json.length + preprocessed.length < 256 * 1024) {
        updatedJson = _updatedPreprocessedCache(
          json,
          playerUrl,
          preprocessed,
          _maxCachedPlayers,
        );
      } else {
        try {
          updatedJson = await Isolate.run(
            () => _updatedPreprocessedCache(
              json,
              playerUrl,
              preprocessed,
              _maxCachedPlayers,
            ),
          );
        } catch (_) {
          updatedJson = _updatedPreprocessedCache(
            json,
            playerUrl,
            preprocessed,
            _maxCachedPlayers,
          );
        }
      }
      await file.parent.create(recursive: true);
      await file.writeAsString(updatedJson);
    } catch (_) {}
  }

  Future<void> reset() {
    final result = _tail.then((_) async {
      _worker.dispose();
      final handle = _handle;
      _handle = null;
      if (handle != null && handle != nullptr) {
        SaturnAudioCoreFfi.tryLoad()?.jsDestroy(handle);
      }
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> close() {
    _closed = true;
    return reset();
  }
}
