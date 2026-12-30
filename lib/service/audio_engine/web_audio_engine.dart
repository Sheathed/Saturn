import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:logging/logging.dart';
import 'package:web/web.dart' as web;

import '../../utils/web_backend.dart';
import '../saturn_audio_models.dart';
import 'saturn_audio_engine.dart';

extension type _SaturnWebDrmBridge(JSObject _) implements JSObject {
  external void setErrorCallback(JSFunction? cb);
  external JSPromise<JSAny?> load(
    web.HTMLAudioElement audioElement,
    String manifestUrl,
    String licenseUrl,
    String licenseHeadersJson,
    String streamHeadersJson,
    String proxyBaseUrl,
    double startTimeSec,
  );
  external JSPromise<JSAny?> unload();
  external JSPromise<JSAny?> destroy();
}

_SaturnWebDrmBridge? _getWebDrmBridge() {
  final raw = web.window.getProperty('saturnWebDrm'.toJS);
  if (raw == null || raw.isUndefinedOrNull) return null;
  return raw as _SaturnWebDrmBridge;
}

/// Web Audio API + HTML5 `<audio>` implementation of [SaturnAudioEngine].
///
/// Features:
/// - Dual `<audio>` decks routed through `AudioContext` for gapless & crossfade transitions
/// - 10-band `BiquadFilterNode` parametric EQ
/// - Loudness normalization gain compensation
/// - Real-time 60fps FFT spectrum bands via `AnalyserNode`
/// - Browser `navigator.mediaSession` metadata + hardware media key handlers
/// - Same-origin `/api/stream` playback (including on-the-fly Blowfish-CBC stripe decryption on `saturn_web_server`)
class WebAudioEngine implements SaturnAudioEngine {
  static final _log = Logger('WebAudioEngine');
  static const List<double> _eqFreqs = [
    32,
    64,
    125,
    250,
    500,
    1000,
    2000,
    4000,
    8000,
    16000,
  ];

  final _stateController = StreamController<AudioEngineSnapshot>.broadcast();
  final _completedController = StreamController<void>.broadcast();
  final _nextTransitionController = StreamController<void>.broadcast();
  final _errorController = StreamController<String>.broadcast();
  final _osControlController = StreamController<OsMediaControlEvent>.broadcast();

  late web.HTMLAudioElement _deckA;
  late web.HTMLAudioElement _deckB;
  late web.HTMLAudioElement _drmDeck;
  bool _aIsActive = true;
  bool _drmActive = false;
  int _loadGeneration = 0;

  web.AudioContext? _ctx;
  web.GainNode? _gainA;
  web.GainNode? _gainB;
  web.GainNode? _masterGain;
  web.AnalyserNode? _analyser;
  final List<web.BiquadFilterNode> _eqFilters = [];
  Uint8List? _fftBytes;

  bool _initialized = false;
  bool _disposed = false;
  bool _playing = false;
  bool _hasActiveSource = false;
  bool _hasNextSource = false;
  bool _crossfadeActive = false;

  AudioProcessingState _processingState = AudioProcessingState.idle;
  Duration _position = Duration.zero;
  Duration _bufferedPosition = Duration.zero;
  Duration? _duration;
  double _speed = 1.0;
  double _volume = 1.0;
  double _crossfadeSeconds = 0.0;
  bool _normEnabled = false;
  double _normTargetLufs = -14.0;
  double? _activeLoudnessDb;
  bool _eqEnabled = false;
  List<double> _eqGainsDb = List<double>.filled(10, 0.0);

  Timer? _pollTimer;

  web.HTMLAudioElement get _activeDeck =>
      _drmActive ? _drmDeck : (_aIsActive ? _deckA : _deckB);
  web.HTMLAudioElement get _nextDeck => _aIsActive ? _deckB : _deckA;
  web.GainNode? get _activeGain => _aIsActive ? _gainA : _gainB;
  web.GainNode? get _nextGain => _aIsActive ? _gainB : _gainA;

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
  Stream<void> get nextTrackTransitionStream => _nextTransitionController.stream;

