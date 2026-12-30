import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../api/definitions.dart';
import '../platform/platform_registry.dart';
import '../settings.dart';
import '../ui/toast.dart';
import '../utils/rpc_service.dart';
import '../utils/soundcloud_relay.dart';
import 'audio_service.dart';
import 'connect/connect_ws.dart';
import 'saturn_connect_service.dart';

enum ClubRole { host, dj, guest }

enum ClubInvitePermission { everyone, djs, host }

ClubInvitePermission clubInvitePermissionFromString(String? raw) {
  switch (raw) {
    case 'host':
      return ClubInvitePermission.host;
    case 'djs':
      return ClubInvitePermission.djs;
    default:
      return ClubInvitePermission.everyone;
  }
}

String clubInvitePermissionToString(ClubInvitePermission perm) {
  switch (perm) {
    case ClubInvitePermission.host:
      return 'host';
    case ClubInvitePermission.djs:
      return 'djs';
    case ClubInvitePermission.everyone:
      return 'everyone';
  }
}

ClubRole clubRoleFromString(String? raw) {
  switch (raw) {
    case 'host':
      return ClubRole.host;
    case 'dj':
      return ClubRole.dj;
    default:
      return ClubRole.guest;
  }
}

class ClubMember {
  final String id;
  final String? userId;
  final String displayName;
  final String? avatarUrl;
  final ClubRole role;
  final bool isGuestAccount;
  final int joinedAtMs;

  const ClubMember({
    required this.id,
    this.userId,
    required this.displayName,
    this.avatarUrl,
    required this.role,
    required this.isGuestAccount,
    required this.joinedAtMs,
  });

  factory ClubMember.fromJson(Map<String, dynamic> json) => ClubMember(
    id: json['id']?.toString() ?? '',
    userId: json['userId']?.toString(),
    displayName: json['displayName']?.toString() ?? 'Guest',
    avatarUrl: json['avatarUrl']?.toString(),
    role: clubRoleFromString(json['role']?.toString()),
    isGuestAccount: json['isGuestAccount'] == true,
    joinedAtMs: (json['joinedAtMs'] as num?)?.toInt() ?? 0,
  );
}

class ClubChatMessage {
  final String id;
  final String senderId;
  final String senderName;
  final String? senderAvatarUrl;
  final ClubRole senderRole;
  final String text;
  final bool system;
  final int timestampMs;

  const ClubChatMessage({
    required this.id,
    required this.senderId,
    required this.senderName,
    this.senderAvatarUrl,
    required this.senderRole,
    required this.text,
    required this.system,
    required this.timestampMs,
  });

  factory ClubChatMessage.fromJson(Map<String, dynamic> json) =>
      ClubChatMessage(
        id: json['id']?.toString() ?? '',
        senderId: json['senderId']?.toString() ?? '',
        senderName: json['senderName']?.toString() ?? 'Guest',
        senderAvatarUrl: json['senderAvatarUrl']?.toString(),
        senderRole: clubRoleFromString(json['senderRole']?.toString()),
        text: json['text']?.toString() ?? '',
        system: json['system'] == true,
        timestampMs: (json['timestampMs'] as num?)?.toInt() ?? 0,
      );
}

class ClubSongRequest {
  final String id;
  final Map<String, dynamic> trackWire;
  final String requestedById;
  final String requestedByName;
  final String? requestedByAvatarUrl;
  final int createdAtMs;
  final String? batchId;
  final String? batchTitle;

  const ClubSongRequest({
    required this.id,
    required this.trackWire,
    required this.requestedById,
    required this.requestedByName,
    this.requestedByAvatarUrl,
    required this.createdAtMs,
    this.batchId,
    this.batchTitle,
  });

  String get title => trackWire['title']?.toString() ?? 'Unknown';
  String get artist => trackWire['artist']?.toString() ?? '';
  String get album => trackWire['album']?.toString().trim() ?? '';
  String get platformId => trackWire['platformId']?.toString() ?? '';
  String? get artUrl =>
      ClubService.toLocalArtUrl(trackWire['artUrl']?.toString());

  factory ClubSongRequest.fromJson(Map<String, dynamic> json) =>
      ClubSongRequest(
        id: json['id']?.toString() ?? '',
        trackWire: json['track'] is Map
            ? Map<String, dynamic>.from(json['track'] as Map)
            : const {},
        requestedById: json['requestedById']?.toString() ?? '',
        requestedByName: json['requestedByName']?.toString() ?? 'Guest',
        requestedByAvatarUrl: json['requestedByAvatarUrl']?.toString(),
        createdAtMs: (json['createdAtMs'] as num?)?.toInt() ?? 0,
        batchId: json['batchId']?.toString(),
        batchTitle: json['batchTitle']?.toString(),
      );
}

class ClubSummary {
  final String code;
  final String name;
  final String hostName;
  final List<String> allowedPlatforms;
  final bool allowGuests;
  final bool allowSongRequests;
  final bool sharedPlayback;
  final bool isPublic;
  final bool hasPassword;
  final int memberCount;
  final int maxMembers;
  final Map<String, dynamic>? currentTrack;
  final bool playing;

  const ClubSummary({
    required this.code,
    required this.name,
    required this.hostName,
    required this.allowedPlatforms,
    required this.allowGuests,
    required this.allowSongRequests,
    this.sharedPlayback = false,
    this.isPublic = true,
    this.hasPassword = false,
    required this.memberCount,
    required this.maxMembers,
    this.currentTrack,
    required this.playing,
  });

  factory ClubSummary.fromJson(Map<String, dynamic> json) => ClubSummary(
    code: json['code']?.toString() ?? '',
    name: json['name']?.toString() ?? 'Club',
    hostName: json['hostName']?.toString() ?? 'Host',
    allowedPlatforms: (json['allowedPlatforms'] as List? ?? const [])
        .map((e) => e.toString())
        .toList(),
    allowGuests: json['allowGuests'] != false,
    allowSongRequests: json['allowSongRequests'] != false,
    sharedPlayback: json['sharedPlayback'] == true,
    isPublic: json['isPublic'] != false,
    hasPassword: json['hasPassword'] == true,
    memberCount: (json['memberCount'] as num?)?.toInt() ?? 0,
    maxMembers: (json['maxMembers'] as num?)?.toInt() ?? 32,
    currentTrack: json['currentTrack'] is Map
        ? () {
            final map = Map<String, dynamic>.from(json['currentTrack'] as Map);
            final localArt = ClubService.toLocalArtUrl(
              map['artUrl']?.toString(),
            );
            if (localArt != null) {
              map['artUrl'] = localArt;
            }
            return map;
          }()
        : null,
    playing: json['playing'] == true,
  );
}

class ClubInviteTarget {
  final String code;
  final String? serverUrl;
  final String? password;

  const ClubInviteTarget({required this.code, this.serverUrl, this.password});

  /// Parses `saturn://club/<CODE>?server=<url>`, `https://<host>/club/<CODE>`,
  /// `<serverUrl>|<CODE>[|<password>]` (Discord join secret), or a raw 6-char club code.
  static ClubInviteTarget? parse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    if (trimmed.contains('|')) {
      final parts = trimmed.split('|');
      if (parts.length >= 2 &&
          parts[0].startsWith('http') &&
          parts[1].trim().isNotEmpty) {
        final pw = parts.length >= 3 ? parts.sublist(2).join('|').trim() : null;
        return ClubInviteTarget(
          serverUrl: parts[0].trim().replaceAll(RegExp(r'/+$'), ''),
          code: parts[1].trim().toUpperCase(),
          password: (pw != null && pw.isNotEmpty) ? pw : null,
        );
      }
    }

    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.hasScheme) {
      if (uri.scheme == 'saturn' && uri.host == 'club') {
        final seg = uri.pathSegments.isNotEmpty ? uri.pathSegments.first : '';
        if (seg.isNotEmpty) {
          final srv = uri.queryParameters['server']?.trim();
          return ClubInviteTarget(
            code: seg.toUpperCase(),
            serverUrl: (srv != null && srv.isNotEmpty)
                ? srv.replaceAll(RegExp(r'/+$'), '')
                : null,
          );
        }
      }
      if ((uri.scheme == 'http' || uri.scheme == 'https') &&
          uri.pathSegments.length >= 2 &&
          uri.pathSegments[0] == 'club') {
        final srv = uri.queryParameters['server']?.trim();
        final origin = Uri(
          scheme: uri.scheme,
          host: uri.host,
          port: uri.hasPort ? uri.port : null,
        ).toString().replaceAll(RegExp(r'/+$'), '');
        return ClubInviteTarget(
          code: uri.pathSegments[1].toUpperCase(),
          serverUrl: (srv != null && srv.isNotEmpty)
              ? srv.replaceAll(RegExp(r'/+$'), '')
              : origin,
        );
      }
    }

    final cleanedCode = trimmed.toUpperCase().replaceAll(
      RegExp(r'[^A-Z0-9]'),
      '',
    );
    if (cleanedCode.length >= 4 && cleanedCode.length <= 10) {
      return ClubInviteTarget(code: cleanedCode);
    }
    return null;
  }
}

/// Real-time Listen Together / Clubs client service.
///
/// Built on top of Saturn Connect's WebSocket sync protocol (`/api/clubs/ws`),
/// while allowing guests to join a club on ANY Connect server strictly for that
/// session without modifying their own Saturn Connect account or server URL.
class ClubService extends ChangeNotifier {
  ClubService._();
  static final ClubService instance = ClubService._();
  static final Logger _log = Logger('ClubService');

  ConnectWsClient? _ws;
  String? _serverUrl;
  String? _clubCode;
  String? _clubName;
  String? _hostMemberId;
  String? _selfMemberId;
  List<String> _allowedPlatforms = const [];
  bool _allowGuests = true;
  bool _allowSongRequests = true;
  bool _sharedPlayback = false;
  ClubInvitePermission _invitePermission = ClubInvitePermission.everyone;
  bool _isPublic = true;
  bool _hasPassword = false;
  bool _includePasswordInDiscordInvite = false;
  String? _clubPassword;
  int _maxMembers = 0; // 0 = unlimited

  List<ClubMember> _members = const [];
  List<ClubChatMessage> _chat = const [];
  List<ClubSongRequest> _requests = const [];
  ConnectPlaybackState _playback = const ConnectPlaybackState();
  List<Map<String, dynamic>> _queueItems = const [];
  int _queueIndex = 0;

  int _clockOffsetMs = 0;
  int _bestClockRttMs = 1 << 30;
  bool _connected = false;
  bool _connecting = false;
  bool _applyingRemoteSync = false;
  bool _syncInProgress = false;
  bool _pendingSync = false;
  bool _pendingSyncUpcomingQueue = false;
  bool _lastPlaybackFromSelf = false;
  bool _listenerLocallyPaused = false;
  bool _ownServerSupportsClubs = false;
  String? _probedConnectServerUrl;
  bool _probingOwnServer = false;
  bool _connectListenerAttached = false;
  List<ClubSummary> _cachedPublicClubs = const [];
  String? _cachedPublicClubsServer;
  static Map<String, String>? _cachedPlatformAvatars;
  static DateTime? _cachedPlatformAvatarsAt;
  double? _appliedNudgeSpeed;
  int _lastCorrectiveSeekWallMs = 0;
  String? _lastError;
  ClubInviteTarget? _pendingInvite;

  ClubInviteTarget? get pendingInvite => _pendingInvite;

  /// Queues an incoming Club invite (e.g. from Discord `ACTIVITY_JOIN` or a
  /// deep link) so an already-mounted [ClubScreen] immediately opens the Join
  /// dialog even if GoRouter reuses the route.
  void setPendingInvite(ClubInviteTarget target) {
    _pendingInvite = target;
    notifyListeners();
  }

