import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../../settings.dart' as app_settings;

/// Response from Google's OAuth 2.0 Device Authorization endpoint.
class YouTubeDeviceCodeResponse {
  const YouTubeDeviceCodeResponse({
    required this.deviceCode,
    required this.userCode,
    required this.verificationUrl,
    required this.expiresIn,
    required this.interval,
  });

  final String deviceCode;
  final String userCode;
  final String verificationUrl;
  final int expiresIn;
  final int interval;
}

/// Result of a single token-poll attempt during Device Authorization.
enum YouTubeDevicePollStatus {
  pending,
  slowDown,
  authorized,
  denied,
  expired,
  error,
}

class YouTubeDevicePollResult {
  const YouTubeDevicePollResult(this.status, {this.errorMessage});

  final YouTubeDevicePollStatus status;
  final String? errorMessage;
}

/// Manages user-supplied Google OAuth 2.0 credentials (TV / Limited-Input
/// Device flow) and YouTube Data API v3 calls for "Enhanced Login" features
/// such as exact Liked Songs (`LL`) and playlist `addedDate` timestamps.
///
/// All credentials and tokens are stored locally under
/// `settings.platformConfigs['youtube_music']['enhancedOAuth']`, which is
/// excluded from Saturn Connect sync.
class YouTubeDataApiOAuth {
  YouTubeDataApiOAuth._();
  static final YouTubeDataApiOAuth instance = YouTubeDataApiOAuth._();

  static const String scope = 'https://www.googleapis.com/auth/youtube.readonly';
  static const String _deviceCodeEndpoint =
      'https://oauth2.googleapis.com/device/code';
  static const String _tokenEndpoint = 'https://oauth2.googleapis.com/token';
  static const String _playlistItemsEndpoint =
      'https://www.googleapis.com/youtube/v3/playlistItems';

  static const String _configKey = 'enhancedOAuth';

  final Logger _log = Logger('YouTubeDataApiOAuth');
  final http.Client _http = http.Client();

  Future<Map<String, int>>? _syncInFlight;
  Map<String, int>? _memoryTimestamps;

  Map<String, dynamic> _readOAuthConfig() {
    final yt = app_settings.settings.platformConfigs['youtube_music'];
    if (yt is Map && yt[_configKey] is Map) {
      return Map<String, dynamic>.from(yt[_configKey] as Map);
    }
    return <String, dynamic>{};
  }

  Future<void> _writeOAuthConfig(Map<String, dynamic> oauthConfig) async {
    final existingYt = app_settings.settings.platformConfigs['youtube_music'];
    final ytConfig = existingYt is Map
        ? Map<String, dynamic>.from(existingYt)
        : <String, dynamic>{};
    ytConfig[_configKey] = oauthConfig;
    app_settings.settings.platformConfigs['youtube_music'] = ytConfig;
    await app_settings.settings.save();
  }

  String get clientId => (_readOAuthConfig()['clientId'] as String?) ?? '';
  String get clientSecret =>
      (_readOAuthConfig()['clientSecret'] as String?) ?? '';
  String? get refreshToken => _readOAuthConfig()['refreshToken'] as String?;
  String? get accessToken => _readOAuthConfig()['accessToken'] as String?;

  bool get isConnected =>
      clientId.isNotEmpty &&
      clientSecret.isNotEmpty &&
      ((refreshToken?.isNotEmpty ?? false) ||
          (accessToken?.isNotEmpty ?? false));

  int? get lastSyncedAtMs => _readOAuthConfig()['likedTimestampsSyncedAtMs']
      is num
      ? (_readOAuthConfig()['likedTimestampsSyncedAtMs'] as num).toInt()
      : null;