  @override
  Stream<String> get errorStream => _errorController.stream;

  @override
  Stream<OsMediaControlEvent> get osControlEvents =>
      _osControlController.stream;

  @override
  Future<void> initialize({required String appTitle, String? appId}) async {
    if (_initialized) return;
    _initialized = true;

    _deckA = _createDeck(isA: true);
    _deckB = _createDeck(isA: false);
    _drmDeck = _createDrmDeck();

    _getWebDrmBridge()?.setErrorCallback(
      ((JSString msg) {
        if (!_drmActive || _disposed || !_hasActiveSource) return;
        final text = msg.toDart;
        _log.warning('Shaka Widevine DRM error: $text');
        _errorController.add(text);
      }).toJS,
    );

    _setupMediaSessionHandlers();

    _pollTimer = Timer.periodic(
      const Duration(milliseconds: 120),
      (_) => _tick(),
    );
  }

  web.HTMLAudioElement _createDeck({required bool isA}) {
    final el = web.HTMLAudioElement()
      ..crossOrigin = 'anonymous'
      ..preload = 'auto';

    el.addEventListener(
      'ended',
      ((web.Event _) {
        final isActive =
            !_drmActive && ((isA && _aIsActive) || (!isA && !_aIsActive));
        if (!isActive || _disposed) return;
        _onActiveDeckEnded();
      }).toJS,
    );

    el.addEventListener(
      'error',
      ((web.Event _) {
        final isActive =
            !_drmActive && ((isA && _aIsActive) || (!isA && !_aIsActive));
        if (!isActive || _disposed || !_hasActiveSource) return;
        final err = el.error;
        final code = err?.code ?? 0;
        final msg = err?.message ?? 'Web audio playback error (code $code)';
        _log.warning('HTMLAudioElement error: $msg');
        _errorController.add(msg);
      }).toJS,
    );

    el.addEventListener(
      'waiting',
      ((web.Event _) {
        final isActive =
            !_drmActive && ((isA && _aIsActive) || (!isA && !_aIsActive));
        if (!isActive || _disposed) return;
        _processingState = AudioProcessingState.buffering;
        _emitSnapshot();
      }).toJS,
    );

    el.addEventListener(
      'canplay',
      ((web.Event _) {
        final isActive =
            !_drmActive && ((isA && _aIsActive) || (!isA && !_aIsActive));
        if (!isActive || _disposed) return;
        if (_processingState == AudioProcessingState.loading ||
            _processingState == AudioProcessingState.buffering) {
          _processingState = AudioProcessingState.ready;
          _emitSnapshot();
        }
      }).toJS,
    );

    el.addEventListener(
      'playing',
      ((web.Event _) {
        final isActive =
            !_drmActive && ((isA && _aIsActive) || (!isA && !_aIsActive));
        if (!isActive || _disposed) return;
        _playing = true;
        if (_processingState != AudioProcessingState.ready) {
          _processingState = AudioProcessingState.ready;
        }
        _emitSnapshot();
      }).toJS,
    );

    el.addEventListener(
      'timeupdate',
      ((web.Event _) {
        final isActive =
            !_drmActive && ((isA && _aIsActive) || (!isA && !_aIsActive));
        if (!isActive || _disposed) return;
        if (!el.paused &&
            el.readyState >= 3 &&
            (_processingState == AudioProcessingState.loading ||
                _processingState == AudioProcessingState.buffering)) {
          _playing = true;
          _processingState = AudioProcessingState.ready;
          _emitSnapshot();
        }
      }).toJS,
    );

    return el;
  }

