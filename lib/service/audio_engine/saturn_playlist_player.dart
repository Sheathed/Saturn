import 'dart:async';

import 'package:rxdart/rxdart.dart';
import 'package:logging/logging.dart';

import '../saturn_audio_models.dart';
import 'audio_engine_factory.dart';
import 'saturn_audio_engine.dart';
import '../../utils/logging.dart';

/// Event emitted when playback state or position changes.
class SaturnPlayerEvent {
  final AudioProcessingState processingState;
  final bool playing;
  final Duration position;
  final Duration bufferedPosition;
  final Duration? duration;
  final double speed;
  final int? currentIndex;

  const SaturnPlayerEvent({
    this.processingState = AudioProcessingState.idle,
    this.playing = false,
    this.position = Duration.zero,
    this.bufferedPosition = Duration.zero,
    this.duration,
    this.speed = 1.0,
    this.currentIndex,
  });
}

class SaturnPlayerError {
  final String message;
  final int? index;

  const SaturnPlayerError(this.message, {this.index});

  @override
  String toString() => message;
}

class SaturnSequenceState {
  final List<SaturnAudioSource> sequence;
  final int? currentIndex;

  const SaturnSequenceState(this.sequence, this.currentIndex);

  SaturnAudioSource? get currentSource {
    final idx = currentIndex;
    if (idx == null || idx < 0 || idx >= sequence.length) return null;
    return sequence[idx];
  }
}

/// Playlist-aware player sitting directly on top of [SaturnAudioEngine]
/// (`HybridAudioEngine`: Rust `saturn_audio_core` + Android Media3 DRM fallback).
///
/// Manages the ordered list of [SaturnAudioSource]s, automatically preloads the
/// next track onto Rust Deck B for true gapless & equal-power crossfade, and
/// cleanly handles seamless Deck A -> Deck B transitions.
class SaturnPlaylistPlayer {
  final SaturnAudioEngine engine;

  /// Optional fresh-source resolver invoked right before playback opens a
  /// track (resolves by `(platformId, id)` or local offline file path so
  /// restored/paused tracks never hit expired stream URLs).
  final Future<SaturnAudioSource?> Function(MediaItem item)? sourceResolver;

  final List<SaturnAudioSource> _sources = [];
  int? _currentIndex;
  LoopMode _loopMode = LoopMode.off;
  double _volume = 1.0;
  double _speed = 1.0;
  bool _disposed = false;
  bool _deckLoaded = false;
  bool _loadingTrack = false;
  bool _desiredPlaying = false;
  int _loadGeneration = 0;
  DateTime? _pausedAt;
  int _streamRecoveryAttempts = 0;
  String? _preloadedNextTrackId;
  Duration _pendingInitialPosition = Duration.zero;

  static const Duration _staleStreamThreshold = Duration(minutes: 5);

  final _playerEventSubject = BehaviorSubject<SaturnPlayerEvent>.seeded(
    const SaturnPlayerEvent(),
  );
  final _processingStateSubject = BehaviorSubject<AudioProcessingState>.seeded(
    AudioProcessingState.idle,
  );
  final _currentIndexSubject = BehaviorSubject<int?>.seeded(null);
  final _durationSubject = BehaviorSubject<Duration?>.seeded(null);
  final _positionSubject = BehaviorSubject<Duration>.seeded(Duration.zero);
  final _volumeSubject = BehaviorSubject<double>.seeded(1.0);
  final _errorController = StreamController<SaturnPlayerError>.broadcast();

  final List<StreamSubscription<dynamic>> _subs = [];

  SaturnPlaylistPlayer({SaturnAudioEngine? engine, this.sourceResolver})
    : engine = engine ?? createPlatformAudioEngine();

