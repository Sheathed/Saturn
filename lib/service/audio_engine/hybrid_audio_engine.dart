import 'dart:async';
import 'dart:io';

import '../saturn_audio_models.dart';
import 'android_drm_engine.dart';
import 'ios_media_bridge.dart';
import 'rust_audio_engine.dart';
import 'saturn_audio_engine.dart';

/// Unified Saturn playback engine:
/// - Routes all non-DRM tracks across Linux, Windows, macOS, Android, and iOS to [RustAudioEngine]
/// - Routes Widevine DRM-protected tracks on Android to [AndroidMediaBridge]'s
///   minimal Media3 ExoPlayer fallback
/// - Routes OS media controls to Rust (MPRIS/SMTC/macOS NowPlaying) on Desktop,
///   `SaturnMediaSessionService` on Android, and `IosMediaBridge` on iOS
class HybridAudioEngine implements SaturnAudioEngine {
  final RustAudioEngine _rust = RustAudioEngine();
  final AndroidMediaBridge _android = AndroidMediaBridge();
  final IosMediaBridge _ios = IosMediaBridge();

  bool _usingDrm = false;
  final List<StreamSubscription<dynamic>> _subs = [];

  final _stateController = StreamController<AudioEngineSnapshot>.broadcast();
  final _completedController = StreamController<void>.broadcast();
  final _nextTransitionController = StreamController<void>.broadcast();
  final _errorController = StreamController<String>.broadcast();
  final _osControlController =
      StreamController<OsMediaControlEvent>.broadcast();
  final _icyMetadataController =
      StreamController<IcyMetadataEvent>.broadcast();

  @override
  bool get playing =>
      _usingDrm ? _android.lastDrmSnapshot.playing : _rust.playing;

  @override
  AudioProcessingState get processingState =>
      _usingDrm
          ? _android.lastDrmSnapshot.processingState
          : _rust.processingState;

  @override
  Duration get position =>
      _usingDrm ? _android.position : _rust.position;

  @override
  Duration get bufferedPosition =>
      _usingDrm
          ? _android.lastDrmSnapshot.bufferedPosition
          : _rust.bufferedPosition;

  @override
  Duration? get duration =>
      _usingDrm ? _android.lastDrmSnapshot.duration : _rust.duration;

  @override
  double get speed => _usingDrm ? _android.lastDrmSnapshot.speed : _rust.speed;

  @override
  double get volume =>
      _usingDrm ? _android.lastDrmSnapshot.volume : _rust.volume;

  @override
  Stream<AudioEngineSnapshot> get stateStream => _stateController.stream;

  @override
  Stream<void> get trackCompletedStream => _completedController.stream;

  @override
  Stream<void> get nextTrackTransitionStream =>
      _nextTransitionController.stream;

  @override
  Stream<String> get errorStream => _errorController.stream;

  @override
  Stream<OsMediaControlEvent> get osControlEvents =>
      _osControlController.stream;

  @override
  Stream<IcyMetadataEvent> get icyMetadataStream =>
      _icyMetadataController.stream;

