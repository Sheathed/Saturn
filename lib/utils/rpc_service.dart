import 'dart:async';

import 'package:package_info_plus/package_info_plus.dart';
import 'package:saturn/service/discord_presence/saturn_discord_presence.dart';
import 'package:saturn/settings.dart';
import 'package:saturn/utils/app_config.dart';

export 'package:saturn/service/discord_presence/saturn_discord_presence.dart'
    show RPCTimestamps, RPCAssets, RPCButton, DiscordActivityType;

/// Unified Discord Rich Presence service backed by:
/// - Native Rust `discord-ipc-0..9` on Linux / Windows / macOS
/// - Android Discord Social SDK (no-OAuth) on Android
class DiscordRPCService {
  static const String _applicationId = '882672432144592957';
  static DiscordRPCService? _instance;

  final DiscordPresenceBackend _backend = createDiscordPresenceBackend();
  Timer? _reconnectTimer;
  String? _cachedAppVersion;
  bool _started = false;

  DiscordRPCService._();

  static Future<DiscordRPCService> getInstance() async {
    _instance ??= DiscordRPCService._();
    return _instance!;
  }

  void discordRPCController() {
    initialize();
  }

  void initialize() {
    if (_started) return;
    _started = true;
    unawaited(_backend.initialize(_applicationId));
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!settings.enableDiscordRPC) return;
      if (!_backend.isConnected) {
        unawaited(_backend.initialize(_applicationId));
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
  }) async {
    if (!settings.enableDiscordRPC) {
      await clearRPC();
      return;
    }
    if (!_started) initialize();

    _cachedAppVersion ??= (await PackageInfo.fromPlatform()).version;
    final activity = DiscordPresenceActivity(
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
        smallImage: 'small',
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
      statusDisplayType: DiscordStatusDisplayType.details,
    );
    await _backend.setActivity(activity);
  }

  Future<void> clearRPC() async {
    await _backend.clearActivity();
  }

  void disconnect() {
    unawaited(_backend.disconnect());
  }

  void dispose() {
    if (!_started) return;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    unawaited(_backend.disconnect());
    _started = false;
  }
}
