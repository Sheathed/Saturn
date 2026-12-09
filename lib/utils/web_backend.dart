import 'package:http/http.dart' as http;

import 'web_backend_io.dart' if (dart.library.js_interop) 'web_backend_web.dart'
    as impl;

/// Platform-aware bridge to the self-hosted Saturn Web Server (`saturn_web_server`).
///
/// On native platforms, all methods are lightweight no-ops / passthroughs.
/// On Flutter Web, this manages:
/// - `/api/config` discovery (`sharedMode`)
/// - `/api/state` site-wide shared persistence (or `localStorage` fallback)
/// - `/api/proxy` transparent CORS-free HTTP proxying (including custom headers & `Set-Cookie`)
/// - `/api/stream` same-origin audio streaming with optional on-the-fly Blowfish-CBC stripe decryption
class WebBackend {
  WebBackend._();

  /// Whether the web server is running in site-wide shared state mode.
  static bool get sharedMode => impl.sharedMode;

  /// Whether the web backend has completed initialization.
  static bool get initialized => impl.initialized;

  /// Initialize the web backend (fetches `/api/config` and hydrates `/api/state` on web).
  static Future<void> init() => impl.init();

  /// Read a persisted state blob by key (`settings`, `metacache`, `playback`, etc.).
  static String? readState(String key) => impl.readState(key);

  /// Write a persisted state blob by key (updates memory immediately and persists to server/localStorage).
  static Future<void> writeState(String key, String value) =>
      impl.writeState(key, value);

  /// Delete a persisted state blob by key.
  static Future<void> deleteState(String key) => impl.deleteState(key);

  /// Rewrite an external URL to go through the same-origin `/api/proxy` endpoint on web.
  static Uri proxyUri(Uri target) => impl.proxyUri(target);

  /// Rewrite an external image URL to go through `/api/proxy` on web (no-op on native).
  static String proxyImageUrl(String url) => impl.proxyImageUrl(url);

  /// Build a same-origin `/api/stream` URL for browser `<audio>` playback (with optional Blowfish-CBC stripe key).
  static String streamUrl(
    String targetUrl, {
    List<int>? blowfishStripeKey,
    Map<String, String>? headers,
    String? contentType,
  }) => impl.streamUrl(
    targetUrl,
    blowfishStripeKey: blowfishStripeKey,
    headers: headers,
    contentType: contentType,
  );

  /// Create the default `package:http` client (transparently proxying external requests on web).
  static http.Client createHttpClient() => impl.createHttpClient();
}
