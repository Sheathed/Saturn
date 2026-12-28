import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:logging/logging.dart';
import 'package:universal_io/io.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:saturn/router/app_router.dart';
import 'package:saturn/service/club_service.dart';
import 'package:saturn/service/discord_presence/saturn_discord_presence.dart';
import 'package:saturn/ui/cached_image.dart';
import 'package:saturn/ui/music_link_navigation.dart';
import 'package:saturn/settings.dart';
import 'package:saturn/translations.i18n.dart';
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

const String _kJoinActionPortName = 'saturn_discord_join_action_port';

/// Top-level background callback for `flutter_local_notifications` on Android
/// when a notification action has `showsUserInterface: false`. Forwards the
/// action to the running main isolate via [IsolateNameServer] so Approve and
/// Reject work without forcing the app to the foreground.
@pragma('vm:entry-point')
void saturnJoinNotificationBackgroundHandler(NotificationResponse response) {
  final payload = response.payload ?? '';
  if (!payload.startsWith('discord_join:')) return;
  final port = IsolateNameServer.lookupPortByName(_kJoinActionPortName);
  port?.send(<String, String?>{
    'actionId': response.actionId,
    'payload': response.payload,
  });
}

class _LastRpcParams {
  final String songName;
  final String artist;
  final String albumArt;
  final String album;
  final RPCTimestamps? timestamps;
  final String? platformName;
  final String? shareUrl;
  final String? artistImage;
  final Map<String, String> extraValues;

  const _LastRpcParams({
    required this.songName,
    required this.artist,
    required this.albumArt,
    required this.album,
    this.timestamps,
    this.platformName,
    this.shareUrl,
    this.artistImage,
    this.extraValues = const {},
  });
}

/// Unified Discord Rich Presence service backed by:
/// - Native Rust `discord-ipc-0..9` on Linux / Windows / macOS
/// - Android Discord Social SDK (no-OAuth) on Android
class DiscordRPCService {
  static const String _applicationId = '882672432144592957';
  static const String _joinNotifChannelId = 'saturn_discord_join_requests';
  static const String _joinNotifChannelName = 'Club Join Requests';
  static const String _joinNotifCategoryId = 'discord_join_request';
  static const String _joinPayloadPrefix = 'discord_join:';
  static bool _launchProtocolRegistered = false;
  static DiscordRPCService? _instance;

  final DiscordPresenceBackend _backend = createDiscordPresenceBackend();
  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  final Map<String, DiscordJoinRequest> _pendingJoinRequests = {};
  final Set<String> _handledJoinRequestIds = {};
  final Map<String, BuildContext> _openJoinDialogContexts = {};
  bool _notificationsInitialized = false;
  ReceivePort? _joinActionPort;
  Timer? _reconnectTimer;
  Timer? _joinPollTimer;
  StreamSubscription<void>? _backendReadySubscription;
  String? _cachedAppVersion;
  DiscordPresenceActivity? _lastActivity;
  _LastRpcParams? _lastParams;
  bool _isPausedInClub = false;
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

  bool get supportsDiscordOAuth => _backend.supportsOAuth;
  bool get isDiscordOAuthSignedIn => _backend.isOAuthAuthenticated;
  String? get discordOAuthUsername => _backend.oAuthUsername;

  Future<String?> signInWithDiscord() async {
    if (!_started) initialize();
    final err = await _backend.signInWithDiscord(_applicationId);
    if (err == null) {
      await refreshActivity();
    }
    return err;
  }

  Future<void> signOutOfDiscord() async {
    await _backend.signOutOfDiscord();
    if (Platform.isIOS) {
      _lastActivity = null;
    } else {
      await refreshActivity();
    }
  }

  static int _notificationIdForUser(String userId) =>
      0x4D000000 | (userId.hashCode & 0x00FFFFFF);

  /// Handles Approve / Reject / Tap responses from Club Join Request local
  /// notifications. Returns `true` if [response] belonged to Discord Join
  /// Requests.
  static bool handleNotificationResponse(NotificationResponse response) {
    final payload = response.payload ?? '';
    if (!payload.startsWith(_joinPayloadPrefix)) return false;
    final userId = payload.substring(_joinPayloadPrefix.length);
    if (userId.isEmpty) return true;
    final instance = _instance;
    if (instance == null) return true;

    final action = response.actionId ?? '';
    if (action == 'approve') {
      unawaited(instance._resolveJoinRequest(userId, accepted: true));
    } else if (action == 'reject') {
      unawaited(instance._resolveJoinRequest(userId, accepted: false));
    } else {
      final req = instance._pendingJoinRequests[userId];
      if (req != null) {
        unawaited(instance._showJoinRequestDialog(req));
      }
    }
    return true;
  }