  Future<void> initialize({required String appTitle, String? appId}) async {
    await engine.initialize(appTitle: appTitle, appId: appId);

    _subs.add(
      engine.stateStream.listen((snap) {
        if (_disposed) return;
        if (_loadingTrack) {
          // Suppress stale state snapshots from the previous track while the
          // newly selected track is resolving its stream URL.
          return;
        }
        if (snap.processingState == AudioProcessingState.ready &&
            snap.playing &&
            snap.position >= const Duration(seconds: 5)) {
          _streamRecoveryAttempts = 0;
        }
        // When there is a next track (or repeat-one), `trackCompletedStream`
        // handles seamless advancement; don't forward `completed` to
        // AudioPlayerHandler or it will race and double-advance / pause.
        if (snap.processingState == AudioProcessingState.completed &&
            (_loopMode == LoopMode.one || _computeNextIndex() != null)) {
          return;
        }
        _processingStateSubject.add(snap.processingState);
        _positionSubject.add(snap.position);
        if (snap.duration != null) {
          _durationSubject.add(snap.duration);
        }
        _playerEventSubject.add(
          SaturnPlayerEvent(
            processingState: snap.processingState,
            playing: snap.playing,
            position: snap.position,
            bufferedPosition: snap.bufferedPosition,
            duration: snap.duration,
            speed: snap.speed,
            currentIndex: _currentIndex,
          ),
        );
      }),
    );

    _subs.add(
      engine.nextTrackTransitionStream.listen((_) {
        if (_disposed || _loadingTrack) return;
        // Rust seamlessly promoted Deck B -> Deck A (gapless or crossfade).
        // If the queue was shuffled during the crossfade, match the promoted
        // track by its preloaded MediaItem ID so UI metadata stays accurate.
        int? nextIdx = _computeNextIndex();
        if (_preloadedNextTrackId != null) {
          final matched = _sources.indexWhere(
            (s) => s.tag.id == _preloadedNextTrackId,
          );
          if (matched != -1) {
            nextIdx = matched;
          }
        }
        _preloadedNextTrackId = null;
        if (nextIdx != null && nextIdx < _sources.length) {
          _currentIndex = nextIdx;
          _streamRecoveryAttempts = 0;
          _currentIndexSubject.add(_currentIndex);
          _durationSubject.add(_sources[nextIdx].tag.duration);
          unawaited(_syncNextDeck());
        }
      }),
    );

    _subs.add(
      engine.trackCompletedStream.listen((_) {
        if (_disposed || _loadingTrack) return;
        // Guard against premature stream EOF (e.g. truncated HTTP/HLS stream
        // dropping after 1-2s on a multi-minute song): recover at the current
        // position instead of cascading skips through the queue.
        final idx = _currentIndex;
        final src = audioSource;
        final expectedDur = engine.duration ?? src?.tag.duration;
        final pos = engine.position;
        final prematureEof =
            expectedDur != null &&
            expectedDur >= const Duration(seconds: 15) &&
            pos < expectedDur - const Duration(seconds: 8);
        if (prematureEof && idx != null && src != null) {
          final isHttp =
              src.uri.scheme == 'http' || src.uri.scheme == 'https';
          if (_desiredPlaying &&
              isHttp &&
              sourceResolver != null &&
              _streamRecoveryAttempts < 2) {
            _streamRecoveryAttempts++;
            final gen = ++_loadGeneration;
            _loadingTrack = true;
            unawaited(
              _resolveFreshSource(idx).then((fresh) async {
                if (_disposed || gen != _loadGeneration) return;
                _loadingTrack = false;
                await _safeSetTrack(
                  fresh,
                  initialPosition: pos,
                  autoPlay: _desiredPlaying,
                );
                if (_disposed || gen != _loadGeneration) return;
                unawaited(_syncNextDeck(expectedGeneration: gen));
              }),
            );
            return;
          }
          _desiredPlaying = false;
          _errorController.add(
            SaturnPlayerError(
              'Stream ended unexpectedly at ${pos.inSeconds}s',
              index: idx,
            ),
          );
          return;
        }
        if (_loopMode == LoopMode.one && _currentIndex != null) {
          unawaited(seek(Duration.zero).then((_) => play()));
          return;
        }
        // If there was no preloaded next deck (e.g. end of queue or DRM track),
        // advance if another track exists, otherwise stay in completed state.
        final nextIdx = _computeNextIndex();
        if (nextIdx != null && nextIdx < _sources.length) {
          final gen = ++_loadGeneration;
          _desiredPlaying = true;
          _loadingTrack = true;
          _currentIndex = nextIdx;
          _currentIndexSubject.add(_currentIndex);
          unawaited(
            _resolveFreshSource(nextIdx).then((fresh) async {
              if (_disposed || gen != _loadGeneration) return;
              _loadingTrack = false;
              await _safeSetTrack(fresh, autoPlay: _desiredPlaying);
              if (_disposed || gen != _loadGeneration) return;
              unawaited(_syncNextDeck(expectedGeneration: gen));
            }),
          );
        } else {
          _desiredPlaying = false;
          _processingStateSubject.add(AudioProcessingState.completed);
        }
      }),
    );

    _subs.add(
      engine.errorStream.listen((msg) {
        if (_disposed) return;
        // If an HTTP stream expired or dropped mid-playback (e.g. after a long
        // pause, cellular handoff, or CDN timeout), transparently refresh the
        // signed URL and resume at the current position instead of pausing.
        final idx = _currentIndex;
        final src = audioSource;
        final isHttp =
            src != null &&
            (src.uri.scheme == 'http' || src.uri.scheme == 'https');
        if (_desiredPlaying &&
            isHttp &&
            sourceResolver != null &&
            idx != null &&
            _streamRecoveryAttempts < 2 &&
            !_loadingTrack) {
          _streamRecoveryAttempts++;
          final resumePos = engine.position;
          final gen = ++_loadGeneration;
          _loadingTrack = true;
          unawaited(
            _resolveFreshSource(idx).then((fresh) async {
              if (_disposed || gen != _loadGeneration) return;
              _loadingTrack = false;
              await _safeSetTrack(
                fresh,
                initialPosition: resumePos,
                autoPlay: _desiredPlaying,
              );
              if (_disposed || gen != _loadGeneration) return;
              unawaited(_syncNextDeck(expectedGeneration: gen));
            }),
          );
          return;
        }
        _desiredPlaying = false;
        _errorController.add(SaturnPlayerError(msg, index: _currentIndex));
      }),
    );
  }

