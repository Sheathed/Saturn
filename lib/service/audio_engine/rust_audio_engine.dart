import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';

import '../saturn_audio_models.dart';
import '../../utils/desktop_window_state.dart';
import 'saturn_audio_core_ffi.dart';
import 'saturn_audio_engine.dart';

/// `SaturnAudioEngine` backed by Saturn's native Rust `saturn_audio_core` library.
///
/// Handles decoding (`symphonia`), HTTP/HLS/local streaming, inline Blowfish
/// decryption, gapless + equal-power crossfade mixing, loudness normalization,
/// 10-band EQ, 60fps FFT visualizer, exclusive/bit-perfect output sinks, and
/// desktop OS media controls (`souvlaki`).
class RustAudioEngine implements SaturnAudioEngine {
  static final _log = Logger('RustAudioEngine');
  static const _iosAudioSessionChannel = MethodChannel(
    's.s.saturn/ios_audio_session',
  );

  SaturnAudioCoreFfi? _ffi;
  Pointer<Void> _handle = nullptr;
  Pointer<SaturnEngineStateC>? _stateBuf;
  Pointer<SaturnOsControlEventC>? _osEventBuf;
  Pointer<Float>? _vizBuf;
  Pointer<Uint64>? _icyTitleSeqBuf;
  Pointer<Uint64>? _icyTransitionSeqBuf;
  Pointer<Uint64>? _icyTransitionPosBuf;

  Timer? _pollTimer;
  Duration _pollInterval = const Duration(milliseconds: 350);
  bool _disposed = false;

  AudioProcessingState _processingState = AudioProcessingState.idle;
  bool _playing = false;
  Duration _position = Duration.zero;
  Duration _lastEmittedPosition = Duration.zero;
  DateTime _lastEmittedAt = DateTime.now();
  Duration _bufferedPosition = Duration.zero;
  Duration _lastEmittedBuffered = Duration.zero;
  Duration? _duration;
  double _speed = 1.0;
  double _volume = 1.0;
  int? _sampleRate;

  int _lastCompletedSeq = 0;
  int _lastNextTransitionSeq = 0;
  int _lastErrorSeq = 0;
  int _lastIcyTitleSeq = 0;
  int _lastIcyTransitionSeq = 0;

  final _stateController = StreamController<AudioEngineSnapshot>.broadcast();
  final _completedController = StreamController<void>.broadcast();
  final _nextTransitionController = StreamController<void>.broadcast();
  final _errorController = StreamController<String>.broadcast();
  final _osControlController =
      StreamController<OsMediaControlEvent>.broadcast();
  final _icyMetadataController =
      StreamController<IcyMetadataEvent>.broadcast();

  static const _seekCoalesceWindow = Duration(milliseconds: 80);
  Timer? _pendingSeekTimer;
  Duration? _pendingSeekPosition;
  DateTime _lastNativeSeekAt = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  bool get playing => _playing;

  @override
  AudioProcessingState get processingState => _processingState;

  @override
  Duration get position => _position;

  @override
  Duration get bufferedPosition => _bufferedPosition;

  @override
  Duration? get duration => _duration;

  @override
  double get speed => _speed;

  @override
  double get volume => _volume;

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

  bool get isNativeAvailable => _ffi != null && _handle != nullptr;

  @override
  Future<void> initialize({required String appTitle, String? appId}) async {
    if (_disposed) return;
    _ffi = SaturnAudioCoreFfi.tryLoad();
    if (_ffi == null) {
      _log.warning(
        'saturn_audio_core native library not found; running in no-op fallback mode',
      );
      return;
    }

    _handle = _ffi!.engineCreate();
    if (_handle == nullptr) {
      _log.severe('saturn_engine_create returned null');
      return;
    }

    _stateBuf = calloc<SaturnEngineStateC>();
    _osEventBuf = calloc<SaturnOsControlEventC>();
    _vizBuf = calloc<Float>(64);
    _icyTitleSeqBuf = calloc<Uint64>();
    _icyTransitionSeqBuf = calloc<Uint64>();
    _icyTransitionPosBuf = calloc<Uint64>();

    if (Platform.isLinux || Platform.isWindows || Platform.isMacOS) {
      final dbusName = (appId ?? 's.s.saturn').toNativeUtf8();
      final displayName = appTitle.toNativeUtf8();
      try {
        _ffi!.osControlsInit(_handle, dbusName, displayName);
      } finally {
        calloc.free(dbusName);
        calloc.free(displayName);
      }
    }

    // Adaptive FFI poll: slows down automatically when paused or when the app
    // is backgrounded/screen-off/minimized to minimize CPU wakeups & battery drain.
    DesktopWindowState.instance.renderingActive.addListener(
      _onRenderingActiveChanged,
    );
    _updatePollCadence();
  }