  /// Dedicated `<audio>` element for Widevine EME/MSE playback via Shaka Player.
  /// Never connected to `AudioContext` because browsers mute `createMediaElementSource`
  /// on EME-protected media elements.
  web.HTMLAudioElement _createDrmDeck() {
    final el = web.HTMLAudioElement()..preload = 'auto';

    el.addEventListener(
      'ended',
      ((web.Event _) {
        if (!_drmActive || _disposed) return;
        _onActiveDeckEnded();
      }).toJS,
    );

    el.addEventListener(
      'error',
      ((web.Event _) {
        if (!_drmActive || _disposed || !_hasActiveSource) return;
        final err = el.error;
        final code = err?.code ?? 0;
        final msg =
            err?.message ?? 'Web Widevine DRM playback error (code $code)';
        _log.warning('DRM HTMLAudioElement error: $msg');
        _errorController.add(msg);
      }).toJS,
    );

    el.addEventListener(
      'waiting',
      ((web.Event _) {
        if (!_drmActive || _disposed) return;
        _processingState = AudioProcessingState.buffering;
        _emitSnapshot();
      }).toJS,
    );

    el.addEventListener(
      'canplay',
      ((web.Event _) {
        if (!_drmActive || _disposed) return;
        if (_processingState == AudioProcessingState.loading ||
            _processingState == AudioProcessingState.buffering) {
          _processingState = AudioProcessingState.ready;
          _emitSnapshot();
        }
      }).toJS,
    );

    el.addEventListener(
      'playing',
      ((web.Event _) {
        if (!_drmActive || _disposed) return;
        _playing = true;
        if (_processingState != AudioProcessingState.ready) {
          _processingState = AudioProcessingState.ready;
        }
        _emitSnapshot();
      }).toJS,
    );

    el.addEventListener(
      'timeupdate',
      ((web.Event _) {
        if (!_drmActive || _disposed) return;
        if (!el.paused &&
            el.readyState >= 3 &&
            (_processingState == AudioProcessingState.loading ||
                _processingState == AudioProcessingState.buffering)) {
          _playing = true;
          _processingState = AudioProcessingState.ready;
          _emitSnapshot();
        }
      }).toJS,
    );

    return el;
  }

  void _ensureAudioGraph() {
    if (_ctx != null) {
      if (_ctx!.state == 'suspended') {
        _ctx!.resume();
      }
      return;
    }
    try {
      final ctx = web.AudioContext();
      _ctx = ctx;

      final srcA = ctx.createMediaElementSource(_deckA);
      final srcB = ctx.createMediaElementSource(_deckB);
      final gainA = ctx.createGain();
      final gainB = ctx.createGain();
      final master = ctx.createGain();
      final analyser = ctx.createAnalyser()
        ..fftSize = 256
        ..smoothingTimeConstant = 0.72;

      _gainA = gainA;
      _gainB = gainB;
      _masterGain = master;
      _analyser = analyser;
      _fftBytes = Uint8List(analyser.frequencyBinCount);

      gainA.gain.value = _aIsActive ? 1.0 : 0.0;
      gainB.gain.value = _aIsActive ? 0.0 : 1.0;

      // 10-band peaking EQ chain
      _eqFilters.clear();
      web.AudioNode chainHead = master;
      for (int i = 0; i < _eqFreqs.length; i++) {
        final filter = ctx.createBiquadFilter()
          ..type = 'peaking'
          ..Q.value = 1.41;
        filter.frequency.value = _eqFreqs[i];
        filter.gain.value = _eqEnabled ? _eqGainsDb[i] : 0.0;
        _eqFilters.add(filter);
      }

      if (_eqFilters.isNotEmpty) {
        srcA.connect(gainA);
        srcB.connect(gainB);
        gainA.connect(_eqFilters.first);
        gainB.connect(_eqFilters.first);
        for (int i = 0; i < _eqFilters.length - 1; i++) {
          _eqFilters[i].connect(_eqFilters[i + 1]);
        }
        _eqFilters.last.connect(master);
        chainHead = master;
      } else {
        srcA.connect(gainA);
        srcB.connect(gainB);
        gainA.connect(master);
        gainB.connect(master);
      }

      chainHead.connect(analyser);
      analyser.connect(ctx.destination);

      _applyMasterGain();
    } catch (e) {
      _log.warning('Could not initialize Web Audio API graph: $e');
    }
  }