  @override
  Future<void> initialize({required String appTitle, String? appId}) async {
    await _rust.initialize(appTitle: appTitle, appId: appId);
    if (Platform.isAndroid) {
      await _android.initialize();
    } else if (Platform.isIOS) {
      await _ios.initialize();
    }

    _subs.add(
      _rust.stateStream.listen((snap) {
        if (!_usingDrm && !_stateController.isClosed) {
          _stateController.add(snap);
        }
      }),
    );
    _subs.add(
      _rust.trackCompletedStream.listen((_) {
        if (!_usingDrm && !_completedController.isClosed) {
          _completedController.add(null);
        }
      }),
    );
    _subs.add(
      _rust.nextTrackTransitionStream.listen((_) {
        if (!_usingDrm && !_nextTransitionController.isClosed) {
          _nextTransitionController.add(null);
        }
      }),
    );
    _subs.add(
      _rust.errorStream.listen((err) {
        if (!_usingDrm && !_errorController.isClosed) {
          _errorController.add(err);
        }
      }),
    );
    _subs.add(
      _rust.osControlEvents.listen((ev) {
        if (!_osControlController.isClosed) _osControlController.add(ev);
      }),
    );
    _subs.add(
      _rust.icyMetadataStream.listen((ev) {
        if (!_usingDrm && !_icyMetadataController.isClosed) {
          _icyMetadataController.add(ev);
        }
      }),
    );

    if (Platform.isAndroid) {
      _subs.add(
        _android.drmStateStream.listen((snap) {
          if (_usingDrm && !_stateController.isClosed) {
            _stateController.add(snap);
          }
        }),
      );
      _subs.add(
        _android.drmCompletedStream.listen((_) {
          if (_usingDrm && !_completedController.isClosed) {
            _completedController.add(null);
          }
        }),
      );
      _subs.add(
        _android.drmErrorStream.listen((err) {
          if (_usingDrm && !_errorController.isClosed) {
            _errorController.add(err);
          }
        }),
      );
      _subs.add(
        _android.osControlEvents.listen((ev) {
          if (!_osControlController.isClosed) _osControlController.add(ev);
        }),
      );
    } else if (Platform.isIOS) {
      _subs.add(
        _ios.osControlEvents.listen((ev) {
          if (!_osControlController.isClosed) _osControlController.add(ev);
        }),
      );
    }
  }

  @override
  Future<void> setTrack(
    SaturnAudioSource source, {
    Duration initialPosition = Duration.zero,
    bool autoPlay = false,
  }) async {
    final useDrm = Platform.isAndroid && source.isDrmProtected;
    if (useDrm) {
      if (!_usingDrm) {
        await _rust.stop();
      }
      _usingDrm = true;
      await _android.drmLoad(
        source: source,
        initialPosition: initialPosition,
        autoPlay: autoPlay,
      );
    } else {
      if (_usingDrm) {
        await _android.drmStop();
      }
      _usingDrm = false;
      await _rust.setTrack(
        source,
        initialPosition: initialPosition,
        autoPlay: autoPlay,
      );
    }
  }

  @override
  Future<bool> setNextTrack(SaturnAudioSource? source) async {
    if (_usingDrm || (source != null && source.isDrmProtected)) {
      return _rust.setNextTrack(null);
    }
    return _rust.setNextTrack(source);
  }

  @override
  Future<void> play() async {
    if (_usingDrm) {
      await _android.drmPlay();
    } else {
      await _rust.play();
    }
  }

  @override
  Future<void> pause() async {
    if (_usingDrm) {
      await _android.drmPause();
    } else {
      await _rust.pause();
    }
  }

  @override
  Future<void> stop() async {
    if (_usingDrm) {
      await _android.drmStop();
      _usingDrm = false;
    }
    await _rust.stop();
  }