  void _onRenderingActiveChanged() {
    if (_disposed || !isNativeAvailable) return;
    _updatePollCadence();
    if (DesktopWindowState.instance.isRenderingActive) {
      // Immediately refresh UI state when returning to foreground.
      _pollNative();
    }
  }

  void _updatePollCadence() {
    final visible = DesktopWindowState.instance.isRenderingActive;
    final active =
        _playing ||
        _processingState == AudioProcessingState.loading ||
        _processingState == AudioProcessingState.buffering;
    final Duration desired;
    if (visible) {
      desired = active
          ? const Duration(milliseconds: 100)
          : const Duration(milliseconds: 350);
    } else {
      // Screen-off / backgrounded / minimized: Rust handles audio, gapless,
      // and crossfade natively so Dart only needs a low-frequency heartbeat.
      // On mobile while paused+backgrounded, OS controls arrive via push
      // MethodChannel rather than FFI polling, so stop polling completely.
      if (!active && (Platform.isAndroid || Platform.isIOS)) {
        _pollTimer?.cancel();
        _pollTimer = null;
        return;
      }
      desired = active
          ? const Duration(milliseconds: 1000)
          : const Duration(milliseconds: 2500);
    }
    _schedulePollTimer(desired);
  }

  void _schedulePollTimer(Duration interval) {
    if (_pollTimer != null && _pollInterval == interval) return;
    _pollInterval = interval;
    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(interval, (_) => _pollNative());
  }

  void _pollNative() {
    if (_disposed || !isNativeAvailable) return;
    final ffi = _ffi!;
    final statePtr = _stateBuf!;
    final osPtr = _osEventBuf!;

    // Drain any OS media control events (desktop MPRIS / SMTC / macOS NowPlaying).
    // On Android & iOS, OS media controls arrive via push MethodChannel instead.
    if (!Platform.isAndroid && !Platform.isIOS) {
      while (ffi.osControlsPollEvent(_handle, osPtr) != 0) {
        final code = osPtr.ref.code;
        final seekMs = osPtr.ref.seekMs;
        final event = _mapOsEvent(code, seekMs);
        if (event != null) {
          _osControlController.add(event);
        }
      }
    }

    if (ffi.getState(_handle, statePtr) == 0) return;
    final ref = statePtr.ref;

    final nextState = _mapProcessingState(ref.processingState);
    final nextPlaying = ref.playing != 0;
    final nextPos = Duration(milliseconds: ref.positionMs);
    final nextBuf = Duration(milliseconds: ref.bufferedMs);
    final nextDur =
        ref.durationMs > 0 ? Duration(milliseconds: ref.durationMs) : _duration;
    final nextSr = ref.sampleRate > 0 ? ref.sampleRate : _sampleRate;

    final now = DateTime.now();
    final expectedPos =
        _playing && _processingState == AudioProcessingState.ready
            ? _lastEmittedPosition +
                Duration(
                  milliseconds:
                      (now.difference(_lastEmittedAt).inMilliseconds * _speed)
                          .round(),
                )
            : _lastEmittedPosition;
    final visible = DesktopWindowState.instance.isRenderingActive;
    final positionDiscontinuity =
        (nextPos - expectedPos).abs() >=
        (visible
            ? const Duration(milliseconds: 1200)
            : const Duration(seconds: 5));
    // Never trigger UI/notification rebuilds for buffer progress while
    // backgrounded/screen-off or on unbounded live streams (where bufferedMs
    // advances continuously forever).
    final bufferedMoved =
        visible &&
        nextDur != null &&
        (nextBuf - _lastEmittedBuffered).abs() >= const Duration(seconds: 2);

    final changed =
        nextState != _processingState ||
        nextPlaying != _playing ||
        nextDur != _duration ||
        nextSr != _sampleRate ||
        positionDiscontinuity ||
        bufferedMoved;

    _processingState = nextState;
    _playing = nextPlaying;
    _position = nextPos;
    _bufferedPosition = nextBuf;
    _duration = nextDur;
    _sampleRate = nextSr;

    if (changed) {
      _lastEmittedPosition = nextPos;
      _lastEmittedAt = now;
      _lastEmittedBuffered = nextBuf;
      _emitSnapshot();
    }

    _updatePollCadence();

    if (ref.nextTransitionSeq > _lastNextTransitionSeq) {
      _lastNextTransitionSeq = ref.nextTransitionSeq;
      _nextTransitionController.add(null);
    }
    if (ref.trackCompletedSeq > _lastCompletedSeq) {
      _lastCompletedSeq = ref.trackCompletedSeq;
      _completedController.add(null);
    }
    if (ref.errorSeq > _lastErrorSeq) {
      _lastErrorSeq = ref.errorSeq;
      final errPtr = ffi.getLastError(_handle);
      final msg =
          errPtr == nullptr ? 'Audio playback error' : errPtr.toDartString();
      _errorController.add(msg);
    }

    final getIcyState = ffi.getIcyState;
    if (getIcyState != null &&
        _playing &&
        _duration == null &&
        _icyTitleSeqBuf != null &&
        _icyTransitionSeqBuf != null &&
        _icyTransitionPosBuf != null) {
      final titlePtr = getIcyState(
        _handle,
        _icyTitleSeqBuf!,
        _icyTransitionSeqBuf!,
        _icyTransitionPosBuf!,
      );
      final titleSeq = _icyTitleSeqBuf!.value;
      final transitionSeq = _icyTransitionSeqBuf!.value;
      final transitionPosMs = _icyTransitionPosBuf!.value;
      if (titleSeq > _lastIcyTitleSeq) {
        final isTransition = transitionSeq > _lastIcyTransitionSeq;
        _lastIcyTitleSeq = titleSeq;
        _lastIcyTransitionSeq = transitionSeq;
        if (titlePtr != nullptr && !_icyMetadataController.isClosed) {
          final title = titlePtr.toDartString();
          if (title.isNotEmpty) {
            _icyMetadataController.add(
              IcyMetadataEvent(
                title: title,
                isTransition: isTransition,
                streamPosition: Duration(milliseconds: transitionPosMs),
              ),
            );
          }
        }
      }
    }
  }