  void _applyMasterGain() {
    double normLinear = 1.0;
    if (_normEnabled) {
      final trackLoudnessDb = _activeLoudnessDb ?? -14.0;
      final deltaDb = (_normTargetLufs - trackLoudnessDb).clamp(-12.0, 12.0);
      normLinear = math.pow(10.0, deltaDb / 20.0).toDouble();
    }
    final perceptualVolume = _volume * _volume;
    final effective = (perceptualVolume * normLinear).clamp(0.0, 2.0);
    if (_initialized) {
      _drmDeck.volume = effective.clamp(0.0, 1.0);
    }
    if (_masterGain != null) {
      _masterGain!.gain.value = effective;
      _deckA.volume = 1.0;
      _deckB.volume = 1.0;
    } else if (_initialized) {
      final clamped = effective.clamp(0.0, 1.0);
      _deckA.volume = clamped;
      _deckB.volume = clamped;
    }
  }

  String _resolveStreamUrl(SaturnAudioSource source) {
    final uri = source.uri;
    if (uri.scheme == 'http' || uri.scheme == 'https') {
      String? ct;
      final fmt = source.format?.toUpperCase() ?? '';
      if (fmt.contains('FLAC')) {
        ct = 'audio/flac';
      } else if (fmt.contains('MP3')) {
        ct = 'audio/mpeg';
      } else if (fmt.contains('AAC') || fmt.contains('M4A')) {
        ct = 'audio/mp4';
      } else if (fmt.contains('OGG') || fmt.contains('OPUS')) {
        ct = 'audio/ogg';
      }
      return WebBackend.streamUrl(
        uri.toString(),
        blowfishStripeKey: source.blowfishStripeKey,
        headers: source.headers.isEmpty ? null : source.headers,
        contentType: ct,
      );
    }
    return uri.toString();
  }

  @override
  Future<void> setTrack(
    SaturnAudioSource source, {
    Duration initialPosition = Duration.zero,
    bool autoPlay = false,
  }) async {
    if (!_initialized) {
      await initialize(appTitle: 'Saturn');
    }
    final gen = ++_loadGeneration;
    _crossfadeActive = false;
    _activeLoudnessDb = source.loudnessDb;
    _applyMasterGain();

    // Stop any preloaded next deck playback
    _nextDeck.pause();
    _nextDeck.currentTime = 0;

    if (source.isDrmProtected) {
      _deckA.pause();
      _deckB.pause();
      _drmDeck.pause();
      _hasNextSource = false;
      _drmActive = true;
      _hasActiveSource = true;
      _position = initialPosition;
      _duration = source.tag.duration;
      _playing = false;
      _processingState = AudioProcessingState.loading;
      _emitSnapshot();

      final bridge = _getWebDrmBridge();
      if (bridge == null) {
        _processingState = AudioProcessingState.idle;
        _emitSnapshot();
        _errorController.add(
          'Widevine DRM bridge (saturn_web_drm.js) is not loaded.',
        );
        return;
      }

      try {
        final proxyBaseUrl = '${web.window.location.origin}/api/proxy';
        await bridge
            .load(
              _drmDeck,
              source.uri.toString(),
              source.drm!.licenseUrl,
              jsonEncode(source.drm!.licenseHeaders),
              jsonEncode(source.headers),
              proxyBaseUrl,
              initialPosition.inMilliseconds / 1000.0,
            )
            .toDart;
      } catch (e) {
        if (_disposed || gen != _loadGeneration) return;
        final msg = e.toString();
        _log.warning('Widevine DRM load failed: $msg');
        _playing = false;
        _processingState = AudioProcessingState.idle;
        _emitSnapshot();
        _errorController.add(msg);
        return;
      }

      if (_disposed || gen != _loadGeneration) return;
      _drmDeck.playbackRate = _speed;
      _applyMasterGain();
      if (autoPlay) {
        await play();
      } else {
        _playing = false;
        _processingState = AudioProcessingState.ready;
        _emitSnapshot();
      }
      return;
    }

    if (_drmActive) {
      _drmActive = false;
      _drmDeck.pause();
      final bridge = _getWebDrmBridge();
      if (bridge != null) {
        unawaited(bridge.unload().toDart.catchError((_) => null));
      }
    }

    final deck = _activeDeck;
    deck.pause();
    deck.src = _resolveStreamUrl(source);
    deck.playbackRate = _speed;
    _hasActiveSource = true;
    _position = initialPosition;
    _duration = source.tag.duration;
    _processingState = AudioProcessingState.loading;

    if (_activeGain != null && _nextGain != null && _ctx != null) {
      final now = _ctx!.currentTime;
      _activeGain!.gain.cancelScheduledValues(now);
      _nextGain!.gain.cancelScheduledValues(now);
      _activeGain!.gain.value = 1.0;
      _nextGain!.gain.value = 0.0;
    }

    if (initialPosition > Duration.zero) {
      final targetSec = initialPosition.inMilliseconds / 1000.0;
      var seekApplied = false;
      void applySeek(web.Event _) {
        if (seekApplied) return;
        try {
          if ((deck.currentTime - targetSec).abs() > 0.75) {
            deck.currentTime = targetSec;
          }
          if ((deck.currentTime - targetSec).abs() <= 1.0) {
            seekApplied = true;
          }
        } catch (_) {}
      }
      deck.addEventListener(
        'loadedmetadata',
        applySeek.toJS,
        web.AddEventListenerOptions(once: true),
      );
      deck.addEventListener(
        'canplay',
        applySeek.toJS,
        web.AddEventListenerOptions(once: true),
      );
    }

    deck.load();

    if (autoPlay) {
      await play();
    } else {
      _playing = false;
      _emitSnapshot();
    }
  }