  /// Cached map of `videoId -> addedTimestampMs` (UTC epoch milliseconds).
  Map<String, int> get cachedLikedTimestamps {
    if (_memoryTimestamps != null) {
      return Map<String, int>.unmodifiable(_memoryTimestamps!);
    }
    final raw = _readOAuthConfig()['likedTimestamps'];
    final parsed = <String, int>{};
    if (raw is Map) {
      for (final entry in raw.entries) {
        final key = entry.key.toString();
        final value = entry.value;
        if (key.isNotEmpty && value is num) {
          parsed[key] = value.toInt();
        }
      }
    }
    _memoryTimestamps = parsed;
    return Map<String, int>.unmodifiable(parsed);
  }

  /// Extracts `client_id` and `client_secret` from a Google Cloud Console
  /// downloaded OAuth client JSON string (supports `installed`, `web`, or flat
  /// JSON objects).
  static ({String clientId, String clientSecret})? parseClientJson(String raw) {
    final trimmed = raw.trim();
    if (!trimmed.startsWith('{')) return null;
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is! Map) return null;
      Map? inner;
      if (decoded['installed'] is Map) {
        inner = decoded['installed'] as Map;
      } else if (decoded['web'] is Map) {
        inner = decoded['web'] as Map;
      } else {
        inner = decoded;
      }
      final id = inner['client_id']?.toString().trim() ?? '';
      final secret = inner['client_secret']?.toString().trim() ?? '';
      if (id.isEmpty) return null;
      return (clientId: id, clientSecret: secret);
    } catch (_) {
      return null;
    }
  }

  /// Saves the user's OAuth client credentials without starting authorization.
  Future<void> saveClientCredentials({
    required String clientId,
    required String clientSecret,
  }) async {
    final config = _readOAuthConfig()
      ..['clientId'] = clientId.trim()
      ..['clientSecret'] = clientSecret.trim();
    await _writeOAuthConfig(config);
  }

  /// Starts Google's TV / Limited-Input Device authorization flow.
  Future<YouTubeDeviceCodeResponse> startDeviceAuth({
    required String clientId,
    required String clientSecret,
  }) async {
    final trimmedId = clientId.trim();
    final trimmedSecret = clientSecret.trim();
    if (trimmedId.isEmpty || trimmedSecret.isEmpty) {
      throw const FormatException(
        'Both Client ID and Client Secret are required.',
      );
    }

    await saveClientCredentials(
      clientId: trimmedId,
      clientSecret: trimmedSecret,
    );

    final response = await _http.post(
      Uri.parse(_deviceCodeEndpoint),
      headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
      body: {'client_id': trimmedId, 'scope': scope},
    );

    Map<String, dynamic> data;
    try {
      data = jsonDecode(response.body) as Map<String, dynamic>;
    } catch (_) {
      throw Exception(
        'Unexpected response from Google OAuth (${response.statusCode}).',
      );
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      final err =
          data['error_description']?.toString() ??
          data['error']?.toString() ??
          'HTTP ${response.statusCode}';
      throw Exception('Google OAuth error: $err');
    }

    final deviceCode = data['device_code']?.toString() ?? '';
    final userCode = data['user_code']?.toString() ?? '';
    final verificationUrl =
        data['verification_url']?.toString() ?? 'https://www.google.com/device';
    final expiresIn = (data['expires_in'] as num?)?.toInt() ?? 1800;
    final interval = (data['interval'] as num?)?.toInt() ?? 5;

    if (deviceCode.isEmpty || userCode.isEmpty) {
      throw Exception('Google OAuth did not return a device code.');
    }

    return YouTubeDeviceCodeResponse(
      deviceCode: deviceCode,
      userCode: userCode,
      verificationUrl: verificationUrl,
      expiresIn: expiresIn,
      interval: interval,
    );
  }

  /// Polls Google's token endpoint once for a pending Device Authorization.
  Future<YouTubeDevicePollResult> pollDeviceToken({
    required String clientId,
    required String clientSecret,
    required String deviceCode,
  }) async {
    final response = await _http.post(
      Uri.parse(_tokenEndpoint),
      headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
      body: {
        'client_id': clientId.trim(),
        'client_secret': clientSecret.trim(),
        'device_code': deviceCode,
        'grant_type': 'urn:ietf:params:oauth:grant-type:device_code',
      },
    );

    Map<String, dynamic> data;
    try {
      data = jsonDecode(response.body) as Map<String, dynamic>;
    } catch (_) {
      return YouTubeDevicePollResult(
        YouTubeDevicePollStatus.error,
        errorMessage: 'Unexpected token response (${response.statusCode}).',
      );
    }

    if (response.statusCode >= 200 && response.statusCode < 300) {
      final access = data['access_token']?.toString() ?? '';
      final refresh = data['refresh_token']?.toString();
      final expiresIn = (data['expires_in'] as num?)?.toInt() ?? 3600;
      if (access.isEmpty) {
        return const YouTubeDevicePollResult(
          YouTubeDevicePollStatus.error,
          errorMessage: 'Google OAuth returned an empty access token.',
        );
      }
      final expiresAtMs =
          DateTime.now().millisecondsSinceEpoch + (expiresIn * 1000);
      final config = _readOAuthConfig()
        ..['clientId'] = clientId.trim()
        ..['clientSecret'] = clientSecret.trim()
        ..['accessToken'] = access
        ..['expiresAtMs'] = expiresAtMs;
      if (refresh != null && refresh.isNotEmpty) {
        config['refreshToken'] = refresh;
      }
      await _writeOAuthConfig(config);
      return const YouTubeDevicePollResult(YouTubeDevicePollStatus.authorized);
    }

    final error = data['error']?.toString() ?? '';
    final description = data['error_description']?.toString();
    switch (error) {
      case 'authorization_pending':
        return const YouTubeDevicePollResult(YouTubeDevicePollStatus.pending);
      case 'slow_down':
        return const YouTubeDevicePollResult(YouTubeDevicePollStatus.slowDown);
      case 'access_denied':
        return YouTubeDevicePollResult(
          YouTubeDevicePollStatus.denied,
          errorMessage: description ?? 'Authorization was denied.',
        );
      case 'expired_token':
        return YouTubeDevicePollResult(
          YouTubeDevicePollStatus.expired,
          errorMessage: description ?? 'Device code expired. Please try again.',
        );
      default:
        return YouTubeDevicePollResult(
          YouTubeDevicePollStatus.error,
          errorMessage: description ?? (error.isEmpty ? 'OAuth error' : error),
        );
    }
  }

  /// Disconnects Enhanced Login (clears OAuth tokens and cached timestamps).
  /// Set [clearClientCredentials] to also wipe the saved Client ID / Secret.
  Future<void> disconnect({bool clearClientCredentials = false}) async {
    _memoryTimestamps = <String, int>{};
    final config = _readOAuthConfig()
      ..remove('accessToken')
      ..remove('refreshToken')
      ..remove('expiresAtMs')
      ..remove('likedTimestamps')
      ..remove('likedTimestampsSyncedAtMs');
    if (clearClientCredentials) {
      config
        ..remove('clientId')
        ..remove('clientSecret');
    }
    await _writeOAuthConfig(config);
  }

  /// Returns a valid OAuth2 access token, refreshing it automatically if
  /// expired or expiring within 2 minutes.
  Future<String?> getValidAccessToken() async {
    final config = _readOAuthConfig();
    final cId = (config['clientId'] as String?) ?? '';
    final cSecret = (config['clientSecret'] as String?) ?? '';
    final access = config['accessToken'] as String?;
    final refresh = config['refreshToken'] as String?;
    final expiresAtMs = (config['expiresAtMs'] as num?)?.toInt();

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (access != null &&
        access.isNotEmpty &&
        expiresAtMs != null &&
        expiresAtMs > nowMs + const Duration(minutes: 2).inMilliseconds) {
      return access;
    }

    if (cId.isEmpty ||
        cSecret.isEmpty ||
        refresh == null ||
        refresh.isEmpty) {
      return access != null && access.isNotEmpty ? access : null;
    }

    try {
      final response = await _http.post(
        Uri.parse(_tokenEndpoint),
        headers: const {'Content-Type': 'application/x-www-form-urlencoded'},
        body: {
          'client_id': cId,
          'client_secret': cSecret,
          'refresh_token': refresh,
          'grant_type': 'refresh_token',
        },
      );
      if (response.statusCode < 200 || response.statusCode >= 300) {
        _log.warning(
          'YouTube OAuth token refresh failed (${response.statusCode}): '
          '${response.body}',
        );
        return null;
      }
      final data = jsonDecode(response.body) as Map<String, dynamic>;
      final newAccess = data['access_token']?.toString() ?? '';
      final expiresIn = (data['expires_in'] as num?)?.toInt() ?? 3600;
      if (newAccess.isEmpty) return null;

      config
        ..['accessToken'] = newAccess
        ..['expiresAtMs'] = nowMs + (expiresIn * 1000);
      await _writeOAuthConfig(config);
      return newAccess;
    } catch (error, stack) {
      _log.warning('Error refreshing YouTube OAuth access token.', error, stack);
      return null;
    }
  }

  /// Records a track liked inside Saturn immediately in the local cache.
  Future<void> recordLocalLike(String videoId) async {
    if (!isConnected || videoId.isEmpty) return;
    final map = Map<String, int>.from(cachedLikedTimestamps);
    map[videoId] = DateTime.now().millisecondsSinceEpoch;
    _memoryTimestamps = map;
    final config = _readOAuthConfig()..['likedTimestamps'] = map;
    await _writeOAuthConfig(config);
  }

  /// Removes a track unliked inside Saturn from the local cache.
  Future<void> removeLocalLike(String videoId) async {
    if (videoId.isEmpty) return;
    final map = Map<String, int>.from(cachedLikedTimestamps);
    if (map.remove(videoId) == null) return;
    _memoryTimestamps = map;
    final config = _readOAuthConfig()..['likedTimestamps'] = map;
    await _writeOAuthConfig(config);
  }

  /// Syncs exact `snippet.publishedAt` timestamps for the user's Liked Videos
  /// (`LL`, which is a superset of Liked Music `LM`) from YouTube Data API v3.
  ///
  /// When [forceFullSync] is `false` and a local cache already exists, paging
  /// stops as soon as an entire page of 50 items is already cached (costing
  /// just 1 quota unit on routine refreshes).
  Future<Map<String, int>> syncLikedTimestamps({
    bool forceFullSync = false,
    int maxPages = 100,
  }) {
    if (!isConnected) {
      return Future.value(const <String, int>{});
    }
    final inFlight = _syncInFlight;
    if (inFlight != null && !forceFullSync) {
      return inFlight;
    }
    final future = _performSyncLikedTimestamps(
      forceFullSync: forceFullSync,
      maxPages: maxPages,
    );
    _syncInFlight = future;
    return future.whenComplete(() {
      if (identical(_syncInFlight, future)) {
        _syncInFlight = null;
      }
    });
  }

  Future<Map<String, int>> _performSyncLikedTimestamps({
    required bool forceFullSync,
    required int maxPages,
  }) async {
    final existing = Map<String, int>.from(cachedLikedTimestamps);
    final updated = forceFullSync ? <String, int>{} : Map<String, int>.from(existing);
    final token = await getValidAccessToken();
    if (token == null || token.isEmpty) {
      return Map<String, int>.unmodifiable(existing);
    }

    String? pageToken;
    var pagesFetched = 0;

    try {
      while (pagesFetched < maxPages) {
        final uri = Uri.parse(_playlistItemsEndpoint).replace(
          queryParameters: {
            'part': 'snippet',
            'playlistId': 'LL',
            'maxResults': '50',
            if (pageToken != null && pageToken.isNotEmpty)
              'pageToken': pageToken,
          },
        );
        final response = await _http.get(
          uri,
          headers: {'Authorization': 'Bearer $token'},
        );
        if (response.statusCode < 200 || response.statusCode >= 300) {
          _log.warning(
            'YouTube Data API playlistItems(LL) failed (${response.statusCode}): '
            '${response.body}',
          );
          break;
        }
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final items = data['items'];
        if (items is! List || items.isEmpty) break;

        var newOnPage = 0;
        for (final rawItem in items) {
          if (rawItem is! Map) continue;
          final snippet = rawItem['snippet'];
          if (snippet is! Map) continue;
          final resourceId = snippet['resourceId'];
          final videoId = resourceId is Map
              ? resourceId['videoId']?.toString()
              : null;
          final publishedAt = snippet['publishedAt']?.toString();
          if (videoId == null || videoId.isEmpty || publishedAt == null) {
            continue;
          }
          final ms = DateTime.tryParse(publishedAt)?.millisecondsSinceEpoch;
          if (ms == null) continue;
          if (!existing.containsKey(videoId)) {
            newOnPage++;
          }
          updated[videoId] = ms;
        }

        pagesFetched++;
        pageToken = data['nextPageToken']?.toString();
        if (pageToken == null || pageToken.isEmpty) break;

        // Incremental sync optimization: stop once we hit a page with zero
        // newly-liked items and we already have a populated cache.
        if (!forceFullSync && existing.isNotEmpty && newOnPage == 0) {
          break;
        }
      }
    } catch (error, stack) {
      _log.warning(
        'Error syncing YouTube liked timestamps via Data API v3.',
        error,
        stack,
      );
    }

    if (updated.isNotEmpty) {
      _memoryTimestamps = updated;
      final config = _readOAuthConfig()
        ..['likedTimestamps'] = updated
        ..['likedTimestampsSyncedAtMs'] = DateTime.now().millisecondsSinceEpoch;
      await _writeOAuthConfig(config);
    }
    return Map<String, int>.unmodifiable(updated);
  }

  /// Fetches `videoId -> addedTimestampMs` for a specific YouTube playlist ID.
  Future<Map<String, int>> fetchPlaylistTimestamps(
    String playlistId, {
    int maxPages = 40,
  }) async {
    if (!isConnected || playlistId.isEmpty) return const {};
    final token = await getValidAccessToken();
    if (token == null || token.isEmpty) return const {};

    var normalizedId = playlistId;
    if (normalizedId.startsWith('VL')) {
      normalizedId = normalizedId.substring(2);
    }
    if (normalizedId == 'LM') normalizedId = 'LL';

    final result = <String, int>{};
    String? pageToken;
    var pages = 0;

    try {
      while (pages < maxPages) {
        final uri = Uri.parse(_playlistItemsEndpoint).replace(
          queryParameters: {
            'part': 'snippet',
            'playlistId': normalizedId,
            'maxResults': '50',
            if (pageToken != null && pageToken.isNotEmpty)
              'pageToken': pageToken,
          },
        );
        final response = await _http.get(
          uri,
          headers: {'Authorization': 'Bearer $token'},
        );
        if (response.statusCode < 200 || response.statusCode >= 300) {
          break;
        }
        final data = jsonDecode(response.body) as Map<String, dynamic>;
        final items = data['items'];
        if (items is! List || items.isEmpty) break;
        for (final rawItem in items) {
          if (rawItem is! Map) continue;
          final snippet = rawItem['snippet'];
          if (snippet is! Map) continue;
          final resourceId = snippet['resourceId'];
          final videoId = resourceId is Map
              ? resourceId['videoId']?.toString()
              : null;
          final publishedAt = snippet['publishedAt']?.toString();
          if (videoId == null || videoId.isEmpty || publishedAt == null) {
            continue;
          }
          final ms = DateTime.tryParse(publishedAt)?.millisecondsSinceEpoch;
          if (ms != null) result[videoId] = ms;
        }
        pages++;
        pageToken = data['nextPageToken']?.toString();
        if (pageToken == null || pageToken.isEmpty) break;
      }
    } catch (error, stack) {
      _log.warning(
        'Error fetching YouTube playlist timestamps ($normalizedId).',
        error,
        stack,
      );
    }
    return result;
  }
}