  void _emitSnapshot() {
    if (_stateController.isClosed) return;
    _stateController.add(
      AudioEngineSnapshot(
        processingState: _processingState,
        playing: _playing,
        position: _position,
        bufferedPosition: _bufferedPosition,
        duration: _duration,
        speed: _speed,
        volume: _volume,
        sampleRate: _sampleRate,
      ),
    );
  }

  static AudioProcessingState _mapProcessingState(int code) {
    switch (code) {
      case 1:
        return AudioProcessingState.loading;
      case 2:
        return AudioProcessingState.buffering;
      case 3:
        return AudioProcessingState.ready;
      case 4:
        return AudioProcessingState.completed;
      case 5:
        return AudioProcessingState.error;
      default:
        return AudioProcessingState.idle;
    }
  }

  static OsMediaControlEvent? _mapOsEvent(int code, int seekMs) {
    switch (code) {
      case 1:
        return const OsMediaControlEvent(OsMediaControlAction.play);
      case 2:
        return const OsMediaControlEvent(OsMediaControlAction.pause);
      case 3:
        return const OsMediaControlEvent(OsMediaControlAction.togglePlayPause);
      case 4:
        return const OsMediaControlEvent(OsMediaControlAction.stop);
      case 5:
        return const OsMediaControlEvent(OsMediaControlAction.next);
      case 6:
        return const OsMediaControlEvent(OsMediaControlAction.previous);
      case 7:
        return OsMediaControlEvent(
          OsMediaControlAction.seek,
          seekPosition: Duration(milliseconds: seekMs.clamp(0, 1 << 50)),
        );
      case 8:
        return const OsMediaControlEvent(OsMediaControlAction.raiseWindow);
      case 9:
        return const OsMediaControlEvent(OsMediaControlAction.quit);
      case 10:
        return OsMediaControlEvent(
          OsMediaControlAction.setShuffle,
          shuffleEnabled: seekMs != 0,
        );
      case 11:
        return OsMediaControlEvent(
          OsMediaControlAction.setRepeat,
          repeatMode:
              seekMs == 1
                  ? AudioServiceRepeatMode.one
                  : (seekMs == 2
                      ? AudioServiceRepeatMode.all
                      : AudioServiceRepeatMode.none),
        );
      case 12:
        return OsMediaControlEvent(
          OsMediaControlAction.setVolume,
          volume: (seekMs / 1000.0).clamp(0.0, 1.0),
        );
      default:
        return null;
    }
  }