  @override
  Future<bool> setNextTrack(SaturnAudioSource? source) async {
    if (!_initialized || _crossfadeActive) return false;
    if (source == null || _drmActive || source.isDrmProtected) {
      _hasNextSource = false;
      _nextDeck.pause();
      _nextDeck.removeAttribute('src');
      _nextDeck.load();
      return source == null;
    }
    _nextDeck.pause();
    _nextDeck.src = _resolveStreamUrl(source);
    _nextDeck.playbackRate = _speed;
    _nextDeck.load();
    _hasNextSource = true;
    return true;
  }

  @override
  Future<void> play() async {
    if (!_initialized || !_hasActiveSource) return;
    if (!_drmActive) {
      _ensureAudioGraph();
    }
    try {
      await _activeDeck.play().toDart;
      _playing = true;
      if (_processingState == AudioProcessingState.idle ||
          _processingState == AudioProcessingState.completed) {
        _processingState = AudioProcessingState.ready;
      }
      _emitSnapshot();
    } catch (e) {
      _log.warning('WebAudioEngine.play failed (autoplay policy?): $e');
      _playing = false;
      _emitSnapshot();
    }
  }

  @override
  Future<void> pause() async {
    if (!_initialized) return;
    _activeDeck.pause();
    if (_crossfadeActive) {
      _nextDeck.pause();
    }
    _playing = false;
    _emitSnapshot();
  }

  @override
  Future<void> stop() async {
    if (!_initialized) return;
    _loadGeneration++;
    _crossfadeActive = false;
    _deckA.pause();
    _deckA.currentTime = 0;
    _deckB.pause();
    _deckB.currentTime = 0;
    _drmDeck.pause();
    if (_drmActive) {
      _drmActive = false;
      final bridge = _getWebDrmBridge();
      if (bridge != null) {
        unawaited(bridge.unload().toDart.catchError((_) => null));
      }
    }
    _playing = false;
    _position = Duration.zero;
    _processingState = AudioProcessingState.idle;
    _emitSnapshot();
  }