  static List<DarwinNotificationCategory> get darwinNotificationCategories =>
      <DarwinNotificationCategory>[
        DarwinNotificationCategory(
          _joinNotifCategoryId,
          actions: <DarwinNotificationAction>[
            DarwinNotificationAction.plain('approve', 'Approve'),
            DarwinNotificationAction.plain(
              'reject',
              'Reject',
              options: <DarwinNotificationActionOption>{
                DarwinNotificationActionOption.destructive,
              },
            ),
          ],
        ),
      ];

  void _registerJoinActionPort() {
    if (kIsWeb || _joinActionPort != null) return;
    IsolateNameServer.removePortNameMapping(_kJoinActionPortName);
    final port = ReceivePort();
    _joinActionPort = port;
    IsolateNameServer.registerPortWithName(port.sendPort, _kJoinActionPortName);
    port.listen((message) {
      if (message is! Map) return;
      final actionId = message['actionId'] as String?;
      final payload = message['payload'] as String?;
      handleNotificationResponse(
        NotificationResponse(
          notificationResponseType:
              NotificationResponseType.selectedNotificationAction,
          actionId: actionId,
          payload: payload,
        ),
      );
    });
  }

  Future<void> _ensureNotificationsInitialized() async {
    if (_notificationsInitialized || kIsWeb) return;
    _registerJoinActionPort();
    try {
      final initialization = InitializationSettings(
        android: const AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(
          notificationCategories: darwinNotificationCategories,
        ),
        macOS: DarwinInitializationSettings(
          notificationCategories: darwinNotificationCategories,
        ),
        linux: const LinuxInitializationSettings(defaultActionName: 'Open'),
        windows: const WindowsInitializationSettings(
          appName: 'Saturn',
          appUserModelId: 's.s.saturn.SaturnApp',
          guid: 'a4c71c7a-7785-4f87-a9b6-46c817fd2d12',
        ),
      );
      await _notifications.initialize(
        settings: initialization,
        onDidReceiveNotificationResponse: (response) {
          if (handleNotificationResponse(response)) return;
          final payload = response.payload;
          if (payload != null && payload.startsWith('http')) {
            final uri = Uri.tryParse(payload);
            if (uri != null) {
              unawaited(launchUrl(uri, mode: LaunchMode.externalApplication));
            }
          }
        },
        onDidReceiveBackgroundNotificationResponse:
            saturnJoinNotificationBackgroundHandler,
      );
      if (Platform.isAndroid) {
        final androidPlugin = _notifications
            .resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin
            >();
        await androidPlugin?.createNotificationChannel(
          const AndroidNotificationChannel(
            _joinNotifChannelId,
            _joinNotifChannelName,
            description: 'Discord Ask-to-Join requests for your Club',
            importance: Importance.high,
          ),
        );
      } else if (Platform.isIOS) {
        await _notifications
            .resolvePlatformSpecificImplementation<
              IOSFlutterLocalNotificationsPlugin
            >()
            ?.requestPermissions(alert: true, badge: false, sound: true);
      }
      _notificationsInitialized = true;
    } catch (e) {
      Logger.root.fine('Could not initialize join request notifications: $e');
    }
  }