  @override
  Future<void> setTrack(
    SaturnAudioSource source, {
    Duration initialPosition = Duration.zero,
    bool autoPlay = false,
  }) async {
    _cancelPendingSeek();
    _lastIcyTitleSeq = 0;
    _lastIcyTransitionSeq = 0;
    _duration = source.tag.duration;
    _position = initialPosition;
    _bufferedPosition = initialPosition;
    _lastEmittedPosition = initialPosition;
    _lastEmittedBuffered = initialPosition;
    _lastEmittedAt = DateTime.now();
    _processingState = AudioProcessingState.loading;
    _playing = autoPlay;
    if (autoPlay) _schedulePollTimer(const Duration(milliseconds: 100));
    _emitSnapshot();

    if (!isNativeAvailable) return;
    final uriPtr = source.uri.toString().toNativeUtf8();
    final headersPtr =
        source.headers.isEmpty
            ? nullptr
            : jsonEncode(source.headers).toNativeUtf8();
    Pointer<Uint8> keyPtr = nullptr;
    final keyLen = source.blowfishStripeKey?.length ?? 0;
    if (keyLen > 0) {
      keyPtr = calloc<Uint8>(keyLen);
      keyPtr.asTypedList(keyLen).setAll(0, source.blowfishStripeKey!);
    }

    try {
      _ffi!.setTrack(
        _handle,
        uriPtr,
        headersPtr,
        keyPtr,
        keyLen,
        source.loudnessDb ?? 0.0,
        source.loudnessDb != null ? 1 : 0,
        initialPosition.inMilliseconds,
        source.isHls ? 1 : 0,
        autoPlay ? 1 : 0,
      );
    } finally {
      calloc.free(uriPtr);
      if (headersPtr != nullptr) calloc.free(headersPtr);
      if (keyPtr != nullptr) calloc.free(keyPtr);
    }
    if (autoPlay) _scheduleFastPoll();
  }

  void _scheduleFastPoll() {
    if (!isNativeAvailable || _disposed) return;
    Future<void>.delayed(const Duration(milliseconds: 60), () {
      if (!_disposed && isNativeAvailable) _pollNative();
    });
  }

  @override
  Future<bool> setNextTrack(SaturnAudioSource? source) async {
    if (!isNativeAvailable) return true;
    if (source == null) {
      final res = _ffi!.setNextTrack(
        _handle,
        nullptr,
        nullptr,
        nullptr,
        0,
        0.0,
        0,
        0,
      );
      return res == 1;
    }
    final uriPtr = source.uri.toString().toNativeUtf8();
    final headersPtr =
        source.headers.isEmpty
            ? nullptr
            : jsonEncode(source.headers).toNativeUtf8();
    Pointer<Uint8> keyPtr = nullptr;
    final keyLen = source.blowfishStripeKey?.length ?? 0;
    if (keyLen > 0) {
      keyPtr = calloc<Uint8>(keyLen);
      keyPtr.asTypedList(keyLen).setAll(0, source.blowfishStripeKey!);
    }
    try {
      final res = _ffi!.setNextTrack(
        _handle,
        uriPtr,
        headersPtr,
        keyPtr,
        keyLen,
        source.loudnessDb ?? 0.0,
        source.loudnessDb != null ? 1 : 0,
        source.isHls ? 1 : 0,
      );
      return res == 1;
    } finally {
      calloc.free(uriPtr);
      if (headersPtr != nullptr) calloc.free(headersPtr);
      if (keyPtr != nullptr) calloc.free(keyPtr);
    }
  }

  void _setIosAudioSessionActive(bool active) {
    if (!Platform.isIOS) return;
    unawaited(
      _iosAudioSessionChannel
          .invokeMethod<void>(active ? 'activate' : 'deactivate')
          .catchError((_) {}),
    );
  }

  @override
  Future<void> play() async {
    _playing = true;
    _setIosAudioSessionActive(true);
    _updatePollCadence();
    if (isNativeAvailable) _ffi!.play(_handle);
    _emitSnapshot();
    _scheduleFastPoll();
  }

  @override
  Future<void> pause() async {
    _playing = false;
    _updatePollCadence();
    if (isNativeAvailable) _ffi!.pause(_handle);
    _setIosAudioSessionActive(false);
    _emitSnapshot();
  }

