import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:universal_io/io.dart';

import '../api/cache.dart';
import '../api/definitions.dart';
import '../api/download.dart';
import '../api/local_playlist_manager.dart';
import '../platform/platform_manager.dart';
import '../platform/platform_registry.dart';
import '../platform/youtube_music/youtube_music_platform.dart';
import '../settings.dart';
import '../ui/audio_visualizer.dart';
import '../utils/desktop_window_state.dart';
import '../utils/soundcloud_relay.dart';
import 'audio_service.dart';
import 'club_service.dart';
import 'connect/connect_ws.dart';

class ConnectServerCapabilities {
  static const int clientProtocolVersion = 2;

  final bool isKnown;
  final String? serverVersion;
  final int protocolVersion;
  final int minClientProtocolVersion;
  final bool settingsSync;
  final bool historySync;
  final bool playlistsSync;
  final bool accountSync;
  final bool clubs;
  final bool oidc;

  const ConnectServerCapabilities({
    required this.isKnown,
    this.serverVersion,
    required this.protocolVersion,
    required this.minClientProtocolVersion,
    required this.settingsSync,
    required this.historySync,
    required this.playlistsSync,
    required this.accountSync,
    required this.clubs,
    required this.oidc,
  });

  const ConnectServerCapabilities.unknown()
    : isKnown = false,
      serverVersion = null,
      protocolVersion = 1,
      minClientProtocolVersion = 1,
      settingsSync = true,
      historySync = true,
      playlistsSync = true,
      accountSync = false,
      clubs = false,
      oidc = false;

  bool get isServerOlder =>
      isKnown && protocolVersion < clientProtocolVersion;
  bool get isClientOutdated =>
      isKnown && minClientProtocolVersion > clientProtocolVersion;

  factory ConnectServerCapabilities.fromServerJson(Map<String, dynamic> json) {
    final rawCaps = json['capabilities'];
    final caps = rawCaps is Map
        ? Map<String, dynamic>.from(rawCaps)
        : const <String, dynamic>{};
    final protocol = (json['protocolVersion'] as num?)?.toInt() ?? 1;
    final minClient = (json['minClientProtocolVersion'] as num?)?.toInt() ?? 1;
    final clubsFlag = caps.containsKey('clubs')
        ? caps['clubs'] == true
        : json['clubsEnabled'] == true;
    final oidcFlag = caps.containsKey('oidc')
        ? caps['oidc'] == true
        : json['oidcEnabled'] == true;
    return ConnectServerCapabilities(
      isKnown: true,
      serverVersion: json['serverVersion']?.toString(),
      protocolVersion: protocol,
      minClientProtocolVersion: minClient,
      settingsSync: caps['settingsSync'] != false,
      historySync: caps['historySync'] != false,
      playlistsSync: caps['playlistsSync'] != false,
      accountSync: caps['accountSync'] == true,
      clubs: clubsFlag,
      oidc: oidcFlag,
    );
  }
}

class ConnectDeviceInfo {
  final String id;
  final String name;
  final String platform;
  final bool online;
  final bool isActive;
  final bool canPlayAudio;
  final int lastSeenAtMs;

  const ConnectDeviceInfo({
    required this.id,
    required this.name,
    required this.platform,
    required this.online,
    required this.isActive,
    required this.canPlayAudio,
    required this.lastSeenAtMs,
  });

  factory ConnectDeviceInfo.fromJson(Map<String, dynamic> json) =>
      ConnectDeviceInfo(
        id: json['id']?.toString() ?? '',
        name: json['name']?.toString() ?? 'Unknown device',
        platform: json['platform']?.toString() ?? 'unknown',
        online: json['online'] == true,
        isActive: json['isActive'] == true,
        canPlayAudio: json['canPlayAudio'] != false,
        lastSeenAtMs: (json['lastSeenAtMs'] as num?)?.toInt() ?? 0,
      );
}

class SaturnConnectServerException implements Exception {
  final String message;

  const SaturnConnectServerException(this.message);

  @override
  String toString() => message;
}

class ConnectPlaybackState {
  final String? activeDeviceId;
  final bool playing;
  final bool buffering;
  final int positionMs;
  final int serverTimestampMs;
  final int? pausedAtServerMs;
  final double speed;
  final double volume;
  final bool shuffle;
  final String repeatMode;
  final int currentIndex;
  final int queueRev;
  final Map<String, dynamic>? currentTrack;

  const ConnectPlaybackState({
    this.activeDeviceId,
    this.playing = false,
    this.buffering = false,
    this.positionMs = 0,
    this.serverTimestampMs = 0,
    this.pausedAtServerMs,
    this.speed = 1.0,
    this.volume = 1.0,
    this.shuffle = false,
    this.repeatMode = 'none',
    this.currentIndex = 0,
    this.queueRev = 0,
    this.currentTrack,
  });

  ConnectPlaybackState copyWith({
    String? activeDeviceId,
    bool? playing,
    bool? buffering,
    int? positionMs,
    int? serverTimestampMs,
    int? pausedAtServerMs,
    double? speed,
    double? volume,
    bool? shuffle,
    String? repeatMode,
    int? currentIndex,
    int? queueRev,
    Map<String, dynamic>? currentTrack,
  }) => ConnectPlaybackState(
    activeDeviceId: activeDeviceId ?? this.activeDeviceId,
    playing: playing ?? this.playing,
    buffering: buffering ?? this.buffering,
    positionMs: positionMs ?? this.positionMs,
    serverTimestampMs: serverTimestampMs ?? this.serverTimestampMs,
    pausedAtServerMs: pausedAtServerMs ?? this.pausedAtServerMs,
    speed: speed ?? this.speed,
    volume: volume ?? this.volume,
    shuffle: shuffle ?? this.shuffle,
    repeatMode: repeatMode ?? this.repeatMode,
    currentIndex: currentIndex ?? this.currentIndex,
    queueRev: queueRev ?? this.queueRev,
    currentTrack: currentTrack ?? this.currentTrack,
  );

  factory ConnectPlaybackState.fromJson(Map<String, dynamic> json) =>
      ConnectPlaybackState(
        activeDeviceId: json['activeDeviceId']?.toString(),
        playing: json['playing'] == true,
        buffering: json['buffering'] == true,
        positionMs: (json['positionMs'] as num?)?.toInt() ?? 0,
        serverTimestampMs: (json['serverTimestampMs'] as num?)?.toInt() ?? 0,
        pausedAtServerMs: (json['pausedAtServerMs'] as num?)?.toInt(),
        speed: (json['speed'] as num?)?.toDouble() ?? 1.0,
        volume: (json['volume'] as num?)?.toDouble() ?? 1.0,
        shuffle: json['shuffle'] == true,
        repeatMode: json['repeatMode']?.toString() ?? 'none',
        currentIndex: (json['currentIndex'] as num?)?.toInt() ?? 0,
        queueRev: (json['queueRev'] as num?)?.toInt() ?? 0,
        currentTrack: json['currentTrack'] is Map
            ? Map<String, dynamic>.from(json['currentTrack'] as Map)
            : null,
      );
}

/// Optional Saturn Connect client service.
/// Does nothing (no timers, no network calls, no UI elsewhere) unless the user
/// explicitly signs in or pairs a device in Settings -> Saturn Connect.
class SaturnConnectService extends ChangeNotifier {
  static const _heartbeatInterval = Duration(seconds: 25);
  // Allow one delayed/missed heartbeat to recover before replacing a socket.
  // A second probe is sent at the next interval, so this timeout avoids
  // reconnecting on a single slow response while still detecting half-open
  // sockets promptly.
  static const _heartbeatTimeout = Duration(seconds: 30);
  static const _resumeHeartbeatTimeout = Duration(seconds: 10);

  SaturnConnectService._() {
    Track.activePlaybackPlatformResolver = () {
      if (isControllingRemoteDevice) {
        return activeDevice?.platform ?? Track.currentPlaybackPlatformId;
      }
      return Track.currentPlaybackPlatformId;
    };
  }
  static final SaturnConnectService instance = SaturnConnectService._();

  static final Logger _log = Logger('SaturnConnect');
  static const _androidAudioChannel = MethodChannel('s.s.saturn/audio_bridge');
  static const _iosMediaChannel = MethodChannel('s.s.saturn/ios_media_bridge');