  Future<void> _showJoinRequestNotification(
    DiscordJoinRequest req,
    String clubName,
  ) async {
    if (kIsWeb) return;
    await _ensureNotificationsInitialized();
    if (!_notificationsInitialized) return;
    try {
      final details = NotificationDetails(
        android: AndroidNotificationDetails(
          _joinNotifChannelId,
          _joinNotifChannelName,
          channelDescription: 'Discord Ask-to-Join requests for your Club',
          importance: Importance.high,
          priority: Priority.high,
          actions: const <AndroidNotificationAction>[
            AndroidNotificationAction(
              'approve',
              'Approve',
              showsUserInterface: false,
              cancelNotification: true,
            ),
            AndroidNotificationAction(
              'reject',
              'Reject',
              showsUserInterface: false,
              cancelNotification: true,
            ),
          ],
        ),
        iOS: const DarwinNotificationDetails(
          categoryIdentifier: _joinNotifCategoryId,
          presentAlert: true,
          presentSound: true,
        ),
        macOS: const DarwinNotificationDetails(
          categoryIdentifier: _joinNotifCategoryId,
          presentAlert: true,
          presentSound: true,
        ),
        linux: const LinuxNotificationDetails(
          urgency: LinuxNotificationUrgency.normal,
          actions: <LinuxNotificationAction>[
            LinuxNotificationAction(key: 'approve', label: 'Approve'),
            LinuxNotificationAction(key: 'reject', label: 'Reject'),
          ],
        ),
        windows: const WindowsNotificationDetails(),
      );
      await _notifications.show(
        id: _notificationIdForUser(req.id),
        title: 'Club Join Request',
        body: '${req.displayName} (@${req.username}) wants to join "$clubName"',
        notificationDetails: details,
        payload: '$_joinPayloadPrefix${req.id}',
      );
    } catch (e) {
      Logger.root.fine('Could not show join request notification: $e');
    }
  }

  Future<void> _resolveJoinRequest(
    String userId, {
    required bool accepted,
  }) async {
    if (_handledJoinRequestIds.contains(userId)) return;
    _handledJoinRequestIds.add(userId);
    _pendingJoinRequests.remove(userId);
    final dialogCtx = _openJoinDialogContexts.remove(userId);
    if (dialogCtx != null && dialogCtx.mounted) {
      Navigator.of(dialogCtx).pop();
    }
    try {
      await _notifications.cancel(id: _notificationIdForUser(userId));
    } catch (_) {}
    if (accepted) {
      await _backend.acceptJoinRequest(userId);
    } else {
      await _backend.declineJoinRequest(userId);
    }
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
    _handledJoinRequestIds.remove(req.id);
    _pendingJoinRequests[req.id] = req;
    final clubName = ClubService.instance.clubName ?? 'your Club';

    // Always post a local notification with Approve / Reject action buttons so
    // the host can respond from the shade/lockscreen when backgrounded.
    unawaited(_showJoinRequestNotification(req, clubName));

    if (DesktopWindowState.instance.isRenderingActive) {
      await _showJoinRequestDialog(req);
    }
  }