  @override
  Future<void> stop() async {
    _cancelPendingSeek();
    _playing = false;
    _processingState = AudioProcessingState.idle;
    _position = Duration.zero;
    _bufferedPosition = Duration.zero;
    _lastEmittedPosition = Duration.zero;
    _lastEmittedBuffered = Duration.zero;
    _lastEmittedAt = DateTime.now();
    _updatePollCadence();
    if (isNativeAvailable) _ffi!.stop(_handle);
    _setIosAudioSessionActive(false);
    _emitSnapshot();
  }

  void _cancelPendingSeek() {
    _pendingSeekTimer?.cancel();
    _pendingSeekTimer = null;
    _pendingSeekPosition = null;
  }

  @override
  Future<void> seek(Duration position) async {
    final clamped = position < Duration.zero ? Duration.zero : position;
    _position = clamped;
    _bufferedPosition = clamped;
    _lastEmittedPosition = clamped;
    _lastEmittedBuffered = clamped;
    _lastEmittedAt = DateTime.now();
    if (isNativeAvailable) {
      final now = DateTime.now();
      final elapsed = now.difference(_lastNativeSeekAt);
      if (elapsed >= _seekCoalesceWindow && _pendingSeekTimer == null) {
        _lastNativeSeekAt = now;
        _ffi!.seekMs(_handle, clamped.inMilliseconds);
      } else {
        _pendingSeekPosition = clamped;
        _pendingSeekTimer ??= Timer(_seekCoalesceWindow, () {
          _pendingSeekTimer = null;
          final target = _pendingSeekPosition;
          _pendingSeekPosition = null;
          if (!_disposed && target != null && isNativeAvailable) {
            _lastNativeSeekAt = DateTime.now();
            _ffi!.seekMs(_handle, target.inMilliseconds);
            _scheduleFastPoll();
          }
        });
      }
    }
    _emitSnapshot();
    _scheduleFastPoll();
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    if (isNativeAvailable) _ffi!.setVolume(_handle, _volume);
  }

  @override
  Future<void> setSpeed(double speed) async {
    _speed = speed.clamp(0.25, 4.0);
    if (isNativeAvailable) _ffi!.setSpeed(_handle, _speed);
    _emitSnapshot();
  }

  @override
  Future<void> setCrossfadeSeconds(double seconds) async {
    if (isNativeAvailable) {
      _ffi!.setCrossfadeSec(_handle, seconds.clamp(0.0, 12.0));
    }
  }

  @override
  Future<void> setNormalization({
    required bool enabled,
    required double targetLufs,
  }) async {
    if (isNativeAvailable) {
      _ffi!.setNormalization(_handle, enabled ? 1 : 0, targetLufs);
    }
  }

  @override
  Future<void> setActiveTrackLoudness(double? loudnessDb) async {
    if (isNativeAvailable) {
      _ffi!.setActiveTrackLoudness(
        _handle,
        loudnessDb ?? 0.0,
        loudnessDb != null ? 1 : 0,
      );
    }
  }

  @override
  Future<void> setEqualizer({
    required bool enabled,
    required List<double> bandGainsDb,
  }) async {
    if (!isNativeAvailable) return;
    final ptr = calloc<Float>(bandGainsDb.length);
    try {
      for (int i = 0; i < bandGainsDb.length; i++) {
        ptr[i] = bandGainsDb[i].clamp(-12.0, 12.0);
      }
      _ffi!.setEqualizer(_handle, enabled ? 1 : 0, ptr, bandGainsDb.length);
    } finally {
      calloc.free(ptr);
    }
  }

  @override
  Future<void> setExclusiveMode(bool enabled) async {
    if (isNativeAvailable) {
      _ffi!.setExclusiveMode(_handle, enabled ? 1 : 0);
    }
  }

  @override
  Future<void> setBitPerfectMode(bool enabled) async {
    if (isNativeAvailable) {
      _ffi!.setBitPerfectMode(_handle, enabled ? 1 : 0);
    }
  }

  @override
  Future<List<AudioOutputDevice>> listOutputDevices() async {
    if (!isNativeAvailable) return const [];
    const bufSize = 16384;
    final buf = calloc<Uint8>(bufSize).cast<Utf8>();
    try {
      final written = _ffi!.listOutputDevices(buf, bufSize);
      if (written <= 0) return const [];
      final raw = buf.toDartString(length: written);
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map(
            (m) => AudioOutputDevice(
              id: (m['id'] ?? '').toString(),
              name: (m['name'] ?? '').toString(),
            ),
          )
          .where((d) => d.id.isNotEmpty)
          .toList();
    } catch (_) {
      return const [];
    } finally {
      calloc.free(buf);
    }
  }

