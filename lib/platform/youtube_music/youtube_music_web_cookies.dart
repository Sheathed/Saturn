import 'dart:async';
import 'dart:convert';

import 'package:logging/logging.dart';
import 'package:webview_all/webview_all.dart';

import '../../settings.dart';
import '../../utils/app_webview_proxy.dart';
import 'youtube_music_auth.dart';

/// Manages YouTube Music session cookies across the HTTP client and WebView
/// storage so pasted cookies/tokens are seeded into the WebView and can be
/// renewed automatically via an offscreen WebView session.
class YouTubeMusicWebCookies {
  static final Logger _log = Logger('YouTubeMusicWebCookies');
  static Future<void> _pending = Future<void>.value();

  static Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _pending.then((_) => action());
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  /// Extracts a raw cookie string from JSON, Metrolist/ytmusicapi exports,
  /// copied HTTP/curl headers, or a bare SAPISID token.
  static String extractRawCookie(String raw) {
    var text = raw.trim();
    if (text.isEmpty) return '';

    // Strip wrapping single or double quotes if copied from curl/devtools.
    if (text.length >= 2 &&
        ((text.startsWith('"') && text.endsWith('"')) ||
            (text.startsWith("'") && text.endsWith("'")))) {
      text = text.substring(1, text.length - 1).trim();
    }

    // JSON exports (ytmusicapi browser.json, custom exports, etc.).
    if (text.startsWith('{') && text.endsWith('}')) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          final cookie = _findCaseInsensitiveString(decoded, 'cookie');
          if (cookie != null && cookie.isNotEmpty) {
            text = cookie.trim();
          } else {
            final headers = _findCaseInsensitiveMap(decoded, 'headers');
            final headerCookie = headers == null
                ? null
                : _findCaseInsensitiveString(headers, 'cookie');
            if (headerCookie != null && headerCookie.isNotEmpty) {
              text = headerCookie.trim();
            }
          }
        }
      } catch (_) {}
    }

    // Metrolist / ytmusicapi multi-line text format.
    final metrolistMatch = RegExp(
      r'^\*{3}INNERTUBE COOKIE\*{3}\s*=\s*(.+)$',
      multiLine: true,
      caseSensitive: false,
    ).firstMatch(text);
    if (metrolistMatch != null) {
      text = metrolistMatch.group(1)!.trim();
    }

    // Multi-line HTTP headers or curl -H 'Cookie: ...'.
    final curlCookieMatch = RegExp(
      r'''(?:-H|--header)\s+['"]cookie:\s*([^'"]+)['"]''',
      caseSensitive: false,
    ).firstMatch(text);
    if (curlCookieMatch != null) {
      text = curlCookieMatch.group(1)!.trim();
    } else if (text.contains('\n')) {
      for (final line in text.split(RegExp(r'\r?\n'))) {
        final trimmed = line.trim();
        if (trimmed.toLowerCase().startsWith('cookie:')) {
          text = trimmed.substring(trimmed.indexOf(':') + 1).trim();
          break;
        }
      }
    }

    // Strip leading "Cookie:" header prefix.
    if (text.toLowerCase().startsWith('cookie:')) {
      text = text.substring(text.indexOf(':') + 1).trim();
    }

    // Strip wrapping quotes again if present after header prefix.
    if (text.length >= 2 &&
        ((text.startsWith('"') && text.endsWith('"')) ||
            (text.startsWith("'") && text.endsWith("'")))) {
      text = text.substring(1, text.length - 1).trim();
    }

    // Collapse accidental line breaks inside a copied cookie header.
    text = text.replaceAll(RegExp(r'\s*\r?\n\s*'), ' ').trim();

    // Bare SAPISID token value (no '=' in input).
    if (!text.contains('=') && text.isNotEmpty) {
      return 'SAPISID=$text; __Secure-3PAPISID=$text';
    }

    return text;
  }

  /// Parses [raw] into a clean map of cookie names to values.
  static Map<String, String> parse(String raw) {
    final header = extractRawCookie(raw);
    if (header.isEmpty) return const {};
    final cookies = <String, String>{};
    for (final part in header.split(';')) {
      final separator = part.indexOf('=');
      if (separator < 1) continue;
      final name = part.substring(0, separator).trim();
      final value = part.substring(separator + 1).trim();
      if (RegExp(r"^[!#\$%&'*+.^_`|~0-9A-Za-z-]+$").hasMatch(name) &&
          value.isNotEmpty &&
          !value.contains(RegExp(r'[\r\n]'))) {
        cookies[name] = value;
      }
    }
    return cookies;
  }

  /// Normalizes [raw] into a clean `name=value; ...` Cookie header string.
  static String sanitizeHeader(String raw) {
    final parsed = parse(raw);
    if (parsed.isEmpty) return extractRawCookie(raw);
    return parsed.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// Merges [overrideHeader] on top of [baseHeader] so refreshed WebView
  /// cookies update rotated values without dropping session cookies that a
  /// platform WebView cookie store could not read back.
  static String mergeHeaders(String? baseHeader, String overrideHeader) {
    final merged = <String, String>{
      if (baseHeader != null && baseHeader.isNotEmpty) ...parse(baseHeader),
      ...parse(overrideHeader),
    };
    return merged.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// Extracts `visitorData` from JSON, Metrolist exports, or copied headers.
  static String? extractVisitorData(String raw) {
    final text = raw.trim();
    if (text.startsWith('{') && text.endsWith('}')) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is Map) {
          final direct =
              _findCaseInsensitiveString(decoded, 'visitorData') ??
              _findCaseInsensitiveString(decoded, 'x-goog-visitor-id');
          if (direct != null && direct.isNotEmpty) return direct.trim();
          final headers = _findCaseInsensitiveMap(decoded, 'headers');
          final fromHeaders = headers == null
              ? null
              : _findCaseInsensitiveString(headers, 'x-goog-visitor-id');
          if (fromHeaders != null && fromHeaders.isNotEmpty) {
            return fromHeaders.trim();
          }
        }
      } catch (_) {}
    }
    final metrolistMatch = RegExp(
      r'^\*{3}VISITOR DATA\*{3}\s*=\s*(.+)$',
      multiLine: true,
      caseSensitive: false,
    ).firstMatch(text);
    if (metrolistMatch != null) {
      final value = metrolistMatch.group(1)!.trim();
      if (value.isNotEmpty) return value;
    }
    final headerMatch = RegExp(
      r'^x-goog-visitor-id:\s*(.+)$',
      multiLine: true,
      caseSensitive: false,
    ).firstMatch(text);
    if (headerMatch != null) {
      final value = headerMatch.group(1)!.trim();
      if (value.isNotEmpty) return value;
    }
    return null;
  }

  /// Reads the current YouTube Music cookie header from WebView storage.
  static Future<String> readCookieHeader() async {
    if (WebViewPlatform.instance == null) return '';
    final manager = WebViewCookieManager();
    final merged = <String, String>{};
    for (final url in const [
      'https://www.youtube.com',
      'https://music.youtube.com',
    ]) {
      try {
        final cookies = await manager.getCookies(domain: Uri.parse(url));
        for (final cookie in cookies) {
          if (cookie.name.isNotEmpty && cookie.value.isNotEmpty) {
            merged[cookie.name] = cookie.value;
          }
        }
      } catch (_) {}
    }
    return merged.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// Installs cookies from [cookieHeader] into WebView storage for YouTube Music.
  static Future<void> install(String cookieHeader) => _serialize(() async {
    if (WebViewPlatform.instance == null) return;
    final cookies = parse(cookieHeader);
    if (cookies.isEmpty) return;
    final manager = WebViewCookieManager();
    for (final entry in cookies.entries) {
      final domain = entry.key.startsWith('__Host-')
          ? 'music.youtube.com'
          : '.youtube.com';
      try {
        await manager.setCookie(
          WebViewCookie(
            name: entry.key,
            value: entry.value,
            domain: domain,
          ),
        );
      } catch (_) {
        // Some browser cookies use attributes that platform WebView cookie
        // APIs reject; continue installing the remaining session cookies.
      }
    }
  });

  /// Mirrors cookies rotated by native HTTP responses into the WebView jar so
  /// a later WebView refresh cannot put an older value back into the API client.
  static Future<void> installUpdates(Map<String, String?> updates) =>
      _serialize(() async {
        if (WebViewPlatform.instance == null) return;
        final manager = WebViewCookieManager();
        for (final entry in updates.entries) {
          // The plugin has no per-cookie removal API, so replace an expired
          // value with an empty one rather than letting a stale value return
          // from the WebView on the next refresh.
          final value = entry.value ?? '';
          final domain = entry.key.startsWith('__Host-')
              ? 'music.youtube.com'
              : '.youtube.com';
          try {
            await manager.setCookie(
              WebViewCookie(name: entry.key, value: value, domain: domain),
            );
          } catch (_) {}
        }
      });

  /// Seeds [seedCookie] (if provided) into the WebView cookie store and loads
  /// `https://music.youtube.com/` in an offscreen WebView so Google's session
  /// scripts can renew/rotate short-lived cookies (`__Secure-1PSIDTS`, etc.).
  static Future<({String cookie, String? visitorData})?> refreshInWebView({
    String? seedCookie,
  }) => _serialize(() async {
    if (WebViewPlatform.instance == null) return null;
    if (seedCookie != null && seedCookie.isNotEmpty) {
      final cookies = parse(seedCookie);
      final manager = WebViewCookieManager();
      for (final entry in cookies.entries) {
        final domain = entry.key.startsWith('__Host-')
            ? 'music.youtube.com'
            : '.youtube.com';
        try {
          await manager.setCookie(
            WebViewCookie(
              name: entry.key,
              value: entry.value,
              domain: domain,
            ),
          );
        } catch (_) {}
      }
    }

    OffscreenWebViewSession? session;
    String? visitorData;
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
      await controller.loadRequest(Uri.parse('https://music.youtube.com/'));
      await ready.future.timeout(const Duration(seconds: 15));
      // Allow YouTube Music's initial RotateCookies / session script to settle.
      await Future<void>.delayed(const Duration(milliseconds: 800));
      try {
        final result = await controller.runJavaScriptReturningResult(
          'window.yt&&window.yt.config_?window.yt.config_.VISITOR_DATA:""',
        );
        visitorData = _unwrapJsString(result);
      } catch (_) {}
    } catch (error, stack) {
      _log.warning(
        'Offscreen YouTube Music WebView cookie refresh failed.',
        error,
        stack,
      );
    } finally {
      if (session != null) {
        try {
          await session.close().timeout(const Duration(seconds: 5));
        } catch (_) {}
      }
    }

    final freshCookie = await readCookieHeader();
    if (!hasFullMusicSessionCookies(freshCookie)) {
      // Only return a merged result when the WebView actually produced
      // session cookies; avoid overwriting a working cookie with an
      // unauthenticated WebView jar that dropped __Secure-* cookies.
      return null;
    }
    final merged = seedCookie != null && seedCookie.isNotEmpty
        ? mergeHeaders(seedCookie, freshCookie)
        : freshCookie;
    return (cookie: merged, visitorData: visitorData);
  });

  static Future<void> clear() => _serialize(() async {
    if (WebViewPlatform.instance == null) return;
    await WebViewCookieManager().clearCookies();
  });

  static String? _unwrapJsString(Object? value) {
    if (value == null) return null;
    var text = value.toString().trim();
    if (text.isEmpty || text == 'null' || text == 'undefined') return null;
    if (text.length >= 2 && text.startsWith('"') && text.endsWith('"')) {
      try {
        final decoded = jsonDecode(text);
        if (decoded is String) text = decoded.trim();
      } catch (_) {
        text = text.substring(1, text.length - 1).trim();
      }
    }
    return text.isEmpty ? null : text;
  }

  static String? _findCaseInsensitiveString(Map map, String key) {
    final target = key.toLowerCase();
    for (final entry in map.entries) {
      if (entry.key.toString().toLowerCase() == target &&
          entry.value is String) {
        return entry.value as String;
      }
    }
    return null;
  }

  static Map? _findCaseInsensitiveMap(Map map, String key) {
    final target = key.toLowerCase();
    for (final entry in map.entries) {
      if (entry.key.toString().toLowerCase() == target && entry.value is Map) {
        return entry.value as Map;
      }
    }
    return null;
  }
}