  Future<void> _showJoinRequestDialog(DiscordJoinRequest req) async {
    SingleInstanceService.focusMainWindow();
    final context = appRouter.routerDelegate.navigatorKey.currentContext;
    if (context == null || !context.mounted) return;
    if (_handledJoinRequestIds.contains(req.id)) return;
    final clubName = ClubService.instance.clubName ?? 'your Club';
    final avatarUrl = req.avatarUrl;
    final initial = req.displayName.isNotEmpty
        ? req.displayName.substring(0, 1).toUpperCase()
        : '?';
    bool? accepted;
    try {
      accepted = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          _openJoinDialogContexts[req.id] = ctx;
          final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          title: Text('Discord Join Request'.i18n),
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
              child: Text('Reject'.i18n),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop(true),
              child: Text('Approve'.i18n),
            ),
          ],
        );
      },
      );
    } finally {
      _openJoinDialogContexts.remove(req.id);
    }
    if (accepted != null) {
      await _resolveJoinRequest(req.id, accepted: accepted);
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

  static String get _flavorAssetUrl {
    final assetId = switch (appBuildFlavor) {
      'canary' => '1586494818186690560',
      'dev' => '1586494817561608233',
      _ => '1274666303168188476',
    };
    return 'https://cdn.discordapp.com/app-assets/$_applicationId/$assetId.png';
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

    _lastParams = _LastRpcParams(
      songName: songName,
      artist: artist,
      albumArt: albumArt,
      album: album,
      timestamps: timestamps,
      platformName: platformName,
      shareUrl: shareUrl,
      artistImage: artistImage,
      extraValues: extraValues,
    );
    _isPausedInClub = false;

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
    final supportsDiscordPartyInvites = !kIsWeb;
    final inPartyClub = inClub && supportsDiscordPartyInvites;
    final canShareInvite = inPartyClub && club.canInvite;
    final memberCount = club.members.isEmpty ? 1 : club.members.length;
    final clubLabel = club.clubName ?? club.clubCode ?? 'Club';
    final clubCountLabel = club.maxMembers > 0
        ? '$memberCount/${club.maxMembers} listening'
        : '$memberCount listening';

    // All desktop club members publish `Playing` (type 0) + `party` so Discord
    // groups them into the same party and renders their avatars in invite slots.
    // Only members allowed to invite publish `secrets.join`, so non-inviters
    // cannot send Discord invites or receive Ask-to-Join requests.
    final clubParty = inPartyClub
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

    // On `type: 0` (Playing) Club activities, hijack `name` as a clean Line 1
    // so Title, Artist, and Club each get their own dedicated line (no
    // duplicated text or custom template clutter). Respects Artist vs Song
    // title preference from settings, defaulting to Song title / Artist.
    final String? effectiveName;
    final String playingDetails;
    final DiscordStatusDisplayType effectiveDisplayType;
    if (inPartyClub) {
      effectiveDisplayType = DiscordStatusDisplayType.name;
      if (settings.discordRpcDisplayMode == 'state' &&
          artist.trim().isNotEmpty) {
        effectiveName = artist.trim();
        playingDetails = songName;
      } else {
        effectiveName = songName.trim().isNotEmpty ? songName.trim() : null;
        playingDetails = artist.trim().isNotEmpty ? artist.trim() : songName;
      }
    } else {
      effectiveName = customName;
      playingDetails = songName;
      effectiveDisplayType = statusDisplayTypeFromSetting(
        settings.discordRpcDisplayMode,
      );
    }

    final flavorIconUrl = _flavorAssetUrl;
    final hasArt = albumArt.isNotEmpty && albumArt != 'null';
    final hasArtistPic = settings.discordRpcShowArtistPic &&
        artistImage != null &&
        artistImage.isNotEmpty &&
        artistImage != 'null';
    final smallImage = hasArtistPic
        ? artistImage
        : (hasArt ? flavorIconUrl : null);
    final smallText = hasArtistPic
        ? (artist.trim().isNotEmpty ? artist : '$appTitle v$_cachedAppVersion')
        : (hasArt ? '$appTitle v$_cachedAppVersion' : null);
    final activity = DiscordPresenceActivity(
      name: effectiveName,
      state: inPartyClub ? 'Club: $clubLabel' : artist,
      details: inPartyClub ? playingDetails : songName,
      timestamps: timestamps,
      assets: RPCAssets(
        largeImage: hasArt ? albumArt : flavorIconUrl,
        largeText: inClub
            ? (inPartyClub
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
      activityType: inPartyClub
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
    final club = ClubService.instance;
    final inClub = club.isConnected && club.clubCode != null;
    final supportsDiscordPartyInvites = !kIsWeb;
    final inPartyClub = inClub && supportsDiscordPartyInvites;

    if (_isPausedInClub) {
      if (!inPartyClub) {
        _isPausedInClub = false;
        _lastParams = null;
        _lastActivity = null;
        await _backend.clearActivity();
        return;
      }
      await clearRPC();
      return;
    }

    final params = _lastParams;
    if (params != null) {
      await updateRPC(
        params.songName,
        params.artist,
        params.albumArt,
        params.album,
        timestamps: params.timestamps,
        platformName: params.platformName,
        shareUrl: params.shareUrl,
        artistImage: params.artistImage,
        extraValues: params.extraValues,
      );
      return;
    }

    if (inClub) {
      final track = club.playback.currentTrack;
      if (track != null &&
          (track['title']?.toString().trim().isNotEmpty ?? false)) {
        await updateRPC(
          track['title']!.toString(),
          track['artist']?.toString() ?? '',
          track['artUrl']?.toString() ?? '',
          track['album']?.toString() ?? '',
        );
      } else {
        await updateRPC(
          club.clubName ?? 'Listen Together',
          'Saturn',
          '',
          'Saturn Club',
        );
      }
    }
  }

  Future<void> clearRPC() async {
    final club = ClubService.instance;
    final supportsDiscordPartyInvites = !kIsWeb;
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
      _isPausedInClub = true;
      _lastActivity = pausedActivity;
      if (_backend.isConnected) {
        await _backend.setActivity(pausedActivity);
      }
      return;
    }

    _isPausedInClub = false;
    _lastParams = null;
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
    _isPausedInClub = false;
    _lastParams = null;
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
    _isPausedInClub = false;
    _lastParams = null;
    _lastActivity = null;
    unawaited(_backend.disconnect());
    _started = false;
  }
}
