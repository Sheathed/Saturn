import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:webview_all/webview_all.dart';

import '../../router/app_router.dart';
import '../../settings.dart';
import '../../translations.i18n.dart';
import '../../ui/app_webview_screen.dart';
import '../../utils/app_webview_proxy.dart';
import '../../utils/web_backend.dart';

/// Fetches Genius pages normally and opens a WebView only after an actual
/// Cloudflare challenge response. WebView cookies are retained by the browser
/// and reused for later Genius requests until the browser expires them.
class GeniusCloudflare {
  GeniusCloudflare._();

  static Future<void> _pending = Future<void>.value();
  static Future<bool>? _solveInFlight;
  static String? _userAgent;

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

    debugPrint('[GeniusHTTP] Cloudflare challenge detected; starting solver');
    if (!await _solve(uri)) {
      debugPrint('[GeniusHTTP] Cloudflare solver did not complete');
      return null;
    }
    response = await _get(uri);
    final stillChallenged = _isChallenge(response);
    debugPrint(
      '[GeniusHTTP] Retry ${uri.path} -> ${response.statusCode}; '
      'challenge=$stillChallenged',
    );
    if (response.statusCode != 200 || stillChallenged) return null;
    return response.body;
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
    if (cookies.containsKey('cf_clearance')) {
      final userAgent = _userAgent;
      if (userAgent != null && userAgent.isNotEmpty) {
        headers['User-Agent'] = userAgent;
      }
    }
    return headers;
  }

  static bool _isChallenge(http.Response response) {
    final headers = {
      for (final entry in response.headers.entries)
        entry.key.toLowerCase(): entry.value.toLowerCase(),
    };
    if (headers['cf-mitigated'] == 'challenge') return true;
    // Genius song pages can include Cloudflare's generic challenge scripts
    // even when the page is usable. Only inspect body markers on error
    // responses; a successful 200 response is not itself a challenge.
    if (response.statusCode < 400) return false;
    final body = response.body.toLowerCase();
    return body.contains('challenge-platform') ||
        body.contains('cf-chl-') ||
        body.contains('just a moment...') ||
        body.contains('checking your browser') ||
        body.contains('verify you are human');
  }

  static Future<bool> _solve(Uri uri) {
    final existing = _solveInFlight;
    if (existing != null) return existing;
    final solving = _serialize(() async {
      if (kIsWeb) return false;
      try {
        if (await _solveOffscreen(uri)) return true;
      } catch (_) {
        // Some challenges require a visible browser interaction.
      }
      return _solveVisible(uri);
    });
    _solveInFlight = solving;
    return solving.whenComplete(() {
      if (identical(_solveInFlight, solving)) _solveInFlight = null;
    });
  }

  static Future<bool> _solveOffscreen(Uri uri) async {
    OffscreenWebViewSession? session;
    try {
      debugPrint('[GeniusHTTP] Trying offscreen Cloudflare verification');
      session = await OffscreenWebViewSession.create();
      final controller = session.controller;
      await _configure(controller);
      _userAgent = await controller.getUserAgent();
      await controller.loadRequest(uri);

      // This poll runs only after HTTP confirmed a real Cloudflare challenge.
      for (var attempt = 0; attempt < 12; attempt++) {
        if (await _pageIsClear(controller)) {
          debugPrint('[GeniusHTTP] Offscreen verification completed');
          return true;
        }
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      debugPrint('[GeniusHTTP] Offscreen verification timed out');
      return false;
    } catch (error) {
      debugPrint('[GeniusHTTP] Offscreen verification failed: $error');
      rethrow;
    } finally {
      try {
        await session?.close().timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
  }

  static Future<bool> _solveVisible(Uri uri) async {
    final context = rootNavigatorKey.currentContext;
    if (context == null || !context.mounted) return false;

    final controller = WebViewController();
    try {
      await _configure(controller);
      _userAgent ??= await controller.getUserAgent();
      await controller.loadRequest(uri);
    } catch (_) {
      return false;
    }
    if (!context.mounted) return false;

    var checking = false;
    var message =
        'Complete the Cloudflare check in this window, then tap Continue.'.i18n;
    final result = await openAppWebView<bool>(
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
        builder: (barContext, setState) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Expanded(child: Text(message)),
              TextButton(
                onPressed: () => Navigator.of(barContext).pop(false),
                child: Text('Cancel'.i18n),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: checking
                    ? null
                    : () async {
                        setState(() {
                          checking = true;
                          message = 'Checking verification…'.i18n;
                        });
                        final passed = await _pageIsClear(controller);
                        if (!barContext.mounted) return;
                        if (passed) {
                          Navigator.of(barContext).pop(true);
                        } else {
                          setState(() {
                            checking = false;
                            message =
                                'Verification is still in progress. Finish it, then try again.'
                                    .i18n;
                          });
                        }
                      },
                child: Text('Continue'.i18n),
              ),
            ],
          ),
        ),
      ),
    );
    if (result != true) return false;
    final cookies = await _readGeniusCookies();
    return cookies.containsKey('cf_clearance');
  }

  static Future<void> _configure(WebViewController controller) async {
    await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await controller.setNavigationDelegate(
      NavigationDelegate(
        onHttpAuthRequest:
            !AppWebViewProxy.handlesAuthChallenges ||
                settings.proxyUsername == null
            ? null
            : AppWebViewProxy.handleHttpAuthRequest,
      ),
    );
  }

  static Future<bool> _pageIsClear(WebViewController controller) async {
    final cookies = await _readGeniusCookies();
    if (!cookies.containsKey('cf_clearance')) return false;
    try {
      final result = await controller.runJavaScriptReturningResult(
        'Boolean(document.body && '
        '(/just a moment|checking your browser|verify you are human|'
        'cloudflare ray id|challenge-platform/i.test(document.body.innerText) || '
        'document.querySelector("#challenge-form, .cf-challenge") !== null))',
      );
      return result != true &&
          result.toString().trim().replaceAll('"', '') != 'true';
    } catch (_) {
      return false;
    }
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
