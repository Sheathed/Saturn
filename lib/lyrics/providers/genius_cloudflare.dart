import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:universal_io/io.dart';
import 'package:webview_all/webview_all.dart';

import '../../router/app_router.dart';
import '../../settings.dart';
import '../../translations.i18n.dart';
import '../../ui/app_webview_screen.dart';
import '../../utils/app_config.dart';
import '../../utils/app_webview_proxy.dart';
import '../../utils/web_backend.dart';

class _VerificationResult {
  const _VerificationResult({required this.verified, this.uri, this.body});

  final bool verified;
  final Uri? uri;
  final String? body;
}

/// Fetches Genius pages normally and opens a visible WebView only after an
/// actual Cloudflare challenge response so the user can complete verification.
/// WebView cookies and the matching browser User-Agent are retained and reused
/// for later Genius requests.
class GeniusCloudflare {
  GeniusCloudflare._();

  static const _userAgentFileName = 'genius_user_agent.txt';

  static Future<void> _pending = Future<void>.value();
  static Future<_VerificationResult>? _verifyInFlight;
  static String? _userAgent;
  static bool _loadedPersistedUserAgent = false;

  static Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _pending.then((_) => action());
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  static Future<String?> fetchPage(Uri uri) async {
    if (!_isGeniusUri(uri)) return null;

    var response = await _get(uri);
    final challenged = _isChallenge(response);
    debugPrint(
      '[GeniusHTTP] ${uri.path} -> ${response.statusCode}; '
      'challenge=$challenged; '
      'contentType=${response.headers['content-type'] ?? 'unknown'}',
    );
    if (!challenged) {
      if (response.statusCode != 200) {
        debugPrint(
          '[GeniusHTTP] Request failed with HTTP ${response.statusCode}',
        );
        return null;
      }
      return response.body;
    }

    debugPrint(
      '[GeniusHTTP] Cloudflare challenge detected; opening visible verification',
    );
    final verification = await _verify(uri);
    if (!verification.verified) {
      debugPrint('[GeniusHTTP] Cloudflare verification did not complete');
      return null;
    }

    response = await _get(uri);
    final stillChallenged = _isChallenge(response);
    debugPrint(
      '[GeniusHTTP] Retry ${uri.path} -> ${response.statusCode}; '
      'challenge=$stillChallenged',
    );
    if (response.statusCode == 200 && !stillChallenged) {
      return response.body;
    }

    if (verification.uri == uri &&
        verification.body != null &&
        verification.body!.isNotEmpty) {
      debugPrint(
        '[GeniusHTTP] Using verified WebView response body for ${uri.path}',
      );
      return verification.body;
    }
    return null;
  }

  static Future<http.Response> _get(Uri uri) async {
    final client = WebBackend.createHttpClient();
    try {
      return await client
          .get(uri, headers: await _requestHeaders(uri))
          .timeout(const Duration(seconds: 20));
    } finally {
      client.close();
    }
  }

  static Future<Map<String, String>> _requestHeaders(Uri uri) async {
    final cookies = await _readGeniusCookies();
    final userAgent = await _loadUserAgent();
    debugPrint(
      '[GeniusHTTP] Request cookie names: '
      '${cookies.isEmpty ? '(none)' : cookies.keys.join(', ')}',
    );
    final headers = <String, String>{
      'Accept': uri.path == '/api/search/multi'
          ? 'application/json, text/plain, */*'
          : 'text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8',
    };
    if (cookies.isNotEmpty) {
      headers['Cookie'] = cookies.entries
          .map((entry) => '${entry.key}=${entry.value}')
          .join('; ');
    }
    if (userAgent != null && userAgent.isNotEmpty) {
      headers['User-Agent'] = userAgent;
    }
    return headers;
  }

  @visibleForTesting
  static bool isChallengeForTest(http.Response response) =>
      _isChallenge(response);

  static bool _isChallenge(http.Response response) {
    final headers = {
      for (final entry in response.headers.entries)
        entry.key.toLowerCase(): entry.value.toLowerCase(),
    };
    final mitigated = headers['cf-mitigated'];
    if (mitigated != null && mitigated.contains('challenge')) return true;
    // Genius song pages can include Cloudflare's generic challenge scripts
    // even when the page is usable. Only inspect body markers on error
    // responses; a successful 200 response is not itself a challenge.
    if (response.statusCode < 400) return false;
    final body = response.body.toLowerCase();
    return body.contains('challenge-platform') ||
        body.contains('cf-chl-') ||
        body.contains('cf_chl_') ||
        body.contains('just a moment...') ||
        body.contains('checking your browser') ||
        body.contains('verify you are human') ||
        body.contains('attention required! | cloudflare') ||
        body.contains('enable javascript and cookies to continue');
  }

