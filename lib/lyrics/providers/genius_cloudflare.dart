import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:webview_all/webview_all.dart';

import '../../router/app_router.dart';
import '../../settings.dart';
import '../../translations.i18n.dart';
import '../../ui/app_webview_screen.dart';
import '../../utils/app_webview_proxy.dart';

/// Uses Genius' browser cookie jar to solve Cloudflare checks and supplies its
/// clearance cookies to Genius HTTP requests. The WebView owns cookie expiry.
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

  static Future<Map<String, String>> requestHeaders(Uri uri) async {
    if (uri.host != 'genius.com' && !uri.host.endsWith('.genius.com')) {
      return const {};
    }
    final cookies = await _readCloudflareCookies();
    if (!cookies.containsKey('cf_clearance')) return const {};
    final headers = <String, String>{
      'Cookie': cookies.entries
          .map((entry) => '${entry.key}=${entry.value}')
          .join('; '),
    };
    final userAgent = _userAgent;
    if (userAgent != null && userAgent.isNotEmpty) {
      headers['User-Agent'] = userAgent;
    }
    return headers;
  }

  /// Tries a background browser challenge first, then asks the user to finish
  /// it in the app if the offscreen WebView cannot obtain clearance.
  static Future<bool> solve(Uri challengeUri) {
    final existing = _solveInFlight;
    if (existing != null) return existing;
    final solving = _serialize(() async {
      if (!_isGeniusUri(challengeUri) || kIsWeb) return false;
      try {
        if (await _solveOffscreen(challengeUri)) return true;
      } catch (_) {
        // Some Cloudflare checks require a visible browser interaction.
      }
      return _solveVisible(challengeUri);
    });
    _solveInFlight = solving;
    return solving.whenComplete(() {
      if (identical(_solveInFlight, solving)) _solveInFlight = null;
    });
  }

  static Future<bool> _solveOffscreen(Uri uri) async {
    OffscreenWebViewSession? session;
    try {
      session = await OffscreenWebViewSession.create();
      final controller = session.controller;
      await _configure(controller);
      _userAgent = await controller.getUserAgent();
      await controller.loadRequest(uri);
      return await _waitForClearance(controller);
    } finally {
      try {
        await session?.close().timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
  }

  static Future<bool> _waitForClearance(WebViewController controller) async {
    for (var attempt = 0; attempt < 25; attempt++) {
      if (await _pageIsClear(controller)) return true;
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    return false;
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
        builder: (barContext, setState) {
          return Padding(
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
          );
        },
      ),
    );
    if (result != true) return false;
    final cookies = await _readCloudflareCookies();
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
    final cookies = await _readCloudflareCookies();
    if (!cookies.containsKey('cf_clearance')) return false;
    try {
      final challengeVisible = await controller.runJavaScriptReturningResult(
        'Boolean(document.body && '
        '(/just a moment|checking your browser|verify you are human|'
        'cloudflare ray id|challenge-platform/i.test(document.body.innerText) || '
        'document.querySelector("#challenge-form, .cf-challenge") !== null))',
      );
      final result = challengeVisible.toString().trim().replaceAll('"', '');
      return challengeVisible != true && result != 'true';
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, String>> _readCloudflareCookies() async {
    final platform = WebViewPlatform.instance;
    if (platform == null) return const {};
    try {
      final cookies = await WebViewCookieManager().getCookies(
        domain: Uri.https('genius.com', '/'),
      );
      return {
        for (final cookie in cookies)
          if (cookie.value.isNotEmpty &&
              (cookie.name == 'cf_clearance' ||
                  cookie.name == '__cf_bm' ||
                  cookie.name.startsWith('cf_chl_')))
            cookie.name: cookie.value,
      };
    } catch (_) {
      return const {};
    }
  }

  static bool _isGeniusUri(Uri uri) =>
      uri.scheme == 'https' &&
      (uri.host == 'genius.com' || uri.host.endsWith('.genius.com'));
}