  static bool get _isMobilePlatform =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS);

  double _cachedMobileSystemVolume = 1.0;

  Future<double> _readMobileSystemVolume() async {
    if (!_isMobilePlatform) return 1.0;
    try {
      final ch = Platform.isAndroid ? _androidAudioChannel : _iosMediaChannel;
      final res = await ch.invokeMethod<dynamic>('getSystemVolume');
      if (res is num && res.isFinite) {
        _cachedMobileSystemVolume = res.toDouble().clamp(0.0, 1.0);
      }
    } catch (_) {}
    return _cachedMobileSystemVolume;
  }

  Future<void> _writeMobileSystemVolume(double volume) async {
    if (!_isMobilePlatform) return;
    final clamped = volume.clamp(0.0, 1.0);
    _cachedMobileSystemVolume = clamped;
    try {
      final ch = Platform.isAndroid ? _androidAudioChannel : _iosMediaChannel;
      await ch.invokeMethod('setSystemVolume', {'volume': clamped});
    } catch (_) {}
  }

  static const Set<String> _forbiddenSettingsKeys = {
    'platformConfigs',
    'privateSoundCloudRelayEnabled',
    'privateSoundCloudRelayUrl',
    'privateSoundCloudRelayToken',
    'arl',
    'lastFMUsername',
    'lastFMPassword',
    'lastFMAPIKey',
    'lastFMAPISecret',
    'proxyAddress',
    'proxyUsername',
    'proxyPassword',
    'downloadPath',
    'audioOutputDevice',
    'songRecognitionDeviceId',
    'songRecognitionDeviceIsOutput',
    'playerVolume',
    'mobileVolumeBoost',
    'enableExclusiveMode',
    'enableBitPerfectMode',
    'connectServerUrl',
    'connectDeviceToken',
    'connectDeviceId',
    'connectDeviceName',
    'connectUsername',
    'connectSyncSettings',
    'connectSettingsNotSynced',
    'connectSyncHistory',
    'connectSyncPlaylists',
    'connectSyncAccounts',
    'tier',
    'noPremium',
    'offlineMode',
    'preventSave',
  };

  ConnectWsClient? _ws;
  Timer? _reconnectTimer;
  Timer? _clockSyncTimer;
  Timer? _playbackPublishDebounce;
  Timer? _settingsPushDebounce;
  Timer? _historyPushDebounce;
  Timer? _searchHistoryPushDebounce;
  Timer? _playlistsPushDebounce;
  Timer? _accountsPushDebounce;
  Timer? _remoteVolumeDebounce;
  Timer? _livenessWatchdog;
  StreamSubscription? _playbackSub;
  StreamSubscription? _playingSub;
  StreamSubscription<double>? _volumeSub;
  StreamSubscription? _durationSub;
  StreamSubscription? _mediaItemSub;
  StreamSubscription? _queueSub;
  bool? _lastPublishedPlaying;
  bool? _lastPublishedBuffering;

  static const int closeCodeReplacedByNewerConnection = 4000;

  bool _initialized = false;
  bool _connected = false;
  bool _connectingSocket = false;
  int _socketGeneration = 0;
  int _reconnectAttempts = 0;
  bool _replacedByNewerConnection = false;
  bool _replacedBannerDismissed = false;
  bool _syncing = false;
  bool _syncRequestedWhileSyncing = false;
  bool _forceSettingsPullRequestedWhileSyncing = false;
  bool _applyingRemoteTransfer = false;
  bool _applyingRemoteSettings = false;
  bool _applyingRemoteHistory = false;
  bool _applyingRemotePlaylists = false;
  bool _isLocallyActive = false;
  int _clockOffsetMs = 0;
  int _clockRttMs = 0;
  int _queueRev = 0;
  int _settingsRev = 0;
  int _pauseGraceWindowSec = 120;
  DateTime? _lastSyncAt;
  DateTime? _lastServerMessageAt;
  DateTime? _disconnectedAt;
  DateTime? _optimisticHoldUntil;
  DateTime? _remoteVolumeHoldUntil;
  double? _optimisticRemoteVolume;
  final List<({Map<String, dynamic> payload, DateTime queuedAt})>
  _pendingRemoteCommands = [];
  String? _lastPushedSettingsJson;
  Map<String, dynamic>? _lastSyncedSettings;
  Map<String, dynamic> _remotePortableSettings = {};
  bool _remoteSettingsLoaded = false;
  String? _lastPushedHistoryHeadKey;
  int _lastPushedHistoryLen = 0;
  final Set<String> _dirtyPlaylistIds = {};
  final Set<String> _deletedPlaylistIds = {};
  final Map<String, Map<String, dynamic>> _dirtySearchHistoryEntries = {};
  String? _lastError;

  bool _applyingRemoteAccounts = false;
  int _lastAccountsRev = 0;
  String? _lastPushedAccountsJson;
  ConnectServerCapabilities _serverCapabilities =
      const ConnectServerCapabilities.unknown();

  List<ConnectDeviceInfo> _devices = const [];
  ConnectPlaybackState _remotePlayback = const ConnectPlaybackState();
  Map<String, dynamic>? _latestRemoteQueueSnapshot;

  bool get isSignedIn =>
      (settings.connectServerUrl?.trim().isNotEmpty ?? false) &&
      (settings.connectDeviceToken?.trim().isNotEmpty ?? false);

  bool get isConnected => _connected;
  bool get isReplacedByNewerConnection => _replacedByNewerConnection;
  bool get showReplacedBanner =>
      isSignedIn && _replacedByNewerConnection && !_replacedBannerDismissed;
  bool get isSyncing => _syncing;
  int get clockOffsetMs => _clockOffsetMs;
  int get clockRttMs => _clockRttMs;
  int get pauseGraceWindowSec => _pauseGraceWindowSec;
  DateTime? get lastSyncAt => _lastSyncAt;
  String? get lastError => _lastError;
  ConnectServerCapabilities get serverCapabilities => _serverCapabilities;
  String? get serverUrl => settings.connectServerUrl;
  String? get deviceId => settings.connectDeviceId;
  String? get deviceName => settings.connectDeviceName;
  String? get username => settings.connectUsername;

  List<ConnectDeviceInfo> get devices => _devices;
  List<ConnectDeviceInfo> get onlineAudioDevices =>
      _devices.where((d) => d.online && d.canPlayAudio).toList();
  ConnectPlaybackState get remotePlayback => _remotePlayback;

  ConnectDeviceInfo? get activeDevice {
    final id = _remotePlayback.activeDeviceId;
    if (id == null) return null;
    for (final d in _devices) {
      if (d.id == id) return d;
    }
    return null;
  }

  bool get isThisDeviceActive =>
      _isLocallyActive ||
      (deviceId != null && _remotePlayback.activeDeviceId == deviceId);

  /// Selected output identity is independent of whether it is playing or paused.
  bool get isRemoteOutputSelected =>
      isSignedIn &&
      _remotePlayback.activeDeviceId != null &&
      _remotePlayback.activeDeviceId != deviceId &&
      activeDevice?.online == true;

  /// True when the remote active device has been paused for longer than
  /// [_pauseGraceWindowSec] (so pressing Play or picking a new queue should
  /// default back to playing locally on this device).
  bool get isRemotePauseStale {
    if (_remotePlayback.playing || _remotePlayback.buffering) return false;
    final pausedAt = _remotePlayback.pausedAtServerMs;
    if (pausedAt == null) return true;
    final serverNow = DateTime.now().millisecondsSinceEpoch + _clockOffsetMs;
    return (serverNow - pausedAt) >= (_pauseGraceWindowSec * 1000);
  }

  bool get _withinReconnectGrace {
    if (_replacedByNewerConnection) return false;
    final disconnectedAt = _disconnectedAt;
    if (disconnectedAt == null) return false;
    // Match the remote pause grace window so waking from Android background
    // (>30s after the OS froze the WebSocket) still routes notification/headset
    // Play taps to the active remote device instead of hijacking local playback.
    return DateTime.now().difference(disconnectedAt) <
        Duration(seconds: _pauseGraceWindowSec);
  }

  /// True when another online Saturn Connect device is the active output device
  /// (playing or recently paused within the grace window) and this device's
  /// player UI should mirror & control it (Spotify Connect style).
  ///
  /// Keeps returning `true` during a brief transient WebSocket reconnect so
  /// tapping Play/Pause on a mobile media notification while waking from
  /// background queues & reconnects instead of hijacking local playback.
  bool get isControllingRemoteDevice =>
      !ClubService.instance.isConnected &&
      isSignedIn &&
      (_connected || _withinReconnectGrace) &&
      !_isLocallyActive &&
      _remotePlayback.activeDeviceId != null &&
      _remotePlayback.activeDeviceId != deviceId &&
      (activeDevice?.online == true) &&
      !isRemotePauseStale;

  /// Latency-compensated live playback position of the active remote device.
  Duration get remoteEstimatedPosition {
    var ms = _remotePlayback.positionMs;
    if (_remotePlayback.playing &&
        !_remotePlayback.buffering &&
        _remotePlayback.serverTimestampMs > 0) {
      final serverNow = DateTime.now().millisecondsSinceEpoch + _clockOffsetMs;
      final elapsed =
          ((serverNow - _remotePlayback.serverTimestampMs) *
                  _remotePlayback.speed)
              .round();
      if (elapsed > 0 && elapsed < 3600000) {
        ms += elapsed;
      }
    }
    final durMs =
        (_remotePlayback.currentTrack?['durationMs'] as num?)?.toInt() ?? 0;
    if (durMs > 0 && ms > durMs) ms = durMs;
    if (ms < 0) ms = 0;
    return Duration(milliseconds: ms);
  }

  /// Optimistically updates mirrored remote playback state for instant UI feedback.
  void optimisticRemotePlayback({
    bool? playing,
    int? positionMs,
    bool? shuffle,
    String? repeatMode,
    int? currentIndex,
    Map<String, dynamic>? currentTrack,
  }) {
    if (!isControllingRemoteDevice) return;
    final serverNow = DateTime.now().millisecondsSinceEpoch + _clockOffsetMs;
    _optimisticHoldUntil = DateTime.now().add(
      const Duration(milliseconds: 550),
    );
    _remotePlayback = _remotePlayback.copyWith(
      playing: playing,
      pausedAtServerMs: playing == false ? serverNow : null,
      positionMs: positionMs ?? remoteEstimatedPosition.inMilliseconds,
      serverTimestampMs: serverNow,
      shuffle: shuffle,
      repeatMode: repeatMode,
      currentIndex: currentIndex,
      currentTrack: currentTrack,
    );
    _syncRemotePlaybackToHandler();
    notifyListeners();
  }

  /// Sends a volume change to the active remote output device with smooth debouncing.
  void sendRemoteVolume(double volume) {
    if (!isControllingRemoteDevice) return;
    final clamped = volume.clamp(0.0, 1.0);
    _optimisticRemoteVolume = clamped;
    _remoteVolumeHoldUntil = DateTime.now().add(
      const Duration(milliseconds: 900),
    );
    _remotePlayback = _remotePlayback.copyWith(volume: clamped);
    notifyListeners();
    _remoteVolumeDebounce?.cancel();
    _remoteVolumeDebounce = Timer(const Duration(milliseconds: 50), () {
      _remoteVolumeHoldUntil = DateTime.now().add(
        const Duration(milliseconds: 900),
      );
      sendRemoteCommand({'kind': 'set_volume', 'volume': clamped});
    });
  }

  String get currentPlatformName {
    if (kIsWeb) return 'web';
    if (Platform.isAndroid) return 'android';
    if (Platform.isIOS) return 'ios';
    if (Platform.isMacOS) return 'macos';
    if (Platform.isWindows) return 'windows';
    return 'linux';
  }

  String get defaultDeviceName {
    if (kIsWeb) return 'Saturn Web';
    if (Platform.isAndroid) return 'Saturn Android';
    if (Platform.isIOS) return 'Saturn iOS';
    if (Platform.isMacOS) return 'Saturn macOS';
    if (Platform.isWindows) return 'Saturn Windows';
    try {
      final host = Platform.localHostname.trim();
      if (host.isNotEmpty) return 'Saturn ($host)';
    } catch (_) {}
    return 'Saturn Desktop';
  }

  String _normalizeBaseUrl(String raw) {
    var trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    if (!trimmed.startsWith('http://') && !trimmed.startsWith('https://')) {
      trimmed = 'http://$trimmed';
    }
    return trimmed.replaceAll(RegExp(r'/+$'), '');
  }

  void _requireSaturnConnectResponse(http.Response response) {
    if (response.headers['x-saturn-connect']?.toLowerCase() ==
        'saturn-connect') {
      return;
    }
    String? serverMessage;
    try {
      final body = jsonDecode(response.body);
      if (body is Map && body['error'] is String) {
        serverMessage = (body['error'] as String).trim();
      }
    } catch (_) {
      final body = response.body.trim();
      if (body.isNotEmpty && !body.startsWith('<')) {
        serverMessage = body.length > 200 ? '${body.substring(0, 200)}…' : body;
      }
    }
    final detail = serverMessage == null || serverMessage.isEmpty
        ? 'The server returned an unrecognized response (${response.statusCode}).'
        : 'Server response: $serverMessage';
    throw SaturnConnectServerException(
      '$detail\n\nIs this a Saturn Connect server? Check the server URL and confirm that Saturn Connect is running there.',
    );
  }

  Future<void> _verifySaturnConnectServer(String base) async {
    final response = await http.get(Uri.parse('$base/api/config'));
    _requireSaturnConnectResponse(response);
    final config = jsonDecode(response.body);
    if (config is! Map || config['service'] != 'saturn-connect') {
      throw const SaturnConnectServerException(
        'This server returned an invalid Saturn Connect configuration. Check the server URL and confirm that Saturn Connect is running there.',
      );
    }
    _applyServerCapabilities(
      Map<String, dynamic>.from(config),
      serverBaseUrl: base,
    );
  }

  void _applyServerCapabilities(
    Map<String, dynamic> raw, {
    String? serverBaseUrl,
  }) {
    _serverCapabilities = ConnectServerCapabilities.fromServerJson(raw);
    if (_serverCapabilities.clubs) {
      final url = serverBaseUrl ?? settings.connectServerUrl;
      if (url != null && url.trim().isNotEmpty) {
        ClubService.instance.markServerSupportsClubs(url);
      }
    }
  }

  Map<String, String> _authHeaders({String? token}) => {
    'Content-Type': 'application/json',
    if ((token ?? settings.connectDeviceToken)?.isNotEmpty == true)
      'Authorization': 'Bearer ${token ?? settings.connectDeviceToken}',
  };

  static const _volumeKeysChannel = MethodChannel('s.s.saturn/volume_keys');
  bool _volumeKeysCaptured = false;

  /// While this phone controls a remote Connect device, hardware volume keys
  /// adjust the host's volume instead of the phone's.
  void _syncVolumeKeyCapture() {
    if (!_isMobilePlatform) return;
    final want = isControllingRemoteDevice;
    if (want == _volumeKeysCaptured) return;
    _volumeKeysCaptured = want;
    unawaited(
      _volumeKeysChannel
          .invokeMethod('setCapture', {'enabled': want})
          .catchError((_) {}),
    );
  }

  @override
  void notifyListeners() {
    Track.refreshEffectivePlaybackPlatform();
    super.notifyListeners();
    _syncVolumeKeyCapture();
  }

  /// Called once during app startup. Completely inert if not signed in.
  void initialize() {
    if (_initialized) return;
    _initialized = true;
    if (_isMobilePlatform) {
      _volumeKeysChannel.setMethodCallHandler((call) async {
        if (call.method != 'onVolumeKey' || !isControllingRemoteDevice) return;
        final up = (call.arguments as Map?)?['direction'] == 'up';
        final next = (_remotePlayback.volume + (up ? 0.0625 : -0.0625)).clamp(
          0.0,
          1.0,
        );
        sendRemoteVolume(next);
      });
    }
    DesktopWindowState.instance.renderingActive.addListener(
      _onAppVisibilityChanged,
    );
    if (isSignedIn) {
      _attachAudioListeners();
      _connectWebSocket();
      unawaited(syncNow());
    }
  }

  void _onAppVisibilityChanged() {
    if (!isSignedIn ||
        _replacedByNewerConnection ||
        !DesktopWindowState.instance.isRenderingActive) {
      return;
    }
    if (!_connected) {
      _connectWebSocket();
      return;
    }
    // Probe the existing socket on resume; if Android/iOS left a half-open
    // TCP socket in the background, force-reconnect within 4s.
    final probeSentAt = DateTime.now();
    sendClockSync();
    _livenessWatchdog?.cancel();
    _livenessWatchdog = Timer(_resumeHeartbeatTimeout, () {
      if (!isSignedIn || !_connected) return;
      final lastMsg = _lastServerMessageAt;
      if (lastMsg == null || lastMsg.isBefore(probeSentAt)) {
        _log.info('Saturn Connect socket stale after resume; reconnecting');
        _forceReconnect();
      }
    });
  }

  /// Dismisses the top replacement notice banner without reconnecting.
  void dismissReplacedBanner() {
    if (!_replacedBannerDismissed) {
      _replacedBannerDismissed = true;
      notifyListeners();
    }
  }

  /// Manually reconnects to Saturn Connect (taking back the session if
  /// another tab or window replaced this client).
  void reconnect() {
    if (!isSignedIn) return;
    _replacedByNewerConnection = false;
    _replacedBannerDismissed = false;
    _lastError = null;
    notifyListeners();
    _connectWebSocket();
  }

  void _forceReconnect() {
    if (_replacedByNewerConnection) return;
    _livenessWatchdog?.cancel();
    _livenessWatchdog = null;
    final old = _ws;
    _ws = null;
    _connected = false;
    _disconnectedAt = DateTime.now();
    _clockSyncTimer?.cancel();
    if (old != null) {
      unawaited(old.close());
    }
    notifyListeners();
    if (isSignedIn) {
      _connectWebSocket();
    }
  }

  /// Direct sign-in using username + password on the Connect server.
  Future<void> loginWithPassword({
    required String serverUrl,
    required String username,
    required String password,
    String? deviceName,
  }) async {
    final base = _normalizeBaseUrl(serverUrl);
    if (base.isEmpty) throw ArgumentError('Server URL is required');
    await _verifySaturnConnectServer(base);
    final name = (deviceName?.trim().isNotEmpty == true)
        ? deviceName!.trim()
        : defaultDeviceName;

    final res = await http.post(
      Uri.parse('$base/api/auth/login'),
      headers: const {'Content-Type': 'application/json'},
      body: jsonEncode({
        'username': username.trim(),
        'password': password,
        'deviceName': name,
        'platform': currentPlatformName,
      }),
    );

    _requireSaturnConnectResponse(res);
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception(
        body['error']?.toString() ?? 'Sign in failed (${res.statusCode})',
      );
    }

    _resetSettingsSyncBaseline();
    settings.connectServerUrl = base;
    settings.connectDeviceToken = body['token']?.toString();
    settings.connectDeviceId = body['deviceId']?.toString();
    settings.connectDeviceName = name;
    final userObj = body['user'] as Map<String, dynamic>?;
    settings.connectUsername =
        userObj?['username']?.toString() ?? username.trim();
    await settings.save();

    _lastError = null;
    _attachAudioListeners();
    await syncNow(forceSettingsPull: true);
    _connectWebSocket();
    notifyListeners();
  }

  /// Step 1 of 6-character pairing: requests a short pairing code from the server.
  Future<({String code, int expiresAtMs})> startDevicePairing({
    required String serverUrl,
    String? deviceName,
  }) async {
    final base = _normalizeBaseUrl(serverUrl);
    if (base.isEmpty) throw ArgumentError('Server URL is required');
    await _verifySaturnConnectServer(base);
    final name = (deviceName?.trim().isNotEmpty == true)
        ? deviceName!.trim()
        : defaultDeviceName;

    final res = await http.post(
      Uri.parse('$base/api/devices/pair/start'),
      headers: const {'Content-Type': 'application/json'},
      body: jsonEncode({
        'deviceName': name,
        'platform': currentPlatformName,
        'canPlayAudio': true,
      }),
    );
    _requireSaturnConnectResponse(res);
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception(body['error']?.toString() ?? 'Failed to start pairing');
    }
    return (
      code: body['code'].toString(),
      expiresAtMs: (body['expiresAtMs'] as num).toInt(),
    );
  }

  /// Step 2 of 6-character pairing: polls until approved on Connect web UI or
  /// another paired Saturn device. Returns `'pending'`, `'approved'`, or `'expired'`.
  Future<String> pollDevicePairing({
    required String serverUrl,
    required String code,
    String? deviceName,
  }) async {
    final base = _normalizeBaseUrl(serverUrl);
    final res = await http.get(
      Uri.parse(
        '$base/api/devices/pair/poll?code=${Uri.encodeQueryComponent(code.trim().toUpperCase())}',
      ),
    );
    _requireSaturnConnectResponse(res);
    if (res.statusCode == 404 || res.statusCode == 410) return 'expired';
    if (res.statusCode < 200 || res.statusCode >= 300) return 'pending';

    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final status = body['status']?.toString() ?? 'pending';
    if (status == 'approved' && body['token'] != null) {
      _resetSettingsSyncBaseline();
      final token = body['token'].toString();
      final devId = body['deviceId']?.toString();
      final name = (deviceName?.trim().isNotEmpty == true)
          ? deviceName!.trim()
          : defaultDeviceName;

      String? resolvedUsername = (body['user'] as Map?)?['username']
          ?.toString();
      if (resolvedUsername == null || resolvedUsername.isEmpty) {
        try {
          final meRes = await http.get(
            Uri.parse('$base/api/auth/me'),
            headers: _authHeaders(token: token),
          );
          if (meRes.statusCode == 200) {
            final me = jsonDecode(meRes.body) as Map<String, dynamic>;
            resolvedUsername = (me['user'] as Map?)?['username']?.toString();
          }
        } catch (_) {}
      }

      settings.connectServerUrl = base;
      settings.connectDeviceToken = token;
      settings.connectDeviceId = devId;
      settings.connectDeviceName = name;
      settings.connectUsername = resolvedUsername ?? 'paired';
      await settings.save();

      _lastError = null;
      _attachAudioListeners();
      await syncNow(forceSettingsPull: true);
      _connectWebSocket();
      notifyListeners();
      return 'approved';
    }
    return status;
  }

  /// Approves another Saturn device's 6-character pairing code from inside this app.
  Future<({String deviceName, String platform})> approvePairingCode(
    String code,
  ) async {
    if (!isSignedIn) throw StateError('Not signed in to Saturn Connect');
    final base = _normalizeBaseUrl(settings.connectServerUrl!);
    final res = await http.post(
      Uri.parse('$base/api/devices/pair/confirm'),
      headers: _authHeaders(),
      body: jsonEncode({'code': code.trim().toUpperCase()}),
    );
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw Exception(body['error']?.toString() ?? 'Failed to approve code');
    }
    unawaited(refreshDevices());
    return (
      deviceName: body['deviceName']?.toString() ?? 'Device',
      platform: body['platform']?.toString() ?? 'unknown',
    );
  }

  Future<void> refreshDevices() async {
    if (!isSignedIn) return;
    final base = _normalizeBaseUrl(settings.connectServerUrl!);
    try {
      final res = await http.get(
        Uri.parse('$base/api/devices'),
        headers: _authHeaders(),
      );
      if (res.statusCode == 200) {
        final body = jsonDecode(res.body) as Map<String, dynamic>;
        final raw = body['devices'] as List? ?? const [];
        _devices = raw
            .whereType<Map>()
            .map(
              (e) => ConnectDeviceInfo.fromJson(Map<String, dynamic>.from(e)),
            )
            .toList();
        notifyListeners();
      }
    } catch (e) {
      _log.fine('refreshDevices failed: $e');
    }
  }

  Future<void> revokeDevice(String targetDeviceId) async {
    if (!isSignedIn) return;
    final base = _normalizeBaseUrl(settings.connectServerUrl!);
    final res = await http.delete(
      Uri.parse('$base/api/devices/${Uri.encodeComponent(targetDeviceId)}'),
      headers: _authHeaders(),
    );
    if (res.statusCode >= 200 && res.statusCode < 300) {
      if (targetDeviceId == deviceId) {
        await signOut();
      } else {
        await refreshDevices();
      }
    }
  }

  Future<void> signOut() async {
    final currentDeviceId = settings.connectDeviceId;
    final currentServerUrl = settings.connectServerUrl;
    if (isSignedIn &&
        currentDeviceId != null &&
        currentDeviceId.isNotEmpty &&
        currentServerUrl != null &&
        currentServerUrl.isNotEmpty) {
      try {
        final base = _normalizeBaseUrl(currentServerUrl);
        await http.delete(
          Uri.parse(
            '$base/api/devices/${Uri.encodeComponent(currentDeviceId)}',
          ),
          headers: _authHeaders(),
        );
      } catch (error) {
        _log.fine('Could not remove this device during sign-out: $error');
      }
    }

    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _clockSyncTimer?.cancel();
    _clockSyncTimer = null;
    _playbackPublishDebounce?.cancel();
    _playbackPublishDebounce = null;
    _settingsPushDebounce?.cancel();
    _settingsPushDebounce = null;
    _historyPushDebounce?.cancel();
    _historyPushDebounce = null;
    _searchHistoryPushDebounce?.cancel();
    _searchHistoryPushDebounce = null;
    _dirtySearchHistoryEntries.clear();
    _playlistsPushDebounce?.cancel();
    _playlistsPushDebounce = null;
    _remoteVolumeDebounce?.cancel();
    _remoteVolumeDebounce = null;
    _livenessWatchdog?.cancel();
    _livenessWatchdog = null;
    _pendingRemoteCommands.clear();
    _latestRemoteQueueSnapshot = null;
    _disconnectedAt = null;
    _remoteVolumeHoldUntil = null;
    _optimisticRemoteVolume = null;
    _replacedByNewerConnection = false;
    _replacedBannerDismissed = false;
    _lastServerMessageAt = null;
    _optimisticHoldUntil = null;
    _lastPushedSettingsJson = null;
    _lastSyncedSettings = null;
    _remotePortableSettings = {};
    _remoteSettingsLoaded = false;
    _settingsRev = 0;
    _detachAudioListeners();
    await _ws?.close();
    _ws = null;

    settings.connectDeviceToken = null;
    settings.connectDeviceId = null;
    settings.connectUsername = null;
    await settings.save();

    _connected = false;
    _isLocallyActive = false;
    _devices = const [];
    _remotePlayback = const ConnectPlaybackState();
    _lastError = null;
    notifyListeners();
  }

  void _resetSettingsSyncBaseline() {
    _settingsRev = 0;
    _lastPushedSettingsJson = null;
    _lastSyncedSettings = null;
    _remotePortableSettings = {};
    _remoteSettingsLoaded = false;
    _lastSyncAt = null;
    _disconnectedAt = null;
  }

  // ==========================================================================
  // WebSocket Hub & NTP Clock Sync
  // ==========================================================================

  void _connectWebSocket() {
    if (!isSignedIn || _replacedByNewerConnection || _connectingSocket) return;
    _reconnectTimer?.cancel();
    _clockSyncTimer?.cancel();

    final base = _normalizeBaseUrl(settings.connectServerUrl!);
    final token = settings.connectDeviceToken!;
    final wsBase = base.startsWith('https://')
        ? 'wss://${base.substring(8)}'
        : base.startsWith('http://')
        ? 'ws://${base.substring(7)}'
        : 'ws://$base';
    final wsUri = Uri.parse(
      '$wsBase/api/connect/ws?token=${Uri.encodeQueryComponent(token)}&clientProtocolVersion=${ConnectServerCapabilities.clientProtocolVersion}',
    );

    unawaited(_openSocket(wsUri, token));
  }

  Duration _nextReconnectDelay() {
    const delays = [2, 4, 8, 15, 30];
    final idx = _reconnectAttempts.clamp(0, delays.length - 1);
    _reconnectAttempts++;
    return Duration(seconds: delays[idx]);
  }

  Future<void> _openSocket(Uri wsUri, String token) async {
    if (_connectingSocket) return;
    _connectingSocket = true;
    final gen = ++_socketGeneration;
    try {
      final prev = _ws;
      _ws = null;
      await prev?.close();
      final client = await openConnectWebSocket(
        wsUri,
        headers: kIsWeb ? null : {'Authorization': 'Bearer $token'},
      );
      if (!isSignedIn || gen != _socketGeneration) {
        await client.close();
        return;
      }
      final isReconnect = _disconnectedAt != null;
      _ws = client;
      _connected = true;
      _replacedByNewerConnection = false;
      _replacedBannerDismissed = false;
      _disconnectedAt = null;
      _lastServerMessageAt = DateTime.now();
      _lastError = null;
      notifyListeners();

      sendClockSync();
      _clockSyncTimer?.cancel();
      _clockSyncTimer = Timer.periodic(_heartbeatInterval, (_) {
        if (!_connected) return;
        final probeAt = DateTime.now();
        sendClockSync();
        _livenessWatchdog?.cancel();
        _livenessWatchdog = Timer(_heartbeatTimeout, () {
          if (!isSignedIn || !_connected) return;
          final last = _lastServerMessageAt;
          if (last == null || last.isBefore(probeAt)) {
            _forceReconnect();
          }
        });
      });

      client.messages.listen(_handleServerMessage);
      // The app already starts an initial sync alongside its first socket
      // connection. Avoid queuing a second full sync when that is still in
      // progress; do retry after a real reconnect or a failed initial sync.
      if (isReconnect || (!_syncing && _lastSyncAt == null)) {
        unawaited(syncNow());
      }
      unawaited(
        client.done.then((_) {
          if (_ws == client) {
            _ws = null;
            _connected = false;
            _disconnectedAt = DateTime.now();
            _clockSyncTimer?.cancel();
            _livenessWatchdog?.cancel();
            final code = client.closeCode;
            final replaced = code == closeCodeReplacedByNewerConnection;
            final revoked = code == 4001 || code == 4003;
            if (replaced) {
              _replacedByNewerConnection = true;
              _replacedBannerDismissed = false;
              _lastError = (client.closeReason?.trim().isNotEmpty ?? false)
                  ? client.closeReason!.trim()
                  : 'Replaced by newer connection';
              _reconnectTimer?.cancel();
              _reconnectTimer = null;
              _log.info(
                'Saturn Connect replaced by newer connection (4000); pausing auto-reconnect',
              );
            } else if (revoked) {
              _lastError = (client.closeReason?.trim().isNotEmpty ?? false)
                  ? client.closeReason!.trim()
                  : 'Device session revoked';
              _reconnectTimer?.cancel();
              _reconnectTimer = null;
              _log.warning(
                'Saturn Connect closed with auth/revoke code $code; stopping auto-reconnect',
              );
            } else if (isSignedIn && !_replacedByNewerConnection) {
              _reconnectTimer?.cancel();
              _reconnectTimer = Timer(
                _nextReconnectDelay(),
                _connectWebSocket,
              );
            }
            notifyListeners();
          }
        }),
      );
    } catch (e) {
      _connected = false;
      _lastError = e.toString();
      notifyListeners();
      if (isSignedIn && !_replacedByNewerConnection) {
        _reconnectTimer?.cancel();
        _reconnectTimer = Timer(_nextReconnectDelay(), _connectWebSocket);
      }
    } finally {
      _connectingSocket = false;
    }
  }

  bool _sendWs(Map<String, dynamic> payload) {
    final ws = _ws;
    if (ws == null) return false;
    try {
      ws.send(jsonEncode(payload));
      return true;
    } catch (e) {
      _log.warning('Saturn Connect WebSocket send failed: $e');
      _forceReconnect();
      return false;
    }
  }

  void sendClockSync() {
    if (!_connected) return;
    _sendWs({
      'type': 'clock_sync',
      'clientSendMs': DateTime.now().millisecondsSinceEpoch,
    });
  }

  void publishClubPresence(Map<String, dynamic>? clubHandoff) {
    if (!_connected) return;
    _sendWs({
      'type': 'club_presence',
      'club': clubHandoff,
    });
  }

  void transferPlaybackTo(String targetDeviceId, {bool startPlaying = true}) {
    if (!_connected) return;
    final handler = _audioHandler;
    final inClub = ClubService.instance.isConnected;
    // Always flush this device's full playback + queue snapshot to the server
    // BEFORE transferring so the target device receives the entire queue and
    // exact current position (not just a single fallback track).
    if (!inClub &&
        handler != null &&
        handler.queue.value.isNotEmpty &&
        (isThisDeviceActive || _remotePlayback.activeDeviceId == null)) {
      _isLocallyActive = true;
      _publishPlaybackSnapshot(forcePublish: true);
      _publishQueueSnapshot();
    }
    if (inClub) {
      // Ensure the Hub has our latest Club handoff info right before transfer.
      publishClubPresence(ClubService.instance.connectHandoffPayload);
    }
    _sendWs({
      'type': 'transfer',
      'targetDeviceId': targetDeviceId,
      'startPlaying': startPlaying,
    });
    // Immediately stop local audio when handing off to another device instead
    // of waiting for a server round-trip transfer_yield. When in a Club, wait
    // for `club_transfer_yield` so the Host never pauses the Club prematurely
    // or drops out if the target device fails to join.
    if (!inClub && targetDeviceId != deviceId && handler != null) {
      _isLocallyActive = false;
      _applyingRemoteTransfer = true;
      unawaited(
        handler.pauseLocalPlayback().whenComplete(() {
          _applyingRemoteTransfer = false;
        }),
      );
      notifyListeners();
    }
  }

  Map<String, dynamic>? _queueSourceToWire(QueueSource? qs) {
    if (qs == null) return null;
    if ((qs.text == null || qs.text!.isEmpty) &&
        (qs.source == null || qs.source!.isEmpty)) {
      return null;
    }
    return {
      if (qs.source != null) 'source': qs.source,
      if (qs.id != null) 'id': qs.id,
      if (qs.text != null) 'text': qs.text,
    };
  }

  QueueSource _queueSourceFromWire(dynamic raw, QueueSource? fallback) {
    if (raw is Map) {
      final src = raw['source']?.toString();
      final id = raw['id']?.toString();
      final text = raw['text']?.toString();
      if ((text != null && text.isNotEmpty) ||
          (src != null && src.isNotEmpty)) {
        return QueueSource(source: src, id: id, text: text);
      }
    }
    if (fallback != null &&
        ((fallback.text?.isNotEmpty ?? false) ||
            (fallback.source?.isNotEmpty ?? false))) {
      return fallback;
    }
    return QueueSource(source: 'queue', id: 'queue', text: '');
  }

  /// Sends a full new queue + start index to the currently active remote output
  /// device so selecting a track/album/playlist on a controller plays on the
  /// destination device instead of locally.
  void sendRemotePlayQueue(
    List<MediaItem> items,
    int index, {
    QueueSource? queueSource,
  }) {
    if (!isControllingRemoteDevice || items.isEmpty) return;
    final clampedIndex = index.clamp(0, items.length - 1);
    final wireItems = items.map(_mediaItemToWire).toList();
    final safeIdx = clampedIndex;
    final wireSource = _queueSourceToWire(queueSource);
    optimisticRemotePlayback(
      playing: true,
      positionMs: 0,
      currentIndex: safeIdx,
      currentTrack: wireItems[safeIdx],
    );
    sendRemoteCommand({
      'kind': 'play_queue',
      'index': safeIdx,
      'items': wireItems,
      'queueSource': ?wireSource,
      'startPlaying': true,
    });
  }

  void claimPlaybackHere({bool startPlaying = true}) {
    if (!_connected) return;
    _isLocallyActive = true;
    _sendWs({'type': 'claim_active', 'startPlaying': startPlaying});
    // If nothing is active on the server yet, start playing the local queue right away.
    final handler = _audioHandler;
    if (_remotePlayback.activeDeviceId == null &&
        startPlaying &&
        handler != null &&
        handler.queue.value.isNotEmpty) {
      unawaited(handler.play());
    }
    notifyListeners();
  }

  void sendRemoteCommand(
    Map<String, dynamic> command, {
    String? targetDeviceId,
  }) {
    final payload = <String, dynamic>{
      'type': 'command',
      'targetDeviceId': ?targetDeviceId,
      'command': command,
    };
    final now = DateTime.now();
    final isStale =
        _lastServerMessageAt != null &&
        now.difference(_lastServerMessageAt!) > const Duration(seconds: 35);
    if (!_connected || _ws == null || isStale) {
      // Queue the command and reconnect immediately so a notification tap while
      // waking from mobile background still reaches the remote device.
      _pendingRemoteCommands.removeWhere(
        (e) => now.difference(e.queuedAt) > const Duration(seconds: 15),
      );
      final kind = command['kind']?.toString();
      if (kind == 'play' ||
          kind == 'pause' ||
          kind == 'set_volume' ||
          kind == 'seek') {
        _pendingRemoteCommands.removeWhere(
          (e) => (e.payload['command'] as Map?)?['kind'] == kind,
        );
      }
      if (_pendingRemoteCommands.length >= 8) {
        _pendingRemoteCommands.removeAt(0);
      }
      _pendingRemoteCommands.add((payload: payload, queuedAt: now));
      if (isStale && _connected) {
        _forceReconnect();
      } else if (isSignedIn) {
        _connectWebSocket();
      }
      return;
    }
    if (!_sendWs(payload)) {
      _pendingRemoteCommands.add((payload: payload, queuedAt: now));
    }
  }

  void _flushPendingRemoteCommands() {
    if (!_connected || _pendingRemoteCommands.isEmpty) return;
    final now = DateTime.now();
    final toSend = List.of(_pendingRemoteCommands);
    _pendingRemoteCommands.clear();
    for (final entry in toSend) {
      if (now.difference(entry.queuedAt) <= const Duration(seconds: 15)) {
        _sendWs(entry.payload);
      }
    }
  }

  void _handleServerMessage(String raw) {
    Map<String, dynamic> msg;
    try {
      msg = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    _lastServerMessageAt = DateTime.now();
    _livenessWatchdog?.cancel();

    final t3 = DateTime.now().millisecondsSinceEpoch;
    switch (msg['type']?.toString()) {
      case 'clock_sync_ack':
        final t0 = (msg['clientSendMs'] as num).toInt();
        final t1 = (msg['serverRecvMs'] as num).toInt();
        final t2 = (msg['serverSendMs'] as num).toInt();
        final rtt = (t3 - t0) - (t2 - t1);
        _clockRttMs = rtt < 0 ? 0 : rtt;
        _clockOffsetMs = (((t1 - t0) + (t2 - t3)) / 2).round();
        _flushPendingRemoteCommands();
        if (ClubService.instance.isConnected) {
          publishClubPresence(ClubService.instance.connectHandoffPayload);
        }
        notifyListeners();
        break;

      case 'hello':
        _reconnectAttempts = 0;
        if (_isMobilePlatform) {
          unawaited(_readMobileSystemVolume());
        }
        _applyServerCapabilities(msg);
        _pauseGraceWindowSec =
            (msg['pauseGraceWindowSec'] as num?)?.toInt() ?? 120;
        if (msg['devices'] is List) {
          _devices = (msg['devices'] as List)
              .whereType<Map>()
              .map(
                (e) => ConnectDeviceInfo.fromJson(Map<String, dynamic>.from(e)),
              )
              .toList();
        }
        if (msg['playback'] is Map) {
          _remotePlayback = ConnectPlaybackState.fromJson(
            Map<String, dynamic>.from(msg['playback'] as Map),
          );
          if (_remotePlayback.activeDeviceId != deviceId) {
            _isLocallyActive = false;
          }
        }
        // If this device is already playing locally when (re)connecting, publish right away.
        final isPlayingLocally = _audioHandler?.player.playing == true;
        if (isPlayingLocally) {
          _publishPlaybackSnapshot(forcePublish: true);
          _publishQueueSnapshot();
        } else if (msg['queue'] is Map ||
            _remotePlayback.currentTrack != null) {
          // Restore the active/last queue from other Connect devices in paused state,
          // and mirror live playback state if another online device is active.
          final qMap = msg['queue'] is Map
              ? Map<String, dynamic>.from(msg['queue'] as Map)
              : const <String, dynamic>{};
          unawaited(
            _restoreRemoteQueueIfIdle(qMap, _remotePlayback).then((_) {
              if (isControllingRemoteDevice) {
                _syncRemotePlaybackToHandler();
              }
            }),
          );
        }
        _flushPendingRemoteCommands();
        if (ClubService.instance.isConnected) {
          publishClubPresence(ClubService.instance.connectHandoffPayload);
        }
        notifyListeners();
        break;

      case 'devices_update':
        if (msg['devices'] is List) {
          final wasControllingRemote = isControllingRemoteDevice;
          _devices = (msg['devices'] as List)
              .whereType<Map>()
              .map(
                (e) => ConnectDeviceInfo.fromJson(Map<String, dynamic>.from(e)),
              )
              .toList();
          if (isControllingRemoteDevice) {
            _syncRemotePlaybackToHandler();
          } else if (wasControllingRemote) {
            // Active remote device went offline; ensure mirrored player isn't stuck playing.
            _stopRemoteMirrorPlayback();
          }
          notifyListeners();
        }
        break;

      case 'playback_state':
        if (msg['playback'] is Map) {
          final incoming = ConnectPlaybackState.fromJson(
            Map<String, dynamic>.from(msg['playback'] as Map),
          );
          final holdUntil = _optimisticHoldUntil;
          if (holdUntil != null &&
              DateTime.now().isBefore(holdUntil) &&
              incoming.activeDeviceId == _remotePlayback.activeDeviceId &&
              incoming.queueRev == _remotePlayback.queueRev &&
              incoming.playing != _remotePlayback.playing) {
            // Ignore stale in-flight echo sent before the remote device
            // processed our optimistic play/pause command.
            break;
          }
          _optimisticHoldUntil = null;
          var effectiveIncoming = incoming;
          final volHoldUntil = _remoteVolumeHoldUntil;
          final optimisticVol = _optimisticRemoteVolume;
          if (incoming.activeDeviceId != _remotePlayback.activeDeviceId) {
            _remoteVolumeHoldUntil = null;
            _optimisticRemoteVolume = null;
          } else if (volHoldUntil != null && optimisticVol != null) {
            if (DateTime.now().isBefore(volHoldUntil)) {
              if ((incoming.volume - optimisticVol).abs() <= 0.015) {
                _remoteVolumeHoldUntil = null;
                _optimisticRemoteVolume = null;
              } else {
                // Ignore stale in-flight volume echo from before the remote
                // device applied our latest slider update.
                effectiveIncoming = incoming.copyWith(volume: optimisticVol);
              }
            } else {
              _remoteVolumeHoldUntil = null;
              _optimisticRemoteVolume = null;
            }
          }
          _remotePlayback = effectiveIncoming;
          if (_remotePlayback.activeDeviceId != deviceId) {
            _isLocallyActive = false;
            if (isControllingRemoteDevice) {
              _syncRemotePlaybackToHandler();
            }
          }
          notifyListeners();
        }
        break;

      case 'queue_state':
        if (msg['queue'] is Map && !isThisDeviceActive) {
          final qMap = Map<String, dynamic>.from(msg['queue'] as Map);
          _latestRemoteQueueSnapshot = qMap;
          unawaited(
            _restoreRemoteQueueIfIdle(qMap, _remotePlayback).then((_) {
              if (isControllingRemoteDevice) {
                _syncRemotePlaybackToHandler();
              }
            }),
          );
        }
        break;

      case 'execute_command':
        if (msg['command'] is Map) {
          unawaited(
            _executeIncomingCommand(
              Map<String, dynamic>.from(msg['command'] as Map),
            ),
          );
        }
        break;

      case 'transfer_receive':
        unawaited(_handleTransferReceive(msg));
        break;

      case 'transfer_yield':
        unawaited(_handleTransferYield());
        break;

      case 'club_transfer_receive':
        unawaited(_handleClubTransferReceive(msg));
        break;

      case 'club_transfer_yield':
        unawaited(_handleClubTransferYield(msg));
        break;

      case 'sync_changed':
        final scope = msg['scope']?.toString();
        if (scope == 'settings' && settings.connectSyncSettings) {
          final data = msg['data'];
          final rev = msg['rev'];
          if (data is Map && rev is num) {
            unawaited(
              _pullSettings(
                snapshot: Map<String, dynamic>.from(data),
                snapshotRev: rev.toInt(),
              ),
            );
          } else {
            unawaited(_pullSettings());
          }
        } else if (scope == 'history' && settings.connectSyncHistory) {
          unawaited(
            Future.wait<void>([_pullHistory(), _pullSearchHistory()]),
          );
        } else if (scope == 'playlists' && settings.connectSyncPlaylists) {
          unawaited(_pullPlaylists());
        } else if (scope == 'accounts' && settings.connectSyncAccounts) {
          unawaited(_pullAccounts());
        }
        break;
    }
  }

  // ==========================================================================
  // AudioPlayerHandler Bridge
  // ==========================================================================

  AudioPlayerHandler? get _audioHandler =>
      GetIt.I.isRegistered<AudioPlayerHandler>()
      ? GetIt.I<AudioPlayerHandler>()
      : null;

  void _attachAudioListeners() {
    _detachAudioListeners();
    final handler = _audioHandler;
    if (handler == null) return;

    _playbackSub = handler.playbackState.listen((state) {
      final buffering =
          state.processingState == AudioProcessingState.loading ||
          state.processingState == AudioProcessingState.buffering;
      if (_lastPublishedPlaying != state.playing ||
          _lastPublishedBuffering != buffering) {
        _publishPlaybackSnapshot();
      } else {
        _schedulePublishPlayback();
      }
    });
    _playingSub = handler.player.playingStream.listen((playing) {
      if (_lastPublishedPlaying != playing) {
        _publishPlaybackSnapshot(overridePlaying: playing);
      }
    });
    // Volume is part of the shared playback snapshot, but it does not cause a
    // playbackState/playing event. Publish it separately so local host volume
    // changes (slider, media controls, etc.) reach the other Connect clients.
    _volumeSub = handler.player.volumeStream.listen((_) {
      _schedulePublishPlayback();
    });
    _durationSub = handler.player.durationStream.listen((dur) {
      if (dur != null && dur > Duration.zero && isThisDeviceActive) {
        _schedulePublishPlayback();
      }
    });
    _mediaItemSub = handler.mediaItem.listen((_) => _schedulePublishPlayback());
    _queueSub = handler.queue.listen((items) {
      _queueRev++;
      if (items.isEmpty && isThisDeviceActive) {
        _schedulePublishPlayback();
        _publishQueueSnapshot();
      } else if (isThisDeviceActive || handler.playbackState.value.playing) {
        _publishQueueSnapshot();
      }
    });
  }

  void _detachAudioListeners() {
    _playbackSub?.cancel();
    _playbackSub = null;
    _playingSub?.cancel();
    _playingSub = null;
    _volumeSub?.cancel();
    _volumeSub = null;
    _durationSub?.cancel();
    _durationSub = null;
    _mediaItemSub?.cancel();
    _mediaItemSub = null;
    _queueSub?.cancel();
    _queueSub = null;
    _lastPublishedPlaying = null;
    _lastPublishedBuffering = null;
  }

  void _schedulePublishPlayback() {
    if (!_connected || _applyingRemoteTransfer) return;
    _playbackPublishDebounce?.cancel();
    _playbackPublishDebounce = Timer(
      const Duration(milliseconds: 180),
      _publishPlaybackSnapshot,
    );
  }

  static bool _isPublicHttpUrl(String? raw) {
    if (raw == null) return false;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return false;
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return false;
    if (uri.scheme != 'https' && uri.scheme != 'http') return false;
    final host = uri.host.toLowerCase();
    if (host.isEmpty ||
        host == 'localhost' ||
        host == '127.0.0.1' ||
        host == '::1') {
      return false;
    }
    return true;
  }

  static String? _resolveCdnArtUrl(MediaItem item) {
    final candidates = <String?>[
      item.extras?['saturnOriginalArtUri']?.toString(),
      item.artUri?.toString(),
      item.extras?['thumb']?.toString(),
    ];
    for (final c in candidates) {
      if (_isPublicHttpUrl(c)) {
        final uri = Uri.parse(c!.trim());
        return SoundCloudRelay.publicUri(uri).toString();
      }
    }
    return null;
  }

  static String? _resolveTrackCdnArtUrl(ImageDetails? art) {
    if (art == null) return null;
    if (_isPublicHttpUrl(art.full)) {
      return SoundCloudRelay.publicUri(Uri.parse(art.full!.trim())).toString();
    }
    if (_isPublicHttpUrl(art.thumb)) {
      return SoundCloudRelay.publicUri(Uri.parse(art.thumb!.trim())).toString();
    }
    return null;
  }

  static List<Map<String, dynamic>>? _encodeArtistsForWire(Object? raw) {
    if (raw == null || raw == 'null') return null;
    try {
      final decoded = raw is String ? jsonDecode(raw) : raw;
      if (decoded is! List || decoded.isEmpty) return null;
      final out = <Map<String, dynamic>>[];
      for (final entry in decoded) {
        if (entry is Map) {
          out.add(Map<String, dynamic>.from(entry));
        }
      }
      return out.isEmpty ? null : out;
    } catch (_) {
      return null;
    }
  }

  static List<Artist>? _decodeArtistsFromWire(
    Object? raw, {
    required String platformId,
  }) {
    if (raw == null || raw == 'null') return null;
    try {
      final decoded = raw is String ? jsonDecode(raw) : raw;
      if (decoded is! List || decoded.isEmpty) return null;
      final out = <Artist>[];
      for (final entry in decoded) {
        if (entry is Map) {
          final map = Map<String, dynamic>.from(entry);
          final artist = Artist.fromJson(map);
          if (artist.platformId.isEmpty) {
            artist.platformId = platformId;
          }
          out.add(artist);
        }
      }
      return out.isEmpty ? null : out;
    } catch (_) {
      return null;
    }
  }

  Map<String, dynamic> _mediaItemToWire(
    MediaItem item, {
    Duration? fallbackDuration,
  }) {
    final extras = item.extras;
    final cdnArt = _resolveCdnArtUrl(item);
    final thumbUrl = extras?['thumb']?.toString().trim();
    final artCaption = extras?['caption']?.toString().trim();
    final albumId = extras?['albumId']?.toString().trim();
    final releaseDate = extras?['releaseDate']?.toString().trim();
    final displayArtistName = extras?['displayArtistName']?.toString().trim();
    final variationRaw = extras?['variation'];
    final variation = variationRaw is num
        ? variationRaw.toInt()
        : int.tryParse(variationRaw?.toString() ?? '');
    final contributorsRaw = extras?['contributors']?.toString();
    final contributors =
        (contributorsRaw != null &&
            contributorsRaw.isNotEmpty &&
            contributorsRaw != 'null')
        ? contributorsRaw
        : null;
    final fallbackId = extras?['fallbackId']?.toString().trim();
    final artists = _encodeArtistsForWire(extras?['artists']);
    final navigableArtists = _encodeArtistsForWire(
      extras?['navigableArtists'],
    );
    final trackNumberRaw = extras?['trackNumber'];
    final trackNumber = trackNumberRaw is num
        ? trackNumberRaw.toInt()
        : int.tryParse(trackNumberRaw?.toString() ?? '');
    final discNumberRaw = extras?['discNumber'];
    final discNumber = discNumberRaw is num
        ? discNumberRaw.toInt()
        : int.tryParse(discNumberRaw?.toString() ?? '');
    final explicitRaw = extras?['explicit'];
    final explicit = explicitRaw is bool
        ? explicitRaw
        : (explicitRaw == 1 || explicitRaw == '1'
              ? true
              : (explicitRaw == 0 || explicitRaw == '0' ? false : null));
    final loudnessRaw = extras?['loudnessDb'];
    final loudnessDb = loudnessRaw is num
        ? loudnessRaw.toDouble()
        : double.tryParse(loudnessRaw?.toString() ?? '');
    final showUrl = extras?['showUrl']?.toString().trim();
    final showJson = extras?['show']?.toString();
    final publishedDate = extras?['publishedDate']?.toString();
    final qualityFormat = extras?['qualityFormat']?.toString();
    final qualityBitrateRaw = extras?['qualityBitrate'];
    final qualityBitrate = qualityBitrateRaw is num
        ? qualityBitrateRaw.toInt()
        : int.tryParse(qualityBitrateRaw?.toString() ?? '');
    final resolvedDuration =
        (item.duration != null && item.duration! > Duration.zero)
        ? item.duration
        : (fallbackDuration != null && fallbackDuration > Duration.zero
              ? fallbackDuration
              : null);
    return {
      'id': item.id,
      'platformId': extras?['platformId']?.toString() ?? 'deezer',
      'title': item.title,
      'artist': item.artist ?? '',
      'artists': ?artists,
      'navigableArtists': ?navigableArtists,
      if (displayArtistName != null && displayArtistName.isNotEmpty)
        'displayArtistName': displayArtistName,
      if (item.album != null) 'album': item.album,
      if (albumId != null && albumId.isNotEmpty) 'albumId': albumId,
      if (releaseDate != null && releaseDate.isNotEmpty)
        'releaseDate': releaseDate,
      'trackNumber': ?trackNumber,
      'discNumber': ?discNumber,
      'explicit': ?explicit,
      if (loudnessDb != null && loudnessDb.isFinite) 'loudnessDb': loudnessDb,
      'variation': ?variation,
      'contributors': ?contributors,
      if (fallbackId != null && fallbackId.isNotEmpty) 'fallbackId': fallbackId,
      'artUrl': ?cdnArt,
      if (thumbUrl != null && thumbUrl.isNotEmpty && thumbUrl != cdnArt)
        'thumbUrl': thumbUrl,
      if (artCaption != null && artCaption.isNotEmpty) 'artCaption': artCaption,
      if (resolvedDuration != null)
        'durationMs': resolvedDuration.inMilliseconds,
      if (qualityFormat != null && qualityFormat.isNotEmpty)
        'qualityFormat': qualityFormat,
      if (qualityBitrate != null && qualityBitrate > 0)
        'qualityBitrate': qualityBitrate,
      if (showUrl != null && showUrl.isNotEmpty) 'showUrl': showUrl,
      if (showJson != null && showJson.isNotEmpty) 'show': showJson,
      if (publishedDate != null && publishedDate.isNotEmpty)
        'publishedDate': publishedDate,
      if (extras?['unavailable'] is bool)
        'unavailable': extras!['unavailable'] == true,
      if (extras?['unavailableOnPlatforms'] is List)
        'unavailableOnPlatforms': (extras!['unavailableOnPlatforms'] as List)
            .map((platform) => platform.toString())
            .toList(),
      if (extras?['unavailableReason'] is String)
        'unavailableReason': extras!['unavailableReason'],
      if (extras?['skipPlaybackAttempt'] is bool)
        'skipPlaybackAttempt': extras!['skipPlaybackAttempt'] == true,
    };
  }

  static List<String>? _unavailablePlatformsFromWire(Object? value) {
    if (value is List) {
      return value.map((platform) => platform.toString()).toList();
    }
    if (value is String && value.isNotEmpty) {
      try {
        final decoded = jsonDecode(value);
        if (decoded is List) {
          return decoded.map((platform) => platform.toString()).toList();
        }
      } catch (_) {}
    }
    return null;
  }

  void _publishPlaybackSnapshot({
    int? overridePositionMs,
    bool? overridePlaying,
    bool forcePublish = false,
  }) {
    if (!_connected ||
        _applyingRemoteTransfer ||
        ClubService.instance.isClubListener) {
      return;
    }
    final handler = _audioHandler;
    if (handler == null) return;
    // Remote buffering is mirrored onto the handler, but it is not a local
    // source load. Publishing it would claim local ownership and briefly drop
    // remote controls until the next server snapshot restores them.
    if (!_isLocallyActive &&
        isRemoteOutputSelected &&
        !handler.player.playing) {
      return;
    }

    final state = handler.playbackState.value;
    final playing =
        overridePlaying ?? (state.playing && handler.player.playing);
    final buffering =
        state.processingState == AudioProcessingState.loading ||
        state.processingState == AudioProcessingState.buffering;
    final item = handler.mediaItem.value;
    final queue = handler.queue.value;
    final queueCleared =
        !playing && !buffering && item == null && queue.isEmpty;

    var justClaimedActive = false;
    if (playing || buffering) {
      if (!_isLocallyActive) {
        _isLocallyActive = true;
        justClaimedActive = true;
      }
    } else if (!isThisDeviceActive && !forcePublish) {
      return;
    }

    _lastPublishedPlaying = playing;
    _lastPublishedBuffering = buffering;
    final stateQueueIdx = state.queueIndex;
    final currentIndex =
        (stateQueueIdx != null &&
            stateQueueIdx >= 0 &&
            stateQueueIdx < queue.length)
        ? stateQueueIdx
        : (item != null
              ? queue.indexWhere((q) => q.id == item.id).clamp(0, queue.length)
              : 0);
    final serverNow = DateTime.now().millisecondsSinceEpoch + _clockOffsetMs;

    final repeatStr = switch (state.repeatMode) {
      AudioServiceRepeatMode.one => 'one',
      AudioServiceRepeatMode.all || AudioServiceRepeatMode.group => 'all',
      AudioServiceRepeatMode.none => 'none',
    };

    if (_isMobilePlatform) {
      unawaited(_readMobileSystemVolume());
    }

    // Send playback_update FIRST so the server marks this device as activeDeviceId
    // before queue_update arrives (otherwise hub.ts drops queue_update from non-active devices).
    _sendWs({
      'type': 'playback_update',
      'snapshot': {
        'playing': playing,
        'buffering': buffering,
        'positionMs': queueCleared
            ? 0
            : (overridePositionMs ??
                  (handler.isRadio
                      ? (handler.hasRadioClock
                            ? handler.syncedPosition.inMilliseconds
                            : 0)
                      : handler.player.position.inMilliseconds)),
        'serverTimestampMs': serverNow,
        'pausedAtServerMs': (playing || queueCleared) ? null : serverNow,
        'speed': state.speed,
        'volume': _isMobilePlatform
            ? _cachedMobileSystemVolume
            : handler.player.volume,
        'shuffle': state.shuffleMode != AudioServiceShuffleMode.none,
        'repeatMode': repeatStr,
        'currentIndex': queueCleared ? 0 : currentIndex,
        'queueRev': _queueRev,
        'currentTrack': item != null
            ? _mediaItemToWire(
                item,
                fallbackDuration: handler.effectiveDuration,
              )
            : null,
      },
    });

    if (justClaimedActive) {
      _publishQueueSnapshot();
    }

    if (queueCleared) {
      _isLocallyActive = false;
      _lastPublishedPlaying = false;
      _publishQueueSnapshot();
    }
  }

  void _publishQueueSnapshot() {
    if (!_connected ||
        _applyingRemoteTransfer ||
        ClubService.instance.isClubListener) {
      return;
    }
    final handler = _audioHandler;
    if (handler == null) return;
    final items = handler.queue.value;
    final stateQueueIdx = handler.playbackState.value.queueIndex;
    final activeId = handler.mediaItem.value?.id;
    final idx =
        (stateQueueIdx != null &&
            stateQueueIdx >= 0 &&
            stateQueueIdx < items.length)
        ? stateQueueIdx
        : (activeId != null ? items.indexWhere((i) => i.id == activeId) : 0);

    final wireSource = _queueSourceToWire(handler.queueSource);
    _sendWs({
      'type': 'queue_update',
      'queue': {
        'queueRev': _queueRev,
        'currentIndex': idx < 0 ? 0 : idx,
        'items': items.map(_mediaItemToWire).toList(),
        'queueSource': ?wireSource,
      },
    });
  }

  Future<void> _executeIncomingCommand(Map<String, dynamic> cmd) async {
    final handler = _audioHandler;
    if (handler == null) return;
    final kind = cmd['kind']?.toString();
    try {
      switch (kind) {
        case 'play':
          _isLocallyActive = true;
          await handler.play();
          break;
        case 'pause':
          await handler.pause();
          break;
        case 'toggle_play_pause':
          if (handler.playbackState.value.playing) {
            await handler.pause();
          } else {
            _isLocallyActive = true;
            await handler.play();
          }
          break;
        case 'next':
          _isLocallyActive = true;
          await handler.skipToNext();
          break;
        case 'previous':
          _isLocallyActive = true;
          await handler.skipToPrevious();
          break;
        case 'seek':
          final posMs = ((cmd['positionMs'] as num?)?.toInt() ?? 0).clamp(
            0,
            86400000,
          );
          await handler.seek(Duration(milliseconds: posMs));
          _publishPlaybackSnapshot(overridePositionMs: posMs);
          return;
        case 'set_volume':
          final vol = ((cmd['volume'] as num?)?.toDouble() ?? 1.0).clamp(
            0.0,
            1.0,
          );
          if (_isMobilePlatform) {
            await _writeMobileSystemVolume(vol);
            _publishPlaybackSnapshot();
            return;
          }
          settings.playerVolume = vol;
          await handler.player.setVolume(vol);
          break;
        case 'set_shuffle':
          final enabled = cmd['enabled'] == true;
          await handler.setShuffleMode(
            enabled
                ? AudioServiceShuffleMode.all
                : AudioServiceShuffleMode.none,
          );
          break;
        case 'set_repeat':
          final mode = switch (cmd['mode']?.toString()) {
            'one' => AudioServiceRepeatMode.one,
            'all' => AudioServiceRepeatMode.all,
            _ => AudioServiceRepeatMode.none,
          };
          await handler.setRepeatMode(mode);
          break;
        case 'jump_to_index':
          final idx = (cmd['index'] as num?)?.toInt();
          if (idx != null) await handler.skipToQueueItem(idx);
          break;
        case 'queue_remove':
          final idx = (cmd['index'] as num?)?.toInt();
          if (idx != null) await handler.removeQueueItemAt(idx);
          break;
        case 'queue_move':
          final oldIdx = (cmd['oldIndex'] as num?)?.toInt();
          final newIdx = (cmd['newIndex'] as num?)?.toInt();
          if (oldIdx != null && newIdx != null) {
            await handler.moveQueueItem(oldIdx, newIdx);
          }
          break;
        case 'play_queue':
          final tracks = _tracksFromWire(cmd, null);
          if (tracks.isEmpty) break;
          final rawIdx = (cmd['index'] as num?)?.toInt() ?? 0;
          final targetIdx = rawIdx.clamp(0, tracks.length - 1);
          final targetTrackId = tracks[targetIdx].id!;
          final remoteSource = _queueSourceFromWire(
            cmd['queueSource'],
            handler.queueSource,
          );
          _isLocallyActive = true;
          await handler.playFromTrackList(
            tracks,
            targetTrackId,
            remoteSource,
            fromConnect: true,
          );
          _publishPlaybackSnapshot(forcePublish: true);
          _publishQueueSnapshot();
          return;
      }
      // Publish confirmation immediately so controlling devices don't wait on
      // the debounce timer or background poll interval.
      _publishPlaybackSnapshot(forcePublish: true);
    } catch (e) {
      _log.warning('Failed to execute Connect command $kind: $e');
    }
  }

  Track _wireToTrack(
    Map<dynamic, dynamic> raw, {
    Map<String, String> localCaptions = const {},
  }) {
    final id = raw['id']?.toString() ?? '';
    final platformId = raw['platformId']?.toString() ?? 'deezer';
    final art = raw['artUrl']?.toString();
    final thumbRaw = raw['thumbUrl']?.toString();
    final artCaptionRaw = raw['artCaption']?.toString().trim();
    final artCaption = (artCaptionRaw != null && artCaptionRaw.isNotEmpty)
        ? artCaptionRaw
        : localCaptions['$platformId:$id'];
    final localArt = art == null || art.isEmpty
        ? null
        : SoundCloudRelay.prepareUrl(Uri.parse(art)).uri.toString();
    final localThumb = thumbRaw == null || thumbRaw.isEmpty
        ? localArt
        : SoundCloudRelay.prepareUrl(Uri.parse(thumbRaw)).uri.toString();

    final artists =
        _decodeArtistsFromWire(raw['artists'], platformId: platformId) ??
        [
          Artist(
            name: raw['artist']?.toString() ?? '',
            platformId: platformId,
          ),
        ];
    final navigableArtists = _decodeArtistsFromWire(
      raw['navigableArtists'],
      platformId: platformId,
    );
    final albumTitle = raw['album']?.toString();
    final albumId = raw['albumId']?.toString().trim();
    final releaseDate = raw['releaseDate']?.toString().trim();
    final album =
        (albumTitle != null && albumTitle.isNotEmpty) ||
            (albumId != null && albumId.isNotEmpty)
        ? Album(
            id: (albumId != null && albumId.isNotEmpty) ? albumId : null,
            title: albumTitle,
            releaseDate: (releaseDate != null && releaseDate.isNotEmpty)
                ? releaseDate
                : null,
            platformId: platformId,
          )
        : null;
    final explicitRaw = raw['explicit'];
    final explicit = explicitRaw is bool
        ? explicitRaw
        : (explicitRaw == 1 || explicitRaw == '1'
              ? true
              : (explicitRaw == 0 || explicitRaw == '0' ? false : null));
    final displayArtistName = raw['displayArtistName']?.toString().trim();

    final variationRaw = raw['variation'];
    final variation = variationRaw is num
        ? variationRaw.toInt()
        : int.tryParse(variationRaw?.toString() ?? '');
    Contributors? contributors;
    final contributorsRaw = raw['contributors'];
    if (contributorsRaw is String &&
        contributorsRaw.isNotEmpty &&
        contributorsRaw != 'null') {
      try {
        final decoded = jsonDecode(contributorsRaw);
        if (decoded is Map) {
          contributors = Contributors.fromJson(
            Map<String, dynamic>.from(decoded),
          );
        }
      } catch (_) {}
    } else if (contributorsRaw is Map) {
      try {
        contributors = Contributors.fromJson(
          Map<String, dynamic>.from(contributorsRaw),
        );
      } catch (_) {}
    }
    final fallbackId = raw['fallbackId']?.toString().trim();

    return Track(
      id: id,
      platformId: platformId,
      title: raw['title']?.toString() ?? 'Unknown',
      artists: artists,
      navigableArtists: navigableArtists,
      displayArtistName:
          (displayArtistName != null && displayArtistName.isNotEmpty)
          ? displayArtistName
          : null,
      album: album,
      albumArt: localArt != null
          ? ImageDetails(
              fullUrl: localArt,
              thumbUrl: localThumb ?? localArt,
              caption: artCaption,
            )
          : (artCaption != null ? ImageDetails(caption: artCaption) : null),
      duration: raw['durationMs'] != null
          ? Duration(milliseconds: (raw['durationMs'] as num).toInt())
          : null,
      trackNumber: (raw['trackNumber'] as num?)?.toInt(),
      diskNumber: (raw['discNumber'] as num?)?.toInt(),
      explicit: explicit,
      loudnessDb: (raw['loudnessDb'] as num?)?.toDouble(),
      variation: variation,
      contributors: contributors,
      fallback: (fallbackId != null && fallbackId.isNotEmpty)
          ? Track(id: fallbackId, platformId: platformId)
          : null,
      qualityFormat: raw['qualityFormat']?.toString(),
      qualityBitrate: (raw['qualityBitrate'] as num?)?.toInt(),
      unavailable: raw['unavailable'] == true,
      unavailableOnPlatforms: _unavailablePlatformsFromWire(
        raw['unavailableOnPlatforms'],
      ),
      unavailableReason: raw['unavailableReason']?.toString(),
      skipPlaybackAttempt: raw['skipPlaybackAttempt'] == true,
    );
  }

  List<Track> _tracksFromWire(
    Map<String, dynamic> qMap,
    Map<String, dynamic>? fallbackTrack, {
    List<MediaItem> existingLocalQueue = const [],
  }) {
    final localCaptions = <String, String>{};
    for (final item in existingLocalQueue) {
      final cap = item.extras?['caption']?.toString().trim();
      if (cap != null && cap.isNotEmpty) {
        final pid = item.extras?['platformId']?.toString() ?? 'deezer';
        localCaptions['$pid:${item.id}'] = cap;
      }
    }
    final rawItems = (qMap['items'] as List? ?? const [])
        .whereType<Map>()
        .toList();
    final tracks = <Track>[];
    for (final raw in rawItems) {
      final id = raw['id']?.toString();
      if (id == null || id.isEmpty) continue;
      tracks.add(_wireToTrack(raw, localCaptions: localCaptions));
    }

    if (tracks.isEmpty && fallbackTrack != null) {
      final id = fallbackTrack['id']?.toString();
      if (id != null && id.isNotEmpty) {
        tracks.add(_wireToTrack(fallbackTrack, localCaptions: localCaptions));
      }
    }
    return tracks;
  }

  bool _matchesLocalQueue(
    AudioPlayerHandler handler,
    List<Track> tracks,
    int targetIdx,
  ) {
    final local = handler.queue.value;
    if (local.length != tracks.length) return false;
    for (var i = 0; i < tracks.length; i++) {
      final localItem = local[i];
      final remoteItem = tracks[i].toMediaItem();
      if (localItem.id != remoteItem.id ||
          localItem.extras?['platformId'] !=
              remoteItem.extras?['platformId'] ||
          localItem.title != remoteItem.title ||
          localItem.artist != remoteItem.artist ||
          localItem.album != remoteItem.album ||
          localItem.artUri != remoteItem.artUri ||
          localItem.duration != remoteItem.duration) {
        return false;
      }
    }
    final localIdx = handler.playbackState.value.queueIndex ?? -1;
    if (localIdx != targetIdx) return false;
    // Also verify the underlying local audio engine actually has the same queue
    // and track loaded — applyRemoteConnectState updates queueIndex/mediaItem
    // for UI mirroring without touching handler.player.
    final player = handler.player;
    if (player.audioSources.length != tracks.length) return false;
    if (player.currentIndex != targetIdx) return false;
    final loadedId = player.audioSource?.tag.id;
    final expectedId = tracks[targetIdx].id;
    if (expectedId != null && loadedId != expectedId) return false;
    return true;
  }

  MediaItem? _trackWireToMediaItem(Map<String, dynamic>? raw) {
    if (raw == null) return null;
    final id = raw['id']?.toString();
    if (id == null || id.isEmpty) return null;
    var base = _wireToTrack(raw).toMediaItem();
    final showUrl = raw['showUrl']?.toString();
    final showJson = raw['show']?.toString();
    final publishedDate = raw['publishedDate']?.toString();
    if ((showUrl != null && showUrl.isNotEmpty) ||
        (showJson != null && showJson.isNotEmpty) ||
        (publishedDate != null && publishedDate.isNotEmpty)) {
      base = base.copyWith(
        extras: {
          ...?base.extras,
          if (showUrl != null && showUrl.isNotEmpty) 'showUrl': showUrl,
          if (showJson != null && showJson.isNotEmpty) 'show': showJson,
          if (publishedDate != null && publishedDate.isNotEmpty)
            'publishedDate': publishedDate,
        },
      );
    }
    if (id.startsWith('radio:')) {
      return base.copyWith(
        displayTitle: base.title,
        displaySubtitle: base.artist,
        extras: {
          ...?base.extras,
          'isRadio': true,
          'radioId': id.substring('radio:'.length),
        },
      );
    }
    return base;
  }

  void _syncRemotePlaybackToHandler() {
    final handler = _audioHandler;
    if (handler == null ||
        !isControllingRemoteDevice ||
        ClubService.instance.isConnected) {
      return;
    }
    if (handler.player.playing || handler.isPlaybackRequested) return;

    final pb = _remotePlayback;
    final repeatMode = switch (pb.repeatMode) {
      'one' => AudioServiceRepeatMode.one,
      'all' => AudioServiceRepeatMode.all,
      _ => AudioServiceRepeatMode.none,
    };
    final shuffleMode = pb.shuffle
        ? AudioServiceShuffleMode.all
        : AudioServiceShuffleMode.none;

    final remoteItem = _trackWireToMediaItem(pb.currentTrack);
    _applyingRemoteTransfer = true;
    try {
      handler.applyRemoteConnectState(
        playing: pb.playing,
        buffering: pb.buffering,
        position: remoteEstimatedPosition,
        speed: pb.speed,
        shuffleMode: shuffleMode,
        repeatMode: repeatMode,
        queueIndex: pb.currentIndex,
        currentItem: remoteItem,
      );
    } finally {
      _applyingRemoteTransfer = false;
    }
  }

  void _stopRemoteMirrorPlayback() {
    final handler = _audioHandler;
    if (handler == null || handler.player.playing) return;
    if (!handler.playbackState.value.playing) return;
    _applyingRemoteTransfer = true;
    try {
      handler.applyRemoteConnectState(
        playing: false,
        buffering: false,
        position: remoteEstimatedPosition,
        speed: _remotePlayback.speed,
        shuffleMode: handler.playbackState.value.shuffleMode,
        repeatMode: handler.playbackState.value.repeatMode,
        queueIndex: handler.playbackState.value.queueIndex ?? 0,
      );
    } finally {
      _applyingRemoteTransfer = false;
    }
  }

  Future<void> _restoreRemoteQueueIfIdle(
    Map<String, dynamic> qMap,
    ConnectPlaybackState pb,
  ) async {
    final handler = _audioHandler;
    if (handler == null ||
        _applyingRemoteTransfer ||
        ClubService.instance.isConnected) {
      return;
    }
    if (handler.player.playing || handler.isPlaybackRequested) return;

    final tracks = _tracksFromWire(
      qMap,
      pb.currentTrack,
      existingLocalQueue: handler.queue.value,
    );
    if (tracks.isEmpty) return;

    final rawIdx = (qMap['currentIndex'] as num?)?.toInt() ?? pb.currentIndex;
    final targetIdx = rawIdx.clamp(0, tracks.length - 1);
    if (_matchesLocalQueue(handler, tracks, targetIdx)) return;

    final posMs = pb.positionMs > 0 ? pb.positionMs : 0;
    final restoredSource = _queueSourceFromWire(
      qMap['queueSource'],
      handler.queueSource,
    );
    _applyingRemoteTransfer = true;
    try {
      await handler.restoreQueueFromTrackList(
        tracks,
        targetIdx,
        restoredSource,
        position: Duration(milliseconds: posMs),
      );
    } catch (e) {
      _log.warning('Failed to restore remote Connect queue: $e');
    } finally {
      _applyingRemoteTransfer = false;
    }
  }

  Future<void> _handleTransferReceive(Map<String, dynamic> msg) async {
    final handler = _audioHandler;
    if (handler == null) return;
    // Mark locally active BEFORE calling playFromTrackList so AudioPlayerHandler
    // never routes the transfer back out as a remote command.
    _isLocallyActive = true;
    _applyingRemoteTransfer = true;
    try {
      final pb = msg['playback'] is Map
          ? ConnectPlaybackState.fromJson(
              Map<String, dynamic>.from(msg['playback'] as Map),
            )
          : const ConnectPlaybackState();
      final qMap = msg['queue'] is Map
          ? Map<String, dynamic>.from(msg['queue'] as Map)
          : const <String, dynamic>{};
      final startPlaying = msg['startPlaying'] != false;

      final tracks = _tracksFromWire(
      qMap,
      pb.currentTrack,
      existingLocalQueue: handler.queue.value,
    );
      if (tracks.isEmpty) {
        if (startPlaying && handler.queue.value.isNotEmpty) {
          await handler.play();
        }
        return;
      }

      final targetIdx = pb.currentIndex.clamp(0, tracks.length - 1);
      final targetTrackId = tracks[targetIdx].id!;

      // Latency-compensated seek using server clock
      int seekMs = pb.positionMs;
      if (pb.playing && pb.serverTimestampMs > 0) {
        final serverNow =
            DateTime.now().millisecondsSinceEpoch + _clockOffsetMs;
        final elapsed = ((serverNow - pb.serverTimestampMs) * pb.speed).round();
        if (elapsed > 0 && elapsed < 30_000) {
          seekMs += elapsed;
        }
      }

      final transferSource = _queueSourceFromWire(
        qMap['queueSource'],
        handler.queueSource,
      );
      if (startPlaying) {
        await handler.playFromTrackList(
          tracks,
          targetTrackId,
          transferSource,
          fromConnect: true,
          initialPosition: Duration(milliseconds: seekMs.clamp(0, 0x7fffffff)),
        );
      } else {
        await handler.restoreQueueFromTrackList(
          tracks,
          targetIdx,
          transferSource,
          position: Duration(milliseconds: seekMs > 0 ? seekMs : 0),
        );
      }
    } catch (e) {
      _log.warning('Failed to apply transfer_receive: $e');
    } finally {
      _applyingRemoteTransfer = false;
      _publishPlaybackSnapshot(forcePublish: true);
      _publishQueueSnapshot();
      notifyListeners();
    }
  }

  Future<void> _handleTransferYield() async {
    if (ClubService.instance.isConnected) return;
    final handler = _audioHandler;
    if (handler == null) return;
    _applyingRemoteTransfer = true;
    _isLocallyActive = false;
    try {
      await handler.pauseLocalPlayback();
    } finally {
      _applyingRemoteTransfer = false;
    }
    final latestQueue = _latestRemoteQueueSnapshot;
    if (latestQueue != null && isControllingRemoteDevice) {
      await _restoreRemoteQueueIfIdle(latestQueue, _remotePlayback);
      _syncRemotePlaybackToHandler();
    }
    notifyListeners();
  }

  Future<void> _handleClubTransferReceive(Map<String, dynamic> msg) async {
    if (msg['club'] is! Map) return;
    final fromDeviceId = msg['fromDeviceId']?.toString() ?? '';
    final clubMap = Map<String, dynamic>.from(msg['club'] as Map);
    final code = clubMap['code']?.toString().trim().toUpperCase() ?? '';
    if (code.isEmpty) return;

    final joined = await ClubService.instance.acceptClubHandoff(clubMap);
    if (!joined) return;

    _isLocallyActive = true;
    _sendWs({
      'type': 'club_transfer_complete',
      'fromDeviceId': fromDeviceId,
      'code': code,
    });
    notifyListeners();
  }

  Future<void> _handleClubTransferYield(Map<String, dynamic> msg) async {
    final code = msg['code']?.toString().trim().toUpperCase() ?? '';
    _isLocallyActive = false;
    if (code.isNotEmpty) {
      await ClubService.instance.yieldClubToAnotherDevice(code);
    }
    notifyListeners();
  }

  /// Called by [Settings.save] to debounce-push portable settings changes
  /// (including per-song lyric provider preferences) to Saturn Connect.
  void notifyLocalSettingsChanged() {
    if (isSignedIn &&
        settings.connectSyncAccounts &&
        !_applyingRemoteAccounts) {
      notifyLocalAccountsChanged();
    }
    if (!isSignedIn ||
        !settings.connectSyncSettings ||
        _applyingRemoteSettings) {
      return;
    }
    _settingsPushDebounce?.cancel();
    _settingsPushDebounce = Timer(
      const Duration(milliseconds: 1200),
      () => unawaited(_pushSettings(deltaOnly: true)),
    );
  }

  /// Debounce-pushes music platform & Last.fm account credentials when the user
  /// has explicitly opted into account sync on this device.
  void notifyLocalAccountsChanged() {
    if (!isSignedIn ||
        !settings.connectSyncAccounts ||
        _applyingRemoteAccounts) {
      return;
    }
    final encoded = jsonEncode(_extractAccountsPayload());
    if (encoded == _lastPushedAccountsJson) return;
    _accountsPushDebounce?.cancel();
    _accountsPushDebounce = Timer(
      const Duration(milliseconds: 1500),
      () => unawaited(_pushAccounts()),
    );
  }

  /// Called when local listening history changes so Saturn Connect pushes
  /// only newly added history entries live across devices.
  void notifyLocalHistoryChanged() {
    if (!isSignedIn || !settings.connectSyncHistory || _applyingRemoteHistory) {
      return;
    }
    if (cache.history.isEmpty) return;
    final head = cache.history.last;
    final headKey = '${head.platformId}:${head.id}';
    if (headKey == _lastPushedHistoryHeadKey &&
        cache.history.length == _lastPushedHistoryLen) {
      return;
    }
    _historyPushDebounce?.cancel();
    _historyPushDebounce = Timer(
      const Duration(milliseconds: 1500),
      () => unawaited(_pushHistory(deltaOnly: true)),
    );
  }

  /// Push new search-history entries live across paired devices.
  void notifyLocalSearchHistoryChanged() {
    if (!isSignedIn || !settings.connectSyncHistory) return;
    final recent = cache.exportSearchHistoryForSync(full: false);
    if (recent.isEmpty) return;
    final entry = recent.single;
    final key = '${entry['type']}:${entry['platformId']}:${entry['itemId']}';
    _dirtySearchHistoryEntries[key] = entry;
    _searchHistoryPushDebounce?.cancel();
    _searchHistoryPushDebounce = Timer(
      const Duration(milliseconds: 1200),
      () => unawaited(_pushSearchHistory()),
    );
  }

  /// Called when a local/offline playlist is created, edited, or deleted so
  /// Saturn Connect pushes only the changed playlist live across devices.
  void notifyLocalPlaylistsChanged({String? playlistId, bool deleted = false}) {
    if (!isSignedIn ||
        !settings.connectSyncPlaylists ||
        _applyingRemotePlaylists) {
      return;
    }
    if (playlistId != null && playlistId.isNotEmpty) {
      final cleanId = playlistId.startsWith('local_')
          ? playlistId.substring(6)
          : playlistId;
      if (deleted) {
        _dirtyPlaylistIds.remove(cleanId);
        _deletedPlaylistIds.add(cleanId);
      } else {
        _deletedPlaylistIds.remove(cleanId);
        _dirtyPlaylistIds.add(cleanId);
      }
    }
    _playlistsPushDebounce?.cancel();
    _playlistsPushDebounce = Timer(
      const Duration(milliseconds: 1500),
      () => unawaited(_pushPlaylists(deltaOnly: true)),
    );
  }

  /// Sends a tiny `PATCH` delta when tracks are added to a local playlist
  /// (falling back to a full playlist `PUT` if the playlist isn't on the server yet).
  void notifyLocalPlaylistTracksAdded(
    String playlistId,
    List<String> storedTrackIds,
  ) {
    if (!isSignedIn ||
        !settings.connectSyncPlaylists ||
        _applyingRemotePlaylists ||
        storedTrackIds.isEmpty) {
      return;
    }
    final cleanId = playlistId.startsWith('local_')
        ? playlistId.substring(6)
        : playlistId;
    final tracks = [
      for (final storedId in storedTrackIds)
        () {
          final ref = LocalPlaylistTrackReference.parse(storedId);
          return {
            'id': ref.trackId,
            'platformId': ref.platformId,
            'title': ref.trackId,
            'artist': '',
          };
        }(),
    ];
    unawaited(
      _patchPlaylist(cleanId, {
        'op': 'add_tracks',
        'tracks': tracks,
        'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
      }),
    );
  }

  /// Sends a tiny `PATCH` delta when a track is removed from a local playlist.
  void notifyLocalPlaylistTrackRemoved(
    String playlistId,
    String storedTrackId,
  ) {
    if (!isSignedIn ||
        !settings.connectSyncPlaylists ||
        _applyingRemotePlaylists) {
      return;
    }
    final cleanId = playlistId.startsWith('local_')
        ? playlistId.substring(6)
        : playlistId;
    final ref = LocalPlaylistTrackReference.parse(storedTrackId);
    unawaited(
      _patchPlaylist(cleanId, {
        'op': 'remove_track',
        'trackId': ref.trackId,
        'platformId': ref.platformId,
        'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
      }),
    );
  }

  Future<void> _patchPlaylist(String cleanId, Map<String, dynamic> body) async {
    if (!isSignedIn) return;
    try {
      final base = _normalizeBaseUrl(settings.connectServerUrl!);
      final res = await http.patch(
        Uri.parse(
          '$base/api/connect/sync/playlists/${Uri.encodeComponent('local:$cleanId')}',
        ),
        headers: _authHeaders(),
        body: jsonEncode(body),
      );
      if (res.statusCode == 404) {
        // Playlist not on server yet—push it once via PUT.
        notifyLocalPlaylistsChanged(playlistId: cleanId);
      }
    } catch (e) {
      _log.fine('Failed to patch playlist $cleanId: $e');
    }
  }

  // ==========================================================================
  // Portable Sync (Settings, History — strictly excluding credentials)
  // ==========================================================================

  Map<String, dynamic> _extractPortableSettings() {
    final full = settings.toJson();
    final portable = <String, dynamic>{};
    for (final entry in full.entries) {
      if (!_canSyncSetting(entry.key) ||
          settings.connectSettingsNotSynced.contains(entry.key)) {
        continue;
      }
      portable[entry.key] = entry.value;
    }
    if (!settings.connectSettingsNotSynced.contains('cacheSorts')) {
      portable['cacheSorts'] = cache.sorts.map((s) => s.toJson()).toList();
    }
    if (!settings.connectSettingsNotSynced.contains('podcastPlaybackSpeed')) {
      portable['podcastPlaybackSpeed'] = cache.podcastPlaybackSpeed;
    }
    return portable;
  }

  bool _canSyncSetting(String key) {
    final lowerKey = key.toLowerCase();
    return !_forbiddenSettingsKeys.contains(key) &&
        !lowerKey.contains('secret') &&
        !lowerKey.contains('password') &&
        !lowerKey.contains('token') &&
        !lowerKey.contains('apikey');
  }

  List<String> get settingsSyncOptions {
    final keys = settings
        .toJson()
        .keys
        .where(_canSyncSetting)
        .toSet()
      ..addAll({'cacheSorts', 'podcastPlaybackSpeed'});
    return keys.toList()..sort();
  }

  Future<void> syncNow({bool forceSettingsPull = false}) async {
    if (!isSignedIn) return;
    if (_syncing) {
      _syncRequestedWhileSyncing = true;
      _forceSettingsPullRequestedWhileSyncing |= forceSettingsPull;
      return;
    }
    _syncing = true;
    notifyListeners();
    try {
      if (settings.connectSyncSettings) {
        await _pullSettings(force: forceSettingsPull);
        await _pushSettings();
      }
      if (settings.connectSyncHistory) {
        await _pushHistory();
        await _pushSearchHistory(full: true);
        await _pullHistory();
        await _pullSearchHistory();
      }
      if (settings.connectSyncPlaylists) {
        await _pushPlaylists();
        await _pullPlaylists();
      }
      if (settings.connectSyncAccounts &&
          (!_serverCapabilities.isKnown || _serverCapabilities.accountSync)) {
        await _pullAccounts();
        await _pushAccounts();
      }
      _lastSyncAt = DateTime.now();
    } catch (e) {
      _log.warning('Saturn Connect sync failed: $e');
    } finally {
      _syncing = false;
      notifyListeners();
      if (_syncRequestedWhileSyncing) {
        _syncRequestedWhileSyncing = false;
        final forcePull = _forceSettingsPullRequestedWhileSyncing;
        _forceSettingsPullRequestedWhileSyncing = false;
        unawaited(syncNow(forceSettingsPull: forcePull));
      }
    }
  }

  Map<String, dynamic> _computeSettingsDelta(
    Map<String, dynamic> current,
    Map<String, dynamic> last,
  ) {
    final delta = <String, dynamic>{};
    for (final entry in current.entries) {
      final key = entry.key;
      final currVal = entry.value;
      final lastVal = last[key];

      if (currVal is Map) {
        final subDelta = <String, dynamic>{};
        final currMap = currVal;
        final lastMap = lastVal is Map ? lastVal : const {};

        for (final subEntry in currMap.entries) {
          if (!lastMap.containsKey(subEntry.key) ||
              lastMap[subEntry.key] != subEntry.value) {
            subDelta[subEntry.key.toString()] = subEntry.value;
          }
        }
        for (final subKey in lastMap.keys) {
          if (!currMap.containsKey(subKey)) {
            subDelta[subKey.toString()] = null;
          }
        }
        if (subDelta.isNotEmpty) {
          delta[key] = subDelta;
        }
      } else if (currVal is List) {
        if (jsonEncode(currVal) != jsonEncode(lastVal)) {
          delta[key] = currVal;
        }
      } else {
        if (currVal != lastVal) {
          delta[key] = currVal;
        }
      }
    }

    for (final key in last.keys) {
      if (!current.containsKey(key) &&
          !settings.connectSettingsNotSynced.contains(key)) {
        delta[key] = null;
      }
    }

    return delta;
  }

  Future<void> _pushSettings({bool deltaOnly = false}) async {
    final portable = _extractPortableSettings();
    final encodedData = jsonEncode(portable);
    if (encodedData == _lastPushedSettingsJson) return;

    final base = _normalizeBaseUrl(settings.connectServerUrl!);

    if (deltaOnly && _lastSyncedSettings != null) {
      final delta = _computeSettingsDelta(portable, _lastSyncedSettings!);
      if (delta.isEmpty) {
        _lastPushedSettingsJson = encodedData;
        return;
      }
      try {
        final res = await http.patch(
          Uri.parse('$base/api/connect/sync/settings'),
          headers: _authHeaders(),
          body: jsonEncode({'rev': _settingsRev, 'data': delta}),
        );
        if (res.statusCode == 200) {
          _lastPushedSettingsJson = encodedData;
          _lastSyncedSettings = jsonDecode(encodedData) as Map<String, dynamic>;
          final body = jsonDecode(res.body) as Map<String, dynamic>;
          final remote = body['data'];
          if (remote is Map) {
            _remotePortableSettings = Map<String, dynamic>.from(remote);
            _remoteSettingsLoaded = true;
          }
          _settingsRev = (body['rev'] as num?)?.toInt() ?? _settingsRev + 1;
          return;
        }
        if (res.statusCode != 404 && res.statusCode != 405) {
          _log.fine('Settings PATCH failed with status ${res.statusCode}');
          return;
        }
      } catch (e) {
        _log.fine('Settings PATCH error: $e');
        return;
      }
    }

    if (!_remoteSettingsLoaded) {
      try {
        final current = await http.get(
          Uri.parse('$base/api/connect/sync/settings'),
          headers: _authHeaders(),
        );
        if (current.statusCode == 200) {
          final currentBody = jsonDecode(current.body) as Map<String, dynamic>;
          final remote = currentBody['data'];
          if (remote is Map) {
            _remotePortableSettings = Map<String, dynamic>.from(remote);
            _remoteSettingsLoaded = true;
          }
        }
      } catch (_) {}
    }
    final upload = Map<String, dynamic>.from(portable);
    for (final key in settings.connectSettingsNotSynced) {
      if (_canSyncSetting(key) && _remotePortableSettings.containsKey(key)) {
        upload[key] = _remotePortableSettings[key];
      }
    }
    final res = await http.put(
      Uri.parse('$base/api/connect/sync/settings'),
      headers: _authHeaders(),
      body: jsonEncode({'rev': _settingsRev, 'data': upload}),
    );
    if (res.statusCode == 200) {
      _lastPushedSettingsJson = encodedData;
      _lastSyncedSettings = jsonDecode(encodedData) as Map<String, dynamic>;
      final body = jsonDecode(res.body) as Map<String, dynamic>;
      final remote = body['data'];
      if (remote is Map) {
        _remotePortableSettings = Map<String, dynamic>.from(remote);
        _remoteSettingsLoaded = true;
      }
      _settingsRev = (body['rev'] as num?)?.toInt() ?? _settingsRev + 1;
    }
  }

  Future<void> _pullSettings({
    Map<String, dynamic>? snapshot,
    int? snapshotRev,
    bool force = false,
  }) async {
    late final Map<String, dynamic> body;
    if (snapshot != null) {
      body = {'rev': snapshotRev ?? _settingsRev, 'data': snapshot};
    } else {
      final base = _normalizeBaseUrl(settings.connectServerUrl!);
      final res = await http.get(
        Uri.parse('$base/api/connect/sync/settings'),
        headers: _authHeaders(),
      );
      if (res.statusCode != 200) return;
      body = jsonDecode(res.body) as Map<String, dynamic>;
    }
    final remoteRev = (body['rev'] as num?)?.toInt() ?? 0;
    final data = body['data'];
    if (data is! Map) return;
    _remotePortableSettings = Map<String, dynamic>.from(data);
    _remoteSettingsLoaded = true;
    if (!force && remoteRev <= _settingsRev) return;
    _settingsRev = remoteRev;

    // Apply the complete portable snapshot. Credentials, platform configs,
    // device-specific paths, and Connect account state remain local.
    _applyingRemoteSettings = true;
    try {
      final currentSettings = settings;
      final mergedSettings = Map<String, dynamic>.from(
        currentSettings.toJson(),
      );
      for (final entry in Map<String, dynamic>.from(data).entries) {
        final key = entry.key;
        if (!_canSyncSetting(key) ||
            settings.connectSettingsNotSynced.contains(key) ||
            key == 'cacheSorts' ||
            key == 'podcastPlaybackSpeed') {
          continue;
        }
        mergedSettings[key] = entry.value;
      }
      final updatedSettings = Settings.fromJson(mergedSettings);
      updatedSettings
        ..offlineMode = currentSettings.offlineMode
        ..preventSave = currentSettings.preventSave
        ..dynamicLightScheme = currentSettings.dynamicLightScheme
        ..dynamicDarkScheme = currentSettings.dynamicDarkScheme;
      currentSettings.disposeArtColorListener();
      settings = updatedSettings;
      if (settings.useArtColor) settings.initArtColorListener();

      var cachePrefsChanged = false;
      if (!settings.connectSettingsNotSynced.contains('podcastPlaybackSpeed') &&
          data['podcastPlaybackSpeed'] is num) {
        final spd = (data['podcastPlaybackSpeed'] as num).toDouble();
        if (spd > 0 && cache.podcastPlaybackSpeed != spd) {
          cache.podcastPlaybackSpeed = spd;
          cachePrefsChanged = true;
        }
      }
      if (!settings.connectSettingsNotSynced.contains('cacheSorts') &&
          data['cacheSorts'] is List) {
        final incomingSorts = <Sorting>[];
        for (final raw in data['cacheSorts'] as List) {
          if (raw is Map) {
            try {
              incomingSorts.add(
                Sorting.fromJson(Map<String, dynamic>.from(raw)),
              );
            } catch (_) {}
          }
        }
        final currentSorts = cache.sorts;
        if (jsonEncode(currentSorts.map((s) => s.toJson()).toList()) !=
            jsonEncode(incomingSorts.map((s) => s.toJson()).toList())) {
          cache.sorts
            ..clear()
            ..addAll(incomingSorts);
          cachePrefsChanged = true;
        }
      }
      await settings.save();
      if (cachePrefsChanged) {
        _applyingRemoteHistory = true;
        try {
          await cache.save();
        } finally {
          _applyingRemoteHistory = false;
        }
      }
      final currentJson = jsonEncode(_extractPortableSettings());
      _lastPushedSettingsJson = currentJson;
      _lastSyncedSettings = jsonDecode(currentJson) as Map<String, dynamic>;
      notifyVisualizerConfigChanged();
      unawaited(_audioHandler?.applyAudioEngineSettings());
    } finally {
      _applyingRemoteSettings = false;
    }
    notifyListeners();
  }

  Future<void> _pushHistory({bool deltaOnly = false}) async {
    final base = _normalizeBaseUrl(settings.connectServerUrl!);
    if (cache.history.isEmpty) return;
    final List<Track> recent;
    if (deltaOnly && _lastPushedHistoryHeadKey != null) {
      final collected = <Track>[];
      for (final t in cache.history.reversed) {
        if ('${t.platformId}:${t.id}' == _lastPushedHistoryHeadKey) break;
        collected.add(t);
        if (collected.length >= 20) break;
      }
      recent = collected;
    } else {
      recent = cache.history.reversed.take(100).toList();
    }
    if (recent.isEmpty) return;

    final now = DateTime.now().millisecondsSinceEpoch;
    final entries = <Map<String, dynamic>>[];
    for (int i = 0; i < recent.length; i++) {
      final t = recent[i];
      if (t.id == null || t.id!.isEmpty) continue;
      final cdnArt = _resolveTrackCdnArtUrl(t.albumArt);
      final artCaption = t.albumArt?.caption?.trim();
      entries.add({
        'platformId': t.platformId,
        'trackId': t.id!,
        'playedAtMs': now - (i * 60_000),
        'title': t.title ?? 'Unknown',
        'artist': t.artistString ?? '',
        if (t.album?.title != null) 'album': t.album!.title,
        'artUrl': ?cdnArt,
        if (artCaption != null && artCaption.isNotEmpty)
          'artCaption': artCaption,
        if (t.duration != null) 'durationMs': t.duration!.inMilliseconds,
      });
    }
    if (entries.isEmpty) return;

    final res = await http.post(
      Uri.parse('$base/api/connect/sync/history'),
      headers: _authHeaders(),
      body: jsonEncode({'entries': entries}),
    );
    if (res.statusCode == 200) {
      final head = cache.history.last;
      _lastPushedHistoryHeadKey = '${head.platformId}:${head.id}';
      _lastPushedHistoryLen = cache.history.length;
    }
  }

  Future<void> _pullHistory() async {
    final base = _normalizeBaseUrl(settings.connectServerUrl!);
    final res = await http.get(
      Uri.parse('$base/api/connect/sync/history?limit=100'),
      headers: _authHeaders(),
    );
    if (res.statusCode != 200) return;
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final entries = (body['entries'] as List? ?? const []).whereType<Map>();
    final existingIds = cache.history
        .map((t) => '${t.platformId}:${t.id}')
        .toSet();
    bool changed = false;
    for (final raw in entries) {
      final trackId = raw['trackId']?.toString();
      final platformId = raw['platformId']?.toString() ?? 'deezer';
      if (trackId == null || trackId.isEmpty) continue;
      final key = '$platformId:$trackId';
      if (existingIds.contains(key)) continue;
      existingIds.add(key);
      final art = raw['artUrl']?.toString();
      final artCaptionRaw = raw['artCaption']?.toString().trim();
      final artCaption = (artCaptionRaw != null && artCaptionRaw.isNotEmpty)
          ? artCaptionRaw
          : null;
      cache.history.add(
        Track(
          id: trackId,
          platformId: platformId,
          title: raw['title']?.toString() ?? 'Unknown',
          artists: [Artist(name: raw['artist']?.toString() ?? '')],
          album: raw['album'] != null
              ? Album(title: raw['album'].toString())
              : null,
          albumArt: art != null && art.isNotEmpty
              ? ImageDetails(fullUrl: art, thumbUrl: art, caption: artCaption)
              : (artCaption != null ? ImageDetails(caption: artCaption) : null),
          duration: raw['durationMs'] != null
              ? Duration(milliseconds: (raw['durationMs'] as num).toInt())
              : null,
        ),
      );
      changed = true;
    }
    if (changed) {
      _applyingRemoteHistory = true;
      try {
        await cache.save();
      } finally {
        _applyingRemoteHistory = false;
      }
    }
  }

  Future<void> _pushSearchHistory({bool full = false}) async {
    final base = _normalizeBaseUrl(settings.connectServerUrl!);
    final entries = full
        ? cache.exportSearchHistoryForSync()
        : _dirtySearchHistoryEntries.values.toList();
    if (entries.isEmpty) return;
    final sent = {
      for (final entry in entries)
        '${entry['type']}:${entry['platformId']}:${entry['itemId']}':
            jsonEncode(entry),
    };
    final res = await http.post(
      Uri.parse('$base/api/connect/sync/search-history'),
      headers: _authHeaders(),
      body: jsonEncode({'entries': entries}),
    );
    if (res.statusCode < 200 || res.statusCode >= 300) return;
    for (final entry in sent.entries) {
      if (jsonEncode(_dirtySearchHistoryEntries[entry.key]) == entry.value) {
        _dirtySearchHistoryEntries.remove(entry.key);
      }
    }
  }

  Future<void> _pullSearchHistory() async {
    final base = _normalizeBaseUrl(settings.connectServerUrl!);
    final res = await http.get(
      Uri.parse('$base/api/connect/sync/search-history?limit=50'),
      headers: _authHeaders(),
    );
    if (res.statusCode != 200) return;
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    await cache.mergeSearchHistoryFromSync(body['entries'] as List? ?? const []);
  }

  Future<void> _pushPlaylists({bool deltaOnly = false}) async {
    final base = _normalizeBaseUrl(settings.connectServerUrl!);

    // Send tombstones for any deleted local playlists first.
    if (_deletedPlaylistIds.isNotEmpty) {
      final toDelete = List<String>.from(_deletedPlaylistIds);
      _deletedPlaylistIds.clear();
      for (final cleanId in toDelete) {
        try {
          await http.delete(
            Uri.parse(
              '$base/api/connect/sync/playlists/${Uri.encodeComponent('local:$cleanId')}',
            ),
            headers: _authHeaders(),
          );
        } catch (e) {
          _log.fine('Failed to tombstone deleted playlist $cleanId: $e');
        }
      }
    }

    final payload = <Map<String, dynamic>>[];

    // 1. Local playlists (only dirty ones on live delta push, or all on full sync)
    try {
      final dirtyFilter = deltaOnly && _dirtyPlaylistIds.isNotEmpty
          ? Set<String>.from(_dirtyPlaylistIds)
          : null;
      _dirtyPlaylistIds.clear();
      if (deltaOnly && dirtyFilter == null) {
        return;
      }
      final localPlaylists = await downloadManager.localPlaylistManager
          .getAllPlaylists();
      for (final lp in localPlaylists) {
        if (dirtyFilter != null && !dirtyFilter.contains(lp.id)) continue;
        final tracks = <Map<String, dynamic>>[];
        final mosaic = lp.mosaicImages ?? const <String>[];
        for (var i = 0; i < lp.trackIds.length; i++) {
          final ref = LocalPlaylistTrackReference.parse(lp.trackIds[i]);
          final artUrl = i < mosaic.length && mosaic[i].isNotEmpty
              ? mosaic[i]
              : null;
          tracks.add({
            'id': ref.trackId,
            'platformId': ref.platformId,
            'title': ref.trackId,
            'artist': '',
            'artUrl': ?artUrl,
          });
        }
        final coverUrl = mosaic.isNotEmpty && mosaic.first.isNotEmpty
            ? mosaic.first
            : null;
        payload.add({
          'id': 'local:${lp.id}',
          'title': lp.title,
          if (lp.description != null) 'description': lp.description,
          'coverUrl': ?coverUrl,
          'keepOffline': lp.offline,
          'deleted': false,
          'updatedAtMs': lp.updatedAt.millisecondsSinceEpoch,
          'tracks': tracks,
        });
      }
    } catch (e) {
      _log.fine('Could not read LocalPlaylists for Connect sync: $e');
    }

    // 2. Platform playlists saved for offline use
    if (!kIsWeb) {
      try {
        final offlinePlaylists = await downloadManager.getOfflinePlaylists();
        for (final pl in offlinePlaylists) {
          if (pl.id == null || pl.id!.isEmpty) continue;
          if (pl.platformId == 'local' || pl.id!.startsWith('local_')) continue;
          final tracks = <Map<String, dynamic>>[];
          for (final t in pl.tracks ?? const <Track>[]) {
            if (t.id == null || t.id!.isEmpty) continue;
            final trackArt = _resolveTrackCdnArtUrl(t.albumArt);
            tracks.add({
              'id': t.id!,
              'platformId': t.platformId,
              'title': t.title ?? 'Unknown',
              'artist': t.artistString ?? '',
              if (t.album?.title != null) 'album': t.album!.title,
              'artUrl': ?trackArt,
              if (t.duration != null) 'durationMs': t.duration!.inMilliseconds,
            });
          }
          final coverArt = _resolveTrackCdnArtUrl(pl.image);
          payload.add({
            'id': '${pl.platformId}:${pl.id}',
            'title': pl.title ?? 'Offline Playlist',
            if (pl.description != null) 'description': pl.description,
            'coverUrl': ?coverArt,
            'keepOffline': true,
            'deleted': false,
            'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
            'tracks': tracks,
          });
        }
      } catch (e) {
        _log.fine(
          'Could not read offline platform playlists for Connect sync: $e',
        );
      }
    }

    if (payload.isEmpty) return;

    await http.put(
      Uri.parse('$base/api/connect/sync/playlists'),
      headers: _authHeaders(),
      body: jsonEncode({'playlists': payload}),
    );
  }

  Future<void> _pullPlaylists() async {
    final base = _normalizeBaseUrl(settings.connectServerUrl!);
    final res = await http.get(
      Uri.parse('$base/api/connect/sync/playlists'),
      headers: _authHeaders(),
    );
    if (res.statusCode != 200) return;
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final rawList = (body['playlists'] as List? ?? const []).whereType<Map>();
    _applyingRemotePlaylists = true;
    try {
      for (final raw in rawList) {
        final id = raw['id']?.toString() ?? '';
        if (!id.startsWith('local:')) continue;
        final cleanId = id.substring(6);
        final updatedAtMs =
            (raw['updatedAtMs'] as num?)?.toInt() ??
            DateTime.now().millisecondsSinceEpoch;
        if (raw['deleted'] == true) {
          try {
            final existing = await downloadManager.localPlaylistManager
                .getPlaylist(cleanId);
            if (existing != null &&
                updatedAtMs >= existing.updatedAt.millisecondsSinceEpoch) {
              await downloadManager.localPlaylistManager.deletePlaylist(
                cleanId,
              );
            }
          } catch (e) {
            _log.fine('Failed to delete tombstoned playlist $cleanId: $e');
          }
          continue;
        }
        final title = raw['title']?.toString() ?? 'Playlist';
        final description = raw['description']?.toString();
        final keepOffline = raw['keepOffline'] == true;
        final rawTracks = (raw['tracks'] as List? ?? const []).whereType<Map>();
        final trackIds = <String>[];
        final syncedMosaic = <String>[];
        for (final t in rawTracks) {
          final tid = t['id']?.toString();
          final pid = t['platformId']?.toString() ?? 'deezer';
          if (tid == null || tid.isEmpty) continue;
          trackIds.add(pid == 'deezer' ? tid : '$pid:$tid');
          if (syncedMosaic.length < 4) {
            final artUrl = t['artUrl']?.toString().trim();
            if (artUrl != null && artUrl.isNotEmpty) {
              syncedMosaic.add(artUrl);
            }
          }
        }
        if (syncedMosaic.isEmpty) {
          final coverUrl = raw['coverUrl']?.toString().trim();
          if (coverUrl != null && coverUrl.isNotEmpty) {
            syncedMosaic.add(coverUrl);
          }
        }
        final updatedAt = DateTime.fromMillisecondsSinceEpoch(updatedAtMs);
        final lp = LocalPlaylist(
          id: cleanId,
          title: title,
          description: description,
          trackIds: trackIds,
          createdAt: updatedAt,
          updatedAt: updatedAt,
          offline: kIsWeb ? false : keepOffline,
          mosaicImages: syncedMosaic.isNotEmpty ? syncedMosaic : null,
        );
        try {
          await downloadManager.localPlaylistManager.upsertSyncedPlaylist(lp);
        } catch (e) {
          _log.fine('Failed to upsert synced playlist $cleanId: $e');
        }
      }
    } finally {
      _applyingRemotePlaylists = false;
    }
  }

  // ==========================================================================
  // Opt-in Account Credentials Sync (strictly per-device opt-in)
  // ==========================================================================

  Map<String, dynamic> _extractAccountsPayload() {
    final cleanPlatforms = <String, Map<String, dynamic>>{};
    for (final entry in settings.platformConfigs.entries) {
      final cfg = entry.value;
      if (cfg is Map && cfg.isNotEmpty) {
        final copy = Map<String, dynamic>.from(cfg);
        final hasValue = copy.values.any(
          (v) => v != null && v != false && v != '',
        );
        if (hasValue) {
          cleanPlatforms[entry.key] = copy;
        }
      }
    }
    return {
      'platformConfigs': cleanPlatforms,
      if (settings.lastFMUsername?.trim().isNotEmpty == true)
        'lastFMUsername': settings.lastFMUsername,
      if (settings.lastFMPassword?.trim().isNotEmpty == true)
        'lastFMPassword': settings.lastFMPassword,
      if (settings.lastFMAPIKey?.trim().isNotEmpty == true)
        'lastFMAPIKey': settings.lastFMAPIKey,
      if (settings.lastFMAPISecret?.trim().isNotEmpty == true)
        'lastFMAPISecret': settings.lastFMAPISecret,
    };
  }

  Future<void> _pushAccounts() async {
    if (!isSignedIn ||
        !settings.connectSyncAccounts ||
        (_serverCapabilities.isKnown && !_serverCapabilities.accountSync)) {
      return;
    }
    final payload = _extractAccountsPayload();
    final encoded = jsonEncode(payload);
    if (encoded == _lastPushedAccountsJson) return;
    final base = _normalizeBaseUrl(settings.connectServerUrl!);
    final res = await http.put(
      Uri.parse('$base/api/connect/sync/accounts'),
      headers: _authHeaders(),
      body: jsonEncode({'data': payload}),
    );
    if (res.statusCode == 200) {
      _lastPushedAccountsJson = encoded;
      try {
        final body = jsonDecode(res.body);
        if (body is Map && body['rev'] is num) {
          _lastAccountsRev = (body['rev'] as num).toInt();
        }
      } catch (_) {}
    }
  }

  Future<void> _pullAccounts({bool force = false}) async {
    if (!isSignedIn ||
        !settings.connectSyncAccounts ||
        (_serverCapabilities.isKnown && !_serverCapabilities.accountSync)) {
      return;
    }
    final base = _normalizeBaseUrl(settings.connectServerUrl!);
    final res = await http.get(
      Uri.parse('$base/api/connect/sync/accounts'),
      headers: _authHeaders(),
    );
    if (res.statusCode != 200) return;
    final body = jsonDecode(res.body);
    if (body is! Map) return;
    final rev = (body['rev'] as num?)?.toInt() ?? 0;
    if (!force && rev <= _lastAccountsRev && rev > 0) return;
    final rawData = body['data'];
    if (rawData is! Map || rawData.isEmpty) {
      _lastAccountsRev = rev;
      return;
    }

    _applyingRemoteAccounts = true;
    var changed = false;
    try {
      final incomingPlatforms = rawData['platformConfigs'];
      if (incomingPlatforms is Map) {
        final merged = Map<String, dynamic>.from(settings.platformConfigs);
        for (final entry in incomingPlatforms.entries) {
          final pid = entry.key.toString();
          final cfg = entry.value;
          if (cfg is! Map || cfg.isEmpty) continue;
          final incomingMap = Map<String, dynamic>.from(cfg);
          final hasValue = incomingMap.values.any(
            (v) => v != null && v != false && v != '',
          );
          if (!hasValue) continue;
          final existing = merged[pid];
          final existingMap = existing is Map
              ? Map<String, dynamic>.from(existing)
              : <String, dynamic>{};
          if (jsonEncode(existingMap) != jsonEncode(incomingMap)) {
            merged[pid] = incomingMap;
            changed = true;
          }
        }
        if (changed) {
          settings.platformConfigs = merged;
        }
      }

      String? str(String key) {
        final v = rawData[key]?.toString();
        return (v != null && v.trim().isNotEmpty) ? v : null;
      }

      final lfmUser = str('lastFMUsername');
      final lfmPass = str('lastFMPassword');
      final lfmKey = str('lastFMAPIKey');
      final lfmSecret = str('lastFMAPISecret');
      if (lfmUser != null && lfmUser != settings.lastFMUsername) {
        settings.lastFMUsername = lfmUser;
        changed = true;
      }
      if (lfmPass != null && lfmPass != settings.lastFMPassword) {
        settings.lastFMPassword = lfmPass;
        changed = true;
      }
      if (lfmKey != null && lfmKey != settings.lastFMAPIKey) {
        settings.lastFMAPIKey = lfmKey;
        changed = true;
      }
      if (lfmSecret != null && lfmSecret != settings.lastFMAPISecret) {
        settings.lastFMAPISecret = lfmSecret;
        changed = true;
      }

      _lastAccountsRev = rev;
      if (changed) {
        await settings.save();
        _lastPushedAccountsJson = jsonEncode(_extractAccountsPayload());
        final ytm = PlatformRegistry.instance.get('youtube_music');
        if (ytm is YouTubeMusicPlatform) {
          ytm.reloadStoredCredentials();
        }
        unawaited(
          PlatformManager.instance.refreshLoggedInStatus(forceNotify: true),
        );
      }
    } finally {
      _applyingRemoteAccounts = false;
    }
  }

  /// Removes stored account credentials from the Connect server.
  Future<bool> deleteSyncedAccountsFromServer() async {
    if (!isSignedIn) return false;
    try {
      final base = _normalizeBaseUrl(settings.connectServerUrl!);
      final res = await http.delete(
        Uri.parse('$base/api/connect/sync/accounts'),
        headers: _authHeaders(),
      );
      if (res.statusCode == 200) {
        _lastAccountsRev = 0;
        _lastPushedAccountsJson = null;
        return true;
      }
    } catch (e) {
      _log.warning('Failed to delete synced accounts from server: $e');
    }
    return false;
  }
}