  static Future<_VerificationResult> _verify(Uri uri) {
    final existing = _verifyInFlight;
    if (existing != null) return existing;
    final verifying = _serialize(() async {
      if (kIsWeb) return const _VerificationResult(verified: false);
      return _verifyVisible(uri);
    });
    _verifyInFlight = verifying;
    return verifying.whenComplete(() {
      if (identical(_verifyInFlight, verifying)) _verifyInFlight = null;
    });
  }

  static Future<_VerificationResult> _verifyVisible(Uri uri) async {
    final context = rootNavigatorKey.currentContext;
    if (context == null || !context.mounted) {
      debugPrint(
        '[GeniusHTTP] No mounted navigator context for Cloudflare verification',
      );
      return const _VerificationResult(verified: false);
    }

    final controller = WebViewController();
    var completed = false;
    var checking = false;
    var message =
        'Complete the Cloudflare check in this window, then tap Continue.'.i18n;
    BuildContext? dialogContext;
    StateSetter? dialogSetState;
    Timer? pollTimer;

    Future<void> tryComplete({bool manual = false}) async {
      final barContext = dialogContext;
      if (completed || checking || barContext == null || !barContext.mounted) {
        return;
      }
      checking = true;
      if (manual && dialogSetState != null) {
        dialogSetState!(() {
          message = 'Checking verification…'.i18n;
        });
      }
      try {
        final passed = await _pageIsClear(controller);
        if (completed || !barContext.mounted) return;
        if (passed) {
          completed = true;
          pollTimer?.cancel();
          if (dialogSetState != null) {
            dialogSetState!(() {
              message = 'Checking verification…'.i18n;
            });
          }
          await _captureUserAgent(controller);
          final body = await _readLoadedBody(controller, uri);
          if (!barContext.mounted) return;
          Navigator.of(barContext).pop(
            _VerificationResult(verified: true, uri: uri, body: body),
          );
        } else if (manual && dialogSetState != null) {
          dialogSetState!(() {
            message =
                'Verification is still in progress. Finish it, then try again.'
                    .i18n;
          });
        }
      } finally {
        if (!completed) {
          checking = false;
          if (manual &&
              dialogContext != null &&
              dialogContext!.mounted &&
              dialogSetState != null) {
            dialogSetState!(() {});
          }
        }
      }
    }

    try {
      await _configure(
        controller,
        onPageFinished: (_) => unawaited(tryComplete()),
      );
      await controller.loadRequest(uri);
    } catch (error) {
      debugPrint(
        '[GeniusHTTP] Failed to initialize Cloudflare verification WebView: $error',
      );
      return const _VerificationResult(verified: false);
    }
    if (!context.mounted) return const _VerificationResult(verified: false);

    // Best-effort capture before presentation; also refreshed on completion
    // once the WebView is guaranteed mounted and loaded.
    unawaited(_captureUserAgent(controller));

    pollTimer = Timer.periodic(
      const Duration(milliseconds: 800),
      (_) => unawaited(tryComplete()),
    );

    try {
      final result = await openAppWebView<_VerificationResult>(
        context: context,
        serviceName: 'Genius Cloudflare verification'.i18n,
        controller: controller,
        barrierDismissible: false,
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            tooltip: 'Reload'.i18n,
            onPressed: () => controller.reload(),
          ),
        ],
        bottomBar: StatefulBuilder(
          builder: (barContext, setState) {
            dialogContext = barContext;
            dialogSetState = setState;
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
              child: Row(
                children: [
                  Expanded(child: Text(message)),
                  TextButton(
                    onPressed: () {
                      completed = true;
                      pollTimer?.cancel();
                      Navigator.of(
                        barContext,
                      ).pop(const _VerificationResult(verified: false));
                    },
                    child: Text('Cancel'.i18n),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: checking
                        ? null
                        : () => unawaited(tryComplete(manual: true)),
                    child: Text('Continue'.i18n),
                  ),
                ],
              ),
            );
          },
        ),
      );
      return result ?? const _VerificationResult(verified: false);
    } finally {
      completed = true;
      pollTimer.cancel();
    }
  }

  static Future<void> _configure(
    WebViewController controller, {
    void Function(String url)? onPageFinished,
  }) async {
    await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await controller.setNavigationDelegate(
      NavigationDelegate(
        onPageFinished: onPageFinished,
        onHttpAuthRequest:
            !AppWebViewProxy.handlesAuthChallenges ||
                settings.proxyUsername == null
            ? null
            : AppWebViewProxy.handleHttpAuthRequest,
      ),
    );
  }

  static Future<bool> _pageIsClear(WebViewController controller) async {
    try {
      final result = await controller.runJavaScriptReturningResult(
        '(function() {'
        'var host = (window.location && window.location.hostname || "").toLowerCase();'
        'if (host !== "genius.com" && !host.endsWith(".genius.com")) return "not_genius";'
        'if (document.readyState === "loading") return "loading";'
        'if (!document.body) return "no_body";'
        'var title = (document.title || "").toLowerCase();'
        'var text = (document.body.innerText || document.body.textContent || "").trim();'
        'if (!text) return "empty";'
        'var lowerText = text.toLowerCase();'
        'if (/just a moment|attention required/i.test(title)) return "challenge_title";'
        'if (/just a moment|checking your browser|verify you are human|'
        'enable javascript and cookies to continue|cloudflare ray id|'
        'challenge-platform/i.test(lowerText)) return "challenge_text";'
        'if (document.querySelector("#challenge-form, #challenge-stage, '
        '#turnstile-wrapper, .cf-challenge, '
        'iframe[src*=\\"challenges.cloudflare.com\\"]") !== null) return "challenge_dom";'
        'return "clear";'
        '})()',
      );
      final state = _decodeJsString(result)?.trim();
      debugPrint('[GeniusHTTP] Verification page state: ${state ?? 'unknown'}');
      return state == 'clear';
    } catch (error) {
      debugPrint('[GeniusHTTP] Verification page check failed: $error');
      return false;
    }
  }

  static Future<String?> _readLoadedBody(
    WebViewController controller,
    Uri expectedUri,
  ) async {
    try {
      final rawHref = await controller.runJavaScriptReturningResult(
        'String((window.location && window.location.href) || "")',
      );
      final href = _decodeJsString(rawHref);
      final current = href == null ? null : Uri.tryParse(href);
      if (current == null ||
          !_isGeniusUri(current) ||
          current.path != expectedUri.path) {
        return null;
      }
      final isApiJson = expectedUri.path == '/api/search/multi';
      final rawBody = await controller.runJavaScriptReturningResult(
        isApiJson
            ? 'String((document.body && (document.body.innerText || document.body.textContent)) || "")'
            : 'String((document.documentElement && document.documentElement.outerHTML) || "")',
      );
      final body = _decodeJsString(rawBody)?.trim();
      if (body == null || body.isEmpty) return null;
      if (isApiJson) {
        final decoded = jsonDecode(body);
        if (decoded is! Map) return null;
      }
      return body;
    } catch (error) {
      debugPrint('[GeniusHTTP] Could not read verified WebView body: $error');
      return null;
    }
  }

  @visibleForTesting
  static String? decodeJsStringForTest(Object? value) => _decodeJsString(value);

  static String? _decodeJsString(Object? value) {
    if (value == null) return null;
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty || trimmed == 'null' || trimmed == 'undefined') {
        return null;
      }
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is String) return decoded;
        if (decoded == null) return null;
        return decoded.toString();
      } catch (_) {
        return value;
      }
    }
    return value.toString();
  }

  static Future<String?> _loadUserAgent() async {
    if (_userAgent != null && _userAgent!.isNotEmpty) return _userAgent;
    if (_loadedPersistedUserAgent || kIsWeb) return _userAgent;
    _loadedPersistedUserAgent = true;
    try {
      final dir = await getFlavorSupportDirectory();
      final file = File(p.join(dir.path, _userAgentFileName));
      if (await file.exists()) {
        final stored = (await file.readAsString()).trim();
        if (stored.isNotEmpty) _userAgent = stored;
      }
    } catch (_) {}
    return _userAgent;
  }

  static Future<void> _captureUserAgent(WebViewController controller) async {
    String? userAgent;
    try {
      userAgent = (await controller.getUserAgent())?.trim();
    } catch (_) {}
    if (userAgent == null || userAgent.isEmpty) {
      try {
        final raw = await controller.runJavaScriptReturningResult(
          'String((window.navigator && window.navigator.userAgent) || "")',
        );
        userAgent = _decodeJsString(raw)?.trim();
      } catch (_) {}
    }
    if (userAgent == null || userAgent.isEmpty) return;
    _userAgent = userAgent;
    _loadedPersistedUserAgent = true;
    if (kIsWeb) return;
    try {
      final dir = await getFlavorSupportDirectory();
      final file = File(p.join(dir.path, _userAgentFileName));
      await file.writeAsString(userAgent);
    } catch (_) {}
  }

  static Future<Map<String, String>> _readGeniusCookies() async {
    if (WebViewPlatform.instance == null) return const {};
    try {
      final cookies = await WebViewCookieManager().getCookies(
        domain: Uri.https('genius.com', '/'),
      );
      return {
        for (final cookie in cookies)
          if (cookie.value.isNotEmpty) cookie.name: cookie.value,
      };
    } catch (_) {
      return const {};
    }
  }

  static bool _isGeniusUri(Uri uri) =>
      uri.scheme == 'https' &&
      (uri.host == 'genius.com' || uri.host.endsWith('.genius.com'));
}
