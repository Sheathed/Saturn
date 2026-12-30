import 'dart:async';

import '../settings.dart';
import 'music_platform.dart';

/// Central registry of compiled-in platform plugins.
///
/// Usage:
///   PlatformRegistry.instance.register(DeezerPlatform());
///   PlatformRegistry.instance.register(SoundCloudPlatform());
class PlatformRegistry {
  PlatformRegistry._();
  static final PlatformRegistry instance = PlatformRegistry._();

  final Map<String, MusicPlatform> _platforms = {};

  /// Register a platform. Called once at app startup in [prepareRun].
  void register(MusicPlatform platform) {
    _platforms[platform.platformId] = platform;
  }

  /// Look up a platform by its stable ID.
  MusicPlatform? get(String platformId) => _platforms[platformId];

  /// Ask each registered platform whether it recognizes a music URL.
  /// The preferred platform is checked first so links remain predictable when
  /// URL patterns overlap between services.
  Future<PlatformLinkResponse?> parseMusicLink(
    String url, {
    String? preferredPlatformId,
  }) async {
    final preferredPlatform = preferredPlatformId == null
        ? null
        : _platforms[preferredPlatformId];
    final orderedPlatforms = <MusicPlatform>[
      ?preferredPlatform,
      ..._platforms.values.where(
        (platform) => platform.platformId != preferredPlatformId,
      ),
    ];

    for (final platform in orderedPlatforms) {
      try {
        final response = await platform.parseLink(url);
        if (response != null) return response;
      } catch (_) {
        // A platform that cannot parse this URL should not block other
        // registered platforms from recognizing it.
      }
    }
    return null;
  }

  /// All registered platforms.
  List<MusicPlatform> get allPlatforms => _platforms.values.toList();

  static bool _hasSavedCredentials(String platformId) {
    final cfg = settings.platformConfigs[platformId];
    if (cfg is! Map || cfg.isEmpty) return false;
    return cfg.values.any((v) => v != null && v != false && v != '');
  }

  /// Platforms the user is currently authenticated with.
  ///
  /// Checks all platforms in parallel with a bounded timeout so a slow or
  /// freshly-booted network cannot stall app startup for 30–60+ seconds.
  Future<List<MusicPlatform>> get loggedInPlatforms async {
    final platforms = _platforms.values.toList();
    final statuses = await Future.wait<bool>(
      platforms.map((p) async {
        try {
          return await p.isLoggedIn().timeout(const Duration(seconds: 4));
        } on TimeoutException {
          return _hasSavedCredentials(p.platformId);
        } catch (_) {
          return false;
        }
      }),
    );
    final result = <MusicPlatform>[];
    for (int i = 0; i < platforms.length; i++) {
      if (statuses[i]) result.add(platforms[i]);
    }
    return result;
  }

  bool get isEmpty => _platforms.isEmpty;
}