  List<SaturnAudioSource> get audioSources => List.unmodifiable(_sources);

  // Selection checks must not copy the entire playlist on every button press.
  int get sourceCount => _sources.length;
  SaturnAudioSource sourceAt(int index) => _sources[index];
  SaturnAudioSource? get audioSource =>
      _currentIndex != null &&
              _currentIndex! >= 0 &&
              _currentIndex! < _sources.length
          ? _sources[_currentIndex!]
          : null;

  SaturnSequenceState get sequenceState =>
      SaturnSequenceState(List.unmodifiable(_sources), _currentIndex);

  int? get currentIndex => _currentIndex;
  bool get playing => _loadingTrack ? _desiredPlaying : engine.playing;
  AudioProcessingState get processingState =>
      _loadingTrack
          ? AudioProcessingState.loading
          : !_deckLoaded && _currentIndex != null
              ? AudioProcessingState.ready
              : engine.processingState;
  Duration get position => _loadingTrack
      ? _positionSubject.value
      : (!_deckLoaded && _currentIndex != null
            ? _pendingInitialPosition
            : engine.position);
  Duration get bufferedPosition =>
      _loadingTrack ? Duration.zero : engine.bufferedPosition;
  Duration? get duration => _loadingTrack
      ? (_durationSubject.value ?? audioSource?.tag.duration)
      : (engine.duration ?? audioSource?.tag.duration);
  double get speed => _speed;
  double get volume => _volume;
  LoopMode get loopMode => _loopMode;
  SaturnPlayerEvent get playerEvent => _playerEventSubject.value;

  Stream<SaturnPlayerEvent> get playerEventStream => _playerEventSubject.stream;
  Stream<bool> get playingStream =>
      _playerEventSubject.stream.map((e) => e.playing).distinct();
  Stream<SaturnSequenceState> get sequenceStateStream =>
      _currentIndexSubject.stream.map((_) => sequenceState);
  Stream<AudioProcessingState> get processingStateStream =>
      _processingStateSubject.stream.distinct();
  Stream<int?> get currentIndexStream => _currentIndexSubject.stream;
  Stream<Duration?> get durationStream => _durationSubject.stream.distinct();
  Stream<Duration> get positionStream => _positionSubject.stream;
  Stream<double> get volumeStream => _volumeSubject.stream.distinct();
  Stream<SaturnPlayerError> get errorStream => _errorController.stream;
  Stream<OsMediaControlEvent> get osControlEvents => engine.osControlEvents;

