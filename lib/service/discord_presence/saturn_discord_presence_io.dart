import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:logging/logging.dart';

import '../../utils/desktop_window_state.dart';
import '../audio_engine/saturn_audio_core_ffi.dart';
import 'discord_social_sdk_ffi.dart';
import 'saturn_discord_presence.dart';

/// Desktop backend talking directly to `discord-ipc-0..9` via native Rust (`saturn_audio_core`).
class DesktopRustDiscordBackend implements DiscordPresenceBackend {
  String? _appId;

  SaturnAudioCoreFfi? get _ffi => SaturnAudioCoreFfi.tryLoad();

  @override
  bool get isConnected => _ffi?.discordIsConnected() == 1;

  @override
  Stream<void> get onReady => const Stream<void>.empty();

  @override
  Future<bool> initialize(String applicationId) async {
    _appId = applicationId;
    final ffi = _ffi;
    if (ffi == null) return false;
    final ptr = applicationId.toNativeUtf8();
    try {
      return ffi.discordConnect(ptr) == 1;
    } finally {
      calloc.free(ptr);
    }
  }

  @override
  Future<bool> setActivity(DiscordPresenceActivity activity) async {
    final ffi = _ffi;
    if (ffi == null) return false;
    if (!isConnected && _appId != null) {
      await initialize(_appId!);
    }
    final payload = jsonEncode(activity.toJson()).toNativeUtf8();
    try {
      return ffi.discordSetActivity(payload) == 1;
    } finally {
      calloc.free(payload);
    }
  }

  @override
  Future<void> clearActivity() async {
    _ffi?.discordClearActivity();
  }

  @override
  Future<void> disconnect() async {
    _ffi?.discordDisconnect();
  }
}

/// Android backend using Discord Social SDK (`libdiscord_partner_sdk.so` C ABI)
/// for zero-OAuth local Discord Rich Presence via the installed Discord app.
class AndroidDiscordSocialBackend implements DiscordPresenceBackend {
  static final _log = Logger('AndroidDiscordSocialBackend');
  static const _readyStatus = 3;
  static const _disconnectedStatus = 0;
  static const _connectingStatus = 1;
  static const _connectedStatus = 2;
  static const _reconnectingStatus = 4;
  static const _retryDelays = [2, 5, 10, 20, 30, 60];

  DiscordSocialSdkFfi? _sdk;
  Pointer<DiscordOpaqueC>? _client;
  int _applicationId = 0;
  Timer? _callbackTimer;
  Timer? _recoveryTimer;
  Timer? _connectionWatchdog;
  final StreamController<void> _readyController =
      StreamController<void>.broadcast(sync: true);
  bool _connected = false;
  bool _hasActivePresence = false;
  bool _recovering = false;
  int _recoveryAttempt = 0;

  @override
  bool get isConnected => _connected && _client != null;

  @override
  Stream<void> get onReady => _readyController.stream;

  @override
  Future<bool> initialize(String applicationId) async {
    final sdk = DiscordSocialSdkFfi.tryLoad();
    if (sdk == null) {
      _log.fine('Discord Social SDK native library not bundled');
      return false;
    }
    final appIdInt = int.tryParse(applicationId);
    if (appIdInt == null || appIdInt <= 0) return false;
    if (_client != null && _sdk == sdk && _applicationId == appIdInt) {
      try {
        sdk.runCallbacks();
        _handleStatusChanged(sdk.clientGetStatus(_client!), 0, 0);
      } catch (_) {}
      return isConnected;
    }
    if (_client != null) _dropClient(clearActivity: true);

    try {
      final client = calloc<DiscordOpaqueC>();
      try {
        sdk.clientInit(client);
        sdk.monitorClient(client, _handleStatusChanged);
        sdk.clientSetApplicationId(client, appIdInt);
        sdk.clientConnect(client);

        _sdk = sdk;
        _client = client;
        _applicationId = appIdInt;
        _connected = false;
        DesktopWindowState.instance.renderingActive.removeListener(
          _rescheduleCallbackTimer,
        );
        DesktopWindowState.instance.renderingActive.addListener(
          _rescheduleCallbackTimer,
        );
        _rescheduleCallbackTimer();
        _scheduleConnectionWatchdog();
        sdk.runCallbacks();
        _handleStatusChanged(sdk.clientGetStatus(client), 0, 0);
        _log.info('Android Discord Social SDK initialized (appId=$appIdInt)');
        return true;
      } catch (_) {
        DiscordSocialSdkFfi.clearStatusListener();
        sdk.clientDrop(client);
        calloc.free(client);
        rethrow;
      }
    } catch (e) {
      _log.warning('Android Discord Social SDK init failed: $e');
      _dropClient(clearActivity: false);
      return false;
    }
  }

