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

  @override
  String? pollJoinSecret() {
    final poll = _ffi?.discordPollJoinSecret;
    if (poll == null) return null;
    const maxLen = 512;
    final buf = calloc<Uint8>(maxLen);
    try {
      final written = poll(buf.cast<Utf8>(), maxLen);
      if (written <= 0) return null;
      return buf.cast<Utf8>().toDartString(length: written);
    } finally {
      calloc.free(buf);
    }
  }

  @override
  DiscordJoinRequest? pollJoinRequest() {
    final poll = _ffi?.discordPollJoinRequest;
    if (poll == null) return null;
    const maxLen = 1024;
    final buf = calloc<Uint8>(maxLen);
    try {
      final written = poll(buf.cast<Utf8>(), maxLen);
      if (written <= 0) return null;
      final raw = buf.cast<Utf8>().toDartString(length: written);
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return DiscordJoinRequest.fromJson(Map<String, dynamic>.from(decoded));
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      calloc.free(buf);
    }
  }

  @override
  Future<void> acceptJoinRequest(String userId) async {
    final fn = _ffi?.discordSendJoinInvite;
    if (fn == null || userId.isEmpty) return;
    final ptr = userId.toNativeUtf8();
    try {
      fn(ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  @override
  Future<void> declineJoinRequest(String userId) async {
    final fn = _ffi?.discordCloseJoinRequest;
    if (fn == null || userId.isEmpty) return;
    final ptr = userId.toNativeUtf8();
    try {
      fn(ptr);
    } finally {
      calloc.free(ptr);
    }
  }
}

/// Android backend using Discord Social SDK (`libdiscord_partner_sdk.so` C ABI)
/// for zero-OAuth local Discord Rich Presence via the installed Discord app.
class AndroidDiscordSocialBackend implements DiscordPresenceBackend {
  static final _log = Logger('AndroidDiscordSocialBackend');

  DiscordSocialSdkFfi? _sdk;
  Pointer<DiscordOpaqueC>? _client;
  int _applicationId = 0;
  Timer? _callbackTimer;
  bool _initialized = false;
  bool _hasActivePresence = false;

  @override
  bool get isConnected => _initialized && _client != null;

  @override
  String? pollJoinSecret() => null;

  @override
  DiscordJoinRequest? pollJoinRequest() => null;

  @override
  Future<void> acceptJoinRequest(String userId) async {}

  @override
  Future<void> declineJoinRequest(String userId) async {}

  @override
  Stream<void> get onReady => const Stream<void>.empty();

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
      return isConnected;
    }
    if (_client != null) _dropClient(clearActivity: true);

    try {
      final client = calloc<DiscordOpaqueC>();
      try {
        sdk.clientInit(client);
        sdk.clientSetApplicationId(client, appIdInt);

        _sdk = sdk;
        _client = client;
        _applicationId = appIdInt;
        _initialized = true;
        DesktopWindowState.instance.renderingActive.removeListener(
          _rescheduleCallbackTimer,
        );
        DesktopWindowState.instance.renderingActive.addListener(
          _rescheduleCallbackTimer,
        );
        _rescheduleCallbackTimer();
        sdk.runCallbacks();
        _log.info(
          'Android Discord Social SDK initialized for direct RPC (appId=$appIdInt)',
        );
        return true;
      } catch (_) {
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

  void _dropClient({required bool clearActivity}) {
    final sdk = _sdk;
    final client = _client;
    _client = null;
    _initialized = false;
    _hasActivePresence = false;
    if (sdk != null && client != null) {
      try {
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
    if (!visible && !_hasActivePresence) return;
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
    if (!_initialized || sdk == null || client == null) return false;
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
    _dropClient(clearActivity: true);
  }
}

DiscordPresenceBackend createPlatformDiscordPresenceBackend() {
  if (Platform.isAndroid) {
    return AndroidDiscordSocialBackend();
  }
  return DesktopRustDiscordBackend();
}