  int? _computeNextIndex() {
    final idx = _currentIndex;
    if (idx == null || _sources.isEmpty) return null;
    var candidate = _nextIndexAfter(idx);
    final visited = <int>{};
    while (candidate != null && visited.add(candidate)) {
      final source = _sources[candidate];
      if (source.uri.scheme != 'saturn-unavailable') return candidate;
      candidate = _nextIndexAfter(candidate);
    }
    return null;
  }

  int? _nextIndexAfter(int index) {
    if (_loopMode == LoopMode.one) return index;
    if (index + 1 < _sources.length) return index + 1;
    if (_loopMode == LoopMode.all) return 0;
    return null;
  }

  /// Loads a source, surfacing failures (including a source that could not be
  /// resolved to a real stream) as player errors instead of leaving the UI
  /// stuck "playing" with nothing loaded.
  Future<void> _safeSetTrack(
    SaturnAudioSource source, {
    Duration initialPosition = Duration.zero,
    bool autoPlay = false,
  }) async {
    if (source.uri.scheme == 'saturn-unavailable' ||
        source.tag.extras?['unavailable'] == true ||
        source.tag.extras?['skipPlaybackAttempt'] == true) {
      _deckLoaded = false;
      _loadingTrack = false;
      _desiredPlaying = false;
      _errorController.add(
        SaturnPlayerError('Track is unavailable', index: _currentIndex),
      );
      return;
    }
    if (source.uri.scheme == 'saturn-unresolved') {
      _deckLoaded = false;
      _loadingTrack = false;
      _desiredPlaying = false;
      appLogger.warning(
        '[Playback] Refusing unresolved source for track '
        '${source.tag.id} (${source.tag.extras?['platformId']})',
      );
      _errorController.add(
        SaturnPlayerError('Could not resolve stream', index: _currentIndex),
      );
      return;
    }
    try {
      // Clear any stale preloaded Deck B from the previous track before
      // installing the new Deck A so it can never be promoted prematurely.
      _preloadedNextTrackId = null;
      await engine.setNextTrack(null);
      await engine.setTrack(
        source,
        initialPosition: initialPosition,
        autoPlay: autoPlay,
      );
    } catch (e) {
      _deckLoaded = false;
      _loadingTrack = false;
      _desiredPlaying = false;
      Logger.root.warning(
        '[Playback] Failed to load track ${source.tag.id}: $e',
        e,
      );
      _errorController.add(SaturnPlayerError('$e', index: _currentIndex));
    }
  }

  Future<SaturnAudioSource> _resolveFreshSource(int index) async {
    final existing = _sources[index];
    final resolver = sourceResolver;
    if (resolver != null) {
      try {
        final fresh = await resolver(existing.tag);
        if (fresh != null &&
            index < _sources.length &&
            identical(_sources[index], existing)) {
          _sources[index] = fresh;
          return fresh;
        }
        appLogger.warning(
          '[Playback] Source resolver returned no source for '
          '${existing.tag.id} (${existing.tag.extras?['platformId']})',
        );
      } catch (error, stackTrace) {
        Logger.root.warning(
          '[Playback] Source resolver failed for ${existing.tag.id}: $error',
          error,
          stackTrace,
        );
      }
    }
    return existing;
  }

