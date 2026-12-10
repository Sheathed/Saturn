import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:logging/logging.dart';

import 'saturn_audio_engine.dart';

/// Thin Dart <-> Swift bridge for iOS Lock Screen / Control Center / Apple Watch /
/// AirPods media controls (`MPNowPlayingInfoCenter` + `MPRemoteCommandCenter` +
/// `AVAudioSession` interruption/headphone-unplug handling).
class IosMediaBridge {
  static final _log = Logger('IosMediaBridge');
  static const _channel = MethodChannel('s.s.saturn/ios_media_bridge');

  final _osControlController =
      StreamController<OsMediaControlEvent>.broadcast();

  bool _initialized = false;

  Stream<OsMediaControlEvent> get osControlEvents =>
      _osControlController.stream;

  Future<void> initialize() async {
    if (!Platform.isIOS || _initialized) return;
    _initialized = true;
    _channel.setMethodCallHandler(_onNativeCall);
    try {
      await _channel.invokeMethod('initialize');
    } catch (e) {
      _log.warning('IosMediaBridge initialize warning: $e');
    }
  }

  Future<dynamic> _onNativeCall(MethodCall call) async {
    if (call.method == 'onMediaControl') {
      final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
      final action = args['action'] as String?;
      final seekMs = (args['seekMs'] as num?)?.toInt();
      final ev = _parseControl(action, seekMs);
      if (ev != null) _osControlController.add(ev);
    }
    return null;
  }

  static OsMediaControlEvent? _parseControl(String? action, int? seekMs) {
    switch (action) {
      case 'play':
        return const OsMediaControlEvent(OsMediaControlAction.play);
      case 'pause':
        return const OsMediaControlEvent(OsMediaControlAction.pause);
      case 'toggle':
        return const OsMediaControlEvent(OsMediaControlAction.togglePlayPause);
      case 'stop':
        return const OsMediaControlEvent(OsMediaControlAction.stop);
      case 'next':
        return const OsMediaControlEvent(OsMediaControlAction.next);
      case 'previous':
        return const OsMediaControlEvent(OsMediaControlAction.previous);
      case 'seek':
        return OsMediaControlEvent(
          OsMediaControlAction.seek,
          seekPosition: Duration(milliseconds: (seekMs ?? 0).clamp(0, 1 << 50)),
        );
      default:
        return null;
    }
  }

  Future<void> updateSessionMetadata({
    required String title,
    String? artist,
    String? album,
    String? artUrl,
    Duration? duration,
  }) async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod('updateMetadata', {
        'title': title,
        'artist': artist ?? '',
        'album': album ?? '',
        'artUrl': artUrl ?? '',
        'durationMs': duration?.inMilliseconds ?? 0,
      });
    } catch (_) {}
  }

  Future<void> updateSessionPlayback({
    required bool playing,
    required Duration position,
  }) async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod('updatePlaybackState', {
        'playing': playing,
        'positionMs': position.inMilliseconds,
      });
    } catch (_) {}
  }

  Future<void> setIgnoreInterruptions(bool ignore) async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod('setIgnoreInterruptions', {'ignore': ignore});
    } catch (_) {}
  }

  Future<void> dispose() async {
    if (Platform.isIOS && _initialized) {
      _channel.setMethodCallHandler(null);
    }
    await _osControlController.close();
  }
}