  @override
  Future<void> seek(Duration position) async {
    if (!_initialized || !_hasActiveSource) return;
    final clampedMs = position.inMilliseconds.clamp(
      0,
      _duration?.inMilliseconds ?? position.inMilliseconds,
    );
    _position = Duration(milliseconds: clampedMs);
    try {
      _activeDeck.currentTime = clampedMs / 1000.0;
    } catch (_) {}
    _emitSnapshot();
  }

  @override
  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    _applyMasterGain();
    _emitSnapshot();
  }

  @override
  Future<void> setSpeed(double speed) async {
    _speed = speed.clamp(0.25, 4.0);
    if (_initialized) {
      _deckA.playbackRate = _speed;
      _deckB.playbackRate = _speed;
      _drmDeck.playbackRate = _speed;
    }
    _emitSnapshot();
  }

  @override
  Future<void> setCrossfadeSeconds(double seconds) async {
    _crossfadeSeconds = seconds.clamp(0.0, 15.0);
  }

  @override
  Future<void> setNormalization({
    required bool enabled,
    required double targetLufs,
  }) async {
    _normEnabled = enabled;
    _normTargetLufs = targetLufs;
    _applyMasterGain();
  }

  @override
  Future<void> setActiveTrackLoudness(double? loudnessDb) async {
    _activeLoudnessDb = loudnessDb;
    _applyMasterGain();
  }

  @override
  Future<void> setEqualizer({
    required bool enabled,
    required List<double> bandGainsDb,
  }) async {
    _eqEnabled = enabled;
    if (bandGainsDb.length == 10) {
      _eqGainsDb = List<double>.from(bandGainsDb);
    }
    for (int i = 0; i < _eqFilters.length && i < _eqGainsDb.length; i++) {
      _eqFilters[i].gain.value = _eqEnabled ? _eqGainsDb[i] : 0.0;
    }
  }

  @override
  Future<void> setExclusiveMode(bool enabled) async {}

  @override
  Future<void> setBitPerfectMode(bool enabled) async {}

  @override
  Future<List<AudioOutputDevice>> listOutputDevices() async => const [];

  @override
  Future<void> setOutputDevice(String? deviceId) async {}

  @override
  bool get isExclusiveActive => false;

  @override
  void setVisualizerActive(bool active) {}

  @override
  List<double> getVisualizerBands({int bandCount = 32}) {
    final analyser = _analyser;
    final bytes = _fftBytes;
    if (_drmActive ||
        !_playing ||
        analyser == null ||
        bytes == null ||
        bandCount <= 0) {
      return List<double>.filled(bandCount, 0.0);
    }
    analyser.getByteFrequencyData(bytes.toJS);
    final binCount = bytes.length;
    if (binCount == 0) return List<double>.filled(bandCount, 0.0);

    final out = List<double>.filled(bandCount, 0.0);
    double sampleAt(double f) {
      final k = f.floor().clamp(0, binCount - 1);
      if (k >= binCount - 1) return bytes[binCount - 1].toDouble();
      final t = f - k;
      return (1.0 - t) * bytes[k] + t * bytes[k + 1];
    }

    for (int b = 0; b < bandCount; b++) {
      final start = (math.pow(binCount, b / bandCount) - 1.0)
          .clamp(0.0, (binCount - 1).toDouble());
      final end = (math.pow(binCount, (b + 1) / bandCount) - 1.0)
          .clamp(0.0, (binCount - 1).toDouble());
      final ka = start.floor();
      final kb = end.floor();
      final double avg;
      if (ka == kb) {
        avg = 0.5 * (sampleAt(start) + sampleAt(end));
      } else {
        final wa = (ka + 1).toDouble() - start;
        final valA = sampleAt(start);
        final valKa1 = bytes[(ka + 1).clamp(0, binCount - 1)].toDouble();
        var total = wa * 0.5 * (valA + valKa1);

        for (int k = ka + 1; k < kb; k++) {
          total += 0.5 * (bytes[k] + bytes[(k + 1).clamp(0, binCount - 1)]);
        }

        final wb = end - kb.toDouble();
        final valKb = bytes[kb.clamp(0, binCount - 1)].toDouble();
        final valB = sampleAt(end);
        total += wb * 0.5 * (valKb + valB);

        final span = end - start;
        avg = span > 1e-5 ? total / span : total;
      }
      out[b] = (avg / 255.0).clamp(0.0, 1.0);
    }
    return out;
  }

  void _tick() {
    if (_disposed || !_hasActiveSource) return;
    final deck = _activeDeck;
    final ct = deck.currentTime;
    if (ct.isFinite && ct >= 0) {
      _position = Duration(milliseconds: (ct * 1000).round());
    }

    final dur = deck.duration;
    if (dur.isFinite && dur > 0) {
      _duration = Duration(milliseconds: (dur * 1000).round());
    }

    final buffered = deck.buffered;
    if (buffered.length > 0) {
      final bEnd = buffered.end(buffered.length - 1);
      if (bEnd.isFinite && bEnd >= 0) {
        _bufferedPosition = Duration(milliseconds: (bEnd * 1000).round());
      }
    }

    _playing = !deck.paused && !deck.ended;

    // Trigger smooth Web Audio crossfade if enabled and next deck is ready
    if (_playing &&
        !_crossfadeActive &&
        _crossfadeSeconds > 0.2 &&
        _hasNextSource &&
        dur.isFinite &&
        dur > _crossfadeSeconds + 1.0) {
      final remaining = dur - ct;
      if (remaining > 0 && remaining <= _crossfadeSeconds) {
        _startCrossfade(remaining);
      }
    }

    _emitSnapshot();
  }

  void _startCrossfade(double fadeSeconds) {
    _crossfadeActive = true;
    _ensureAudioGraph();

    final outGain = _activeGain;
    final inGain = _nextGain;
    final ctx = _ctx;

    _nextDeck.currentTime = 0;
    _nextDeck.playbackRate = _speed;
    _nextDeck.play();

    if (ctx != null && outGain != null && inGain != null) {
      final now = ctx.currentTime;
      outGain.gain.cancelScheduledValues(now);
      inGain.gain.cancelScheduledValues(now);
      outGain.gain.setValueAtTime(1.0, now);
      outGain.gain.linearRampToValueAtTime(0.0, now + fadeSeconds);
      inGain.gain.setValueAtTime(0.0, now);
      inGain.gain.linearRampToValueAtTime(1.0, now + fadeSeconds);
    }
  }

  void _onActiveDeckEnded() {
    if (_hasNextSource) {
      final wasCrossfading = _crossfadeActive;
      _crossfadeActive = false;

      // Promote next deck to active
      final oldDeck = _activeDeck;
      oldDeck.pause();
      oldDeck.currentTime = 0;

      _aIsActive = !_aIsActive;
      _hasNextSource = false;

      if (_ctx != null && _activeGain != null && _nextGain != null) {
        final now = _ctx!.currentTime;
        _activeGain!.gain.cancelScheduledValues(now);
        _nextGain!.gain.cancelScheduledValues(now);
        _activeGain!.gain.value = 1.0;
        _nextGain!.gain.value = 0.0;
      }

      if (!wasCrossfading) {
        _activeDeck.currentTime = 0;
        _activeDeck.playbackRate = _speed;
        _activeDeck.play();
      }

      _playing = true;
      _position = Duration.zero;
      _processingState = AudioProcessingState.ready;
      _emitSnapshot();
      _nextTransitionController.add(null);
    } else {
      _playing = false;
      _processingState = AudioProcessingState.completed;
      _emitSnapshot();
      _completedController.add(null);
    }
  }

  void _emitSnapshot() {
    if (_disposed) return;
    _stateController.add(
      AudioEngineSnapshot(
        processingState: _processingState,
        playing: _playing,
        position: _position,
        bufferedPosition: _bufferedPosition,
        duration: _duration,
        speed: _speed,
        volume: _volume,
      ),
    );
  }

  void _setupMediaSessionHandlers() {
    try {
      final ms = web.window.navigator.mediaSession;
      ms.setActionHandler(
        'play',
        (() {
          _osControlController.add(
            const OsMediaControlEvent(OsMediaControlAction.play),
          );
        }).toJS,
      );
      ms.setActionHandler(
        'pause',
        (() {
          _osControlController.add(
            const OsMediaControlEvent(OsMediaControlAction.pause),
          );
        }).toJS,
      );
      ms.setActionHandler(
        'stop',
        (() {
          _osControlController.add(
            const OsMediaControlEvent(OsMediaControlAction.stop),
          );
        }).toJS,
      );
      ms.setActionHandler(
        'previoustrack',
        (() {
          _osControlController.add(
            const OsMediaControlEvent(OsMediaControlAction.previous),
          );
        }).toJS,
      );
      ms.setActionHandler(
        'nexttrack',
        (() {
          _osControlController.add(
            const OsMediaControlEvent(OsMediaControlAction.next),
          );
        }).toJS,
      );
      ms.setActionHandler(
        'seekto',
        ((JSObject? details) {
          if (details != null) {
            final raw = details.getProperty('seekTime'.toJS);
            if (raw.isA<JSNumber>()) {
              final seekSec = (raw as JSNumber).toDartDouble;
              if (seekSec.isFinite && seekSec >= 0) {
                _osControlController.add(
                  OsMediaControlEvent(
                    OsMediaControlAction.seek,
                    seekPosition: Duration(
                      milliseconds: (seekSec * 1000).round(),
                    ),
                  ),
                );
              }
            }
          }
        }).toJS,
      );
    } catch (_) {}
  }

  @override
  Future<void> updateOsMediaMetadata({
    required String title,
    String? artist,
    String? album,
    String? artUrl,
    Duration? duration,
  }) async {
    try {
      final ms = web.window.navigator.mediaSession;
      final artwork = <web.MediaImage>[];
      if (artUrl != null && artUrl.isNotEmpty) {
        artwork.add(
          web.MediaImage(
            src: WebBackend.proxyImageUrl(artUrl),
            sizes: '512x512',
            type: 'image/jpeg',
          ),
        );
      }
      ms.metadata = web.MediaMetadata(
        web.MediaMetadataInit(
          title: title,
          artist: artist ?? '',
          album: album ?? '',
          artwork: artwork.toJS,
        ),
      );
    } catch (_) {}
  }

  @override
  Future<void> updateOsPlaybackState({
    required bool playing,
    required Duration position,
    bool isRemote = false,
    bool buffering = false,
  }) async {
    try {
      final ms = web.window.navigator.mediaSession;
      ms.playbackState = playing ? 'playing' : 'paused';
      final dur = _duration;
      if (dur != null && dur > Duration.zero) {
        final durSec = dur.inMilliseconds / 1000.0;
        final posSec = (position.inMilliseconds / 1000.0).clamp(0.0, durSec);
        ms.setPositionState(
          web.MediaPositionState(
            duration: durSec,
            playbackRate: _speed,
            position: posSec,
          ),
        );
      }
    } catch (_) {}
  }

  @override
  Future<void> updateOsModes({
    required bool shuffle,
    required AudioServiceRepeatMode repeatMode,
    required double volume,
  }) async {}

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
    _pollTimer?.cancel();
    _pollTimer = null;
    if (_initialized) {
      _deckA.pause();
      _deckB.pause();
      _drmDeck.pause();
      final bridge = _getWebDrmBridge();
      if (bridge != null) {
        unawaited(bridge.destroy().toDart.catchError((_) => null));
      }
    }
    try {
      _ctx?.close();
    } catch (_) {}
    await _stateController.close();
    await _completedController.close();
    await _nextTransitionController.close();
    await _errorController.close();
    await _osControlController.close();
  }
}
