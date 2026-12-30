import 'dart:async';
import 'package:universal_io/io.dart';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:logging/logging.dart';

import '../saturn_audio_models.dart';
import 'saturn_audio_engine.dart';

/// Thin MethodChannel bridge to Saturn's Android Media3 shell:
/// - `SaturnDrmPlayer` (Media3 ExoPlayer strictly for Widevine DRM SoundCloud tracks)
/// - `SaturnMediaSessionService` (foreground notification, lockscreen, BT/headset, Android Auto, audio focus)
/// - `SaturnBitPerfectAudioSink` (Android 14+ API 34 `MIXER_BEHAVIOR_BIT_PERFECT`)
class AndroidMediaBridge {
  static final _log = Logger('AndroidMediaBridge');
  static const _channel = MethodChannel('s.s.saturn/audio_bridge');

  static Future<List<MediaItem>> Function(String parentId)? _onGetChildren;
  static Future<void> Function(String mediaId)? _onPlayFromMediaId;
  static Future<List<MediaItem>> Function(String query)? _onSearchMedia;

  static void setBrowseHandlers({
    required Future<List<MediaItem>> Function(String parentId) onGetChildren,
    required Future<void> Function(String mediaId) onPlayFromMediaId,
    Future<List<MediaItem>> Function(String query)? onSearchMedia,
  }) {
    _onGetChildren = onGetChildren;
    _onPlayFromMediaId = onPlayFromMediaId;
    _onSearchMedia = onSearchMedia;
    if (Platform.isAndroid) {
      unawaited(
        _channel.invokeMethod('setBrowseReady').catchError((Object e) {
          _log.warning('setBrowseReady warning: $e');
        }),
      );
    }
  }