  Future<void> _syncNextDeck({
    bool force = false,
    int? expectedGeneration,
  }) async {
    if (_disposed || !_deckLoaded) return;
    final gen = expectedGeneration ?? _loadGeneration;
    var nextIdx = _computeNextIndex();
    final visited = <int>{};
    SaturnAudioSource? fresh;
    while (nextIdx != null &&
        nextIdx >= 0 &&
        nextIdx < _sources.length &&
        visited.add(nextIdx)) {
      final targetId = _sources[nextIdx].tag.id;
      if (!force && _preloadedNextTrackId == targetId) {
        return;
      }
      fresh = await _resolveFreshSource(nextIdx);
      if (_disposed || !_deckLoaded || gen != _loadGeneration) return;
      final nowUnavailable =
          fresh.uri.scheme == 'saturn-unavailable' ||
          fresh.tag.extras?['unavailable'] == true ||
          fresh.tag.extras?['skipPlaybackAttempt'] == true;
      if (nowUnavailable) {
        fresh = fresh.copyWith(
          uri: Uri(scheme: 'saturn-unavailable', path: fresh.tag.id),
        );
        _sources[nextIdx] = fresh;
        nextIdx = _computeNextIndex();
        continue;
      }
      final currentNextIdx = _computeNextIndex();
      if (currentNextIdx != nextIdx ||
          currentNextIdx == null ||
          currentNextIdx >= _sources.length ||
          _sources[currentNextIdx].tag.id != fresh.tag.id) {
        return;
      }
      final accepted = await engine.setNextTrack(fresh);
      if (accepted && gen == _loadGeneration) {
        _preloadedNextTrackId = fresh.tag.id;
      }
      return;
    }
    if (!force && _preloadedNextTrackId == null) {
      return;
    }
    final accepted = await engine.setNextTrack(null);
    if (accepted && gen == _loadGeneration) {
      _preloadedNextTrackId = null;
    }
  }

  /// Replaces the playlist order in-place without reloading or interrupting the
  /// currently playing Deck A (used when toggling shuffle).
  Future<void> reorderSourcesKeepingCurrent(
    List<SaturnAudioSource> sources, {
    required int currentIndex,
  }) async {
    _sources
      ..clear()
      ..addAll(sources);
    if (_sources.isEmpty) {
      _currentIndex = null;
      _currentIndexSubject.add(null);
      await _syncNextDeck(force: true);
      return;
    }
    final clampedIdx = currentIndex.clamp(0, _sources.length - 1);
    _currentIndex = clampedIdx;
    _currentIndexSubject.add(_currentIndex);
    await _syncNextDeck();
  }