  /// Consumes and clears any queued incoming Club invite.
  ClubInviteTarget? takePendingInvite() {
    final target = _pendingInvite;
    _pendingInvite = null;
    return target;
  }

  final List<StreamSubscription<dynamic>> _audioSubs = [];
  Timer? _outboundDebounce;
  Timer? _clockSyncTimer;
  Timer? _driftTimer;
  Timer? _postStartCatchUpTimer;
  Timer? _applyingRemoteSyncTimer;
  String? _lastQueueKey;
  String? _lastPlaybackKey;
  String? _lastPublishedTrackId;
  String? _pendingQueueAnnouncement;
  int _lastSentPosMs = 0;
  int _lastSentWallMs = 0;
  bool _lastSentPlaying = false;

  bool _joiningViaHandoff = false;
  bool _handoffSyncPending = false;
  Completer<void>? _handoffCompleter;
  int _lastStuckRecoveryWallMs = 0;

  bool get isInClub => _clubCode != null && (_connected || _connecting);
  bool get isConnected => _connected;
  bool get isConnecting => _connecting;
  bool get ownServerSupportsClubs => _ownServerSupportsClubs;
  bool get showClubsNav => _ownServerSupportsClubs || isInClub;
  List<ClubSummary> get cachedPublicClubs {
    final eff = effectiveClubsServerUrl;
    if (eff == null || _cachedPublicClubsServer != eff) return const [];
    return _cachedPublicClubs;
  }

  String? get serverUrl => _serverUrl;
  String? get clubCode => _clubCode;
  String? get clubName => _clubName;
  String? get hostMemberId => _hostMemberId;
  String? get selfMemberId => _selfMemberId;
  List<String> get allowedPlatforms => List.unmodifiable(_allowedPlatforms);
  bool get allowGuests => _allowGuests;
  bool get allowSongRequests => _allowSongRequests;
  bool get sharedPlayback => _sharedPlayback;
  ClubInvitePermission get invitePermission => _invitePermission;
  bool get isPublic => _isPublic;
  bool get hasPassword => _hasPassword;
  bool get includePasswordInDiscordInvite => _includePasswordInDiscordInvite;
  String? get clubPassword => _clubPassword;
  int get maxMembers => _maxMembers;
  List<ClubMember> get members => List.unmodifiable(_members);
  List<ClubChatMessage> get chat => List.unmodifiable(_chat);
  List<ClubSongRequest> get requests => List.unmodifiable(_requests);
  ConnectPlaybackState get playback => _playback;
  List<Map<String, dynamic>> get queueItems => List.unmodifiable(_queueItems);
  int get queueIndex => _queueIndex;
  String? get lastError => _lastError;

  ClubMember? get selfMember {
    final id = _selfMemberId;
    if (id == null) return null;
    for (final m in _members) {
      if (m.id == id) return m;
    }
    return null;
  }

  ClubRole get selfRole => selfMember?.role ?? ClubRole.guest;
  bool get isHost => selfRole == ClubRole.host;
  bool get isDjOrHost => selfRole == ClubRole.host || selfRole == ClubRole.dj;
  bool get canControlPlayback => isDjOrHost || _sharedPlayback;
  bool get canInvite {
    switch (_invitePermission) {
      case ClubInvitePermission.everyone:
        return true;
      case ClubInvitePermission.djs:
        return isDjOrHost;
      case ClubInvitePermission.host:
        return isHost;
    }
  }

  bool get isClubListener => _connected && !canControlPlayback;
  bool get isListenerPlaybackLocked => isClubListener && !_applyingRemoteSync;
  bool get isListenerLocallyPaused => _listenerLocallyPaused;

  String? get inviteUrl => (_serverUrl != null && _clubCode != null)
      ? '${_serverUrl!.replaceAll(RegExp(r'/+$'), '')}/club/$_clubCode'
      : null;

  String? get deepLinkUrl => (_serverUrl != null && _clubCode != null)
      ? 'saturn://club/$_clubCode?server=${Uri.encodeComponent(_serverUrl!)}'
      : null;

  /// Join secret embedded in Discord Rich Presence:
  /// `<serverUrl>|<clubCode>` or `<serverUrl>|<clubCode>|<password>` when
  /// [includePasswordInDiscordInvite] is enabled and a password is set.
  String? get discordJoinSecret {
    if (_serverUrl == null || _clubCode == null) return null;
    if (_includePasswordInDiscordInvite &&
        _clubPassword != null &&
        _clubPassword!.isNotEmpty) {
      return '$_serverUrl|$_clubCode|$_clubPassword';
    }
    return '$_serverUrl|$_clubCode';
  }

  /// Collects available profile picture URLs from all logged-in platforms
  /// (cached in memory for 10 minutes so opening Clubs doesn't hammer every
  /// music platform's API on mobile).
  static Future<Map<String, String>> collectPlatformAvatars({
    bool forceRefresh = false,
  }) async {
    final cached = _cachedPlatformAvatars;
    final cachedAt = _cachedPlatformAvatarsAt;
    if (!forceRefresh &&
        cached != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < const Duration(minutes: 10)) {
      return Map<String, String>.from(cached);
    }
    final out = <String, String>{};
    final loggedIn = await PlatformRegistry.instance.loggedInPlatforms;
    await Future.wait(
      loggedIn.map((p) async {
        try {
          final url = await p.getUserAvatarUrl().timeout(
            const Duration(seconds: 4),
          );
          if (url != null && url.trim().isNotEmpty) {
            out[p.platformId] = url.trim();
          }
        } catch (_) {}
      }),
    );
    _cachedPlatformAvatars = Map<String, String>.from(out);
    _cachedPlatformAvatarsAt = DateTime.now();
    return out;
  }

  /// Checks which platforms from [requiredPlatforms] the local user cannot stream.
  /// Platforms with `capabilities.supportsGuestStreaming == true` are always allowed.
  static Future<List<String>> checkMissingPlatforms(
    List<String> requiredPlatforms,
  ) async {
    final missing = <String>[];
    for (final pid in requiredPlatforms) {
      final platform = PlatformRegistry.instance.get(pid);
      if (platform == null) {
        missing.add(pid);
        continue;
      }
      if (platform.capabilities.supportsGuestStreaming) continue;
      final loggedIn = await platform.isLoggedIn();
      if (!loggedIn) missing.add(pid);
    }
    return missing;
  }

  String _normalizeServerUrl(String raw) =>
      raw.trim().replaceAll(RegExp(r'/+$'), '');

  /// Returns the effective Connect server URL used for Clubs: the dedicated
  /// [settings.clubServerUrl] override when configured, otherwise the main
  /// [settings.connectServerUrl].
  String? get effectiveClubsServerUrl {
    final custom = settings.clubServerUrl?.trim();
    if (custom != null && custom.isNotEmpty) {
      return _normalizeServerUrl(custom);
    }
    final main = settings.connectServerUrl?.trim();
    if (main != null && main.isNotEmpty) {
      return _normalizeServerUrl(main);
    }
    return null;
  }

  /// Probes the configured Clubs server once (and re-probes whenever Connect
  /// auth/server or the dedicated Clubs server changes) so navigation surfaces
  /// can show the Clubs item only when the server actually supports Clubs.
  void ensureConnectServerProbed() {
    if (!_connectListenerAttached) {
      _connectListenerAttached = true;
      SaturnConnectService.instance.addListener(_onConnectServiceChanged);
    }
    unawaited(_refreshOwnServerClubsSupport());
  }

  Future<void> refreshServerClubsSupport() async {
    _probedConnectServerUrl = null;
    await _refreshOwnServerClubsSupport();
  }

  void _onConnectServiceChanged() {
    unawaited(_refreshOwnServerClubsSupport());
  }

  Future<void> _refreshOwnServerClubsSupport() async {
    final connect = SaturnConnectService.instance;
    final customUrl = settings.clubServerUrl?.trim() ?? '';
    final mainUrl = settings.connectServerUrl?.trim() ?? '';
    final rawUrl = customUrl.isNotEmpty
        ? customUrl
        : (connect.isSignedIn ? mainUrl : '');
    if (rawUrl.isEmpty) {
      _probedConnectServerUrl = null;
      if (_ownServerSupportsClubs) {
        _ownServerSupportsClubs = false;
        notifyListeners();
      }
      return;
    }
    final normalized = _normalizeServerUrl(rawUrl);
    // Only probe once automatically per configured server URL on startup once
    // we get a definitive answer (`true` or `false`). Transient startup errors
    // (`null`) do not lock out a retry.
    if (_probedConnectServerUrl == normalized) {
      return;
    }
    if (_probingOwnServer) {
      return;
    }
    _probingOwnServer = true;
    try {
      final enabled = await probeServerClubsEnabled(normalized);
      if (enabled != null) {
        _probedConnectServerUrl = normalized;
        if (enabled != _ownServerSupportsClubs) {
          _ownServerSupportsClubs = enabled;
          notifyListeners();
        }
      }
    } finally {
      _probingOwnServer = false;
    }
  }

  /// Marks [serverUrl] as supporting Clubs when a live Clubs endpoint (such as
  /// `/api/clubs/public`) succeeds on the configured Clubs server.
  void markServerSupportsClubs(String serverUrl) {
    final eff = effectiveClubsServerUrl;
    if (eff == null) return;
    if (_normalizeServerUrl(serverUrl) == eff) {
      _probedConnectServerUrl = eff;
      if (!_ownServerSupportsClubs) {
        _ownServerSupportsClubs = true;
        notifyListeners();
      }
    }
  }

  /// Fetches server config to check whether Clubs are enabled on [serverUrl].
  /// Returns `true` if enabled, `false` if the server explicitly reports
  /// disabled, or `null` on transient network/timeout errors.
  Future<bool?> probeServerClubsEnabled(String serverUrl) async {
    final normalized = _normalizeServerUrl(serverUrl);
    if (_probedConnectServerUrl == normalized && _ownServerSupportsClubs) {
      return true;
    }
    try {
      final uri = Uri.parse('$normalized/api/config');
      final resp = await http.get(uri).timeout(const Duration(seconds: 4));
      if (resp.statusCode == 200) {
        final map = jsonDecode(resp.body);
        final enabled = map is Map && map['clubsEnabled'] == true;
        if (enabled) markServerSupportsClubs(normalized);
        return enabled;
      }
      if (resp.statusCode >= 400 && resp.statusCode < 500) {
        return false;
      }
    } catch (_) {}
    return null;
  }

  /// Fetches server config to check whether Clubs are enabled on [serverUrl].
  Future<bool> checkServerClubsEnabled(String serverUrl) async {
    return (await probeServerClubsEnabled(serverUrl)) == true;
  }

  /// Lists currently active public clubs on [serverUrl] and also reports
  /// whether Clubs are enabled (`true` on 200, `false` on 403/404, `null` on
  /// transient network error) in a single HTTP round-trip.
  Future<({bool? clubsEnabled, List<ClubSummary> clubs})>
  fetchPublicClubsWithStatus(String serverUrl) async {
    final base = _normalizeServerUrl(serverUrl);
    final sw = Stopwatch()..start();
    try {
      final resp = await http
          .get(Uri.parse('$base/api/clubs'))
          .timeout(const Duration(seconds: 6));
      _log.info(
        'GET $base/api/clubs -> ${resp.statusCode} in ${sw.elapsedMilliseconds}ms',
      );
      if (resp.statusCode == 200) {
        markServerSupportsClubs(base);
        final decoded = jsonDecode(resp.body);
        final list = (decoded is Map && decoded['clubs'] is List)
            ? (decoded['clubs'] as List)
                  .whereType<Map>()
                  .map(
                    (c) => ClubSummary.fromJson(Map<String, dynamic>.from(c)),
                  )
                  .toList()
            : const <ClubSummary>[];
        _cachedPublicClubs = list;
        _cachedPublicClubsServer = base;
        return (clubsEnabled: true, clubs: list);
      }
      if (resp.statusCode == 403 || resp.statusCode == 404) {
        return (clubsEnabled: false, clubs: const <ClubSummary>[]);
      }
    } catch (e) {
      _log.warning(
        'GET $base/api/clubs failed after ${sw.elapsedMilliseconds}ms: $e',
      );
    }
    return (
      clubsEnabled: null,
      clubs: _cachedPublicClubsServer == base
          ? _cachedPublicClubs
          : const <ClubSummary>[],
    );
  }

