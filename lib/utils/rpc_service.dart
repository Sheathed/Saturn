import 'dart:async';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:saturn/service/discord_presence/saturn_discord_presence.dart';
import 'package:saturn/settings.dart';
import 'package:saturn/utils/app_config.dart';
import 'package:saturn/utils/desktop_window_state.dart';

export 'package:saturn/service/discord_presence/saturn_discord_presence.dart'
    show
        RPCTimestamps,
        RPCAssets,
        RPCButton,
        DiscordActivityType,
        DiscordStatusDisplayType;

/// Unified Discord Rich Presence service backed by:
/// - Native Rust `discord-ipc-0..9` on Linux / Windows / macOS
/// - Android Discord Social SDK (no-OAuth) on Android
class DiscordRPCService {
  static const String _applicationId = '882672432144592957';
  static DiscordRPCService? _instance;

  final DiscordPresenceBackend _backend = createDiscordPresenceBackend();
  Timer? _reconnectTimer;
  String? _cachedAppVersion;
  DiscordPresenceActivity? _lastActivity;
  bool _started = false;

  DiscordRPCService._();

  static Future<DiscordRPCService> getInstance() async {
    _instance ??= DiscordRPCService._();
    return _instance!;
  }

  static const List<({String token, String label})> customPlaceholders = [
    (token: '{title}', label: 'Song title'),
    (token: '{artist}', label: 'Artist'),
    (token: '{album}', label: 'Album'),
    (token: '{platform}', label: 'Platform'),
    (token: '{app}', label: 'App name'),
    (token: '{version}', label: 'App version'),
    (token: '{artists}', label: 'All artists'),
    (token: '{year}', label: 'Release year'),
    (token: '{date}', label: 'Release date'),
    (token: '{duration}', label: 'Track length'),
    (token: '{trackNumber}', label: 'Track number'),
    (token: '{discNumber}', label: 'Disc number'),
    (token: '{quality}', label: 'Audio quality'),
    (token: '{url}', label: 'Track link'),
  ];

  static DiscordStatusDisplayType statusDisplayTypeFromSetting(String mode) {
    switch (mode) {
      case 'name':
      case 'custom':
        return DiscordStatusDisplayType.name;
      case 'state':
        return DiscordStatusDisplayType.state;
      case 'details':
      default:
        return DiscordStatusDisplayType.details;
    }
  }

  /// Expands custom template placeholders and clamps to Discord's 128-char limit.
  static String formatCustomTemplate(
    String template, {
    required String songName,
    required String artist,
    required String album,
    String? platformName,
    required String appName,
    String? appVersion,
    Map<String, String> extraValues = const {},
  }) {
    final platform =
        (platformName != null && platformName.trim().isNotEmpty)
            ? platformName.trim()
            : appName;
    var base = template;
    // Longer tokens first so e.g. {artists} isn't clobbered by {artist}.
    base = base.replaceAll('{artists}', extraValues['artists'] ?? artist);
    for (final e in extraValues.entries) {
      if (e.key == 'artists') continue;
      base = base.replaceAll('{${e.key}}', e.value);
    }
    final expanded = base
        .replaceAll('{title}', songName)
        .replaceAll('{artist}', artist)
        .replaceAll('{album}', album)
        .replaceAll('{platform}', platform)
        .replaceAll('{app}', appName)
        .replaceAll('{version}', appVersion ?? '')
        .replaceAll(RegExp(r'\s{2,}'), ' ')
        .trim();
    if (expanded.isEmpty) return appName;
    return expanded.length > 128 ? expanded.substring(0, 128) : expanded;
  }

  void discordRPCController() {
    initialize();
  }

  void initialize() {
    if (_started) return;
    _started = true;
    DesktopWindowState.instance.renderingActive.removeListener(
      _onVisibilityChanged,
    );
    DesktopWindowState.instance.renderingActive.addListener(
      _onVisibilityChanged,
    );
    unawaited(_backend.initialize(_applicationId));
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer.periodic(const Duration(seconds: 10), (_) async {
      if (!settings.enableDiscordRPC) {
        _reconnectTimer?.cancel();
        _reconnectTimer = null;
        _started = false;
        return;
      }
      if (!DesktopWindowState.instance.isRenderingActive &&
          _lastActivity == null) {
        return;
      }
      if (!_backend.isConnected) {
        final ok = await _backend.initialize(_applicationId);
        if (ok && _lastActivity != null) {
          await _backend.setActivity(_lastActivity!);
        }
      }
    });
  }

  Future<void> updateRPC(
    String songName,
    String artist,
    String albumArt,
    String album, {
    RPCTimestamps? timestamps,
    String? platformName,
    String? shareUrl,
    Map<String, String> extraValues = const {},
  }) async {
    if (!settings.enableDiscordRPC) {
      await clearRPC();
      return;
    }
    if (!_started) initialize();

    _cachedAppVersion ??= (await PackageInfo.fromPlatform()).version;
    final isCustom = settings.discordRpcDisplayMode == 'custom';
    final customName = isCustom
        ? formatCustomTemplate(
            settings.discordRpcCustomTemplate,
            songName: songName,
            artist: artist,
            album: album,
            platformName: platformName,
            appName: appTitle,
            appVersion: _cachedAppVersion,
            extraValues: {...extraValues, 'url': shareUrl ?? ''},
          )
        : null;
    final activity = DiscordPresenceActivity(
      name: customName,
      state: artist,
      details: songName,
      timestamps: timestamps,
      assets: RPCAssets(
        largeImage:
            (albumArt.isEmpty || albumArt == 'null') ? null : albumArt,
        largeText:
            platformName != null
                ? (album.isEmpty ? platformName : '$album on $platformName')
                : (album.isEmpty ? null : album),
        smallImage:
            'https://cdn.discordapp.com/app-assets/$_applicationId/1274666303168188476.png',
        smallText: '$appTitle v$_cachedAppVersion',
      ),
      buttons: [
        RPCButton(
          label:
              platformName != null
                  ? 'Listen on $platformName'
                  : 'Download Saturn',
          url: shareUrl ?? 'https://saturn.kim/',
        ),
      ],
      activityType: DiscordActivityType.listening,
      statusDisplayType: statusDisplayTypeFromSetting(
        settings.discordRpcDisplayMode,
      ),
    );
    _lastActivity = activity;
    await _backend.setActivity(activity);
  }

  Future<void> clearRPC() async {
    _lastActivity = null;
    await _backend.clearActivity();
    if (!settings.enableDiscordRPC) {
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      _started = false;
    }
  }

  void disconnect() {
    _lastActivity = null;
    unawaited(_backend.disconnect());
  }

  void _onVisibilityChanged() {
    if (!settings.enableDiscordRPC ||
        !DesktopWindowState.instance.isRenderingActive) {
      return;
    }
    final activity = _lastActivity;
    if (activity == null) return;
    unawaited(() async {
      if (!_backend.isConnected) {
        await _backend.initialize(_applicationId);
      }
      if (_backend.isConnected && _lastActivity != null) {
        await _backend.setActivity(_lastActivity!);
      }
    }());
  }

  void dispose() {
    if (!_started) return;
    DesktopWindowState.instance.renderingActive.removeListener(
      _onVisibilityChanged,
    );
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _lastActivity = null;
    unawaited(_backend.disconnect());
    _started = false;
  }
}
