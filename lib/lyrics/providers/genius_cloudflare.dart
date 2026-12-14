import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:webview_all/webview_all.dart';

import '../../router/app_router.dart';
import '../../settings.dart';
import '../../translations.i18n.dart';
import '../../ui/app_webview_screen.dart';
import '../../utils/app_webview_proxy.dart';

class GeniusSongSelection {
  const GeniusSongSelection({required this.uri, required this.markup});

  final Uri uri;
  final String markup;
}

/// Loads Genius' public pages in a WebView and handles Cloudflare checks there.
class GeniusCloudflare {
  GeniusCloudflare._();

  static Future<void> _pending = Future<void>.value();

  static Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _pending.then((_) => action());
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  /// Returns markup after Genius' public page has rendered in a WebView.
  /// This intentionally uses website pages rather than Genius' private API.
  static Future<String?> renderedPage(Uri uri) async {
    if (!_isGeniusUri(uri) || kIsWeb) return null;
    return _serialize(() => _renderedPage(uri));
  }

  /// Lets the user search Genius' public site and select the exact song page.
  /// This avoids guessing from unrelated recommendation links on its search
  /// page, and keeps any Cloudflare interaction in the same visible browser.
  static Future<GeniusSongSelection?> chooseSong(Uri searchUri) async {
    if (!_isGeniusUri(searchUri) || kIsWeb) return null;
    final context = rootNavigatorKey.currentContext;
    if (context == null || !context.mounted) return null;

    final controller = WebViewController();
    try {
      await _configure(controller);
      await controller.loadRequest(searchUri);
    } catch (error) {
      debugPrint('[GeniusCloudflare] Could not open Genius search: $error');
      return null;
    }
    if (!context.mounted) return null;

    var selecting = false;
    var message =
        'Search Genius, open the song you want, then select it here.'.i18n;
    return openAppWebView<GeniusSongSelection>(
      context: context,
      serviceName: 'Choose a Genius song'.i18n,
      controller: controller,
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
                onPressed: () => Navigator.of(barContext).pop(),
                child: Text('Cancel'.i18n),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: selecting
                    ? null
                    : () async {
                        setState(() {
                          selecting = true;
                          message = 'Checking selected song…'.i18n;
                        });
                        final selectedUri = Uri.tryParse(
                          await controller.currentUrl() ?? '',
                        );
                        if (selectedUri == null || !_isSongUri(selectedUri)) {
                          if (!barContext.mounted) return;
                          setState(() {
                            selecting = false;
                            message =
                                'Open a Genius song page before selecting it.'
                                    .i18n;
                          });
                          return;
                        }
                        final hasLyrics = await _hasPageContent(
                          controller,
                          selectedUri,
                        );
                        if (!hasLyrics) {
                          if (!barContext.mounted) return;
                          setState(() {
                            selecting = false;
                            message =
                                'Wait for the song page or Cloudflare check to finish, then try again.'
                                    .i18n;
                          });
                          return;
                        }
                        final markup = await _renderedMarkup(controller);
                        if (!barContext.mounted) return;
                        if (markup == null || markup.isEmpty) {
                          setState(() {
                            selecting = false;
                            message =
                                'Could not read the selected song page.'.i18n;
                          });
                          return;
                        }
                        Navigator.of(barContext).pop(
                          GeniusSongSelection(uri: selectedUri, markup: markup),
                        );
                      },
                child: Text('Use this song'.i18n),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static Future<String?> _renderedPage(Uri uri) async {
    OffscreenWebViewSession? session;
    try {
      session = await OffscreenWebViewSession.create();
      final controller = session.controller;
      await _configure(controller);
      await controller.loadRequest(uri);

      String? markup;
      for (var attempt = 0; attempt < 15; attempt++) {
        final challenge = await _pageShowsChallenge(controller);
        if (!challenge) {
          markup = await _renderedMarkup(controller);
          if (await _hasPageContent(controller, uri) ||
              (attempt == 14 && markup != null)) {
            break;
          }
        } else if (attempt == 5) {
          await session!.close();
          session = null;
          if (!await _solveVisible(uri)) return null;
          return await _renderedPage(uri);
        }
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      return markup;
    } catch (error) {
      debugPrint('[GeniusCloudflare] Browser page load failed: $error');
      return null;
    } finally {
      try {
        await session?.close().timeout(const Duration(seconds: 5));
      } catch (_) {}
    }
  }

  static Future<String?> _renderedMarkup(WebViewController controller) async {
    try {
      final value = await controller.runJavaScriptReturningResult(
        'Array.from(document.querySelectorAll('
        '${jsonEncode('[data-lyrics-container="true"]')}))'
        '.map((element) => element.outerHTML).join("\\n")',
      );
      return value is String ? value : value.toString();
    } catch (_) {
      return null;
    }
  }

  static Future<bool> _hasPageContent(
    WebViewController controller,
    Uri uri,
  ) async {
    final selector = uri.path == '/search'
        ? 'a[href*="-lyrics"]'
        : '[data-lyrics-container="true"]';
    try {
      final result = await controller.runJavaScriptReturningResult(
        'document.querySelector(${jsonEncode(selector)}) !== null',
      );
      return result == true || result.toString().trim() == 'true';
    } catch (_) {
      return false;
    }
  }

  static Future<bool> _pageShowsChallenge(WebViewController controller) async {
    try {
      final result = await controller.runJavaScriptReturningResult(
        'Boolean(document.body && '
        '(/just a moment|checking your browser|verify you are human|'
        'cloudflare ray id|challenge-platform/i.test(document.body.innerText) || '
        'document.querySelector("#challenge-form, .cf-challenge") !== null))',
      );
      return result == true ||
          result.toString().trim().replaceAll('"', '') == 'true';
    } catch (_) {
      return true;
    }
  }

  static Future<bool> _solveVisible(Uri uri) async {
    final context = rootNavigatorKey.currentContext;
    if (context == null || !context.mounted) return false;

    final controller = WebViewController();
    try {
      await _configure(controller);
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
    return !await _pageShowsChallenge(controller);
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

  static bool _isSongUri(Uri uri) =>
      _isGeniusUri(uri) && uri.path.toLowerCase().endsWith('-lyrics');
}
