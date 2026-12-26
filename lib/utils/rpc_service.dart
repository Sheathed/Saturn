import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:logging/logging.dart';
import 'package:universal_io/io.dart';
import 'package:saturn/router/app_router.dart';
import 'package:saturn/service/club_service.dart';
import 'package:saturn/service/discord_presence/saturn_discord_presence.dart';
import 'package:saturn/ui/cached_image.dart';
import 'package:saturn/ui/music_link_navigation.dart';
import 'package:saturn/settings.dart';
import 'package:saturn/utils/app_config.dart';
import 'package:saturn/utils/desktop_window_state.dart';
import 'package:saturn/utils/single_instance.dart';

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
  static bool _launchProtocolRegistered = false;
  static DiscordRPCService? _instance;

  final DiscordPresenceBackend _backend = createDiscordPresenceBackend();
  Timer? _reconnectTimer;
  Timer? _joinPollTimer;
  StreamSubscription<void>? _backendReadySubscription;
  String? _cachedAppVersion;
  DiscordPresenceActivity? _lastActivity;
  DateTime? _nextReconnectAt;
  int _reconnectFailures = 0;
  bool _reconnectInFlight = false;
  bool _restoreInFlight = false;
  bool _started = false;

  static const _reconnectDelays = [2, 5, 10, 20, 30, 60];

  DiscordRPCService._();

  static Future<DiscordRPCService> getInstance() async {
    _instance ??= DiscordRPCService._();
    return _instance!;
  }

  static const Map<String, List<({String token, String label})>>
  customPlaceholderGroups = {
    'Track': [
      (token: '%title%', label: 'Song title'),
      (token: '%artist%', label: 'Artist'),
      (token: '%artists%', label: 'All artists'),
      (token: '%album%', label: 'Album'),
    ],
    'App': [
      (token: '%platform%', label: 'Platform'),
      (token: '%app%', label: 'App name'),
      (token: '%version%', label: 'App version'),
    ],
    'Track details': [
      (token: '%year%', label: 'Release year'),
      (token: '%date%', label: 'Release date'),
      (token: '%duration%', label: 'Track length'),
      (token: '%trackNumber%', label: 'Track number'),
      (token: '%discNumber%', label: 'Disc number'),
      (token: '%quality%', label: 'Audio quality'),
    ],
    'Links': [(token: '%url%', label: 'Track link')],
  };

  static List<({String token, String label})> get customPlaceholders =>
      customPlaceholderGroups.values.expand((group) => group).toList();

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

  /// Expands percent tokens, then clamps to Discord's 128-character limit.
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
    final values = <String, String>{
      'title': songName,
      'artist': artist,
      'artists': extraValues['artists'] ?? artist,
      'album': album,
      'platform': platform,
      'app': appName,
      'version': appVersion ?? '',
      ...extraValues,
    };
    final expanded = template
        .replaceAllMapped(
          RegExp(r'%([A-Za-z][A-Za-z0-9]*)%'),
          (match) => values[match[1]] ?? match[0]!,
        )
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
    _backendReadySubscription ??= _backend.onReady.listen((_) {
      unawaited(_restoreActivityAfterReconnect());
    });
    unawaited(_backend.initialize(_applicationId));
    unawaited(_registerDiscordLaunchProtocol());
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer.periodic(const Duration(seconds: 5), (_) async {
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
      await _maintainConnection();
    });
    _joinPollTimer?.cancel();
    _joinPollTimer = Timer.periodic(const Duration(milliseconds: 600), (_) {
      final secret = _backend.pollJoinSecret();
      if (secret != null && secret.isNotEmpty) {
        unawaited(openScreenByURL(secret));
      }
      final req = _backend.pollJoinRequest();
      if (req != null && req.id.isNotEmpty) {
        unawaited(_handleDiscordJoinRequest(req));
      }
    });
  }

  Future<void> _handleDiscordJoinRequest(DiscordJoinRequest req) async {
    if (!ClubService.instance.isConnected || !ClubService.instance.canInvite) {
      await _backend.declineJoinRequest(req.id);
      return;
    }
    SingleInstanceService.focusMainWindow();
    final context = appRouter.routerDelegate.navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    final clubName = ClubService.instance.clubName ?? 'your Club';
    final avatarUrl = req.avatarUrl;
    final initial = req.displayName.isNotEmpty
        ? req.displayName.substring(0, 1).toUpperCase()
        : '?';
    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          title: const Text('Discord Join Request'),
          content: SizedBox(
            width: 360,
            child: Row(
              children: [
                if (avatarUrl != null && avatarUrl.isNotEmpty)
                  ClipOval(
                    child: CachedImage(
                      url: avatarUrl,
                      width: 48,
                      height: 48,
                    ),
                  )
                else
                  CircleAvatar(
                    radius: 24,
                    child: Text(
                      initial,
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        req.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      Text(
                        '@${req.username}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'Wants to join "$clubName"',
                        style: const TextStyle(fontSize: 13),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(false),
              child: const Text('Decline'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: const Text('Invite'),
            ),
          ],
        );
      },
    );
    if (accepted == true) {
      await _backend.acceptJoinRequest(req.id);
    } else {
      await _backend.declineJoinRequest(req.id);
    }
  }

  /// Registers the `discord-<appId>://` protocol handler on desktop so Discord's
  /// "Launch Game" button on ended invites launches or focuses Saturn and opens
  /// the Club creation screen.
  Future<void> _registerDiscordLaunchProtocol() async {
    if (_launchProtocolRegistered || kIsWeb) return;
    if (!Platform.isLinux && !Platform.isWindows) return;
    _launchProtocolRegistered = true;
    const scheme = 'discord-$_applicationId';
    final exe = Platform.resolvedExecutable;
    try {
      if (Platform.isLinux) {
        final home = Platform.environment['HOME'];
        if (home == null || home.isEmpty) return;
        final appsDir = Directory('$home/.local/share/applications');
        if (!await appsDir.exists()) {
          await appsDir.create(recursive: true);
        }
        final desktopName = '$scheme.desktop';
        final desktopFile = File('${appsDir.path}/$desktopName');
        final escapedExe = exe.replaceAll('"', '\\"');
        await desktopFile.writeAsString(
          '[Desktop Entry]\n'
          'Name=Saturn\n'
          'Exec="$escapedExe" %u\n'
          'Type=Application\n'
          'NoDisplay=true\n'
          'Categories=AudioVideo;Player;\n'
          'MimeType=x-scheme-handler/$scheme;\n',
        );
        await Process.run('xdg-mime', [
          'default',
          desktopName,
          'x-scheme-handler/$scheme',
        ]);
        try {
          await Process.run('update-desktop-database', [appsDir.path]);
        } catch (_) {}
      } else if (Platform.isWindows) {
        final key = 'HKCU\\Software\\Classes\\$scheme';
        await Process.run('reg', [
          'add',
          key,
          '/ve',
          '/d',
          'URL:Saturn Discord Launch',
          '/f',
        ]);
        await Process.run('reg', [
          'add',
          key,
          '/v',
          'URL Protocol',
          '/d',
          '',
          '/f',
        ]);
        await Process.run('reg', [
          'add',
          '$key\\shell\\open\\command',
          '/ve',
          '/d',
          '"$exe" "%1"',
          '/f',
        ]);
      }
    } catch (e) {
      Logger.root.fine('Could not register $scheme protocol: $e');
    }
  }

  Future<void> _maintainConnection() async {
    if (_backend.isConnected) {
      _reconnectFailures = 0;
      _nextReconnectAt = null;
      return;
    }
    if (_reconnectInFlight ||
        (_nextReconnectAt != null && DateTime.now().isBefore(_nextReconnectAt!))) {
      return;
    }
    _reconnectInFlight = true;
    try {
      await _backend.initialize(_applicationId);
      if (_backend.isConnected) {
        _reconnectFailures = 0;
        _nextReconnectAt = null;
        await _restoreActivityAfterReconnect();
      } else {
        final delayIndex = _reconnectFailures.clamp(0, _reconnectDelays.length - 1);
        _reconnectFailures++;
        _nextReconnectAt = DateTime.now().add(
          Duration(seconds: _reconnectDelays[delayIndex]),
        );
      }
    } catch (error, stackTrace) {
      Logger.root.fine('Discord RPC reconnect attempt failed', error, stackTrace);
      final delayIndex = _reconnectFailures.clamp(0, _reconnectDelays.length - 1);
      _reconnectFailures++;
      _nextReconnectAt = DateTime.now().add(
        Duration(seconds: _reconnectDelays[delayIndex]),
      );
    } finally {
      _reconnectInFlight = false;
    }
  }

  Future<void> _restoreActivityAfterReconnect() async {
    if (_restoreInFlight) return;
    _restoreInFlight = true;
    try {
      await _backend.clearActivity();
      _reconnectFailures = 0;
      _nextReconnectAt = null;
      if (!settings.enableDiscordRPC || !_backend.isConnected) return;
      final activity = _lastActivity;
      if (activity != null) await _backend.setActivity(activity);
    } finally {
      _restoreInFlight = false;
    }
  }

  static String get _flavorAssetKey {
    switch (appBuildFlavor) {
      case 'canary':
        return 'canary';
      case 'dev':
        return 'dev';
      default:
        return 'small';
    }
  }

  Future<void> updateRPC(
    String songName,
    String artist,
    String albumArt,
    String album, {
    RPCTimestamps? timestamps,
    String? platformName,
    String? shareUrl,
    String? artistImage,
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
    final club = ClubService.instance;
    final inClub = club.isConnected && club.clubCode != null;
    // Android's Social SDK backend doesn't wire party/secrets yet, so only
    // desktop clients switch to `Playing` + Discord party mode.
    final supportsDiscordPartyInvites =
        !kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS);
    final inDesktopClub = inClub && supportsDiscordPartyInvites;
    final canShareInvite = inDesktopClub && club.canInvite;
    final memberCount = club.members.isEmpty ? 1 : club.members.length;
    final clubLabel = club.clubName ?? club.clubCode ?? 'Club';
    final clubCountLabel = club.maxMembers > 0
        ? '$memberCount/${club.maxMembers} listening'
        : '$memberCount listening';

    // All desktop club members publish `Playing` (type 0) + `party` so Discord
    // groups them into the same party and renders their avatars in invite slots.
    // Only members allowed to invite publish `secrets.join`, so non-inviters
    // cannot send Discord invites or receive Ask-to-Join requests.
    final clubParty = inDesktopClub
        ? RPCParty(
            id: 'saturn_club_${club.clubCode}',
            currentSize: memberCount,
            maxSize: club.maxMembers,
            isPublic: club.isPublic,
          )
        : null;
    final clubSecrets = canShareInvite && club.discordJoinSecret != null
        ? RPCSecrets(join: club.discordJoinSecret)
        : null;

    // Discord ignores `status_display_type` (state/details) on `type: 0`
    // (Playing) activities, so map the user's chosen display mode directly into
    // `name` (line 1) and use `details` as a clean non-duplicated line 2.
    final String? effectiveName;
    final String playingDetails;
    final DiscordStatusDisplayType effectiveDisplayType;
    if (inDesktopClub) {
      effectiveDisplayType = DiscordStatusDisplayType.name;
      switch (settings.discordRpcDisplayMode) {
        case 'custom':
          effectiveName = customName;
          playingDetails = artist.trim().isNotEmpty
              ? '$songName • $artist'
              : songName;
          break;
        case 'name':
          effectiveName = null;
          playingDetails = artist.trim().isNotEmpty
              ? '$songName • $artist'
              : songName;
          break;
        case 'state':
          effectiveName = artist.trim().isNotEmpty ? artist.trim() : null;
          playingDetails = songName;
          break;
        case 'details':
        default:
          effectiveName = songName.trim().isNotEmpty ? songName.trim() : null;
          playingDetails = artist.trim().isNotEmpty ? artist.trim() : songName;
          break;
      }
    } else {
      effectiveName = customName;
      playingDetails = songName;
      effectiveDisplayType = statusDisplayTypeFromSetting(
        settings.discordRpcDisplayMode,
      );
    }

    final flavorIconKey = _flavorAssetKey;
    final hasArt = albumArt.isNotEmpty && albumArt != 'null';
    final hasArtistPic = settings.discordRpcShowArtistPic &&
        artistImage != null &&
        artistImage.isNotEmpty &&
        artistImage != 'null';
    final smallImage = hasArtistPic
        ? artistImage
        : (hasArt ? flavorIconKey : null);
    final smallText = hasArtistPic
        ? (artist.trim().isNotEmpty ? artist : '$appTitle v$_cachedAppVersion')
        : (hasArt ? '$appTitle v$_cachedAppVersion' : null);
    final activity = DiscordPresenceActivity(
      name: effectiveName,
      state: inDesktopClub ? 'Club: $clubLabel' : artist,
      details: inDesktopClub ? playingDetails : songName,
      timestamps: timestamps,
      assets: RPCAssets(
        largeImage: hasArt ? albumArt : flavorIconKey,
        largeText: inClub
            ? (inDesktopClub
                  ? 'Listening together in $clubLabel'
                  : 'Club: $clubLabel ($clubCountLabel)')
            : (platformName != null
                ? (album.isEmpty ? platformName : '$album on $platformName')
                : (album.isEmpty ? null : album)),
        smallImage: smallImage,
        smallText: smallText,
      ),
      party: clubParty,
      secrets: clubSecrets,
      // Discord ignores custom buttons when `secrets.join` is present.
      buttons: clubSecrets != null
          ? null
          : [
              RPCButton(
                label: platformName != null
                    ? 'Listen on $platformName'
                    : 'Download Saturn',
                url: shareUrl ?? 'https://saturn.kim/',
              ),
            ],
      activityType: inDesktopClub
          ? DiscordActivityType.playing
          : DiscordActivityType.listening,
      statusDisplayType: effectiveDisplayType,
    );
    _lastActivity = activity;
    if (!_backend.isConnected) await _maintainConnection();
    if (!_backend.isConnected) return;
    await _backend.setActivity(activity);
  }

  /// Re-publishes the latest activity (e.g. when joining/leaving a Club or
  /// when club member count changes).
  Future<void> refreshActivity() async {
    if (!settings.enableDiscordRPC) return;
    final prev = _lastActivity;
    final club = ClubService.instance;
    if (prev == null) {
      if (club.isConnected && club.clubCode != null) {
        final track = club.playback.currentTrack;
        if (track != null &&
            (track['title']?.toString().trim().isNotEmpty ?? false)) {
          await updateRPC(
            track['title']!.toString(),
            track['artist']?.toString() ?? '',
            track['album']?.toString() ?? '',
            track['artUrl']?.toString() ?? '',
          );
        } else {
          await updateRPC(
            club.clubName ?? 'Listen Together',
            'Saturn',
            'Saturn Club',
            '',
          );
        }
      }
      return;
    }
    final inClub = club.isConnected && club.clubCode != null;
    final supportsDiscordPartyInvites =
        !kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS);
    final inDesktopClub = inClub && supportsDiscordPartyInvites;
    final canShareInvite = inDesktopClub && club.canInvite;
    final updated = DiscordPresenceActivity(
      name: prev.name,
      details: prev.details,
      state: prev.state,
      timestamps: prev.timestamps,
      assets: prev.assets,
      party: inDesktopClub
          ? RPCParty(
              id: 'saturn_club_${club.clubCode}',
              currentSize: club.members.isEmpty ? 1 : club.members.length,
              maxSize: club.maxMembers,
              isPublic: club.isPublic,
            )
          : null,
      secrets: canShareInvite && club.discordJoinSecret != null
          ? RPCSecrets(join: club.discordJoinSecret)
          : null,
      buttons: canShareInvite && club.discordJoinSecret != null
          ? null
          : (inClub && !inDesktopClub && club.inviteUrl != null
                ? [RPCButton(label: 'Join Club', url: club.inviteUrl!)]
                : prev.buttons),
      activityType: inDesktopClub
          ? DiscordActivityType.playing
          : DiscordActivityType.listening,
      statusDisplayType: prev.statusDisplayType,
    );
    _lastActivity = updated;
    if (!_backend.isConnected) await _maintainConnection();
    if (!_backend.isConnected) return;
    await _backend.setActivity(updated);
  }

  Future<void> clearRPC() async {
    final club = ClubService.instance;
    final supportsDiscordPartyInvites =
        !kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS);
    if (settings.enableDiscordRPC &&
        supportsDiscordPartyInvites &&
        club.isConnected &&
        club.clubCode != null) {
      // Keep Discord Rich Presence party alive while in an active Club so
      // previously sent Discord Game Invitation cards don't immediately mark
      // themselves as "Ended" whenever playback is paused, and keep all club
      // members' avatars visible in the party slots.
      final prev = _lastActivity;
      final pausedActivity = DiscordPresenceActivity(
        name: prev?.name,
        details: prev?.details ?? (club.clubName ?? 'Listen Together'),
        state: 'Paused • Club: ${club.clubName ?? club.clubCode}',
        assets: prev?.assets,
        party: RPCParty(
          id: 'saturn_club_${club.clubCode}',
          currentSize: club.members.isEmpty ? 1 : club.members.length,
          maxSize: club.maxMembers,
          isPublic: club.isPublic,
        ),
        secrets: club.canInvite && club.discordJoinSecret != null
            ? RPCSecrets(join: club.discordJoinSecret)
            : null,
        activityType: DiscordActivityType.playing,
        statusDisplayType:
            prev?.statusDisplayType ??
            statusDisplayTypeFromSetting(settings.discordRpcDisplayMode),
      );
      _lastActivity = pausedActivity;
      if (_backend.isConnected) {
        await _backend.setActivity(pausedActivity);
      }
      return;
    }

    _lastActivity = null;
    await _backend.clearActivity();
    if (!settings.enableDiscordRPC) {
      _reconnectTimer?.cancel();
      _reconnectTimer = null;
      _joinPollTimer?.cancel();
      _joinPollTimer = null;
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
        await _maintainConnection();
        return; // _maintainConnection clears stale state before restoring.
      }
      // Android's direct Social SDK RPC path has no authenticated connection
      // status to observe. Clear and republish on resume to refresh stale IPC
      // activity after Discord or Android suspended the app in the background.
      await _restoreActivityAfterReconnect();
    }());
  }

  void dispose() {
    if (!_started) return;
    DesktopWindowState.instance.renderingActive.removeListener(
      _onVisibilityChanged,
    );
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _backendReadySubscription?.cancel();
    _backendReadySubscription = null;
    _lastActivity = null;
    unawaited(_backend.disconnect());
    _started = false;
  }
}