  @override
  Future<void> seek(Duration position) async {
    if (_usingDrm) {
      await _android.drmSeek(position);
    } else {
      await _rust.seek(position);
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    await _rust.setVolume(volume);
    if (Platform.isAndroid) {
      await _android.drmSetVolume(volume);
    }
  }

  @override
  Future<void> setSpeed(double speed) async {
    await _rust.setSpeed(speed);
    if (Platform.isAndroid) {
      await _android.drmSetSpeed(speed);
    }
  }

  @override
  Future<void> setCrossfadeSeconds(double seconds) =>
      _rust.setCrossfadeSeconds(seconds);

  @override
  Future<void> setNormalization({
    required bool enabled,
    required double targetLufs,
  }) => _rust.setNormalization(enabled: enabled, targetLufs: targetLufs);

  @override
  Future<void> setActiveTrackLoudness(double? loudnessDb) =>
      _rust.setActiveTrackLoudness(loudnessDb);

  @override
  Future<void> setEqualizer({
    required bool enabled,
    required List<double> bandGainsDb,
  }) => _rust.setEqualizer(enabled: enabled, bandGainsDb: bandGainsDb);

  @override
  Future<void> setExclusiveMode(bool enabled) async {
    await _rust.setExclusiveMode(enabled);
    if (Platform.isAndroid) {
      await _android.setBitPerfectUsbDac(enabled);
    }
  }

  @override
  Future<void> setBitPerfectMode(bool enabled) async {
    await _rust.setBitPerfectMode(enabled);
    if (Platform.isAndroid) {
      await _android.setBitPerfectUsbDac(enabled);
    }
  }

  @override
  Future<List<AudioOutputDevice>> listOutputDevices() =>
      _rust.listOutputDevices();

  @override
  Future<void> setOutputDevice(String? deviceId) =>
      _rust.setOutputDevice(deviceId);

  @override
  bool get isExclusiveActive => !_usingDrm && _rust.isExclusiveActive;

  @override
  void setVisualizerActive(bool active) => _rust.setVisualizerActive(active && !_usingDrm);

  @override
  List<double> getVisualizerBands({int bandCount = 32}) {
    if (_usingDrm) return List<double>.filled(bandCount.clamp(1, 64), 0.0);
    return _rust.getVisualizerBands(bandCount: bandCount);
  }

  @override
  Future<void> setIgnoreInterruptions(bool ignore) async {
    if (Platform.isAndroid) {
      await _android.setIgnoreInterruptions(ignore);
    } else if (Platform.isIOS) {
      await _ios.setIgnoreInterruptions(ignore);
    }
  }

  @override
  Future<void> updateOsMediaMetadata({
    required String title,
    String? artist,
    String? album,
    String? artUrl,
    Duration? duration,
  }) async {
    if (Platform.isAndroid) {
      await _android.updateSessionMetadata(
        title: title,
        artist: artist,
        album: album,
        artUrl: artUrl,
        duration: duration,
      );
    } else if (Platform.isIOS) {
      await _ios.updateSessionMetadata(
        title: title,
        artist: artist,
        album: album,
        artUrl: artUrl,
        duration: duration,
      );
    } else {
      await _rust.updateOsMediaMetadata(
        title: title,
        artist: artist,
        album: album,
        artUrl: artUrl,
        duration: duration,
      );
    }
  }

  @override
  Future<void> updateOsPlaybackState({
    required bool playing,
    required Duration position,
    bool isRemote = false,
    bool buffering = false,
  }) async {
    if (Platform.isAndroid) {
      await _android.updateSessionPlayback(
        playing: playing,
        position: position,
        isRemote: isRemote,
        buffering: buffering,
      );
    } else if (Platform.isIOS) {
      await _ios.updateSessionPlayback(
        playing: playing,
        position: position,
      );
    } else {
      await _rust.updateOsPlaybackState(playing: playing, position: position);
    }
  }

  @override
  Future<void> updateOsModes({
    required bool shuffle,
    required AudioServiceRepeatMode repeatMode,
    required double volume,
  }) async {
    if (!Platform.isAndroid && !Platform.isIOS) {
      await _rust.updateOsModes(
        shuffle: shuffle,
        repeatMode: repeatMode,
        volume: volume,
      );
    }
  }

  @override
  Future<void> updateOsQueue({
    required List<MediaItem> queue,
    required int currentIndex,
  }) async {
    if (Platform.isAndroid) {
      await _android.updateSessionQueue(
        queue: queue,
        currentIndex: currentIndex,
      );
    }
  }

  @override
  Future<void> dispose() async {
    for (final sub in _subs) {
      await sub.cancel();
    }
    _subs.clear();
    await _rust.dispose();
    await _android.dispose();
    await _ios.dispose();
    await _stateController.close();
    await _completedController.close();
    await _nextTransitionController.close();
    await _errorController.close();
    await _osControlController.close();
    await _icyMetadataController.close();
  }
}