  /// Lists currently active public clubs on [serverUrl].
  Future<List<ClubSummary>> fetchPublicClubs(String serverUrl) async {
    final res = await fetchPublicClubsWithStatus(serverUrl);
    return res.clubs;
  }

  /// Fetches public preview info for a club on [serverUrl].
  Future<ClubSummary> fetchClubSummary({
    required String serverUrl,
    required String code,
  }) async {
    final base = _normalizeServerUrl(serverUrl);
    final cleanCode = code.trim().toUpperCase();
    final http.Response resp;
    try {
      resp = await http
          .get(Uri.parse('$base/api/clubs/$cleanCode'))
          .timeout(const Duration(seconds: 8));
    } on TimeoutException {
      throw Exception(
        'Timed out contacting the Clubs server. Check your connection and try again.',
      );
    }
    if (resp.statusCode != 200) {
      String msg = 'Club not found';
      try {
        final decoded = jsonDecode(resp.body);
        if (decoded is Map && decoded['error'] != null) {
          msg = decoded['error'].toString();
        }
      } catch (_) {}
      throw Exception(msg);
    }
    final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
    return ClubSummary.fromJson(
      Map<String, dynamic>.from(decoded['club'] as Map),
    );
  }

  /// Creates a new club on the user's signed-in Saturn Connect server and joins it as Host.
  Future<void> createAndJoinClub({
    required String name,
    required List<String> allowedPlatforms,
    required bool allowGuests,
    required bool allowSongRequests,
    bool sharedPlayback = false,
    ClubInvitePermission invitePermission = ClubInvitePermission.everyone,
    bool isPublic = true,
    String? password,
    bool includePasswordInDiscordInvite = false,
    int maxMembers = 0, // 0 = unlimited
    required String displayName,
    String? avatarUrl,
  }) async {
    final connect = SaturnConnectService.instance;
    final targetServer = effectiveClubsServerUrl;
    if (targetServer == null) {
      throw Exception(
        'Configure a Saturn Connect or Clubs server first to host a club.',
      );
    }
    final mainServer = settings.connectServerUrl != null
        ? _normalizeServerUrl(settings.connectServerUrl!)
        : null;
    final useConnectToken =
        connect.isSignedIn &&
        settings.connectDeviceToken != null &&
        mainServer == targetServer;
    if (!useConnectToken && mainServer == targetServer) {
      throw Exception('Sign in to Saturn Connect first to host a club.');
    }
    final base = targetServer;
    final cleanPassword = password?.trim();
    final sw = Stopwatch()..start();
    final http.Response resp;
    try {
      resp = await http
          .post(
            Uri.parse('$base/api/clubs'),
            headers: {
              'Content-Type': 'application/json',
              if (useConnectToken)
                'Authorization': 'Bearer ${settings.connectDeviceToken}',
            },
            body: jsonEncode({
              'name': name.trim(),
              'allowedPlatforms': allowedPlatforms,
              'allowGuests': allowGuests,
              'allowSongRequests': allowSongRequests,
              'sharedPlayback': sharedPlayback,
              'invitePermission': clubInvitePermissionToString(
                invitePermission,
              ),
              'isPublic': isPublic,
              if (cleanPassword != null && cleanPassword.isNotEmpty)
                'password': cleanPassword,
              'includePasswordInDiscordInvite': includePasswordInDiscordInvite,
              'maxMembers': maxMembers <= 0 ? 0 : maxMembers.clamp(2, 500),
              'displayName': displayName.trim(),
              'avatarUrl': avatarUrl,
            }),
          )
          .timeout(const Duration(seconds: 15));
      _log.info(
        'POST $base/api/clubs -> ${resp.statusCode} in ${sw.elapsedMilliseconds}ms',
      );
    } on TimeoutException {
      _log.warning(
        'POST $base/api/clubs timed out after ${sw.elapsedMilliseconds}ms',
      );
      throw Exception(
        'Timed out creating the club on $base (${sw.elapsedMilliseconds}ms). Check your server connection and try again.',
      );
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      String msg = 'Could not create club';
      try {
        final decoded = jsonDecode(resp.body);
        if (decoded is Map && decoded['error'] != null) {
          msg = decoded['error'].toString();
        }
      } catch (_) {}
      throw Exception(msg);
    }
    final decoded = jsonDecode(resp.body) as Map<String, dynamic>;
    final code = decoded['code']?.toString() ?? '';
    if (code.isEmpty) throw Exception('Server did not return a club code');

    await joinClub(
      serverUrl: base,
      code: code,
      displayName: displayName,
      avatarUrl: avatarUrl,
      password: cleanPassword,
      skipPlatformCheck: true,
    );
  }

  /// Payload sent to the Saturn Connect Hub so switching output devices on the
  /// same account can seamlessly hand off this Club session (including Host/DJ).
  Map<String, dynamic>? get connectHandoffPayload {
    if (!_connected || _clubCode == null || _serverUrl == null) return null;
    final roleStr = switch (selfRole) {
      ClubRole.host => 'host',
      ClubRole.dj => 'dj',
      ClubRole.guest => 'guest',
    };
    return {
      'serverUrl': _serverUrl!,
      'code': _clubCode!,
      'name': _clubName ?? 'Club',
      'role': roleStr,
      'displayName':
          selfMember?.displayName ?? settings.clubDisplayName ?? 'Guest',
      'avatarUrl': selfMember?.avatarUrl ?? settings.clubAvatarUrl,
      if (_clubPassword != null && _clubPassword!.isNotEmpty)
        'password': _clubPassword,
      'allowedPlatforms': _allowedPlatforms,
      if (_selfMemberId != null) 'fromMemberId': _selfMemberId,
    };
  }

  void _syncClubPresenceToConnect() {
    SaturnConnectService.instance.publishClubPresence(connectHandoffPayload);
  }

  /// Joins a Club on this device as part of a Saturn Connect device handoff.
  /// Returns `true` once the Club session and playback state are synced so the
  /// old device can cleanly yield; returns `false` if this device cannot join
  /// (e.g. missing a required platform), leaving the old device untouched.
  Future<bool> acceptClubHandoff(Map<String, dynamic> clubInfo) async {
    final serverUrl = clubInfo['serverUrl']?.toString().trim() ?? '';
    final code = clubInfo['code']?.toString().trim().toUpperCase() ?? '';
    if (serverUrl.isEmpty || code.isEmpty) return false;

    final allowed = (clubInfo['allowedPlatforms'] as List? ?? const [])
        .map((e) => e.toString())
        .where((e) => e.isNotEmpty)
        .toList();
    if (allowed.isNotEmpty) {
      final missing = await checkMissingPlatforms(allowed);
      if (missing.isNotEmpty) {
        Fluttertoast.showToast(
          msg: 'Cannot move Club here: log into ${missing.join(', ')} first.',
        );
        return false;
      }
    }

    final displayName =
        clubInfo['displayName']?.toString().trim().isNotEmpty == true
        ? clubInfo['displayName'].toString().trim()
        : (settings.clubDisplayName ?? 'Guest');
    final avatarUrl = clubInfo['avatarUrl']?.toString();
    final password = clubInfo['password']?.toString();
    final fromMemberId = clubInfo['fromMemberId']?.toString();

    final completer = Completer<void>();
    _handoffCompleter = completer;
    _joiningViaHandoff = true;
    try {
      await joinClub(
        serverUrl: serverUrl,
        code: code,
        displayName: displayName,
        avatarUrl: avatarUrl,
        password: password,
        skipPlatformCheck: true,
        takeoverMemberId: fromMemberId,
        isHandoff: true,
      );
      await completer.future.timeout(const Duration(seconds: 15));
      return _connected && _clubCode == code;
    } catch (e) {
      _log.warning('Club handoff failed on target device: $e');
      _joiningViaHandoff = false;
      if (!completer.isCompleted) completer.complete();
      await leaveClub();
      return false;
    } finally {
      if (identical(_handoffCompleter, completer)) {
        _handoffCompleter = null;
      }
    }
  }

