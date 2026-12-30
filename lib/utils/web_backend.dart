import 'package:http/http.dart' as http;

import 'web_backend_io.dart' if (dart.library.js_interop) 'web_backend_web.dart'
    as impl;

/// Public profile metadata returned by `saturn_web_server`.
class WebProfile {
  final String id;
  final String name;
  final String avatarColor;
  final String? avatarUrl;
  final bool isAdmin;
  final String lockType; // 'none' | 'pin' | 'password'
  final bool isOidc;
  final String? oidcEmail;

  const WebProfile({
    required this.id,
    required this.name,
    required this.avatarColor,
    this.avatarUrl,
    required this.isAdmin,
    required this.lockType,
    required this.isOidc,
    this.oidcEmail,
  });

  bool get isLocked => lockType == 'pin' || lockType == 'password';

  factory WebProfile.fromJson(Map<String, dynamic> json) {
    return WebProfile(
      id: json['id']?.toString() ?? '',
      name: json['name']?.toString() ?? 'User',
      avatarColor: json['avatarColor']?.toString() ?? '#D0BCFF',
      avatarUrl: json['avatarUrl']?.toString(),
      isAdmin: json['isAdmin'] == true,
      lockType: json['lockType']?.toString() ?? 'none',
      isOidc: json['isOidc'] == true,
      oidcEmail: json['oidcEmail']?.toString(),
    );
  }
}

/// Platform-aware bridge to the self-hosted Saturn Web Server (`saturn_web_server`).
///
/// On native platforms, all methods are lightweight no-ops / passthroughs.
/// On Flutter Web, this manages:
/// - `/api/config` discovery (`sharedMode`, `profilesEnabled`, OIDC, active session)
/// - `/api/profiles` & `/api/auth/*` multi-user profiles, PIN/password auth, and OIDC SSO
/// - `/api/state` per-profile isolated persistence (or `localStorage` fallback)
/// - `/api/proxy` transparent CORS-free HTTP proxying (including custom headers & `Set-Cookie`)
/// - `/api/stream` same-origin audio streaming with optional on-the-fly Blowfish-CBC stripe decryption
class WebBackend {
  WebBackend._();

  /// Whether the web server is running in server-persisted state mode.
  static bool get sharedMode => impl.sharedMode;

  /// Whether multi-user profiles are enabled by the web server.
  static bool get profilesEnabled => impl.profilesEnabled;

  /// Whether at least one profile has been created on the server.
  static bool get hasProfiles => impl.hasProfiles;

  /// Whether OIDC SSO is configured on the web server.
  static bool get oidcEnabled => impl.oidcEnabled;

  /// Display name for the configured OIDC provider (e.g. "Authentik", "SSO").
  static String? get oidcDisplayName => impl.oidcDisplayName;

  /// Whether the browser currently has an authenticated profile session.
  static bool get isAuthenticated => impl.isAuthenticated;

  /// Currently signed-in web profile, if any.
  static WebProfile? get activeProfile => impl.activeProfile;

  /// Whether the web backend has completed initialization.
  static bool get initialized => impl.initialized;

  /// Initialize the web backend (fetches `/api/config` and hydrates `/api/state` if authenticated).
  static Future<void> init() => impl.init();

  /// Fetches `/api/state` for the active authenticated profile into memory.
  static Future<void> hydrateState() => impl.hydrateState();

  /// Lists all profiles on the server (sanitized public metadata).
  static Future<List<WebProfile>> listProfiles() => impl.listProfiles();

  /// Creates the initial admin profile on first run and signs in.
  static Future<WebProfile> setupAdminProfile({
    required String name,
    String? avatarColor,
    String lockType = 'none',
    String? secret,
  }) => impl.setupAdminProfile(
    name: name,
    avatarColor: avatarColor,
    lockType: lockType,
    secret: secret,
  );

  /// Signs into an existing local profile (verifying PIN/password if locked).
  static Future<WebProfile> loginProfile({
    required String profileId,
    String? secret,
  }) => impl.loginProfile(profileId: profileId, secret: secret);

  /// Clears the session cookie and optionally reloads the web app to return to the profile picker.
  static Future<void> logoutProfile({bool reloadPage = true}) =>
      impl.logoutProfile(reloadPage: reloadPage);

  /// Initiates top-level browser redirect to `/api/auth/oidc/login`.
  static void startOidcLogin() => impl.startOidcLogin();

  /// Admin-only: creates a new local profile.
  static Future<WebProfile> createProfile({
    required String name,
    String? avatarColor,
    String lockType = 'none',
    String? secret,
    bool isAdmin = false,
  }) => impl.createProfile(
    name: name,
    avatarColor: avatarColor,
    lockType: lockType,
    secret: secret,
    isAdmin: isAdmin,
  );

  /// Updates a profile's name, avatar color, lock settings, or admin flag.
  static Future<WebProfile> updateProfile(
    String id, {
    String? name,
    String? avatarColor,
    String? lockType,
    String? secret,
    bool? isAdmin,
  }) => impl.updateProfile(
    id,
    name: name,
    avatarColor: avatarColor,
    lockType: lockType,
    secret: secret,
    isAdmin: isAdmin,
  );

  /// Admin-only: deletes a profile and its isolated state directory.
  static Future<void> deleteProfile(String id) => impl.deleteProfile(id);

  /// Reloads the web page at `/` (used after switching profiles for clean state isolation).
  static void reloadApp() => impl.reloadApp();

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
