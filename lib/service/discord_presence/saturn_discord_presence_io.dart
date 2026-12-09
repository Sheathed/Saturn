import 'dart:convert';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';

import '../audio_engine/saturn_audio_core_ffi.dart';
import 'saturn_discord_presence.dart';

/// Desktop backend talking directly to `discord-ipc-0..9` via native Rust (`saturn_audio_core`).
class DesktopRustDiscordBackend implements DiscordPresenceBackend {
  String? _appId;

  SaturnAudioCoreFfi? get _ffi => SaturnAudioCoreFfi.tryLoad();

  @override
  bool get isConnected => _ffi?.discordIsConnected() == 1;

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

/// Android backend bridging to Discord Social SDK (zero-OAuth local Discord app presence).
class AndroidDiscordSocialBackend implements DiscordPresenceBackend {
  static final _log = Logger('AndroidDiscordSocialBackend');
  static const _channel = MethodChannel('s.s.saturn/discord_social');

  bool _connected = false;

  @override
  bool get isConnected => _connected;

  @override
  Future<bool> initialize(String applicationId) async {
    try {
      final ok = await _channel.invokeMethod<bool>('initialize', {
        'applicationId': applicationId,
      });
      _connected = ok == true;
      return _connected;
    } catch (e) {
      _log.fine('Android Discord Social SDK unavailable: $e');
      _connected = false;
      return false;
    }
  }

  @override
  Future<bool> setActivity(DiscordPresenceActivity activity) async {
    try {
      final ok = await _channel.invokeMethod<bool>(
        'setActivity',
        activity.toJson(),
      );
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  @override
  Future<void> clearActivity() async {
    try {
      await _channel.invokeMethod('clearActivity');
    } catch (_) {}
  }

  @override
  Future<void> disconnect() async {
    _connected = false;
    try {
      await _channel.invokeMethod('disconnect');
    } catch (_) {}
  }
}

DiscordPresenceBackend createPlatformDiscordPresenceBackend() {
  if (Platform.isAndroid) {
    return AndroidDiscordSocialBackend();
  }
  return DesktopRustDiscordBackend();
}
