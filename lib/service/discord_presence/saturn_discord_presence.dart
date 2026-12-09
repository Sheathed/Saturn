import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';

import '../audio_engine/saturn_audio_core_ffi.dart';

/// Saturn-owned Discord Rich Presence activity model (replaces `flutter_discord_rpc`).
class RPCTimestamps {
  final int? start;
  final int? end;

  const RPCTimestamps({this.start, this.end});

  static int _toUnixSeconds(int ts) => ts > 100000000000 ? ts ~/ 1000 : ts;

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{};
    if (start != null) map['start'] = _toUnixSeconds(start!);
    if (end != null) map['end'] = _toUnixSeconds(end!);
    return map;
  }
}

class RPCAssets {
  final String? largeImage;
  final String? largeText;
  final String? smallImage;
  final String? smallText;

  const RPCAssets({
    this.largeImage,
    this.largeText,
    this.smallImage,
    this.smallText,
  });

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{};
    if (largeImage != null && largeImage!.isNotEmpty) {
      map['large_image'] = largeImage;
    }
    if (largeText != null && largeText!.isNotEmpty) {
      map['large_text'] = largeText;
    }
    if (smallImage != null && smallImage!.isNotEmpty) {
      map['small_image'] = smallImage;
    }
    if (smallText != null && smallText!.isNotEmpty) {
      map['small_text'] = smallText;
    }
    return map;
  }
}

class RPCButton {
  final String label;
  final String url;

  const RPCButton({required this.label, required this.url});

  Map<String, dynamic> toJson() => {'label': label, 'url': url};
}

enum DiscordActivityType { playing, streaming, listening, watching, competing }

/// Controls what Discord shows in the member list after "Listening to ...":
/// - [name] (`0`): "Listening to Saturn"
/// - [state] (`1`): "Listening to <artist>"
/// - [details] (`2`): "Listening to <song title>"
enum DiscordStatusDisplayType { name, state, details }

class DiscordPresenceActivity {
  /// Optional custom activity `name` override (used when `statusDisplayType`
  /// is [DiscordStatusDisplayType.name], e.g. for custom templates).
  final String? name;
  final String? details;
  final String? state;
  final RPCTimestamps? timestamps;
  final RPCAssets? assets;
  final List<RPCButton>? buttons;
  final DiscordActivityType activityType;
  final DiscordStatusDisplayType statusDisplayType;

  const DiscordPresenceActivity({
    this.name,
    this.details,
    this.state,
    this.timestamps,
    this.assets,
    this.buttons,
    this.activityType = DiscordActivityType.listening,
    this.statusDisplayType = DiscordStatusDisplayType.details,
  });

  int get _typeCode {
    switch (activityType) {
      case DiscordActivityType.playing:
        return 0;
      case DiscordActivityType.streaming:
        return 1;
      case DiscordActivityType.listening:
        return 2;
      case DiscordActivityType.watching:
        return 3;
      case DiscordActivityType.competing:
        return 5;
    }
  }

  int get _statusDisplayTypeCode {
    switch (statusDisplayType) {
      case DiscordStatusDisplayType.name:
        return 0;
      case DiscordStatusDisplayType.state:
        return 1;
      case DiscordStatusDisplayType.details:
        return 2;
    }
  }

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{
      'type': _typeCode,
      'status_display_type': _statusDisplayTypeCode,
    };
    if (name != null && name!.isNotEmpty) map['name'] = name;
    if (details != null && details!.isNotEmpty) map['details'] = details;
    if (state != null && state!.isNotEmpty) map['state'] = state;
    if (timestamps != null) {
      final ts = timestamps!.toJson();
      if (ts.isNotEmpty) map['timestamps'] = ts;
    }
    if (assets != null) {
      final a = assets!.toJson();
      if (a.isNotEmpty) map['assets'] = a;
    }
    if (buttons != null && buttons!.isNotEmpty) {
      map['buttons'] = buttons!.map((b) => b.toJson()).toList();
    }
    return map;
  }
}

/// Abstract Discord presence backend interface so Desktop IPC, Android Social SDK,
/// and any future iOS/OAuth backend plug in cleanly.
abstract class DiscordPresenceBackend {
  bool get isConnected;
  Future<bool> initialize(String applicationId);
  Future<bool> setActivity(DiscordPresenceActivity activity);
  Future<void> clearActivity();
  Future<void> disconnect();
}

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

/// Factory picking the right Discord Presence backend for the current platform.
DiscordPresenceBackend createDiscordPresenceBackend() {
  if (Platform.isAndroid) {
    return AndroidDiscordSocialBackend();
  }
  return DesktopRustDiscordBackend();
}