  static Future<void> notifyChildrenChanged(String parentMediaId) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('notifyChildrenChanged', {
        'parentMediaId': parentMediaId,
      });
    } catch (e) {
      _log.fine('notifyChildrenChanged warning: $e');
    }
  }

  static List<Map<String, dynamic>> _serializeMediaItems(
    List<MediaItem> items,
  ) {
    return items.map((item) {
      Map<String, dynamic>? safeExtras;
      final extras = item.extras;
      if (extras != null && extras.isNotEmpty) {
        final filtered = <String, dynamic>{};
        for (final entry in extras.entries) {
          final v = entry.value;
          if (v is int || v is bool || v is String || v is double) {
            filtered[entry.key] = v;
          }
        }
        if (filtered.isNotEmpty) safeExtras = filtered;
      }
      return <String, dynamic>{
        'id': item.id,
        'title': item.title,
        'displayTitle': ?item.displayTitle,
        'displaySubtitle': ?item.displaySubtitle,
        'artist': ?item.artist,
        'album': ?item.album,
        if (item.artUri != null) 'artUri': item.artUri.toString(),
        'playable': item.playable ?? true,
        'extras': ?safeExtras,
      };
    }).toList();
  }

  final _osControlController =
      StreamController<OsMediaControlEvent>.broadcast();
  final _drmStateController =
      StreamController<AudioEngineSnapshot>.broadcast();
  final _drmCompletedController = StreamController<void>.broadcast();
  final _drmErrorController = StreamController<String>.broadcast();

  bool _initialized = false;
  AudioEngineSnapshot _lastDrmSnapshot = const AudioEngineSnapshot();
  final Stopwatch _positionClock = Stopwatch();
  Duration _positionClockBase = Duration.zero;

  Stream<OsMediaControlEvent> get osControlEvents =>
      _osControlController.stream;
  Stream<AudioEngineSnapshot> get drmStateStream => _drmStateController.stream;
  Stream<void> get drmCompletedStream => _drmCompletedController.stream;
  Stream<String> get drmErrorStream => _drmErrorController.stream;
  AudioEngineSnapshot get lastDrmSnapshot => _lastDrmSnapshot;

  Duration get position {
    final snapshot = _lastDrmSnapshot;
    if (!snapshot.playing || !_positionClock.isRunning) {
      return snapshot.position;
    }
    final elapsed = Duration(
      microseconds: (_positionClock.elapsedMicroseconds * snapshot.speed)
          .round(),
    );
    final estimated = _positionClockBase + elapsed;
    final duration = snapshot.duration;
    return duration != null && estimated > duration ? duration : estimated;
  }

  Future<void> initialize() async {
    if (_initialized || !Platform.isAndroid) return;
    _initialized = true;
    _channel.setMethodCallHandler(_handleNativeCall);
    try {
      await _channel.invokeMethod('initialize');
    } catch (e) {
      _log.warning('AndroidMediaBridge initialize warning: $e');
    }
  }

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    switch (call.method) {
      case 'onForceRedraw':
        final binding = WidgetsBinding.instance;
        binding.handleMetricsChanged();
        binding.scheduleForcedFrame();
        return null;
      case 'onMediaControl':
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
        final action = args['action'] as String?;
        final seekMs = (args['seekMs'] as num?)?.toInt();
        final ev = _parseControl(action, seekMs);
        if (ev != null) _osControlController.add(ev);
        return null;
      case 'onDrmState':
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
        final stateIdx = (args['processingState'] as num?)?.toInt() ?? 0;
        final state =
            AudioProcessingState.values[stateIdx.clamp(
              0,
              AudioProcessingState.values.length - 1,
            )];
        _lastDrmSnapshot = AudioEngineSnapshot(
          processingState: state,
          playing: args['playing'] == true,
          position: Duration(
            milliseconds: (args['positionMs'] as num?)?.toInt() ?? 0,
          ),
          bufferedPosition: Duration(
            milliseconds: (args['bufferedMs'] as num?)?.toInt() ?? 0,
          ),
          duration:
              ((args['durationMs'] as num?)?.toInt() ?? 0) > 0
                  ? Duration(
                    milliseconds: (args['durationMs'] as num).toInt(),
                  )
                  : null,
          speed: (args['speed'] as num?)?.toDouble() ?? 1.0,
          volume: (args['volume'] as num?)?.toDouble() ?? 1.0,
        );
        _positionClock
          ..stop()
          ..reset();
        _positionClockBase = _lastDrmSnapshot.position;
        if (_lastDrmSnapshot.playing &&
            _lastDrmSnapshot.processingState == AudioProcessingState.ready) {
          _positionClock.start();
        }
        _drmStateController.add(_lastDrmSnapshot);
        return null;
      case 'onDrmCompleted':
        _drmCompletedController.add(null);
        return null;
      case 'onDrmError':
        final msg = call.arguments?.toString() ?? 'Android DRM playback error';
        _drmErrorController.add(msg);
        return null;
      case 'getChildren':
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
        final parentId = args['parentMediaId'] as String? ?? 'root';
        final handler = _onGetChildren;
        if (handler == null) return const <Map<String, dynamic>>[];
        try {
          final items = await handler(parentId);
          return _serializeMediaItems(items);
        } catch (e, st) {
          _log.warning('Android Auto getChildren($parentId) error', e, st);
          return const <Map<String, dynamic>>[];
        }
      case 'playFromMediaId':
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
        final mediaId = args['mediaId'] as String? ?? '';
        final handler = _onPlayFromMediaId;
        if (handler != null && mediaId.isNotEmpty) {
          unawaited(
            handler(mediaId).catchError((Object e, StackTrace st) {
              _log.warning('Android Auto playFromMediaId($mediaId) error', e, st);
            }),
          );
        }
        return null;
      case 'searchMedia':
        final args = (call.arguments as Map?)?.cast<String, dynamic>() ?? {};
        final query = (args['query'] as String? ?? '').trim();
        final handler = _onSearchMedia;
        if (handler == null || query.isEmpty) {
          return const <Map<String, dynamic>>[];
        }
        try {
          final items = await handler(query);
          return _serializeMediaItems(items);
        } catch (e, st) {
          _log.warning('Android Auto searchMedia($query) error', e, st);
          return const <Map<String, dynamic>>[];
        }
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
      case 'skipToQueueItem':
        return OsMediaControlEvent(
          OsMediaControlAction.skipToQueueItem,
          queueIndex: (seekMs ?? 0).clamp(0, 1 << 30),
        );
      case 'duck':
        return const OsMediaControlEvent(OsMediaControlAction.duck);
      case 'unduck':
        return const OsMediaControlEvent(OsMediaControlAction.unduck);
      default:
        return null;
    }
  }

  Future<void> setIgnoreInterruptions(bool ignore) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('setIgnoreInterruptions', {'ignore': ignore});
    } catch (_) {}
  }

  Future<void> updateSessionMetadata({
    required String title,
    String? artist,
    String? album,
    String? artUrl,
    Duration? duration,
  }) async {
    if (!Platform.isAndroid) return;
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

  bool? _lastSentPlaying;
  bool? _lastSentRemote;
  bool? _lastSentBuffering;
  int _lastSentPositionMs = 0;
  DateTime? _lastSentAt;

  Future<void> updateSessionPlayback({
    required bool playing,
    required Duration position,
    bool isRemote = false,
    bool buffering = false,
  }) async {
    if (!Platform.isAndroid) return;
    final posMs = position.inMilliseconds;
    final now = DateTime.now();
    // Media3 extrapolates playback position natively via PositionSupplier.
    // Skip redundant MethodChannel + NotificationManager updates when only
    // bufferedPosition ticked (every ~2s), and only push when playing/remote
    // changes or position jumps by >= 1.5s from the extrapolated clock.
    if (_lastSentPlaying == playing &&
        _lastSentRemote == isRemote &&
        _lastSentBuffering == buffering &&
        _lastSentAt != null) {
      final elapsedMs = playing && !buffering
          ? now.difference(_lastSentAt!).inMilliseconds
          : 0;
      final expectedMs = _lastSentPositionMs + elapsedMs;
      if ((posMs - expectedMs).abs() < 1500) {
        return;
      }
    }
    _lastSentPlaying = playing;
    _lastSentRemote = isRemote;
    _lastSentBuffering = buffering;
    _lastSentPositionMs = posMs;
    _lastSentAt = now;
    try {
      await _channel.invokeMethod('updatePlaybackState', {
        'playing': playing,
        'positionMs': posMs,
        'isRemote': isRemote,
        'buffering': buffering,
      });
    } catch (_) {}
  }

  int _lastSentQueueLength = -1;
  int _lastSentQueueHash = 0;

  int _computeQueueSignature(List<MediaItem> queue) {
    // Fast O(N) hash of item IDs + titles so we only re-serialize the full
    // queue over MethodChannel when the queue actually changes—skip/rewind
    // sends a single integer (`updateQueueIndex`) in <0.1ms.
    int h = queue.length;
    for (int i = 0; i < queue.length; i++) {
      final item = queue[i];
      h = (h * 31 + item.id.hashCode) & 0x3fffffff;
      h = (h * 31 + item.title.hashCode) & 0x3fffffff;
    }
    return h;
  }

  Future<void> updateSessionQueue({
    required List<MediaItem> queue,
    required int currentIndex,
  }) async {
    if (!Platform.isAndroid || queue.isEmpty) return;
    final clampedIndex = currentIndex.clamp(0, queue.length - 1);
    final sig = _computeQueueSignature(queue);
    if (queue.length == _lastSentQueueLength && sig == _lastSentQueueHash) {
      try {
        await _channel.invokeMethod('updateQueueIndex', {
          'currentIndex': clampedIndex,
        });
      } catch (_) {}
      return;
    }
    _lastSentQueueLength = queue.length;
    _lastSentQueueHash = sig;
    final items = <Map<String, dynamic>>[
      for (final item in queue)
        {
          'id': item.id,
          'title': item.title,
          'artist': item.artist ?? '',
          'album': item.album ?? '',
          'artUrl': item.artUri?.toString() ?? '',
          'durationMs': item.duration?.inMilliseconds ?? 0,
        },
    ];
    try {
      await _channel.invokeMethod('updateQueue', {
        'items': items,
        'currentIndex': clampedIndex,
        'baseOffset': 0,
      });
    } catch (_) {}
  }

  Future<void> setBitPerfectUsbDac(bool enabled) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod('setBitPerfectUsbDac', {'enabled': enabled});
    } catch (_) {}
  }

  // ---- DRM ExoPlayer Fallback (Widevine SoundCloud only) ----

  Future<void> drmLoad({
    required SaturnAudioSource source,
    required Duration initialPosition,
    required bool autoPlay,
  }) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod('drmLoad', {
      'uri': source.uri.toString(),
      'format': source.format ?? (source.isDash ? 'DASH' : 'HLS'),
      'headers': source.headers,
      'licenseUrl': source.drm?.licenseUrl ?? '',
      'licenseHeaders': source.drm?.licenseHeaders ?? const <String, String>{},
      'initialPositionMs': initialPosition.inMilliseconds,
      'autoPlay': autoPlay,
    });
  }

  Future<void> drmPlay() async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod('drmPlay');
  }

  Future<void> drmPause() async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod('drmPause');
  }

  Future<void> drmStop() async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod('drmStop');
  }

  Future<void> drmSeek(Duration position) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod('drmSeek', {
      'positionMs': position.inMilliseconds,
    });
  }

  Future<void> drmSetVolume(double volume) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod('drmSetVolume', {'volume': volume});
  }

  Future<void> drmSetSpeed(double speed) async {
    if (!Platform.isAndroid) return;
    await _channel.invokeMethod('drmSetSpeed', {'speed': speed});
  }

  Future<void> dispose() async {
    if (Platform.isAndroid && _initialized) {
      try {
        await _channel.invokeMethod('dispose');
      } catch (_) {}
      _channel.setMethodCallHandler(null);
    }
    await _osControlController.close();
    await _drmStateController.close();
    await _drmCompletedController.close();
    await _drmErrorController.close();
  }
}