  /// Called on the old device after another of the user's Connect devices has
  /// taken over the Club session.
  Future<void> yieldClubToAnotherDevice(String code) async {
    if (_clubCode == null || _clubCode!.toUpperCase() != code.toUpperCase()) {
      return;
    }
    await leaveClub();
    if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
      try {
        await GetIt.I<AudioPlayerHandler>().pauseLocalPlayback();
      } catch (_) {}
    }
  }

  /// Joins an existing club on [serverUrl] (can be a different Connect server
  /// strictly for this session!).
  Future<void> joinClub({
    required String serverUrl,
    required String code,
    required String displayName,
    String? avatarUrl,
    String? password,
    bool skipPlatformCheck = false,
    String? takeoverMemberId,
    bool isHandoff = false,
  }) async {
    final base = _normalizeServerUrl(serverUrl);
    final cleanCode = code.trim().toUpperCase();

    if (!skipPlatformCheck) {
      final summary = await fetchClubSummary(serverUrl: base, code: cleanCode);
      final missing = await checkMissingPlatforms(summary.allowedPlatforms);
      if (missing.isNotEmpty) {
        throw Exception(
          'Missing required platform login(s): ${missing.join(', ')}',
        );
      }
    }

    await leaveClub(notify: false);

    _joiningViaHandoff = isHandoff;

    // Save chosen Club profile prefs locally
    settings.clubDisplayName = displayName.trim();
    settings.clubAvatarUrl = avatarUrl;
    unawaited(settings.save());

    _serverUrl = base;
    _clubCode = cleanCode;
    _connecting = true;
    _lastError = null;
    notifyListeners();

    final wsBase = base.startsWith('https://')
        ? base.replaceFirst('https://', 'wss://')
        : base.replaceFirst('http://', 'ws://');

    // Only attach Connect device token if joining our OWN configured Connect server!
    final ownServer = settings.connectServerUrl != null
        ? _normalizeServerUrl(settings.connectServerUrl!)
        : null;
    final token =
        (ownServer == base && SaturnConnectService.instance.isSignedIn)
        ? settings.connectDeviceToken
        : null;

    final cleanPassword = password?.trim();
    final queryParams = <String, String>{
      'code': cleanCode,
      'displayName': displayName.trim().isNotEmpty
          ? displayName.trim()
          : 'Guest',
      if (avatarUrl != null && avatarUrl.trim().isNotEmpty)
        'avatarUrl': avatarUrl.trim(),
      if (cleanPassword != null && cleanPassword.isNotEmpty)
        'password': cleanPassword,
      if (takeoverMemberId != null && takeoverMemberId.trim().isNotEmpty)
        'takeoverMemberId': takeoverMemberId.trim(),
      if (token != null && token.isNotEmpty) 'token': token,
    };

    final wsUri = Uri.parse(
      '$wsBase/api/clubs/ws',
    ).replace(queryParameters: queryParams);

    try {
      final ws = await openConnectWebSocket(
        wsUri,
      ).timeout(const Duration(seconds: 12));
      _ws = ws;
      ws.messages.listen(
        _onWsMessage,
        onError: (Object err) {
          final safeErr = _redactError(err);
          _log.warning('Club WS error: $safeErr');
          _lastError = safeErr;
          _teardownSession();
        },
        onDone: () {
          _teardownSession();
        },
        cancelOnError: false,
      );
      _startClockSync();
      _startDriftCorrectionLoop();
    } on TimeoutException {
      const msg = 'Timed out connecting to the Club session. Please try again.';
      _lastError = msg;
      _teardownSession();
      throw Exception(msg);
    } catch (e) {
      final safeErr = _redactError(e);
      _lastError = safeErr;
      _teardownSession();
      throw Exception(safeErr);
    }
  }

  void _sendClockSyncPing() {
    if (_ws == null) return;
    _sendWs({
      'type': 'clock_sync',
      'clientSendMs': DateTime.now().millisecondsSinceEpoch,
    });
  }

  void _startClockSync() {
    _clockSyncTimer?.cancel();
    _bestClockRttMs = 1 << 30;
    // 3 quick samples on connect so we lock onto the minimum-RTT path, then
    // refresh every 30s to counter clock drift.
    _sendClockSyncPing();
    Future<void>.delayed(const Duration(milliseconds: 160), _sendClockSyncPing);
    Future<void>.delayed(const Duration(milliseconds: 360), _sendClockSyncPing);
    _clockSyncTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _sendClockSyncPing();
    });
  }

  void _startDriftCorrectionLoop() {
    _driftTimer?.cancel();
    _driftTimer = Timer.periodic(const Duration(milliseconds: 1000), (_) {
      unawaited(_checkAndCorrectDrift());
    });
  }

  void _restoreNudgedSpeed({double? targetSpeed}) {
    if (_appliedNudgeSpeed == null) return;
    _appliedNudgeSpeed = null;
    if (!GetIt.I.isRegistered<AudioPlayerHandler>()) return;
    final handler = GetIt.I<AudioPlayerHandler>();
    final speed = (targetSpeed ?? _playback.speed).clamp(0.5, 2.0);
    unawaited(handler.player.setSpeed(speed).catchError((_) {}));
  }

  /// Whether the host's `buffering` flag is still fresh. Guards against an
  /// older host client (or missed transition) leaving `buffering: true` stuck
  /// for the whole track and disabling listener drift correction.
  bool get _isHostActivelyBuffering {
    if (!_playback.buffering) return false;
    if (_playback.serverTimestampMs <= 0) return false;
    final serverNow = DateTime.now().millisecondsSinceEpoch + _clockOffsetMs;
    return (serverNow - _playback.serverTimestampMs) < 2000;
  }

  /// Live estimated club playback position right now, accounting for clock
  /// offset and elapsed wall time since the host's snapshot.
  int _estimatedClubPositionMs() {
    var posMs = _playback.positionMs;
    if (_playback.playing &&
        !_isHostActivelyBuffering &&
        _playback.serverTimestampMs > 0) {
      final serverNow = DateTime.now().millisecondsSinceEpoch + _clockOffsetMs;
      final elapsed =
          ((serverNow - _playback.serverTimestampMs) * _playback.speed).round();
      if (elapsed > 0 && elapsed < 300_000) {
        posMs += elapsed;
      }
    }
    final durMs = (_playback.currentTrack?['durationMs'] as num?)?.toInt();
    if (durMs != null && durMs > 0) {
      return posMs.clamp(0, durMs);
    }
    return posMs.clamp(0, 0x7fffffff);
  }

  Future<void> leaveClub({bool notify = true}) async {
    _outboundDebounce?.cancel();
    _outboundDebounce = null;
    _clockSyncTimer?.cancel();
    _clockSyncTimer = null;
    _driftTimer?.cancel();
    _driftTimer = null;
    _postStartCatchUpTimer?.cancel();
    _postStartCatchUpTimer = null;
    _applyingRemoteSyncTimer?.cancel();
    _applyingRemoteSyncTimer = null;
    _applyingRemoteSync = false;
    _syncInProgress = false;
    _pendingSync = false;
    _pendingSyncUpcomingQueue = false;
    _restoreNudgedSpeed(targetSpeed: 1.0);
    for (final sub in _audioSubs) {
      unawaited(sub.cancel());
    }
    _audioSubs.clear();
    try {
      await _ws?.close();
    } catch (_) {}
    _ws = null;
    _connected = false;
    _connecting = false;
    _lastPlaybackFromSelf = false;
    _listenerLocallyPaused = false;
    _bestClockRttMs = 1 << 30;
    _clubCode = null;
    _clubName = null;
    _serverUrl = null;
    _hostMemberId = null;
    _selfMemberId = null;
    _members = const [];
    _chat = const [];
    _requests = const [];
    _queueItems = const [];
    _allowedPlatforms = const [];
    _isPublic = true;
    _sharedPlayback = false;
    _invitePermission = ClubInvitePermission.everyone;
    _hasPassword = false;
    _includePasswordInDiscordInvite = false;
    _clubPassword = null;
    _lastQueueKey = null;
    _lastPlaybackKey = null;
    _lastPublishedTrackId = null;
    _lastSentPosMs = 0;
    _lastSentWallMs = 0;
    _lastSentPlaying = false;
    _refreshDiscordPresence();
    if (notify) notifyListeners();
  }

  void closeClub() {
    if (!isHost) return;
    _sendWs({'type': 'club_close'});
    unawaited(leaveClub());
  }

  static String _redactError(Object err) => err.toString().replaceAll(
    RegExp(r'([?&](?:token|password)=)[^&\s#]+'),
    r'$1[redacted]',
  );

  void _teardownSession() {
    _outboundDebounce?.cancel();
    _outboundDebounce = null;
    _clockSyncTimer?.cancel();
    _clockSyncTimer = null;
    _driftTimer?.cancel();
    _driftTimer = null;
    _postStartCatchUpTimer?.cancel();
    _postStartCatchUpTimer = null;
    _applyingRemoteSyncTimer?.cancel();
    _applyingRemoteSyncTimer = null;
    _applyingRemoteSync = false;
    _syncInProgress = false;
    _pendingSync = false;
    _pendingSyncUpcomingQueue = false;
    _restoreNudgedSpeed(targetSpeed: 1.0);
    for (final sub in _audioSubs) {
      unawaited(sub.cancel());
    }
    _audioSubs.clear();
    _ws = null;
    _connected = false;
    _connecting = false;
    _lastPlaybackFromSelf = false;
    _listenerLocallyPaused = false;
    _joiningViaHandoff = false;
    _handoffSyncPending = false;
    if (_handoffCompleter != null && !_handoffCompleter!.isCompleted) {
      _handoffCompleter!.completeError(StateError('Club session closed'));
    }
    _handoffCompleter = null;
    _clubCode = null;
    if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
      unawaited(
        GetIt.I<AudioPlayerHandler>().player.engine.setCrossfadeSeconds(
          settings.crossfadeSeconds,
        ),
      );
    }
    _syncClubPresenceToConnect();
    _refreshDiscordPresence();
    notifyListeners();
  }

  void _sendWs(Map<String, dynamic> payload) {
    final ws = _ws;
    if (ws == null) return;
    try {
      ws.send(jsonEncode(payload));
    } catch (_) {}
  }

  void _onWsMessage(dynamic raw) {
    Map<String, dynamic> msg;
    try {
      msg = Map<String, dynamic>.from(jsonDecode(raw.toString()) as Map);
    } catch (_) {
      return;
    }

    switch (msg['type']) {
      case 'clock_sync_ack':
        final t0 = (msg['clientSendMs'] as num?)?.toInt() ?? 0;
        final t1 = (msg['serverRecvMs'] as num?)?.toInt() ?? 0;
        final t2 = (msg['serverSendMs'] as num?)?.toInt() ?? 0;
        final t3 = DateTime.now().millisecondsSinceEpoch;
        final rtt = ((t3 - t0) - (t2 - t1)).clamp(0, 60000);
        final sampleOffset = (((t1 - t0) + (t2 - t3)) / 2).round();
        if (rtt <= _bestClockRttMs + 20) {
          // Lowest-RTT path wins directly; otherwise blend gently to track drift.
          if (rtt < _bestClockRttMs) {
            _bestClockRttMs = rtt;
            _clockOffsetMs = sampleOffset;
          } else {
            _clockOffsetMs = ((_clockOffsetMs * 0.7) + (sampleOffset * 0.3))
                .round();
          }
        }
        break;

      case 'club_hello':
        _selfMemberId = msg['selfMemberId']?.toString();
        _connected = true;
        _connecting = false;
        if (msg['club'] is Map) {
          _applyClubState(Map<String, dynamic>.from(msg['club'] as Map));
        }
        _attachAudioListeners();
        if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
          unawaited(
            GetIt.I<AudioPlayerHandler>().player.engine.setCrossfadeSeconds(
              0.0,
            ),
          );
        }
        _syncClubPresenceToConnect();
        if (_joiningViaHandoff) {
          _joiningViaHandoff = false;
          _handoffSyncPending = true;
          // Handoff target (even if Host!) must pull the Club's active queue &
          // position and finish buffering/catching up BEFORE publishing any
          // playback updates, so listeners never see a buffering or 0:00 blip.
          _lastPlaybackFromSelf = false;
          final handoffCompleter = _handoffCompleter;
          unawaited(_completeHandoffSync(handoffCompleter));
        } else if (isHost) {
          _lastPlaybackFromSelf = true;
          // Publish host's current queue & playback immediately if allowed
          unawaited(_publishLocalStateToClub(force: true));
        } else {
          _lastPlaybackFromSelf = false;
          unawaited(_syncLocalAudioToClub());
        }
        _refreshDiscordPresence();
        notifyListeners();
        break;

      case 'club_state':
        if (msg['club'] is Map) {
          _applyClubState(Map<String, dynamic>.from(msg['club'] as Map));
        }
        _syncClubPresenceToConnect();
        _refreshDiscordPresence();
        notifyListeners();
        break;

      case 'club_members_update':
        _hostMemberId = msg['hostMemberId']?.toString() ?? _hostMemberId;
        if (msg['members'] is List) {
          _members = (msg['members'] as List)
              .whereType<Map>()
              .map((m) => ClubMember.fromJson(Map<String, dynamic>.from(m)))
              .toList();
        }
        if (isDjOrHost) {
          _listenerLocallyPaused = false;
        }
        _syncClubPresenceToConnect();
        _refreshDiscordPresence();
        notifyListeners();
        break;

      case 'club_chat_message':
        if (msg['message'] is Map) {
          final chatMsg = ClubChatMessage.fromJson(
            Map<String, dynamic>.from(msg['message'] as Map),
          );
          _chat = [..._chat, chatMsg];
          if (_chat.length > 150) {
            _chat = _chat.sublist(_chat.length - 150);
          }
          notifyListeners();
        }
        break;

      case 'club_requests_update':
        if (msg['requests'] is List) {
          _requests = (msg['requests'] as List)
              .whereType<Map>()
              .map(
                (r) => ClubSongRequest.fromJson(Map<String, dynamic>.from(r)),
              )
              .toList();
          notifyListeners();
        }
        break;

      case 'club_queue_state':
        if (msg['queue'] is Map) {
          final q = Map<String, dynamic>.from(msg['queue'] as Map);
          _queueIndex = (q['currentIndex'] as num?)?.toInt() ?? 0;
          _queueItems = (q['items'] as List? ?? const [])
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList();
          // Update _lastQueueKey so Host doesn't immediately re-broadcast and overwrite.
          _lastQueueKey =
              '${_queueItems.map((t) => t['id']).join(',')}:$_queueIndex';
          if (msg['fromMemberId']?.toString() != _selfMemberId) {
            unawaited(_syncUpcomingQueueOnly());
          }
          notifyListeners();
        }
        break;

      case 'club_playback_state':
        if (msg['playback'] is Map) {
          _playback = ConnectPlaybackState.fromJson(
            Map<String, dynamic>.from(msg['playback'] as Map),
          );
          final fromSelf = msg['fromMemberId']?.toString() == _selfMemberId;
          _lastPlaybackFromSelf = fromSelf;
          if (!fromSelf) {
            unawaited(_syncLocalAudioToClub());
          }
          _refreshDiscordPresence();
          notifyListeners();
        }
        break;

      case 'club_closed':
        _lastError = msg['reason']?.toString() ?? 'Club ended';
        _teardownSession();
        break;

      case 'club_error':
        _lastError = msg['message']?.toString();
        notifyListeners();
        break;
    }
  }

  void _applyClubState(Map<String, dynamic> raw) {
    _clubCode = raw['code']?.toString() ?? _clubCode;
    _clubName = raw['name']?.toString() ?? _clubName;
    _hostMemberId = raw['hostMemberId']?.toString() ?? _hostMemberId;
    _allowedPlatforms = (raw['allowedPlatforms'] as List? ?? const [])
        .map((e) => e.toString())
        .toList();
    _allowGuests = raw['allowGuests'] != false;
    _allowSongRequests = raw['allowSongRequests'] != false;
    _sharedPlayback = raw['sharedPlayback'] == true;
    if (_sharedPlayback) {
      _listenerLocallyPaused = false;
    }
    _invitePermission = clubInvitePermissionFromString(
      raw['invitePermission']?.toString(),
    );
    _isPublic = raw['isPublic'] != false;
    _hasPassword = raw['hasPassword'] == true;
    _includePasswordInDiscordInvite =
        raw['includePasswordInDiscordInvite'] == true;
    if (raw.containsKey('password')) {
      final pw = raw['password']?.toString().trim();
      _clubPassword = (pw != null && pw.isNotEmpty) ? pw : null;
    } else if (!_hasPassword) {
      _clubPassword = null;
    }
    _maxMembers = (raw['maxMembers'] as num?)?.toInt() ?? 0;
    _members = (raw['members'] as List? ?? const [])
        .whereType<Map>()
        .map((m) => ClubMember.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    _chat = (raw['chat'] as List? ?? const [])
        .whereType<Map>()
        .map((m) => ClubChatMessage.fromJson(Map<String, dynamic>.from(m)))
        .toList();
    _requests = (raw['requests'] as List? ?? const [])
        .whereType<Map>()
        .map((r) => ClubSongRequest.fromJson(Map<String, dynamic>.from(r)))
        .toList();
    if (raw['playback'] is Map) {
      _playback = ConnectPlaybackState.fromJson(
        Map<String, dynamic>.from(raw['playback'] as Map),
      );
    }
    if (raw['queue'] is Map) {
      final q = Map<String, dynamic>.from(raw['queue'] as Map);
      _queueIndex = (q['currentIndex'] as num?)?.toInt() ?? 0;
      _queueItems = (q['items'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .toList();
    }
  }

  void _attachAudioListeners() {
    for (final sub in _audioSubs) {
      unawaited(sub.cancel());
    }
    _audioSubs.clear();
    if (!GetIt.I.isRegistered<AudioPlayerHandler>()) return;
    final handler = GetIt.I<AudioPlayerHandler>();

    void schedulePublish({required bool queueOnly}) {
      if (!_connected ||
          !canControlPlayback ||
          _applyingRemoteSync ||
          _handoffSyncPending) {
        return;
      }
      // The Host is always the automatic playback clock authority; DJs only
      // publish queue edits automatically and send playback changes on explicit
      // user actions (via notifyLocalPlaybackAction / notifyLocalSeek) so a
      // DJ's buffering or natural track end never fights the Host.
      if (!queueOnly && !isHost) return;
      _outboundDebounce?.cancel();
      _outboundDebounce = Timer(const Duration(milliseconds: 120), () {
        unawaited(_publishLocalStateToClub(queueOnly: queueOnly));
      });
    }

    _audioSubs.add(
      handler.playbackState.listen((_) => schedulePublish(queueOnly: false)),
    );
    _audioSubs.add(
      handler.mediaItem.listen((_) => schedulePublish(queueOnly: false)),
    );
    _audioSubs.add(
      handler.queue.listen((_) => schedulePublish(queueOnly: !isHost)),
    );
  }

  /// Unwraps any SoundCloud Relay `/fetch?url=...` wrapper (both this device's
  /// configured relay and any foreign relay endpoint from an older Host) so
  /// only public upstream artwork URLs ever travel over Club messages.
  static String? _toPublicArtUrl(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (!trimmed.startsWith('https://') && !trimmed.startsWith('http://')) {
      return null;
    }
    var uri = Uri.tryParse(trimmed);
    if (uri == null) return null;
    uri = SoundCloudRelay.publicUri(uri);
    if (uri.path.endsWith('/fetch')) {
      final inner = uri.queryParameters['url'];
      if (inner != null && inner.isNotEmpty) {
        final innerUri = Uri.tryParse(inner);
        if (innerUri != null &&
            (innerUri.scheme == 'https' || innerUri.scheme == 'http')) {
          uri = innerUri;
        }
      }
    }
    return uri.toString();
  }

  /// Prepares an incoming Club artwork URL for local display: first strips any
  /// foreign relay wrapper, then applies *this* device's SoundCloud Relay if
  /// enabled.
  static String? toLocalArtUrl(String? raw) {
    final pub = _toPublicArtUrl(raw);
    if (pub == null) return null;
    final uri = Uri.tryParse(pub);
    if (uri == null) return pub;
    return SoundCloudRelay.prepareUrl(uri).uri.toString();
  }

  static String? _resolveRemoteArtUrl(MediaItem item) {
    final candidates = <String?>[
      item.extras?['saturnOriginalArtUri']?.toString(),
      item.artUri?.toString(),
      item.extras?['thumb']?.toString(),
    ];
    for (final raw in candidates) {
      final pub = _toPublicArtUrl(raw);
      if (pub != null) return pub;
    }
    return null;
  }

  Map<String, dynamic> _mediaItemToWire(MediaItem item) {
    final remoteArt = _resolveRemoteArtUrl(item);
    final showUrl = item.extras?['showUrl']?.toString().trim();
    final isRadio = AudioPlayerHandler.isRadioItem(item);
    return {
      'id': item.id,
      'platformId': item.extras?['platformId']?.toString() ?? 'deezer',
      'title': item.title,
      'artist': item.artist ?? '',
      if (item.album != null) 'album': item.album,
      'artUrl': ?remoteArt,
      if (item.duration != null) 'durationMs': item.duration!.inMilliseconds,
      if (showUrl != null && showUrl.isNotEmpty) 'showUrl': showUrl,
      if (isRadio) 'isRadio': true,
    };
  }

  Map<String, dynamic> _trackToWire(Track track) {
    final remoteArt = _toPublicArtUrl(
      track.albumArt?.full ?? track.albumArt?.thumb,
    );
    return {
      'id': track.id ?? '',
      'platformId': track.platformId,
      'title': track.title ?? 'Unknown',
      'artist': track.artistString,
      if (track.album?.title != null) 'album': track.album!.title,
      'artUrl': ?remoteArt,
      if (track.duration != null) 'durationMs': track.duration!.inMilliseconds,
    };
  }

  Track _wireToTrack(Map<String, dynamic> wire) {
    final art = toLocalArtUrl(wire['artUrl']?.toString());
    final durMs = (wire['durationMs'] as num?)?.toInt();
    final artistStr = wire['artist']?.toString() ?? '';
    final pid = wire['platformId']?.toString() ?? 'deezer';
    return Track(
      id: wire['id']?.toString() ?? '',
      platformId: pid,
      title: wire['title']?.toString() ?? 'Unknown',
      artists: artistStr.isNotEmpty
          ? [Artist(name: artistStr, platformId: pid)]
          : const [],
      album: wire['album'] != null
          ? Album(title: wire['album']?.toString(), platformId: pid)
          : null,
      albumArt: art != null && art.isNotEmpty
          ? ImageDetails(fullUrl: art, thumbUrl: art)
          : null,
      duration: durMs != null ? Duration(milliseconds: durMs) : null,
    );
  }

  /// Called by [AudioPlayerHandler] right after a user-initiated queue reorder,
  /// insertion, or removal so DJ/Host queue edits publish immediately.
  void notifyLocalQueueChanged() {
    if (!_connected ||
        !canControlPlayback ||
        _applyingRemoteSync ||
        _handoffSyncPending) {
      return;
    }
    _outboundDebounce?.cancel();
    _outboundDebounce = null;
    unawaited(_publishLocalStateToClub(force: true, queueOnly: !isHost));
  }

  /// Called by [AudioPlayerHandler] on explicit user-initiated playback
  /// controls (play, pause, skip, jump, shuffle, repeat) so DJ commands
  /// propagate to the Host without DJs ever auto-publishing background ticks.
  void notifyLocalPlaybackAction({int? overridePositionMs}) {
    if (!_connected ||
        !canControlPlayback ||
        _applyingRemoteSync ||
        _handoffSyncPending) {
      return;
    }
    _outboundDebounce?.cancel();
    _outboundDebounce = null;
    unawaited(
      _publishLocalStateToClub(
        force: true,
        overridePositionMs: overridePositionMs,
      ),
    );
  }

  /// Called by [AudioPlayerHandler] right after a user-initiated seek (or
  /// restart-to-0 on skipToPrevious) so Club listeners jump immediately.
  void notifyLocalSeek(Duration position) {
    if (!_connected || !canControlPlayback || _applyingRemoteSync) return;
    _outboundDebounce?.cancel();
    _outboundDebounce = null;
    unawaited(
      _publishLocalStateToClub(
        force: true,
        overridePositionMs: position.inMilliseconds,
      ),
    );
  }

  Future<void> _publishLocalStateToClub({
    bool force = false,
    bool queueOnly = false,
    int? overridePositionMs,
  }) async {
    if (!_connected || !canControlPlayback || _applyingRemoteSync) return;
    if (!GetIt.I.isRegistered<AudioPlayerHandler>()) return;
    final handler = GetIt.I<AudioPlayerHandler>();

    final activeItem = handler.mediaItem.value;
    final pb = handler.playbackState.value;
    final q = handler.queue.value;

    bool isClubEligibleItem(MediaItem item) {
      // Podcasts with a direct RSS/episode showUrl work for everyone regardless
      // of platform login; normal tracks & radio require an allowed platform.
      final showUrl = item.extras?['showUrl']?.toString().trim();
      if (showUrl != null && showUrl.isNotEmpty) return true;
      final pid = item.extras?['platformId']?.toString().toLowerCase() ?? '';
      return _allowedPlatforms.contains(pid);
    }

    final filteredQueue = q.where(isClubEligibleItem).toList();
    final activeAllowed = activeItem != null && isClubEligibleItem(activeItem);

    final activeTrackWire = activeAllowed ? _mediaItemToWire(activeItem) : null;
    final queueWire = filteredQueue.map(_mediaItemToWire).toList();
    final idx = activeItem != null
        ? filteredQueue.indexWhere((i) => i.id == activeItem.id)
        : 0;
    final safeIdx = idx < 0 ? 0 : idx;

    var posMs = overridePositionMs ?? handler.player.position.inMilliseconds;
    final activeTrackId = activeTrackWire?['id']?.toString();
    final isBufferingState =
        pb.processingState == AudioProcessingState.buffering ||
        pb.processingState == AudioProcessingState.loading;
    // Never publish the outgoing track's end-of-song position for a newly
    // selected track that hasn't finished resetting its player position yet.
    if (overridePositionMs == null &&
        activeTrackId != null &&
        activeTrackId != _lastPublishedTrackId &&
        isBufferingState) {
      posMs = 0;
    }
    final nowWallMs = DateTime.now().millisecondsSinceEpoch;
    final serverNow = nowWallMs + _clockOffsetMs;

    var localUiChanged = false;

    // 1. Only publish queue_update when queue items or active index actually changed.
    // Never broadcast a transient empty queue wipe while the club already has items.
    final queueKey = '${queueWire.map((t) => t['id']).join(',')}:$safeIdx';
    if ((force || queueKey != _lastQueueKey) &&
        !(queueWire.isEmpty && _queueItems.isNotEmpty)) {
      _lastQueueKey = queueKey;
      _queueItems = queueWire;
      _queueIndex = safeIdx;
      localUiChanged = true;
      final announcement = _pendingQueueAnnouncement;
      _pendingQueueAnnouncement = null;
      _sendWs({
        'type': 'club_queue_update',
        if (announcement != null && announcement.isNotEmpty)
          'announcement': announcement,
        'queue': {
          'queueRev': _playback.queueRev + 1,
          'currentIndex': safeIdx,
          'items': queueWire,
        },
      });
    }

    if (queueOnly) {
      if (localUiChanged) {
        notifyListeners();
      }
      return;
    }

    // 2. Only publish playback_update when track/playing/buffering/speed/index/
    // shuffle/repeat changes OR when a manual seek jumped position by > 2 seconds
    // relative to elapsed time. Ignore micro-nudged playback speed while following another DJ.
    final effectiveSpeed = _appliedNudgeSpeed != null
        ? _playback.speed
        : pb.speed;
    final isBuffering =
        pb.processingState == AudioProcessingState.buffering ||
        pb.processingState == AudioProcessingState.loading;
    final shuffleEnabled = pb.shuffleMode != AudioServiceShuffleMode.none;
    final repeatModeStr = switch (pb.repeatMode) {
      AudioServiceRepeatMode.one => 'one',
      AudioServiceRepeatMode.all || AudioServiceRepeatMode.group => 'all',
      AudioServiceRepeatMode.none => 'none',
    };
    final playbackKey =
        '${activeTrackWire?['id']}:${pb.playing}:$isBuffering:$effectiveSpeed:$safeIdx:$shuffleEnabled:$repeatModeStr';
    final expectedPosMs = _lastSentPlaying && _lastSentWallMs > 0
        ? _lastSentPosMs +
              ((nowWallMs - _lastSentWallMs) * effectiveSpeed).round()
        : _lastSentPosMs;
    final positionJumped = (posMs - expectedPosMs).abs() > 2000;

    if (force || playbackKey != _lastPlaybackKey || positionJumped) {
      _lastPlaybackFromSelf = true;
      _restoreNudgedSpeed(targetSpeed: effectiveSpeed);
      _lastPlaybackKey = playbackKey;
      _lastPublishedTrackId = activeTrackId;
      _lastSentPosMs = posMs;
      _lastSentWallMs = nowWallMs;
      _lastSentPlaying = pb.playing;
      final snapshot = <String, dynamic>{
        'playing': pb.playing,
        'buffering': isBuffering,
        'positionMs': posMs,
        'serverTimestampMs': serverNow,
        'pausedAtServerMs': pb.playing ? null : serverNow,
        'speed': effectiveSpeed,
        'volume': 1.0,
        'shuffle': shuffleEnabled,
        'repeatMode': repeatModeStr,
        'currentIndex': safeIdx,
        'queueRev': _playback.queueRev + 1,
        'currentTrack': activeTrackWire,
      };
      // Keep local _playback in sync on the Host/DJ too (server excludes sender).
      _playback = ConnectPlaybackState.fromJson(snapshot);
      localUiChanged = true;
      _sendWs({'type': 'club_playback_update', 'snapshot': snapshot});
    }

    if (localUiChanged) {
      notifyListeners();
    }
  }

  /// Syncs newly added/approved upcoming tracks into the local player queue
  /// WITHOUT ever restarting, seeking, or switching the currently playing track.
  Future<void> _syncUpcomingQueueOnly() async {
    if (!_connected || !GetIt.I.isRegistered<AudioPlayerHandler>()) return;
    if (_queueItems.isEmpty) return;
    final handler = GetIt.I<AudioPlayerHandler>();

    final localCurrentId = handler.mediaItem.value?.id;
    final localQueue = handler.queue.value;
    if (localCurrentId == null || localQueue.isEmpty) return;

    // Prefer _queueIndex when it already matches localCurrentId (handles
    // duplicate track IDs in the queue accurately).
    int clubActiveIdx = -1;
    if (_queueIndex >= 0 &&
        _queueIndex < _queueItems.length &&
        _queueItems[_queueIndex]['id']?.toString() == localCurrentId) {
      clubActiveIdx = _queueIndex;
    } else {
      clubActiveIdx = _queueItems.indexWhere(
        (w) => w['id']?.toString() == localCurrentId,
      );
    }
    // If localCurrentId isn't in the incoming Club queue at all (e.g. Host
    // switched to a brand new playlist and club_queue_state landed just before
    // club_playback_state), let club_playback_state load the new queue cleanly.
    if (clubActiveIdx < 0) return;

    final tracks = _queueItems.map(_wireToTrack).toList();
    if (tracks.isEmpty) return;
    final showUrlsById = _extractShowUrls(_queueItems);

    _outboundDebounce?.cancel();
    _outboundDebounce = null;
    _applyingRemoteSyncTimer?.cancel();
    _applyingRemoteSync = true;
    try {
      // Sync the entire queue order (additions, removals, shuffles, reorders)
      // while keeping Deck A playing uninterrupted.
      if (clubActiveIdx < tracks.length &&
          tracks[clubActiveIdx].id == localCurrentId) {
        await handler.replaceQueueKeepingCurrent(
          tracks,
          clubActiveIdx,
          showUrlsById: showUrlsById,
        );
      }
    } catch (e) {
      _log.warning('Club upcoming queue sync failed: $e');
    } finally {
      _releaseRemoteSyncSoon();
    }
  }

  Future<void> _completeHandoffSync(Completer<void>? handoffCompleter) async {
    try {
      await _syncLocalAudioToClub();
      if (_connected &&
          _playback.playing &&
          GetIt.I.isRegistered<AudioPlayerHandler>()) {
        final handler = GetIt.I<AudioPlayerHandler>();
        // Wait for the target device's stream to actually become ready & playing
        // (up to 6s) before unlocking Host publishing so listeners never receive
        // a transient buffering or pre-seek position snapshot.
        for (var i = 0; i < 30; i++) {
          if (!_connected || !_playback.playing) break;
          if (handler.player.processingState == AudioProcessingState.ready &&
              handler.player.playing) {
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        if (_connected &&
            _playback.playing &&
            handler.player.processingState == AudioProcessingState.ready) {
          final liveMs = _estimatedClubPositionMs();
          final localMs = handler.player.position.inMilliseconds;
          if ((liveMs - localMs).abs() > 350) {
            try {
              await handler.seekLocalPlayback(
                Duration(milliseconds: (liveMs + 60).clamp(0, 0x7fffffff)),
              );
            } catch (_) {}
          }
        }
      }
      // Seed publish baselines from the already-synced state so unlocking Host
      // publishing doesn't immediately re-broadcast an identical snapshot.
      _lastQueueKey =
          '${_queueItems.map((t) => t['id']).join(',')}:$_queueIndex';
      _lastSentPosMs = _estimatedClubPositionMs();
      _lastSentWallMs = DateTime.now().millisecondsSinceEpoch;
      _lastSentPlaying = _playback.playing;
    } finally {
      _handoffSyncPending = false;
      if (isHost) {
        _lastPlaybackFromSelf = true;
      }
      if (handoffCompleter != null && !handoffCompleter.isCompleted) {
        handoffCompleter.complete();
      }
    }
  }

  void _releaseRemoteSyncSoon([
    Duration delay = const Duration(milliseconds: 250),
  ]) {
    _applyingRemoteSyncTimer?.cancel();
    _applyingRemoteSyncTimer = Timer(delay, () {
      if (!_syncInProgress) {
        _applyingRemoteSync = false;
      }
    });
  }

  Future<void> _syncLocalAudioToClub({bool syncUpcomingQueue = false}) async {
    if (!_connected || !GetIt.I.isRegistered<AudioPlayerHandler>()) return;
    if (isClubListener && _listenerLocallyPaused) return;
    if (_syncInProgress) {
      _pendingSync = true;
      if (syncUpcomingQueue) _pendingSyncUpcomingQueue = true;
      return;
    }

    _syncInProgress = true;
    _applyingRemoteSyncTimer?.cancel();
    _applyingRemoteSync = true;
    var nextSyncUpcomingQueue = syncUpcomingQueue;

    try {
      do {
        _pendingSync = false;
        final doUpcoming = nextSyncUpcomingQueue;
        nextSyncUpcomingQueue = false;
        await _runSingleLocalAudioSync(syncUpcomingQueue: doUpcoming);
        if (_pendingSync) {
          nextSyncUpcomingQueue = _pendingSyncUpcomingQueue;
          _pendingSyncUpcomingQueue = false;
        }
      } while (_pendingSync &&
          _connected &&
          !(isClubListener && _listenerLocallyPaused));
    } finally {
      _syncInProgress = false;
      _releaseRemoteSyncSoon();
    }
  }

  Map<String, String> _extractShowUrls(List<Map<String, dynamic>> wireList) {
    final map = <String, String>{};
    for (final w in wireList) {
      final id = w['id']?.toString();
      final showUrl = w['showUrl']?.toString().trim();
      if (id != null &&
          id.isNotEmpty &&
          showUrl != null &&
          showUrl.isNotEmpty) {
        map[id] = showUrl;
      }
    }
    return map;
  }

  bool get _isClubActiveTrackRadio {
    final cur = _playback.currentTrack;
    if (cur == null) return false;
    return cur['isRadio'] == true ||
        (cur['id']?.toString().startsWith('radio:') ?? false);
  }

  Future<void> _runSingleLocalAudioSync({
    bool syncUpcomingQueue = false,
  }) async {
    if (!_connected || !GetIt.I.isRegistered<AudioPlayerHandler>()) return;
    if (isClubListener && _listenerLocallyPaused) return;
    final handler = GetIt.I<AudioPlayerHandler>();

    final currentTrackWire = _playback.currentTrack;
    final rawWireList = _queueItems.isNotEmpty
        ? _queueItems
        : (currentTrackWire != null
              ? [currentTrackWire]
              : const <Map<String, dynamic>>[]);
    final tracks = rawWireList.map(_wireToTrack).toList();
    final showUrlsById = _extractShowUrls(rawWireList);

    if (tracks.isEmpty) return;

    final targetTrackId = currentTrackWire?['id']?.toString();
    var targetIdx = _playback.currentIndex.clamp(0, tracks.length - 1);
    if (targetTrackId != null && tracks[targetIdx].id != targetTrackId) {
      final found = tracks.indexWhere((t) => t.id == targetTrackId);
      if (found != -1) targetIdx = found;
    }

    final isRadioTrack =
        _isClubActiveTrackRadio ||
        (tracks[targetIdx].id?.startsWith('radio:') ?? false);
    final targetPosMs = isRadioTrack ? 0 : _estimatedClubPositionMs();
    final targetPos = Duration(milliseconds: targetPosMs);

    final localCurrentId = handler.mediaItem.value?.id;
    final loadedSourceId = handler.player.audioSource?.tag.id;
    final playerUnloaded =
        handler.player.audioSource == null ||
        loadedSourceId != tracks[targetIdx].id ||
        handler.player.processingState == AudioProcessingState.idle ||
        handler.player.processingState == AudioProcessingState.error ||
        handler.player.processingState == AudioProcessingState.completed;
    final needsTrackChange =
        localCurrentId != tracks[targetIdx].id || playerUnloaded;

    if (needsTrackChange || !syncUpcomingQueue) {
      _postStartCatchUpTimer?.cancel();
      _postStartCatchUpTimer = null;
    }
    try {
      final targetRepeatMode = switch (_playback.repeatMode) {
        'one' => AudioServiceRepeatMode.one,
        'all' => AudioServiceRepeatMode.all,
        _ => AudioServiceRepeatMode.none,
      };
      final source = QueueSource(
        id: 'club:$_clubCode',
        source: 'club',
        text: _clubName ?? 'Listen Together',
      );
      if (needsTrackChange) {
        _restoreNudgedSpeed(targetSpeed: _playback.speed);
        // When a brand-new track just started at 0:00, begin cleanly at 0:00
        // rather than chopping off the opening second due to transit latency.
        final startPos =
            !isRadioTrack && _playback.positionMs == 0 && targetPosMs < 1200
            ? Duration.zero
            : targetPos;
        if (_playback.playing) {
          await handler.playFromTrackList(
            tracks,
            tracks[targetIdx].id!,
            source,
            fromConnect: true,
            initialPosition: startPos,
            initialIndex: targetIdx,
            showUrlsById: showUrlsById.isNotEmpty ? showUrlsById : null,
          );
          // Ensure playback actually starts even if the player was previously
          // paused or just finished loading.
          if (!handler.player.playing && _playback.playing) {
            await handler.playLocalPlayback();
          }
          // Compensate for stream-fetch & buffering latency once audio is ready
          // (live radio streams are not seekable).
          if (!isRadioTrack) {
            _schedulePostStartCatchUp(
              expectedTrackId: tracks[targetIdx].id!,
              waitForReady: true,
            );
          }
        } else {
          await handler.restoreQueueFromTrackList(
            tracks,
            targetIdx,
            source,
            position: targetPos,
            showUrlsById: showUrlsById.isNotEmpty ? showUrlsById : null,
          );
        }
        await handler.syncClubShuffleAndRepeat(
          shuffle: _playback.shuffle,
          repeatMode: targetRepeatMode,
        );
        // Match Host playback speed (e.g. 1.5x for group podcast listening).
        if (!isRadioTrack &&
            (handler.player.speed - _playback.speed).abs() > 0.01) {
          unawaited(
            handler.player.setSpeed(_playback.speed).catchError((_) {}),
          );
        }
      } else {
        await handler.syncClubShuffleAndRepeat(
          shuffle: _playback.shuffle,
          repeatMode: targetRepeatMode,
        );
        if (!isRadioTrack &&
            _appliedNudgeSpeed == null &&
            (handler.player.speed - _playback.speed).abs() > 0.01) {
          unawaited(
            handler.player.setSpeed(_playback.speed).catchError((_) {}),
          );
        }
        // Same track is already loaded — NEVER restart the stream!
        // Sync queue order (additions, removals, shuffles, reorders) seamlessly.
        if (syncUpcomingQueue) {
          final localIds = handler.queue.value.map((i) => i.id).toList();
          final clubIds = tracks
              .map((t) => t.id)
              .whereType<String>()
              .where((id) => id.isNotEmpty)
              .toList();
          var queueDiffers = localIds.length != clubIds.length;
          if (!queueDiffers) {
            for (var i = 0; i < localIds.length; i++) {
              if (localIds[i] != clubIds[i]) {
                queueDiffers = true;
                break;
              }
            }
          }
          if (queueDiffers &&
              targetIdx < tracks.length &&
              tracks[targetIdx].id == localCurrentId) {
            await handler.replaceQueueKeepingCurrent(
              tracks,
              targetIdx,
              showUrlsById: showUrlsById,
            );
          }
        }

        final wasPlaying = handler.player.playing;
        final isResuming = _playback.playing && !wasPlaying;
        final localPosMs = handler.player.position.inMilliseconds;

        if (!_playback.playing) {
          _restoreNudgedSpeed(targetSpeed: _playback.speed);
          if (wasPlaying) {
            await handler.pauseLocalPlayback();
          }
          // Snap paused playhead cleanly to host's paused position so the next
          // resume starts from the exact same spot (skip for live radio).
          if (!isRadioTrack && (localPosMs - targetPosMs).abs() > 250) {
            await handler.seekLocalPlayback(targetPos);
          }
        } else if (isResuming) {
          // Resuming from pause: snap to live position (including transit
          // latency) first, start audio directly via playLocalPlayback so
          // listener locks or Connect remote-control never swallow the resume,
          // then run a one-shot post-resume catch-up.
          _restoreNudgedSpeed(targetSpeed: _playback.speed);
          if (!isRadioTrack) {
            final freshTargetMs = _estimatedClubPositionMs();
            if ((localPosMs - freshTargetMs).abs() > 250) {
              await handler.seekLocalPlayback(
                Duration(milliseconds: freshTargetMs),
              );
            }
          }
          await handler.playLocalPlayback();
          if (!isRadioTrack) {
            _schedulePostStartCatchUp(
              expectedTrackId: tracks[targetIdx].id!,
              waitForReady: true,
            );
          }
        } else if (!isRadioTrack) {
          // Already playing the same track: jump immediately on manual seeks
          // (>500ms); tiny residual drift is handled smoothly by the speed nudger.
          final freshTargetMs = _estimatedClubPositionMs();
          final residualDriftMs = (localPosMs - freshTargetMs).abs();
          if (residualDriftMs > 500) {
            _restoreNudgedSpeed(targetSpeed: _playback.speed);
            await handler.seekLocalPlayback(
              Duration(milliseconds: freshTargetMs + 60),
            );
            _lastCorrectiveSeekWallMs = DateTime.now().millisecondsSinceEpoch;
          } else if (residualDriftMs > 80) {
            unawaited(_checkAndCorrectDrift());
          }
        }
      }
    } catch (e) {
      _log.warning('Club audio sync failed: $e');
    }
  }

  /// Runs a one-shot post-resume / post-buffer catch-up so the time spent
  /// opening the stream or waking the audio output doesn't leave the listener
  /// permanently behind the host.
  void _schedulePostStartCatchUp({
    required String expectedTrackId,
    required bool waitForReady,
  }) {
    _postStartCatchUpTimer?.cancel();
    var attempts = 0;
    const maxAttempts = 75; // up to ~15s while stream fetches/buffers

    _postStartCatchUpTimer = Timer.periodic(const Duration(milliseconds: 200), (
      timer,
    ) async {
      attempts++;
      if (!_connected ||
          _lastPlaybackFromSelf ||
          !_playback.playing ||
          !GetIt.I.isRegistered<AudioPlayerHandler>()) {
        timer.cancel();
        return;
      }
      if (_isHostActivelyBuffering) {
        if (attempts >= maxAttempts) timer.cancel();
        return;
      }
      final handler = GetIt.I<AudioPlayerHandler>();
      if (handler.mediaItem.value?.id != expectedTrackId) {
        timer.cancel();
        return;
      }
      final isReady =
          handler.player.processingState == AudioProcessingState.ready &&
          handler.player.playing;
      if (waitForReady && !isReady) {
        if (attempts >= maxAttempts) timer.cancel();
        return;
      }
      if (!waitForReady && !isReady && attempts < 15) {
        return;
      }
      timer.cancel();

      // Give the audio pipeline a brief moment to start advancing frames.
      await Future<void>.delayed(const Duration(milliseconds: 140));
      if (!_connected ||
          _lastPlaybackFromSelf ||
          !_playback.playing ||
          _isHostActivelyBuffering ||
          handler.mediaItem.value?.id != expectedTrackId) {
        return;
      }

      Future<void> applyCatchUpSeek() async {
        final liveTargetMs = _estimatedClubPositionMs();
        final localPosMs = handler.player.position.inMilliseconds;
        final driftMs = liveTargetMs - localPosMs;

        if (driftMs.abs() > 350) {
          _applyingRemoteSyncTimer?.cancel();
          _applyingRemoteSync = true;
          try {
            // Add a small 60ms lead when seeking forward to account for seek settle.
            final seekTargetMs = (liveTargetMs + (driftMs > 0 ? 60 : 0)).clamp(
              0,
              0x7fffffff,
            );
            await handler.seekLocalPlayback(
              Duration(milliseconds: seekTargetMs),
            );
            _lastCorrectiveSeekWallMs = DateTime.now().millisecondsSinceEpoch;
          } catch (_) {
          } finally {
            _releaseRemoteSyncSoon();
          }
        } else if (driftMs.abs() > 80) {
          // Small residual latency: smoothly pull in with click-free speed nudge.
          await _checkAndCorrectDrift();
        }
      }

      await applyCatchUpSeek();

      // Verify once more 350ms later in case the backend ignored or reset
      // the initial seek right after stream open.
      await Future<void>.delayed(const Duration(milliseconds: 350));
      if (!_connected ||
          _lastPlaybackFromSelf ||
          !_playback.playing ||
          _isHostActivelyBuffering ||
          handler.mediaItem.value?.id != expectedTrackId) {
        return;
      }
      final verifyDriftMs =
          (_estimatedClubPositionMs() - handler.player.position.inMilliseconds)
              .abs();
      if (verifyDriftMs > 500) {
        await applyCatchUpSeek();
      }
    });
  }

  /// Periodic click-free drift correction for listeners.
  /// - Large drift (> 1400ms): single hard seek (rate-limited to once per 4s).
  /// - Moderate drift (110ms..1400ms): subtle ±2%..±5% playback-rate micro-nudge
  ///   so audio catches up seamlessly with zero re-buffering or clicks.
  /// - Locked (< 55ms): restore exact club playback speed.
  Future<void> _checkAndCorrectDrift() async {
    if (!_connected ||
        _listenerLocallyPaused ||
        _applyingRemoteSync ||
        !_playback.playing ||
        _isHostActivelyBuffering ||
        !GetIt.I.isRegistered<AudioPlayerHandler>()) {
      return;
    }
    // The Club host is always the playback clock authority and must never
    // speed-nudge itself (even after a DJ triggers a track change or seek).
    if (isHost || _lastPlaybackFromSelf) {
      if (_appliedNudgeSpeed != null) {
        _restoreNudgedSpeed(targetSpeed: _playback.speed);
      }
      return;
    }
    final handler = GetIt.I<AudioPlayerHandler>();
    if (_isClubActiveTrackRadio || handler.isRadio) return;
    final targetTrackId = _playback.currentTrack?['id']?.toString();
    final loadedSourceId = handler.player.audioSource?.tag.id;
    final state = handler.player.processingState;

    // Watchdog: if the Club is playing and this listener's player failed to
    // load a jumped track (stuck in idle/error/completed or on the wrong
    // audioSource), re-trigger sync automatically instead of staying stuck.
    final stuckOnWrongOrFailedTrack =
        state == AudioProcessingState.idle ||
        state == AudioProcessingState.error ||
        state == AudioProcessingState.completed ||
        handler.player.audioSource == null ||
        (targetTrackId != null &&
            loadedSourceId != targetTrackId &&
            state != AudioProcessingState.loading &&
            state != AudioProcessingState.buffering);
    if (stuckOnWrongOrFailedTrack && !_syncInProgress) {
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - _lastStuckRecoveryWallMs >= 4000) {
        _lastStuckRecoveryWallMs = now;
        unawaited(_syncLocalAudioToClub());
      }
      return;
    }

    if (!handler.player.playing || state != AudioProcessingState.ready) {
      return;
    }
    if (targetTrackId != null && handler.mediaItem.value?.id != targetTrackId) {
      return;
    }

    final liveTargetMs = _estimatedClubPositionMs();
    final localPosMs = handler.player.position.inMilliseconds;
    final driftMs = liveTargetMs - localPosMs;
    final absDrift = driftMs.abs();

    if (absDrift > 1400) {
      final now = DateTime.now().millisecondsSinceEpoch;
      if (now - _lastCorrectiveSeekWallMs < 4000) return;
      _lastCorrectiveSeekWallMs = now;
      _restoreNudgedSpeed(targetSpeed: _playback.speed);
      _applyingRemoteSyncTimer?.cancel();
      _applyingRemoteSync = true;
      try {
        await handler.seekLocalPlayback(
          Duration(
            milliseconds: (liveTargetMs + (driftMs > 0 ? 60 : 0)).clamp(
              0,
              0x7fffffff,
            ),
          ),
        );
      } catch (_) {
      } finally {
        _releaseRemoteSyncSoon();
      }
      return;
    }

    if (absDrift > 80) {
      final magnitude = absDrift > 450 ? 0.05 : (absDrift > 200 ? 0.035 : 0.02);
      final baseSpeed = _playback.speed.clamp(0.5, 2.0);
      final minSpeed = (baseSpeed - 0.08).clamp(0.5, 2.0);
      final maxSpeed = (baseSpeed + 0.08).clamp(0.5, 2.0);
      final desiredSpeed =
          (baseSpeed * (1.0 + (driftMs > 0 ? magnitude : -magnitude))).clamp(
            minSpeed,
            maxSpeed,
          );
      if (_appliedNudgeSpeed == null ||
          (_appliedNudgeSpeed! - desiredSpeed).abs() >= 0.005) {
        _appliedNudgeSpeed = desiredSpeed;
        try {
          await handler.player.setSpeed(desiredSpeed);
        } catch (_) {}
      }
    } else if (absDrift < 35 && _appliedNudgeSpeed != null) {
      _restoreNudgedSpeed(targetSpeed: _playback.speed);
    }
  }

  // ---- Listener Playback Lock Helpers ----

  /// Pauses local audio for a non-DJ listener without affecting the club.
  /// Incoming host updates will keep this listener paused until they press Play.
  Future<void> pauseAsListener() async {
    if (!isClubListener) return;
    _listenerLocallyPaused = true;
    _postStartCatchUpTimer?.cancel();
    _postStartCatchUpTimer = null;
    _pendingSync = false;
    _pendingSyncUpcomingQueue = false;
    _restoreNudgedSpeed(targetSpeed: _playback.speed);
    if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
      await GetIt.I<AudioPlayerHandler>().pauseLocalPlayback();
    }
    notifyListeners();
  }

  /// Resumes a locally-paused listener by jumping directly to whatever track
  /// and live position the host is currently playing.
  Future<void> resumeAsListener() async {
    if (!isClubListener) return;
    _listenerLocallyPaused = false;
    notifyListeners();
    await _syncLocalAudioToClub();
  }

  /// Handles a non-DJ listener tapping a track anywhere in the app:
  /// if the track's platform is enabled in this club and requests are allowed,
  /// submits it as a song request instead of overriding local playback.
  void handleListenerTrackTap(Track track) {
    if (!isClubListener) return;
    final err = requestSong(track);
    if (err != null) {
      Fluttertoast.showToast(msg: err);
      return;
    }
    Fluttertoast.showToast(
      msg: 'Requested "${track.title ?? 'track'}" in ${_clubName ?? 'club'}',
    );
  }

  /// Converts a [MediaItem] to a [Track] and delegates to [handleListenerTrackTap].
  void handleListenerMediaItemTap(MediaItem item) {
    final pid = item.extras?['platformId']?.toString() ?? 'deezer';
    handleListenerTrackTap(
      Track(
        id: item.id,
        platformId: pid,
        title: item.title,
        artists: (item.artist != null && item.artist!.isNotEmpty)
            ? [Artist(name: item.artist!, platformId: pid)]
            : const [],
        album: item.album != null
            ? Album(title: item.album, platformId: pid)
            : null,
        albumArt: item.artUri != null
            ? ImageDetails(
                fullUrl: item.artUri.toString(),
                thumbUrl: item.artUri.toString(),
              )
            : null,
        duration: item.duration,
      ),
    );
  }

  // ---- Chat, Song Requests, Roles & Club Actions ----

  void sendChat(String text) {
    if (!_connected || text.trim().isEmpty) return;
    _sendWs({'type': 'club_chat_send', 'text': text.trim()});
  }

  /// Submits a song request. Returns an error message if rejected locally
  /// (e.g. disallowed platform, requests disabled, already in queue or
  /// already requested), or `null` if sent to the server.
  String? requestSong(Track track) {
    if (!_connected) return 'Not connected to a club';
    final pid = track.platformId.toLowerCase();
    if (!_allowedPlatforms.contains(pid)) {
      final pName = PlatformRegistry.instance.get(pid)?.platformName ?? pid;
      return "$pName isn't enabled in this club";
    }
    if (!_allowSongRequests && !isDjOrHost) {
      return 'Song requests are disabled in this club';
    }
    final tid = track.id;
    if (tid != null && tid.isNotEmpty) {
      final inQueue =
          _playback.currentTrack?['id']?.toString() == tid ||
          _queueItems.any((t) => t['id']?.toString() == tid);
      if (inQueue) {
        return 'Already in the club queue';
      }
      if (_requests.any((r) => r.trackWire['id']?.toString() == tid)) {
        return 'Already requested';
      }
    }
    _sendWs({'type': 'club_request_song', 'track': _trackToWire(track)});
    return null;
  }

  /// Appends [tracks] (e.g. a track, album, or playlist) directly into the
  /// active Club queue as a Host or DJ. Returns an error message or `null`.
  Future<String?> queueTracksAsDj(
    List<Track> tracks, {
    String? collectionTitle,
  }) async {
    if (!_connected) return 'Not connected to a club';
    if (!canControlPlayback) {
      return 'Only the host or DJs can add directly to the club queue';
    }
    if (!GetIt.I.isRegistered<AudioPlayerHandler>()) {
      return 'Audio player is not ready';
    }
    final allowed = tracks
        .where(
          (t) =>
              (t.id?.isNotEmpty ?? false) &&
              _allowedPlatforms.contains(t.platformId.toLowerCase()),
        )
        .toList();
    if (allowed.isEmpty) {
      return 'No tracks from allowed platforms in this selection';
    }
    if (collectionTitle != null && collectionTitle.trim().isNotEmpty) {
      _pendingQueueAnnouncement =
          '${collectionTitle.trim()} (${allowed.length} ${allowed.length == 1 ? 'track' : 'tracks'})';
    }
    await GetIt.I<AudioPlayerHandler>().addQueueItems(
      allowed.map((t) => t.toMediaItem()).toList(),
    );
    return null;
  }

  /// Submits a batch of song requests (e.g. an entire album or playlist).
  /// Returns an error message if rejected locally, or `null` if sent.
  String? requestTracks(List<Track> tracks, {String? collectionTitle}) {
    if (!_connected) return 'Not connected to a club';
    if (!_allowSongRequests && !isDjOrHost) {
      return 'Song requests are disabled in this club';
    }
    final seen = <String>{};
    final inQueueIds = <String>{
      if (_playback.currentTrack?['id'] != null)
        _playback.currentTrack!['id'].toString(),
      ..._queueItems
          .map((t) => t['id']?.toString() ?? '')
          .where((id) => id.isNotEmpty),
    };
    final requestedIds = <String>{
      ..._requests
          .map((r) => r.trackWire['id']?.toString() ?? '')
          .where((id) => id.isNotEmpty),
    };
    final wireTracks = <Map<String, dynamic>>[];
    for (final t in tracks) {
      final tid = t.id ?? '';
      if (tid.isEmpty) continue;
      if (!_allowedPlatforms.contains(t.platformId.toLowerCase())) continue;
      if (inQueueIds.contains(tid) ||
          requestedIds.contains(tid) ||
          !seen.add(tid)) {
        continue;
      }
      wireTracks.add(_trackToWire(t));
    }
    if (wireTracks.isEmpty) {
      return 'All tracks are already queued, requested, or on a disallowed platform';
    }
    if (wireTracks.length == 1 &&
        (collectionTitle == null || collectionTitle.trim().isEmpty)) {
      _sendWs({'type': 'club_request_song', 'track': wireTracks.first});
      return null;
    }
    _sendWs({
      'type': 'club_request_batch',
      'tracks': wireTracks,
      if (collectionTitle != null && collectionTitle.trim().isNotEmpty)
        'collectionTitle': collectionTitle.trim(),
    });
    return null;
  }

  void resolveSongRequest(String requestId, String action) {
    if (!_connected || !canControlPlayback) return;
    _sendWs({
      'type': 'club_request_resolve',
      'requestId': requestId,
      'action': action, // 'approve_append' | 'approve_next' | 'reject'
    });
  }

  void resolveSongRequestBatch(List<String> requestIds, String action) {
    if (!_connected || !canControlPlayback || requestIds.isEmpty) return;
    _sendWs({
      'type': 'club_request_resolve_batch',
      'requestIds': requestIds,
      'action': action, // 'approve_append' | 'approve_next' | 'reject'
    });
  }

  void setMemberRole(String memberId, ClubRole role) {
    if (!_connected || !isHost) return;
    _sendWs({
      'type': 'club_set_role',
      'targetMemberId': memberId,
      'role': role == ClubRole.dj ? 'dj' : 'guest',
    });
  }

  void kickMember(String memberId) {
    if (!_connected || !isHost) return;
    _sendWs({'type': 'club_kick', 'targetMemberId': memberId});
  }

  void updateMyProfile({String? displayName, String? avatarUrl}) {
    if (displayName != null && displayName.trim().isNotEmpty) {
      settings.clubDisplayName = displayName.trim();
    }
    settings.clubAvatarUrl = avatarUrl;
    unawaited(settings.save());
    if (!_connected) return;
    _sendWs({
      'type': 'club_update_profile',
      if (displayName != null) 'displayName': displayName.trim(),
      'avatarUrl': avatarUrl,
    });
  }

  void updateClubSettings({
    String? name,
    bool? allowGuests,
    bool? allowSongRequests,
    bool? sharedPlayback,
    ClubInvitePermission? invitePermission,
    bool? isPublic,
    String? password,
    bool? includePasswordInDiscordInvite,
    int? maxMembers,
  }) {
    if (!_connected || !isDjOrHost) return;
    _sendWs({
      'type': 'club_update_settings',
      if (name != null) 'name': name.trim(),
      'allowGuests': ?allowGuests,
      'allowSongRequests': ?allowSongRequests,
      'sharedPlayback': ?sharedPlayback,
      if (invitePermission != null)
        'invitePermission': clubInvitePermissionToString(invitePermission),
      'isPublic': ?isPublic,
      if (password != null) 'password': password.trim(),
      'includePasswordInDiscordInvite': ?includePasswordInDiscordInvite,
      'maxMembers': ?maxMembers,
    });
  }

  void _refreshDiscordPresence() {
    unawaited(() async {
      try {
        final rpc = await DiscordRPCService.getInstance();
        await rpc.refreshActivity();
      } catch (_) {}
    }());
  }
}