  Future<void> setAudioSources(
    List<SaturnAudioSource> sources, {
    int? initialIndex = 0,
    Duration initialPosition = Duration.zero,
    bool preload = true,
  }) async {
    _sources
      ..clear()
      ..addAll(sources);

    if (_sources.isEmpty) {
      ++_loadGeneration;
      _currentIndex = null;
      _deckLoaded = false;
      _loadingTrack = false;
      _desiredPlaying = false;
      _pendingInitialPosition = Duration.zero;
      _currentIndexSubject.add(null);
      await engine.stop();
      return;
    }

    final clampedIdx = (initialIndex ?? 0).clamp(0, _sources.length - 1);
    _currentIndex = clampedIdx;
    _currentIndexSubject.add(_currentIndex);
    _durationSubject.add(_sources[clampedIdx].tag.duration);

    if (preload) {
      final gen = ++_loadGeneration;
      _deckLoaded = true;
      _loadingTrack = true;
      _streamRecoveryAttempts = 0;
      _pausedAt = null;
      _pendingInitialPosition = Duration.zero;
      _processingStateSubject.add(AudioProcessingState.loading);
      _positionSubject.add(initialPosition);
      _playerEventSubject.add(
        SaturnPlayerEvent(
          processingState: AudioProcessingState.loading,
          playing: _desiredPlaying,
          position: initialPosition,
          bufferedPosition: Duration.zero,
          duration: _sources[clampedIdx].tag.duration,
          speed: _speed,
          currentIndex: _currentIndex,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (_disposed || gen != _loadGeneration) return;
      if (engine.playing) {
        await engine.pause();
      }
      final fresh = await _resolveFreshSource(clampedIdx);
      if (_disposed || gen != _loadGeneration) return;
      _loadingTrack = false;
      await _safeSetTrack(
        fresh,
        initialPosition: initialPosition,
        autoPlay: _desiredPlaying,
      );
      if (_disposed || gen != _loadGeneration) return;
      // Preload Deck B asynchronously so the active track exits loading/buffering
      // immediately instead of waiting on the next track's network resolution.
      unawaited(_syncNextDeck(expectedGeneration: gen));
    } else {
      // Lazy restore (e.g. app startup): keep paused at initialPosition with
      // zero network I/O until the user actually presses Play.
      ++_loadGeneration;
      _deckLoaded = false;
      _loadingTrack = false;
      _desiredPlaying = false;
      _pendingInitialPosition = initialPosition;
      await engine.stop();
      _processingStateSubject.add(AudioProcessingState.ready);
      _positionSubject.add(initialPosition);
      _playerEventSubject.add(
        SaturnPlayerEvent(
          processingState: AudioProcessingState.ready,
          playing: false,
          position: initialPosition,
          bufferedPosition: Duration.zero,
          duration: _sources[clampedIdx].tag.duration,
          speed: _speed,
          currentIndex: _currentIndex,
        ),
      );
    }
  }

  /// Quietly resolves and pre-buffers the current paused track in the
  /// background (e.g. after startup restores the last queue) so pressing Play
  /// starts immediately without a buffering delay.
  Future<void> prebufferCurrentPaused() async {
    if (_disposed || _deckLoaded || _loadingTrack || _desiredPlaying) return;
    final idx = _currentIndex;
    if (idx == null || idx < 0 || idx >= _sources.length) return;
    final gen = ++_loadGeneration;
    final initialPos = _pendingInitialPosition;
    _loadingTrack = true;
    try {
      final fresh = await _resolveFreshSource(idx);
      if (_disposed || gen != _loadGeneration) return;
      _deckLoaded = true;
      _pendingInitialPosition = Duration.zero;
      _loadingTrack = false;
      // Note: play() may have arrived while _resolveFreshSource was in flight
      // and returned early expecting this load to honor _desiredPlaying.
      await _safeSetTrack(
        fresh,
        initialPosition: initialPos,
        autoPlay: _desiredPlaying,
      );
      if (_disposed || gen != _loadGeneration) return;
      unawaited(_syncNextDeck(expectedGeneration: gen));
    } catch (e) {
      if (gen == _loadGeneration) {
        _deckLoaded = false;
        _loadingTrack = false;
        if (_desiredPlaying) {
          _desiredPlaying = false;
          _errorController.add(SaturnPlayerError(e.toString(), index: idx));
        }
      }
      Logger.root.fine('Background startup prebuffer skipped: $e');
    } finally {
      if (gen == _loadGeneration) {
        _loadingTrack = false;
      }
    }
  }

  Future<void> addAudioSources(List<SaturnAudioSource> sources) async {
    if (sources.isEmpty) return;
    final wasEmpty = _sources.isEmpty;
    _sources.addAll(sources);
    if (wasEmpty) {
      _currentIndex = 0;
      _currentIndexSubject.add(0);
    }
    await _syncNextDeck();
  }

  Future<void> insertAudioSource(int index, SaturnAudioSource source) async {
    final clamped = index.clamp(0, _sources.length);
    _sources.insert(clamped, source);
    if (_currentIndex != null && clamped <= _currentIndex!) {
      _currentIndex = _currentIndex! + 1;
      _currentIndexSubject.add(_currentIndex);
    }
    await _syncNextDeck();
  }

  Future<void> removeAudioSourceAt(int index) async {
    if (index < 0 || index >= _sources.length) return;
    _sources.removeAt(index);
    if (_sources.isEmpty) {
      _currentIndex = null;
      _currentIndexSubject.add(null);
      await engine.stop();
      return;
    }
    if (_currentIndex != null) {
      if (index < _currentIndex!) {
        _currentIndex = _currentIndex! - 1;
        _currentIndexSubject.add(_currentIndex);
      } else if (index == _currentIndex!) {
        _currentIndex = _currentIndex!.clamp(0, _sources.length - 1);
        _currentIndexSubject.add(_currentIndex);
        if (_deckLoaded) {
          final gen = ++_loadGeneration;
          _loadingTrack = true;
          final fresh = await _resolveFreshSource(_currentIndex!);
          if (_disposed || gen != _loadGeneration) return;
          _loadingTrack = false;
          await _safeSetTrack(fresh, autoPlay: _desiredPlaying);
          if (_disposed || gen != _loadGeneration) return;
        }
      }
    }
    await _syncNextDeck();
  }

  Future<void> moveAudioSource(int oldIndex, int newIndex) async {
    if (oldIndex < 0 ||
        oldIndex >= _sources.length ||
        newIndex < 0 ||
        newIndex >= _sources.length ||
        oldIndex == newIndex) {
      return;
    }
    final moved = _sources.removeAt(oldIndex);
    _sources.insert(newIndex, moved);
    if (_currentIndex != null) {
      if (_currentIndex == oldIndex) {
        _currentIndex = newIndex;
      } else if (oldIndex < _currentIndex! && newIndex >= _currentIndex!) {
        _currentIndex = _currentIndex! - 1;
      } else if (oldIndex > _currentIndex! && newIndex <= _currentIndex!) {
        _currentIndex = _currentIndex! + 1;
      }
      _currentIndexSubject.add(_currentIndex);
    }
    await _syncNextDeck();
  }

  Future<void> clearAudioSources() async {
    ++_loadGeneration;
    _sources.clear();
    _currentIndex = null;
    _deckLoaded = false;
    _loadingTrack = false;
    _desiredPlaying = false;
    _currentIndexSubject.add(null);
    await engine.stop();
  }

  Future<void> play() async {
    _desiredPlaying = true;
    final pausedAt = _pausedAt;
    _pausedAt = null;
    if (_loadingTrack) {
      // A track load (from setAudioSources / seek(index:)) is already in flight
      // and will pass `autoPlay: _desiredPlaying` (true) once resolved.
      return;
    }
    final src = audioSource;
    final isHttp =
        src != null && (src.uri.scheme == 'http' || src.uri.scheme == 'https');
    final staleHttpResume =
        _deckLoaded &&
        isHttp &&
        sourceResolver != null &&
        pausedAt != null &&
        DateTime.now().difference(pausedAt) >= _staleStreamThreshold;

    if (_currentIndex != null &&
        _currentIndex! < _sources.length &&
        (staleHttpResume ||
            !_deckLoaded ||
            engine.processingState == AudioProcessingState.idle ||
            engine.processingState == AudioProcessingState.error)) {
      final gen = ++_loadGeneration;
      final startPos = _deckLoaded && engine.position > Duration.zero
          ? engine.position
          : _pendingInitialPosition;
      _deckLoaded = true;
      _loadingTrack = true;
      _streamRecoveryAttempts = 0;
      _pendingInitialPosition = Duration.zero;
      _processingStateSubject.add(AudioProcessingState.loading);
      _positionSubject.add(startPos);
      _playerEventSubject.add(
        SaturnPlayerEvent(
          processingState: AudioProcessingState.loading,
          playing: _desiredPlaying,
          position: startPos,
          bufferedPosition: Duration.zero,
          duration: _sources[_currentIndex!].tag.duration,
          speed: _speed,
          currentIndex: _currentIndex,
        ),
      );
      final fresh = await _resolveFreshSource(_currentIndex!);
      if (_disposed || gen != _loadGeneration) return;
      _loadingTrack = false;
      await _safeSetTrack(
        fresh,
        initialPosition: startPos,
        autoPlay: _desiredPlaying,
      );
      if (_disposed || gen != _loadGeneration) return;
      unawaited(_syncNextDeck(expectedGeneration: gen));
      return;
    }
    await engine.play();
  }

  Future<void> pause() {
    _desiredPlaying = false;
    _pausedAt ??= DateTime.now();
    return engine.pause();
  }

  Future<void> stop() {
    ++_loadGeneration;
    _deckLoaded = false;
    _loadingTrack = false;
    _desiredPlaying = false;
    _pausedAt = null;
    _streamRecoveryAttempts = 0;
    _pendingInitialPosition = Duration.zero;
    return engine.stop();
  }

  /// Immediately resets reported playback position and enters the loading
  /// state when a track jump starts, suppressing stale snapshots from the
  /// previous track until the new track begins loading.
  void preparePendingTrack({
    required Duration position,
    Duration? duration,
  }) {
    if (_disposed) return;
    _loadingTrack = true;
    _processingStateSubject.add(AudioProcessingState.loading);
    _positionSubject.add(position);
    if (duration != null) {
      _durationSubject.add(duration);
    }
    _playerEventSubject.add(
      SaturnPlayerEvent(
        processingState: AudioProcessingState.loading,
        playing: _desiredPlaying,
        position: position,
        bufferedPosition: Duration.zero,
        duration: duration ?? _durationSubject.value,
        speed: _speed,
        currentIndex: _currentIndex,
      ),
    );
  }

  Future<void> seek(Duration? position, {int? index, bool? autoPlay}) async {
    final targetPos = position ?? Duration.zero;
    if (index != null && index >= 0 && index < _sources.length) {
      final gen = ++_loadGeneration;
      final shouldPlay = autoPlay ?? (_desiredPlaying || engine.playing);
      _desiredPlaying = shouldPlay;
      _currentIndex = index;
      _currentIndexSubject.add(_currentIndex);
      _durationSubject.add(_sources[index].tag.duration);
      _deckLoaded = true;
      _loadingTrack = true;
      _streamRecoveryAttempts = 0;
      _pausedAt = null;
      _pendingInitialPosition = Duration.zero;
      _processingStateSubject.add(AudioProcessingState.loading);
      _positionSubject.add(targetPos);
      _playerEventSubject.add(
        SaturnPlayerEvent(
          processingState: AudioProcessingState.loading,
          playing: _desiredPlaying,
          position: targetPos,
          bufferedPosition: Duration.zero,
          duration: _sources[index].tag.duration,
          speed: _speed,
          currentIndex: _currentIndex,
        ),
      );
      // Publish the selected index immediately, but let rapid button presses
      // settle before URL resolution, decoder allocation and native I/O.
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (_disposed || gen != _loadGeneration) return;
      if (engine.playing) {
        await engine.pause();
        if (_disposed || gen != _loadGeneration) return;
      }
      final fresh = await _resolveFreshSource(index);
      if (_disposed || gen != _loadGeneration) return;
      try {
        await _safeSetTrack(
          fresh,
          initialPosition: targetPos,
          autoPlay: _desiredPlaying,
        );
      } finally {
        if (!_disposed && gen == _loadGeneration) {
          _loadingTrack = false;
        }
      }
      if (_disposed || gen != _loadGeneration) return;
      unawaited(_syncNextDeck(expectedGeneration: gen));
      return;
    }
    if (_deckLoaded && audioSource?.isHls == true &&
        audioSource?.isDrmProtected != true && _currentIndex != null) {
      // The HLS reader advances segment-by-segment. Reopen at the requested
      // segment instead of issuing a progressive-source seek it cannot handle.
      return seek(targetPos, index: _currentIndex, autoPlay: _desiredPlaying || engine.playing);
    }
    if (!_deckLoaded && _currentIndex != null) {
      _pendingInitialPosition = targetPos;
      _positionSubject.add(targetPos);
      _playerEventSubject.add(
        SaturnPlayerEvent(
          processingState: AudioProcessingState.ready,
          playing: false,
          position: targetPos,
          bufferedPosition: Duration.zero,
          duration: duration,
          speed: _speed,
          currentIndex: _currentIndex,
        ),
      );
      return;
    }
    await engine.seek(targetPos);
  }

  Future<void> seekToNext() async {
    final nextIdx = _computeNextIndex();
    if (nextIdx != null) {
      await seek(Duration.zero, index: nextIdx);
    }
  }

  Future<void> seekToPrevious() async {
    final idx = _currentIndex;
    if (idx == null || _sources.isEmpty) return;
    if (idx > 0) {
      await seek(Duration.zero, index: idx - 1);
    } else {
      await seek(Duration.zero, index: _sources.length - 1);
    }
  }

  Future<void> setLoopMode(LoopMode mode) async {
    _loopMode = mode;
    await _syncNextDeck();
  }

  Future<void> setShuffleModeEnabled(bool enabled) async {
    // Queue shuffle order is managed directly by AudioPlayerHandler.
  }

  Future<void> setVolume(double volume) async {
    _volume = volume.clamp(0.0, 1.0);
    _volumeSubject.add(_volume);
    await engine.setVolume(_volume);
  }

  Future<void> setSpeed(double speed) async {
    _speed = speed.clamp(0.25, 4.0);
    await engine.setSpeed(_speed);
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    for (final sub in _subs) {
      await sub.cancel();
    }
    _subs.clear();
    await engine.dispose();
    await _playerEventSubject.close();
    await _processingStateSubject.close();
    await _currentIndexSubject.close();
    await _durationSubject.close();
    await _positionSubject.close();
    await _volumeSubject.close();
    await _errorController.close();
  }
}