  void _handleStatusChanged(int status, int error, int detail) {
    final wasConnected = _connected;
    _connected = status == _readyStatus;
    if (_connected) {
      _connectionWatchdog?.cancel();
      _connectionWatchdog = null;
      _recoveryTimer?.cancel();
      _recoveryTimer = null;
      _recoveryAttempt = 0;
      if (!wasConnected) _readyController.add(null);
      _rescheduleCallbackTimer();
      _log.info('Discord Social SDK is ready');
      return;
    }

    if (status == _reconnectingStatus) {
      // The Social SDK owns transient reconnects. Let it finish instead of
      // replacing its client and interrupting its recovery state.
      _connectionWatchdog?.cancel();
      _connectionWatchdog = null;
      _recoveryTimer?.cancel();
      _recoveryTimer = null;
      _rescheduleCallbackTimer();
      _log.info('Discord Social SDK is reconnecting');
      return;
    }

    if (status == _connectingStatus || status == _connectedStatus) {
      _recoveryTimer?.cancel();
      _recoveryTimer = null;
      _scheduleConnectionWatchdog();
      _rescheduleCallbackTimer();
      return;
    }

    _rescheduleCallbackTimer();
    _scheduleConnectionWatchdog();
    if (status == _disconnectedStatus || error != 0) {
      _log.warning(
        'Discord Social SDK disconnected (status=$status, error=$error, detail=$detail)',
      );
      _scheduleRecovery();
    }
  }

  void _scheduleConnectionWatchdog() {
    if (_connectionWatchdog?.isActive == true || _client == null) return;
    _connectionWatchdog = Timer(const Duration(seconds: 30), () {
      _connectionWatchdog = null;
      if (!_connected && !_recovering) _scheduleRecovery();
    });
  }

  void _scheduleRecovery() {
    if (_recovering || _recoveryTimer?.isActive == true || _client == null) {
      return;
    }
    final delayIndex = _recoveryAttempt.clamp(0, _retryDelays.length - 1);
    final delay = _retryDelays[delayIndex];
    _recoveryAttempt++;
    _recoveryTimer = Timer(Duration(seconds: delay), () {
      _recoveryTimer = null;
      unawaited(_reconnectClient());
    });
  }

  Future<void> _reconnectClient() async {
    if (_recovering || _connected || _applicationId <= 0) return;
    _recovering = true;
    try {
      final sdk = _sdk;
      final client = _client;
      if (sdk == null || client == null) return;
      _log.info('Reconnecting Discord Social SDK client');
      sdk.clientConnect(client);
      sdk.runCallbacks();
      _handleStatusChanged(sdk.clientGetStatus(client), 0, 0);
      _scheduleConnectionWatchdog();
    } finally {
      _recovering = false;
    }
  }

  void _dropClient({required bool clearActivity}) {
    final sdk = _sdk;
    final client = _client;
    _client = null;
    _connected = false;
    _hasActivePresence = false;
    if (sdk != null && client != null) {
      try {
        DiscordSocialSdkFfi.clearStatusListener();
        if (clearActivity) sdk.clientClearRichPresence(client);
        sdk.runCallbacks();
        sdk.clientDrop(client);
      } catch (error) {
        _log.fine('Discord Social SDK client cleanup failed: $error');
      }
      calloc.free(client);
    }
  }

  void _rescheduleCallbackTimer() {
    _callbackTimer?.cancel();
    _callbackTimer = null;
    if (_client == null || _sdk == null) return;
    final visible = DesktopWindowState.instance.isRenderingActive;
    // When backgrounded with no active presence, stop pumping completely (0% CPU).
    // While playing in background, pump every 2s so Discord's Android local IPC
    // stays alive across track switches instead of timing out at 10s.
    if (!visible && !_hasActivePresence && _connected) return;
    final interval = visible
        ? const Duration(seconds: 1)
        : const Duration(seconds: 2);
    _callbackTimer = Timer.periodic(interval, (_) {
      try {
        _sdk?.runCallbacks();
      } catch (_) {}
    });
  }

  @override
  Future<bool> setActivity(DiscordPresenceActivity activity) async {
    final sdk = _sdk;
    final client = _client;
    if (!_connected || sdk == null || client == null) return false;
    try {
      final wasActive = _hasActivePresence;
      _hasActivePresence = true;
      if (!wasActive) _rescheduleCallbackTimer();
      sdk.updateActivity(client, _applicationId, activity);
      sdk.runCallbacks();
      return true;
    } catch (e) {
      _log.warning('Android Discord Social SDK setActivity failed: $e');
      return false;
    }
  }

  @override
  Future<void> clearActivity() async {
    _hasActivePresence = false;
    _rescheduleCallbackTimer();
    final sdk = _sdk;
    final client = _client;
    if (sdk == null || client == null) return;
    try {
      sdk.clientClearRichPresence(client);
      sdk.runCallbacks();
    } catch (_) {}
  }

  @override
  Future<void> disconnect() async {
    DesktopWindowState.instance.renderingActive.removeListener(
      _rescheduleCallbackTimer,
    );
    _callbackTimer?.cancel();
    _callbackTimer = null;
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _connectionWatchdog?.cancel();
    _connectionWatchdog = null;
    _connected = false;
    DiscordSocialSdkFfi.clearStatusListener();
    _dropClient(clearActivity: true);
  }
}

DiscordPresenceBackend createPlatformDiscordPresenceBackend() {
  if (Platform.isAndroid) {
    return AndroidDiscordSocialBackend();
  }
  return DesktopRustDiscordBackend();
}