  @override
  Future<void> setOutputDevice(String? deviceId) async {
    if (!isNativeAvailable) return;
    if (deviceId == null || deviceId.isEmpty) {
      _ffi!.setOutputDevice(_handle, nullptr);
      return;
    }
    final ptr = deviceId.toNativeUtf8();
    try {
      _ffi!.setOutputDevice(_handle, ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  @override
  bool get isExclusiveActive {
    if (!isNativeAvailable) return false;
    return _ffi!.isExclusiveActive(_handle) != 0;
  }

  @override
  void setVisualizerActive(bool active) {
    if (isNativeAvailable) {
      _ffi!.setVisualizerActive?.call(_handle, active ? 1 : 0);
    }
  }

  @override
  List<double> getVisualizerBands({int bandCount = 32}) {
    final count = bandCount.clamp(1, 64);
    if (!isNativeAvailable || _vizBuf == null) {
      return List<double>.filled(count, 0.0);
    }
    final ok = _ffi!.getVisualizerBands(_handle, _vizBuf!, count);
    if (ok == 0) return List<double>.filled(count, 0.0);
    return List<double>.generate(count, (i) => _vizBuf![i].clamp(0.0, 1.0));
  }

  @override
  Future<void> updateOsMediaMetadata({
    required String title,
    String? artist,
    String? album,
    String? artUrl,
    Duration? duration,
  }) async {
    if (!isNativeAvailable) return;
    final tPtr = title.toNativeUtf8();
    final arPtr = artist != null ? artist.toNativeUtf8() : nullptr;
    final alPtr = album != null ? album.toNativeUtf8() : nullptr;
    final covPtr = artUrl != null ? artUrl.toNativeUtf8() : nullptr;
    try {
      _ffi!.osControlsSetMetadata(
        _handle,
        tPtr,
        arPtr,
        alPtr,
        covPtr,
        duration?.inMilliseconds ?? 0,
      );
    } finally {
      calloc.free(tPtr);
      if (arPtr != nullptr) calloc.free(arPtr);
      if (alPtr != nullptr) calloc.free(alPtr);
      if (covPtr != nullptr) calloc.free(covPtr);
    }
  }

  @override
  Future<void> updateOsPlaybackState({
    required bool playing,
    required Duration position,
    bool isRemote = false,
    bool buffering = false,
  }) async {
    if (!isNativeAvailable) return;
    _ffi!.osControlsSetPlayback(
      _handle,
      playing ? 1 : 0,
      position.inMilliseconds,
    );
  }

  @override
  Future<void> updateOsModes({
    required bool shuffle,
    required AudioServiceRepeatMode repeatMode,
    required double volume,
  }) async {
    if (!isNativeAvailable) return;
    final repeatCode =
        repeatMode == AudioServiceRepeatMode.one
            ? 1
            : (repeatMode == AudioServiceRepeatMode.all ? 2 : 0);
    _ffi!.osControlsSetModes(_handle, shuffle ? 1 : 0, repeatCode, volume);
  }

  @override
  Future<void> updateOsQueue({
    required List<MediaItem> queue,
    required int currentIndex,
  }) async {}

  @override
  Future<void> setIgnoreInterruptions(bool ignore) async {}

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    DesktopWindowState.instance.renderingActive.removeListener(
      _onRenderingActiveChanged,
    );
    _pollTimer?.cancel();
    _pollTimer = null;
    _cancelPendingSeek();
    _setIosAudioSessionActive(false);

    if (isNativeAvailable) {
      _ffi!.engineDestroy(_handle);
      _handle = nullptr;
    }
    if (_stateBuf != null) {
      calloc.free(_stateBuf!);
      _stateBuf = null;
    }
    if (_osEventBuf != null) {
      calloc.free(_osEventBuf!);
      _osEventBuf = null;
    }
    if (_vizBuf != null) {
      calloc.free(_vizBuf!);
      _vizBuf = null;
    }
    if (_icyTitleSeqBuf != null) {
      calloc.free(_icyTitleSeqBuf!);
      _icyTitleSeqBuf = null;
    }
    if (_icyTransitionSeqBuf != null) {
      calloc.free(_icyTransitionSeqBuf!);
      _icyTransitionSeqBuf = null;
    }
    if (_icyTransitionPosBuf != null) {
      calloc.free(_icyTransitionPosBuf!);
      _icyTransitionPosBuf = null;
    }

    await _stateController.close();
    await _completedController.close();
    await _nextTransitionController.close();
    await _errorController.close();
    await _osControlController.close();
    await _icyMetadataController.close();
  }
}
