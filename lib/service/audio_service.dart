import '../utils/startup_diagnostics.dart';
import 'package:window_manager/window_manager.dart';

import '../utils/app_config.dart';
import '../utils/background_run.dart';
import '../utils/desktop_window_state.dart';
import '../utils/web_backend.dart';
import 'dart:async';
import 'dart:convert';
import 'package:universal_io/io.dart';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:rxdart/rxdart.dart';
import 'package:scrobblenaut/scrobblenaut.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:saturn/utils/rpc_service.dart';

import 'audio_engine/android_drm_engine.dart';
import 'audio_engine/saturn_audio_engine.dart';
import 'audio_engine/saturn_playlist_player.dart';
import 'saturn_audio_models.dart';
export 'saturn_audio_models.dart';
import 'club_service.dart';
import 'saturn_connect_service.dart';

import '../api/cache.dart';
import '../api/download.dart';
import '../router/app_router.dart';
import '../ui/toast.dart';
import '../platform/music_platform.dart';
import '../platform/desktop_audio_player.dart';
import '../platform/platform_manager.dart';
import '../platform/platform_registry.dart';
import '../platform/stream_proxy_server.dart';
import '../platform/stream_audio_source.dart';
import '../platform/stream_provider.dart';
import '../api/definitions.dart';
import '../settings.dart';
import '../translations.i18n.dart';
import '../ui/android_auto.dart';
import '../ui/cached_image.dart';
import '../utils/mediaitem_converter.dart';
import '../utils/format_utils.dart';
import '../utils/soundcloud_relay.dart';

Future<AudioPlayerHandler> initAudioService() async {
  return AudioPlayerHandler();
}

Future<void> _raiseWindowFromMpris() async {
  try {
    final window = WindowManager.instance.getCurrent();
    if (window != null) {
      window.show();
      if (window.isMinimized) window.restore();
      window.focus();
    }
    if (rootNavigatorKey.currentState != null) {
      openPlayerScreen();
    } else {
      // MPRIS can be ready before Flutter has mounted its first route.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (rootNavigatorKey.currentState != null) openPlayerScreen();
      });
    }
  } catch (error, stack) {
    Logger.root.warning('Could not raise Saturn window: $error', error, stack);
  }
}

Future<void> _quitFromMpris() async {
  try {
    // Use the same orderly close path as the window manager. exit(0) tears
    // down Flutter while MPV and its Dart callbacks are still live.
    WindowManager.instance.getCurrent()?.close();
  } catch (error, stack) {
    Logger.root.warning(
      'Could not close Saturn from MPRIS: $error',
      error,
      stack,
    );
  }
}

/// State of live radio playback. Non-null on the handler while a radio
/// station is the active item.
class RadioState {
  final String stationId;
  final String stationName;
  final String platformId;

  /// Song currently on air, when the station is fingerprinted and known.
  final Track? nowPlaying;

  const RadioState({
    required this.stationId,
    required this.stationName,
    this.platformId = '',
    this.nowPlaying,
  });

  RadioState copyWith({Track? nowPlaying, bool clearNowPlaying = false}) =>
      RadioState(
        stationId: stationId,
        stationName: stationName,
        platformId: platformId,
        nowPlaying: clearNowPlaying ? null : (nowPlaying ?? this.nowPlaying),
      );
}

class AudioPlayerHandler {
  final BehaviorSubject<PlaybackState> playbackState =
      BehaviorSubject<PlaybackState>.seeded(PlaybackState());
  final BehaviorSubject<List<MediaItem>> queue =
      BehaviorSubject<List<MediaItem>>.seeded(const []);
  final BehaviorSubject<MediaItem?> mediaItem =
      BehaviorSubject<MediaItem?>.seeded(null);
  final BehaviorSubject<String> queueTitle = BehaviorSubject<String>.seeded('');
  StreamSubscription<OsMediaControlEvent>? _osControlSub;

  AudioPlayerHandler() {
    _connectivitySub = Connectivity().onConnectivityChanged.listen((results) {
      if (results.any((result) => result != ConnectivityResult.none)) {
        unawaited(_flushPendingListenLogs());
      }
    });
    // Connectivity streams don't emit the current state on every platform.
    // Flush records left from a previous session as soon as the handler starts.
    unawaited(_flushPendingListenLogs());
    _offlineTracksRemovedSub = downloadManager.offlineTracksRemoved.listen((
      track,
    ) {
      unawaited(_refreshPlayingTrackAfterOfflineRemoval(track));
    });
    _unavailableStreamSub = StreamProxyServer.instance.unavailableEvents.listen((
      event,
    ) {
      if (event.platformId != 'soundcloud' ||
          !event.message.contains('DRM-encrypted') ||
          event.trackId != mediaItem.value?.id) {
        return;
      }
      final now = DateTime.now();
      if (_lastDrmTrackId == event.trackId &&
          _lastDrmNoticeAt != null &&
          now.difference(_lastDrmNoticeAt!) < const Duration(seconds: 10)) {
        return;
      }
      _lastDrmTrackId = event.trackId;
      _lastDrmNoticeAt = now;
      Fluttertoast.showToast(
        msg:
            'SoundCloud only provides a DRM-protected stream for this track. Saturn cannot play it.'.i18n,
        toastLength: Toast.LENGTH_LONG,
      );
    });
    _init();
  }

  late final StreamSubscription<
    ({String platformId, String trackId, String message})
  >
  _unavailableStreamSub;
  late final StreamSubscription<Track> _offlineTracksRemovedSub;
  late final StreamSubscription<List<ConnectivityResult>> _connectivitySub;
  StreamSubscription<double>? _playerVolumeSub;
  Timer? _playerVolumeSaveTimer;
  bool _playerVolumeSavePending = false;
  bool _flushingPendingListenLogs = false;
  String? _lastDrmTrackId;
  DateTime? _lastDrmNoticeAt;
  Future<void> _playbackSpeedUpdateTail = Future<void>.value();

  static final Completer<void> _androidRuntimeReady = Completer<void>();

  /// Unblock player construction after settings, providers, and the stream
  /// proxy are ready. Android can dispatch a media-resume click before then.
  static void markAndroidRuntimeReady() {
    if (!_androidRuntimeReady.isCompleted) _androidRuntimeReady.complete();
  }

  final AndroidAuto _androidAuto =
      AndroidAuto(); // Create an instance of AndroidAuto

  // Media commands can arrive before the player has finished initializing.
  final Completer<void> _playerInitializedCompleter = Completer<void>();
  // Completes when the saved queue has been loaded (or when it's confirmed there is none).
  final Completer<void> _queueReadyCompleter = Completer<void>();
  bool get isQueueReady => _queueReadyCompleter.isCompleted;
  late SaturnPlaylistPlayer _player;

  SaturnPlaylistPlayer get player => _player;

  double get _mobileEffectiveVolume =>
      (0.7 + settings.mobileVolumeBoost.clamp(0.0, 1.0) * 0.3).clamp(0.7, 1.0);

  /// Applies crossfade, loudness normalization, 10-band EQ, exclusive mode,
  /// and bit-perfect settings to Saturn's native Rust / Android audio engine.
  Future<void> applyAudioEngineSettings() async {
    if (!_playerInitializedCompleter.isCompleted) return;
    final eng = _player.engine;
    final effectiveCrossfade =
        ClubService.instance.isConnected ? 0.0 : settings.crossfadeSeconds;
    await eng.setCrossfadeSeconds(effectiveCrossfade);
    await eng.setNormalization(
      enabled: settings.enableNormalization,
      targetLufs: settings.normalizationTargetLufs,
    );
    await eng.setEqualizer(
      enabled: settings.enableEqualizer,
      bandGainsDb: settings.equalizerBands.length == 10
          ? settings.equalizerBands
          : List<double>.filled(10, 0.0),
    );
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      final targetVol = _mobileEffectiveVolume;
      settings.playerVolume = targetVol;
      await _player.setVolume(targetVol);
    }
    await eng.setBitPerfectMode(settings.enableExclusiveMode);
    await eng.setOutputDevice(settings.audioOutputDevice);
    await eng.setExclusiveMode(settings.enableExclusiveMode);
  }

  /// Enumerate selectable hardware audio output devices (desktop only).
  Future<List<AudioOutputDevice>> listOutputDevices() async {
    if (!_playerInitializedCompleter.isCompleted) return const [];
    return _player.engine.listOutputDevices();
  }

  /// Whether the active audio sink is currently running in hardware exclusive mode.
  bool get isExclusiveActive {
    if (!_playerInitializedCompleter.isCompleted) return false;
    return _player.engine.isExclusiveActive;
  }

  final Set<Object> _visibleVisualizers = <Object>{};

  void setVisualizerVisible(Object owner, bool visible) {
    final changed = visible
        ? _visibleVisualizers.add(owner)
        : _visibleVisualizers.remove(owner);
    if (changed && _playerInitializedCompleter.isCompleted) {
      _player.engine.setVisualizerActive(_visibleVisualizers.isNotEmpty);
    }
  }

  /// Presentation-aligned FFT spectrum bands (`0.0..1.0`).
  List<double> getVisualizerBands({int bandCount = 32}) {
    if (!_playerInitializedCompleter.isCompleted) {
      return List<double>.filled(bandCount.clamp(1, 64), 0.0);
    }
    return _player.engine.getVisualizerBands(bandCount: bandCount);
  }

  /// The queue item may not contain a duration even after the player has
  /// loaded the stream. Prefer its metadata when valid, then use the duration
  /// reported by just_audio so every player surface and RPC shares one value.
  Duration? get effectiveDuration {
    final itemDuration = mediaItem.value?.duration;
    if (itemDuration != null && itemDuration > Duration.zero) {
      return itemDuration;
    }
    final connect = SaturnConnectService.instance;
    if (connect.isControllingRemoteDevice) {
      final remoteDurMs =
          (connect.remotePlayback.currentTrack?['durationMs'] as num?)?.toInt();
      if (remoteDurMs != null && remoteDurMs > 0) {
        return Duration(milliseconds: remoteDurMs);
      }
    }
    if (!_playerInitializedCompleter.isCompleted) return null;
    final playerDuration = _player.duration;
    return playerDuration != null && playerDuration > Duration.zero
        ? playerDuration
        : null;
  }

  Scrobblenaut? _scrobblenaut;
  bool _scrobblenautReady = false;
  final Map<String, DateTime> _recentLastFmScrobbles = {};
  static const _lastFmDuplicateScrobbleCooldown = Duration(minutes: 4);
  // Last logged track id
  String? _loggedTrackId;
  bool emptied = false;

  DateTime? _currentTrackStartTime;
  int _currentTrackListenedSeconds = 0;
  String? _lastThresholdHistoryTrackId;
  int _currentTrackSeekCount = 0;
  int _currentTrackPauseCount = 0;
  String? _currentTrackStreamId;
  int _lastLoggedPartialPositionSeconds = -1;
  // ignore: unused_field flutter no detect this for some reason??
  bool _hasLoggedFullListen = false;

  void _startListenSession() {
    _currentTrackStartTime = DateTime.now();
    _currentTrackListenedSeconds = 0;
    _lastThresholdHistoryTrackId = null;
    _currentTrackSeekCount = 0;
    _currentTrackPauseCount = 0;
    String hex(int len) => List.generate(
      len,
      (_) => math.Random().nextInt(16).toRadixString(16),
    ).join();
    _currentTrackStreamId =
        '${hex(8)}-${hex(4)}-4${hex(3)}-a${hex(3)}-${hex(12)}';
    _lastLoggedPartialPositionSeconds = -1;
    _hasLoggedFullListen = false;
  }

  /// Finalizes the current listen session (logging it if long enough) and
  /// starts a fresh session with a new `streamId` when the same track is
  /// restarted (repeat-one, previous-to-start, or seeking back to 0:00).
  void _handleTrackRestart() {
    if (_currentTrackListenedSeconds >= 10 &&
        currentIndex >= 0 &&
        currentIndex < currentQueue.length) {
      _logListen(currentQueue[currentIndex], isNext: true);
    }
    _startListenSession();
  }

  QueueSource? queueSource;
  StreamSubscription? _queueStateSub;
  final BehaviorSubject<QueueState> _queueStateSubject =
      BehaviorSubject<QueueState>.seeded(QueueState.empty);
  Stream<QueueState> get queueStateStream => _queueStateSubject.stream;
  QueueState get queueState =>
      _queueStateSubject.valueOrNull ?? QueueState.empty;
  bool get isPreparingQueueForShuffle => _preparingQueueForShuffle;
  bool get isLoadingMoreQueue => _queueEndRequest != null;
  bool _queueSourceExhausted = false;
  bool get canLoadMoreQueue {
    if (_queueSourceExhausted) return false;
    final source = queueSource?.source;
    return (source == 'playlist_page' ||
            source == 'favorites_page' ||
            source == 'platform_history_page' ||
            source == 'show_page_partial' ||
            source == 'libraryshuffle' ||
            source == 'artist_smartradio' ||
            source == 'smartradio' ||
            source == 'smarttracklist' ||
            source == 'track_mix_contextual' ||
            source == 'mix' ||
            source == 'flow') &&
        _lastQueueLoadAtLength != currentQueue.length;
  }

  Future<bool> loadMoreQueueItems({bool force = false}) {
    if (force) {
      _queueSourceExhausted = false;
      _lastQueueLoadAtLength = -1;
    }
    return _loadMoreAtQueueEnd();
  }

  // ---------------------------------------------------------------------
  // Live radio
  final BehaviorSubject<RadioState?> _radioStateSubject =
      BehaviorSubject<RadioState?>.seeded(null);
  Stream<RadioState?> get radioStateStream => _radioStateSubject.stream;
  RadioState? get radioState => _radioStateSubject.value;
  bool get isRadio => isRadioItem(mediaItem.value) || _radioStationItem != null;
  bool get isPlaybackActive => _playbackRequested || _player.playing;
  StreamSubscription<RadioNowPlaying>? _radioSubscription;
  Timer? _radioFallbackTimer;
  bool _radioRefreshInFlight = false;
  Timer? _streamMetadataTimer;
  String? _directBitrateKey;
  Future<int?>? _directBitrateLookup;
  MediaItem? _radioStationItem;
  // Station start time for the current radio song. The stream clock below
  // maps it onto the audio actually being played.
  DateTime? _radioSongStart;
  // Local time represented by position zero in the current radio stream.
  // Calibrated on load and moved to live after a buffering stall.
  DateTime? _radioStreamPositionZero;
  // Track audible playout time independently of just_audio's event position,
  // which can lag behind its extrapolated position after buffering.
  Duration _radioPlayoutBase = Duration.zero;
  final Stopwatch _radioPlayoutClock = Stopwatch();
  bool _radioReanchorAfterBuffering = false;

  static bool isRadioItem(MediaItem? item) =>
      item?.extras?['isRadio'] == true ||
      item?.extras?['radioUrl'] != null ||
      item?.id.startsWith('radio:') == true;

  /// True while live radio can say where in the current song the listener is.
  bool get hasRadioClock =>
      isRadio && _radioSongStart != null && _radioStreamPositionZero != null;

  DateTime? get _radioAudibleTime {
    final streamZero = _radioStreamPositionZero;
    if (streamZero == null) return null;
    return streamZero.add(_radioPlayoutBase + _radioPlayoutClock.elapsed);
  }

  void _reanchorRadioClockToLive() {
    if (_radioStreamPositionZero == null) return;
    _radioStreamPositionZero = DateTime.now().toUtc().subtract(
      _radioPlayoutBase + _radioPlayoutClock.elapsed,
    );
    final state = radioState;
    if (state != null) _radioStateSubject.add(state);
  }

  void _updateRadioPlayoutClock({
    bool? playing,
    AudioProcessingState? processingState,
  }) {
    if (_radioStreamPositionZero == null) return;
    final active = playing ?? _player.playing;
    final state = processingState ?? _player.processingState;
    if (state == AudioProcessingState.buffering && active) {
      _radioReanchorAfterBuffering = true;
    }
    if (active && state == AudioProcessingState.ready) {
      if (_radioReanchorAfterBuffering) {
        // A resumed live stream should use the station's current live time,
        // rather than wait for the player's stale position to catch up.
        _reanchorRadioClockToLive();
        _radioReanchorAfterBuffering = false;
      }
      if (!_radioPlayoutClock.isRunning) _radioPlayoutClock.start();
    } else if (_radioPlayoutClock.isRunning) {
      _radioPlayoutClock.stop();
      _radioPlayoutBase += _radioPlayoutClock.elapsed;
      _radioPlayoutClock.reset();
    }
  }

  /// Position within the current song. Follows the active remote Saturn Connect
  /// output device when mirroring, the live radio playout clock for radio, or
  /// the local player otherwise.
  Duration get syncedPosition {
    final connect = SaturnConnectService.instance;
    if (connect.isControllingRemoteDevice) {
      return connect.remoteEstimatedPosition;
    }
    final start = _radioSongStart;
    if (!isRadio) return _player.position;
    if (start == null) return Duration.zero;
    final playoutTime = _radioAudibleTime;
    if (playoutTime == null) return Duration.zero;
    final station = radioState;
    final adjustment = station == null
        ? Duration.zero
        : PlatformRegistry.instance
                  .get(station.platformId)
                  ?.radioPositionAdjustment(station.stationId) ??
              Duration.zero;
    final elapsed = playoutTime.difference(start.toUtc()) + adjustment;
    if (elapsed.isNegative) return Duration.zero;
    final length = mediaItem.value?.duration;
    if (length != null && length > Duration.zero && elapsed > length) {
      return length;
    }
    return elapsed;
  }

  bool _captureRadioStreamClock() {
    if (!isRadio) return false;
    if (!_player.playing ||
        _player.processingState != AudioProcessingState.ready) {
      return false;
    }
    if (_radioStreamPositionZero != null) return false;
    final position = _player.position;
    final queuedAudio = _player.bufferedPosition - position;
    final initialDelay =
        queuedAudio > Duration.zero &&
            queuedAudio <= const Duration(seconds: 30)
        ? queuedAudio
        : Duration.zero;
    // Some live decoders report no meaningful buffered position. In that case
    // start at the live point rather than leave the song clock uninitialized.
    _radioStreamPositionZero = DateTime.now().toUtc().subtract(
      position + initialDelay,
    );
    _radioPlayoutBase = position;
    _radioPlayoutClock
      ..reset()
      ..start();
    // Publish the first usable clock even if song timing arrived before audio.
    final state = radioState;
    if (state != null) _radioStateSubject.add(state);
    final adjustment = state == null
        ? Duration.zero
        : PlatformRegistry.instance
                  .get(state.platformId)
                  ?.radioPositionAdjustment(state.stationId) ??
              Duration.zero;
    Logger.root.info(
      initialDelay > Duration.zero
          ? 'Radio player reported ${initialDelay.inMilliseconds} ms buffered '
                '(position adjustment ${adjustment.inMilliseconds} ms; '
                'station stream delay unknown)'
          : 'Radio player buffer unavailable; assuming 0 ms '
                '(position adjustment ${adjustment.inMilliseconds} ms; '
                'station stream delay unknown)',
    );
    return true;
  }

  void _resetRadioStreamClock() {
    _radioStreamPositionZero = null;
    _radioPlayoutClock
      ..stop()
      ..reset();
    _radioPlayoutBase = Duration.zero;
    _radioReanchorAfterBuffering = false;
  }

  static bool _isExcludedQueueLivestream(Track track) =>
      track.id?.startsWith('radio:') == true;

  static bool _isExcludedQueueLivestreamItem(MediaItem item) =>
      item.id.startsWith('radio:');

  /// Replace metadata of the currently playing item without touching the
  /// audio source. Used by live radio where the song changes mid-stream.
  void setMetadata(MediaItem updated) {
    if (currentIndex < 0 || currentIndex >= currentQueue.length) return;
    if (currentQueue[currentIndex].id != updated.id) return;
    currentQueue[currentIndex] = updated;
    _publishMediaItem(updated);
    queue.add(List.unmodifiable(currentQueue));
    if (!Platform.isIOS) {
      unawaited(_updateDiscordRPC(updated));
    }
  }

  Future<void> _refreshPlayingTrackAfterOfflineRemoval(Track track) async {
    if (!_playerInitializedCompleter.isCompleted) {
      await _playerInitializedCompleter.future;
    }
    // Queue paging may currently be appending sources. Let that transaction
    // finish, then replace any loaded queue entries still backed by the
    // deleted file. The removed item may be later in the queue, not current.
    final pendingSources = _pendingQueueSources;
    if (pendingSources != null) {
      try {
        await pendingSources;
      } catch (_) {
        // The replacement below will resolve the current item independently.
      }
    }

    final sources = List<SaturnAudioSource>.of(_player.audioSources);
    final loadedCount = math.min(sources.length, currentQueue.length);
    final indexesToReplace = <int>[];
    for (var index = 0; index < loadedCount; index++) {
      final queuedTrack = Track.fromMediaItem(currentQueue[index]);
      final source = sources[index];
      if (queuedTrack.id == track.id &&
          queuedTrack.platformId == track.platformId &&
          source.uri.scheme.toLowerCase() == 'file') {
        indexesToReplace.add(index);
      }
    }
    if (indexesToReplace.isEmpty) return;

    final wasPlaying = _player.playing;
    final position = _player.position;
    final requestId = ++_playRequestId;
    final index = currentIndex;
    _requestedIndex = index;
    _rearranging = true;
    try {
      for (final replacementIndex in indexesToReplace) {
        final replacement = await _getTrackAudioSource(
          currentQueue[replacementIndex],
        );
        if (requestId != _playRequestId) return;
        if (replacement == null) continue;
        currentQueue[replacementIndex] = replacement.tag;
        sources[replacementIndex] = replacement;
      }
      await _player.setAudioSources(
        sources,
        initialIndex: index >= 0 && index < sources.length ? index : null,
        initialPosition: position,
      );
      if (requestId != _playRequestId) return;
      _requestedIndex = -1;
      if (index >= 0 && index < currentQueue.length) currentIndex = index;
      queue.add(List.unmodifiable(currentQueue));
      if (currentIndex >= 0 && currentIndex < currentQueue.length) {
        _publishMediaItem(currentQueue[currentIndex]);
        _onSelectedSourceReady(currentIndex);
      }
      if (wasPlaying) unawaited(_player.play());
      _saveQueueToFile();
    } catch (error, stackTrace) {
      if (requestId == _playRequestId) _requestedIndex = -1;
      Logger.root.warning(
        'Could not switch queued tracks back to streaming after removing an offline file: $error',
        error,
        stackTrace,
      );
    } finally {
      _rearranging = false;
    }
  }

  bool _hasPositiveDuration(Duration? value) =>
      value != null && value > Duration.zero;

  /// Keep a duration already learned for an item when later queue/source
  /// metadata for that same ID omits it or carries a zero placeholder.
  void _publishMediaItem(MediaItem? item) {
    // Clear radio-only state synchronously with the selected item. Relying on
    // the mediaItem stream listener leaves a window where restored radio
    // metadata can leak into a normal track transition.
    if (!isRadioItem(item) &&
        (_radioStationItem != null || _radioStateSubject.value != null)) {
      _stopRadioPolling();
    }
    if (identical(item, mediaItem.value)) return;
    final generation = ++_publishedMediaGeneration;
    if (item == null) {
      mediaItem.add(null);
      return;
    }
    var published = item;
    if (!_hasPositiveDuration(item.duration) && !isRadioItem(item)) {
      final current = mediaItem.value;
      Duration? knownDuration;
      if (current?.id == item.id && _hasPositiveDuration(current?.duration)) {
        knownDuration = current!.duration;
      } else {
        for (final queued in currentQueue) {
          if (queued.id == item.id && _hasPositiveDuration(queued.duration)) {
            knownDuration = queued.duration;
            break;
          }
        }
      }
      if (knownDuration != null) {
        published = item.copyWith(duration: knownDuration);
      }
    }
    if (currentIndex >= 0 && currentIndex < currentQueue.length) {
      final queued = currentQueue[currentIndex];
      if (queued.id == published.id &&
          !_hasPositiveDuration(queued.duration) &&
          _hasPositiveDuration(published.duration)) {
        currentQueue[currentIndex] = published;
      }
    }
    // Publish immediately so skip/rewind updates the UI on the very next frame
    // without waiting for background HTTP artwork download & 512x512 PNG crop.
    mediaItem.add(published);
    final artworkUri = published.artUri;
    final relayArtwork = artworkUri != null &&
        SoundCloudRelay.isRelayUri(artworkUri);
    if (!kIsWeb &&
        (settings.cropMediaArtwork || relayArtwork) &&
        artworkUri != null) {
      unawaited(_publishItemWithCroppedArtwork(published, generation));
    }
  }

  Future<void> _publishItemWithCroppedArtwork(
    MediaItem item,
    int generation,
  ) async {
    try {
      // Debounce rapid multi-track queue jumps so we don't decode/crop skipped
      // intermediate covers on the UI isolate.
      await Future<void>.delayed(const Duration(milliseconds: 450));
      if (generation != _publishedMediaGeneration) return;
      final sourceUri = item.artUri!;
      final cropToSquare = settings.cropMediaArtwork;
      final cacheKey = '${cropToSquare ? 'crop' : 'raw'}:$sourceUri';
      final cropRequest = _croppedArtworkUris.putIfAbsent(
        cacheKey,
        () => _createSquareArtwork(
          sourceUri,
          item.artHeaders ?? SoundCloudRelay.headersForRelayUri(sourceUri),
          forceLocal: SoundCloudRelay.isRelayUri(sourceUri),
          cropToSquare: cropToSquare,
        ),
      );
      final croppedUri = await cropRequest;
      if (_croppedArtworkUris.length > 64) {
        _croppedArtworkUris.remove(_croppedArtworkUris.keys.first);
      }
      if (generation != _publishedMediaGeneration) return;
      if (croppedUri == sourceUri) return;
      // audio_service publishes this item both to native media controls and
      // to Saturn's own player UI. Keep the source URI in extras so the app
      // can continue showing the original artwork while the platform receives
      // its square-cropped copy.
      mediaItem.add(
        item.copyWith(
          artUri: croppedUri,
          extras: {
            ...?item.extras,
            'saturnOriginalArtUri': sourceUri.toString(),
          },
        ),
      );
    } catch (error, stackTrace) {
      final keyPrefix = settings.cropMediaArtwork ? 'crop' : 'raw';
      _croppedArtworkUris.remove('$keyPrefix:${item.artUri}');
      Logger.root.warning(
        'Could not crop artwork for media controls; using the original image.',
        error,
        stackTrace,
      );
      if (generation == _publishedMediaGeneration) mediaItem.add(item);
    }
  }

  Future<Uri> _createSquareArtwork(
    Uri sourceUri,
    Map<String, String>? headers, {
    bool forceLocal = false,
    bool cropToSquare = true,
  }) async {
    if (kIsWeb) return sourceUri;
    if (!cropToSquare) {
      if (!forceLocal) return sourceUri;
      final sourceFile = sourceUri.scheme == 'file'
          ? File.fromUri(sourceUri)
          : await saturnImageCacheManager.getSingleFile(
              sourceUri.toString(),
              headers: headers,
            );
      return sourceFile.uri;
    }
    final appDirectory = await getTemporaryDirectory();
    final cacheDirectory = Directory(
      p.join(appDirectory.path, 'media_artwork'),
    );
    await cacheDirectory.create(recursive: true);
    final digest = sha256.convert(utf8.encode(sourceUri.toString()));
    // v2 stores a true center crop. v1 decoded non-square inputs into a square
    // first, which stretched the artwork before the crop was applied.
    final output = File(p.join(cacheDirectory.path, 'square-v2-$digest.png'));
    if (await output.exists() && await output.length() > 0) {
      return output.uri;
    }

    final sourceFile = sourceUri.scheme == 'file'
        ? File.fromUri(sourceUri)
        : await saturnImageCacheManager.getSingleFile(
            sourceUri.toString(),
            headers: headers,
          );
    final encodedImage = await ui.ImmutableBuffer.fromUint8List(
      await sourceFile.readAsBytes(),
    );
    try {
      final descriptor = await ui.ImageDescriptor.encoded(encodedImage);
      try {
        // Already square (standard album art) — skip GPU readback & PNG encode.
        if (!forceLocal && (descriptor.width - descriptor.height).abs() <= 2) {
          return sourceUri;
        }
        // Decode with the shorter edge at 256px while letting the other edge
        // follow the original aspect ratio.
        final codec = await descriptor.instantiateCodec(
          targetWidth: descriptor.width <= descriptor.height ? 256 : null,
          targetHeight: descriptor.height < descriptor.width ? 256 : null,
        );
        try {
          final frame = await codec.getNextFrame();
          final sourceImage = frame.image;
          try {
            final side = math
                .min(sourceImage.width, sourceImage.height)
                .toDouble();
            final sourceRect = ui.Rect.fromLTWH(
              (sourceImage.width - side) / 2,
              (sourceImage.height - side) / 2,
              side,
              side,
            );
            final recorder = ui.PictureRecorder();
            final canvas = ui.Canvas(recorder);
            canvas.drawImageRect(
              sourceImage,
              sourceRect,
              ui.Rect.fromLTWH(0, 0, 256, 256),
              ui.Paint()..filterQuality = ui.FilterQuality.medium,
            );
            final squareImage = await recorder.endRecording().toImage(256, 256);
            try {
              final png = await squareImage.toByteData(
                format: ui.ImageByteFormat.png,
              );
              if (png == null) {
                throw const FormatException('Artwork encode failed');
              }
              await output.writeAsBytes(
                png.buffer.asUint8List(png.offsetInBytes, png.lengthInBytes),
              );
            } finally {
              squareImage.dispose();
            }
          } finally {
            sourceImage.dispose();
          }
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      encodedImage.dispose();
    }
    return output.uri;
  }

  /// Re-publish the original queued item after the artwork preference changes.
  void refreshMediaMetadata() {
    if (currentIndex >= 0 && currentIndex < currentQueue.length) {
      _publishMediaItem(currentQueue[currentIndex]);
    }
  }

  /// Start playing a live radio station using platform-generic endpoints.
  Future<void> playRadio({
    required String id,
    required String title,
    String? description,
    String? artUrl,
    String? platformId,
    bool fromConnect = false,
  }) async {
    final pId = platformId ?? PlatformManager.instance.active.platformId;
    if (!fromConnect && ClubService.instance.isListenerPlaybackLocked) {
      Fluttertoast.showToast(
        msg: 'Only the host or DJs can change playback in a club'.i18n,
      );
      return;
    }
    final connect = SaturnConnectService.instance;
    if (!fromConnect && connect.isControllingRemoteDevice) {
      final subtitle = 'Live Radio'.i18n;
      final radioItem = MediaItem(
        id: 'radio:$id',
        title: title,
        artist: subtitle,
        displayTitle: title,
        displaySubtitle: subtitle,
        displayDescription: description,
        artUri: artUrl != null ? Uri.tryParse(artUrl) : null,
        extras: {
          'platformId': pId,
          'isRadio': true,
          'radioId': id,
          'radioTitle': title,
        },
      );
      connect.sendRemotePlayQueue(
        [radioItem],
        0,
        queueSource: QueueSource(id: id, text: title, source: 'radio'),
      );
      return;
    }
    final platform =
        PlatformRegistry.instance.get(pId) ?? PlatformManager.instance.active;
    final url = await platform.getRadioStreamUrl(id);
    final path = url != null
        ? (Uri.tryParse(url)?.path.toLowerCase() ?? '')
        : '';
    final urlLower = url?.toLowerCase() ?? '';
    var format = 'MP3';
    int bitrate = 128;
    if (urlLower.isNotEmpty &&
        (path.endsWith('.m4a') ||
            path.endsWith('.mp4') ||
            path.endsWith('.aac') ||
            urlLower.contains('aac') ||
            urlLower.contains('m3u8') ||
            urlLower.contains('hls'))) {
      format = 'AAC';
      bitrate = 128;
    } else if (path.endsWith('.opus') || path.endsWith('.ogg')) {
      format = 'OPUS';
      bitrate = 128;
    } else if (path.endsWith('.flac')) {
      format = 'FLAC';
      bitrate = 0;
    }

    final subtitle = 'Live Radio'.i18n;
    final station = MediaItem(
      id: 'radio:$id',
      title: title,
      artist: subtitle,
      displayTitle: title,
      displaySubtitle: subtitle,
      displayDescription: description,
      artUri: artUrl != null ? Uri.tryParse(artUrl) : null,
      extras: {
        'platformId': pId,
        'isRadio': true,
        'radioId': id,
        'radioUrl': ?url,
        'radioTitle': title,
        'displayArtistName': subtitle,
        'artists': '[]',
        'navigableArtists': '[]',
        'qualityFormat': format,
        'qualityBitrate': bitrate,
        'unavailable': false,
      },
    );
    _radioStationItem = station;
    _radioStateSubject.add(
      RadioState(stationId: id, stationName: title, platformId: pId),
    );
    // Start the now-playing subscription as soon as the station is selected.
    // Loading the audio source can take long enough for the hub's initial
    // update to be missed or delayed, especially on a cold app launch.
    _startRadioPolling();
    await _loadQueueAndPlayAtIndex(
      QueueSource(id: id, text: title, source: 'radio'),
      [station],
      0,
    );
  }

  void _startRadioPolling() {
    _radioSubscription?.cancel();
    var station = _radioStationItem;
    var state = radioState;
    if (station == null && isRadioItem(mediaItem.value)) {
      station = mediaItem.value;
      _radioStationItem = station;
    }
    if (station == null) return;
    final targetStation = station;

    final pId =
        targetStation.extras?['platformId'] as String? ??
        state?.platformId ??
        'neurokaraoke';
    final radioId =
        targetStation.extras?['radioId'] as String? ??
        state?.stationId ??
        (targetStation.id.startsWith('radio:')
            ? targetStation.id.substring('radio:'.length)
            : targetStation.id);

    if (state == null ||
        state.stationId != radioId ||
        state.platformId != pId) {
      state = RadioState(
        stationId: radioId,
        stationName: targetStation.title,
        platformId: pId,
      );
      _radioStateSubject.add(state);
    }

    final platform =
        PlatformRegistry.instance.get(pId) ?? PlatformManager.instance.active;

    _radioSubscription = platform.getRadioInfoStream(state.stationId).listen((
      info,
    ) {
      _applyRadioNowPlaying(targetStation, info);
    });

    _radioFallbackTimer?.cancel();
    if (!platform.supportsRadioTiming && platform.capabilities.supportsRadio) {
      unawaited(_refreshRadioNowPlaying(platform, targetStation));
      _radioFallbackTimer = Timer.periodic(
        const Duration(seconds: 30),
        (_) => unawaited(_refreshRadioNowPlaying(platform, targetStation)),
      );
    }
  }

  Future<void> _refreshRadioNowPlaying(
    MusicPlatform platform,
    MediaItem station,
  ) async {
    if (_radioRefreshInFlight || _radioStationItem?.id != station.id) return;
    _radioRefreshInFlight = true;
    try {
      final state = radioState;
      if (state == null) return;
      final track = await platform.getRadioNowPlaying(state.stationId);
      _applyRadioNowPlaying(station, RadioNowPlaying(track: track));
    } catch (error, stack) {
      Logger.root.fine('Could not refresh live radio metadata: $error');
      Logger.root.fine('$stack');
    } finally {
      _radioRefreshInFlight = false;
    }
  }

  void _applyRadioNowPlaying(MediaItem station, RadioNowPlaying info) {
    if (_radioStationItem?.id != station.id) return;
    final currentState = radioState;
    if (currentState == null) return;

    final track = info.track;
    if (track == null) {
      _radioSongStart = null;
      if (currentState.nowPlaying != null) {
        _radioStateSubject.add(currentState.copyWith(clearNowPlaying: true));
        setMetadata(station);
      }
      return;
    }

    final previousTrackId = currentState.nowPlaying?.id;
    final isNewTrack = previousTrackId != track.id;
    final previousStart = _radioSongStart;
    if (info.startedAt != null) {
      final start = info.startedAt!.toUtc();
      final audibleTime = _radioAudibleTime;
      if (currentState.nowPlaying?.id != track.id &&
          _player.playing &&
          _player.processingState == AudioProcessingState.ready &&
          audibleTime != null &&
          audibleTime.isBefore(start) &&
          !start.isAfter(DateTime.now().toUtc())) {
        // A confirmed new song has passed the playout clock. Move to live
        // instead of leaving its progress pinned at zero.
        _reanchorRadioClockToLive();
      }
      if (previousStart != null &&
          currentState.nowPlaying?.id == track.id &&
          previousStart != info.startedAt) {
        Logger.root.info(
          'Radio timing revised for ${track.id}: '
          '${info.startedAt!.difference(previousStart).inMilliseconds} ms',
        );
      }
      _radioSongStart = info.startedAt;
    } else if (currentState.nowPlaying?.id != track.id) {
      _radioSongStart = null;
    }
    final trackInfo = track.toMediaItem();
    final title =
        info.displayTitle ??
        (trackInfo.artist != null
            ? '${trackInfo.artist} - ${trackInfo.title}'
            : trackInfo.title);
    final nextExtras = <String, dynamic>{
      ...?station.extras,
      'thumb': trackInfo.extras?['thumb'],
      'albumId': trackInfo.extras?['albumId'],
      'artists': trackInfo.extras?['artists'],
      'navigableArtists': trackInfo.extras?['navigableArtists'],
      'contributors': trackInfo.extras?['contributors'],
      'caption': trackInfo.extras?['caption'],
      'radioTrackId': track.id,
    }..remove('saturnOriginalArtUri');
    final updatedStation = station.copyWith(
      title: title,
      album: trackInfo.album,
      artist: currentState.stationName,
      displayTitle: title,
      displaySubtitle: currentState.stationName,
      artUri: trackInfo.artUri ?? station.artUri,
      duration: hasRadioClock && _player.playing ? track.duration : null,
      extras: nextExtras,
    );
    final previousStation = _radioStationItem;
    if (currentState.nowPlaying?.id == track.id &&
        previousStart == _radioSongStart &&
        previousStation?.title == updatedStation.title &&
        previousStation?.album == updatedStation.album &&
        previousStation?.artist == updatedStation.artist &&
        previousStation?.displayTitle == updatedStation.displayTitle &&
        previousStation?.displaySubtitle == updatedStation.displaySubtitle &&
        previousStation?.artUri == updatedStation.artUri &&
        previousStation?.duration == updatedStation.duration &&
        mapEquals(previousStation?.extras, updatedStation.extras)) {
      return;
    }
    _radioStateSubject.add(currentState.copyWith(nowPlaying: track));
    _radioStationItem = updatedStation;
    if (currentIndex >= 0 && currentIndex < currentQueue.length) {
      currentQueue[currentIndex] = updatedStation;
    }
    setMetadata(updatedStation);
    if (isNewTrack) unawaited(_addToHistory(updatedStation));
    // Playback state carries the position shown by notifications and MPRIS.
    unawaited(_broadcastState(_player.playerEvent));
  }

  void _stopRadioPolling() {
    _resetRadioStreamClock();
    _radioSubscription?.cancel();
    _radioSubscription = null;
    _radioFallbackTimer?.cancel();
    _radioFallbackTimer = null;
    _radioRefreshInFlight = false;
    _radioStationItem = null;
    _radioSongStart = null;
    if (_radioStateSubject.value != null) _radioStateSubject.add(null);
  }

  int currentIndex = 0;
  List<MediaItem> currentQueue = [];
  final BehaviorSubject<List<int>> _shuffleIndicesSubject =
      BehaviorSubject<List<int>>.seeded([]);
  List<int> _shuffleIndices = [];
  bool _shuffleModeEnabled = false;
  // True while currentQueue is the shuffled copy of _preShuffleQueue.
  bool _queueShuffled = false;
  List<MediaItem>? _preShuffleQueue;

  int _playRequestId = 0;
  Future<void>? _queueEndRequest;
  Future<void>? _queueLoadRequest;
  int _requestedIndex = -1;
  // A completed event is only actionable after the selected source reached
  // ready. Reopening a failed YTM stream can emit completion for the old load.
  int _completionArmedIndex = -1;
  int _lastQueueLoadAtLength = -1;
  bool _rearranging = false;
  bool _recoveringPlayerError = false;
  bool _playbackRequested = false;
  Timer? _osMetadataDebounce;
  int _publishedMediaGeneration = 0;
  final Map<String, Future<Uri>> _croppedArtworkUris = {};

  String? _lastRpcTrackId;
  bool? _lastRpcPlaying;
  int? _lastRpcStartTimeMs;
  Timer? _rpcUpdateDebounce;

  Future<void>? _disposeRequest;
  Future<void> _playCommandTail = Future<void>.value();
  Future<List<SaturnAudioSource>>? _pendingQueueSources;
  int _queueGeneration = 0;
  int _nextTrackPrefetchGeneration = -1;
  final Map<String, ({DateTime? expiresAt, bool failed})>
  _nextTrackPrefetchAttempts = {};
  final Set<String> _nextTrackAudioAttempts = {};
  // Source rows consumed by a paginated queue can exceed visible queue length
  // when live streams are filtered out.
  int _queueSourceOffset = 0;
  String? _sortedPlaylistQueueId;
  List<Track>? _sortedPlaylistQueueTracks;
  bool _preparingQueueForShuffle = false;
  int _consecutiveSourceErrors = 0;
  static const int _maxConsecutiveSourceErrors = 3;
  int _lastSavedPositionMs = 0;
  int _lastSavedQueueIndex = -1;

  Future<void> _init() async {
    if (Platform.isAndroid) await _androidRuntimeReady.future;
    await _startSession();
    _playerVolumeSub = _player.volumeStream.distinct().listen((volume) {
      if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) return;
      final normalizedVolume = volume.clamp(0.0, 1.0).toDouble();
      if (settings.playerVolume == normalizedVolume) return;
      settings.playerVolume = normalizedVolume;
      _playerVolumeSavePending = true;
      _playerVolumeSaveTimer?.cancel();
      _playerVolumeSaveTimer = Timer(const Duration(milliseconds: 500), () {
        _playerVolumeSavePending = false;
        unawaited(settings.save());
      });
      unawaited(
        _player.engine.updateOsModes(
          shuffle:
              playbackState.value.shuffleMode != AudioServiceShuffleMode.none,
          repeatMode: playbackState.value.repeatMode,
          volume: normalizedVolume,
        ),
      );
    });
    _playerInitializedCompleter.complete();
    unawaited(applyAudioEngineSettings());

    // Keep OS media controls (MPRIS Shuffle/LoopStatus/Volume) in sync whenever
    // repeat or shuffle mode changes from either Saturn UI or MPRIS.
    playbackState.listen((state) {
      if (!_playerInitializedCompleter.isCompleted) return;
      unawaited(
        _player.engine.updateOsModes(
          shuffle: state.shuffleMode != AudioServiceShuffleMode.none,
          repeatMode: state.repeatMode,
          volume: SaturnConnectService.instance.isControllingRemoteDevice
              ? SaturnConnectService.instance.remotePlayback.volume
              : _player.volume,
        ),
      );
    });

    // Wire Android Auto browse / playFromMediaId / search callbacks to Media3
    if (!kIsWeb && Platform.isAndroid) {
      AndroidMediaBridge.setBrowseHandlers(
        onGetChildren: (parentId) => getChildren(parentId),
        onPlayFromMediaId: (mediaId) => playFromMediaId(mediaId),
        onSearchMedia: _searchAndroidAutoMedia,
      );
      _lastAndroidAutoPlatformId = PlatformManager.instance.isInitialized
          ? PlatformManager.instance.activePlatformId
          : null;
      PlatformManager.instance.removeListener(_onPlatformChangedForAndroidAuto);
      PlatformManager.instance.addListener(_onPlatformChangedForAndroidAuto);
    }

    // Subscribe to unified OS media control events (souvlaki on Desktop, Media3 on Android)
    _osControlSub?.cancel();
    _osControlSub = _player.osControlEvents.listen((event) {
      switch (event.action) {
        case OsMediaControlAction.play:
          unawaited(play());
          break;
        case OsMediaControlAction.pause:
          unawaited(pause());
          break;
        case OsMediaControlAction.togglePlayPause:
          if (playbackState.value.playing) {
            unawaited(pause());
          } else {
            unawaited(play());
          }
          break;
        case OsMediaControlAction.stop:
          unawaited(stop());
          break;
        case OsMediaControlAction.next:
          unawaited(skipToNext());
          break;
        case OsMediaControlAction.previous:
          unawaited(skipToPrevious());
          break;
        case OsMediaControlAction.seek:
          if (event.seekPosition != null) {
            unawaited(seek(event.seekPosition!));
          }
          break;
        case OsMediaControlAction.raiseWindow:
          unawaited(_raiseWindowFromMpris());
          break;
        case OsMediaControlAction.quit:
          unawaited(_quitFromMpris());
          break;
        case OsMediaControlAction.setShuffle:
          unawaited(
            setShuffleMode(
              event.shuffleEnabled == true
                  ? AudioServiceShuffleMode.all
                  : AudioServiceShuffleMode.none,
            ),
          );
          break;
        case OsMediaControlAction.setRepeat:
          if (event.repeatMode != null) {
            unawaited(setRepeatMode(event.repeatMode!));
          }
          break;
        case OsMediaControlAction.setVolume:
          if (event.volume != null) {
            if (SaturnConnectService.instance.isControllingRemoteDevice) {
              SaturnConnectService.instance.sendRemoteVolume(event.volume!);
            } else {
              unawaited(_player.setVolume(event.volume!));
            }
          }
          break;
        case OsMediaControlAction.skipToQueueItem:
          if (event.queueIndex != null) {
            unawaited(skipToQueueItem(event.queueIndex!));
          }
          break;
        case OsMediaControlAction.duck:
          unawaited(
            _player.engine.setVolume(
              (settings.playerVolume * 0.25).clamp(0.0, 1.0),
            ),
          );
          break;
        case OsMediaControlAction.unduck:
          unawaited(
            _player.engine.setVolume(settings.playerVolume.clamp(0.0, 1.0)),
          );
          break;
      }
    });

    // Keep podcast speed as a preference, and apply it only while an episode
    // is active. Serialize updates so a delayed setSpeed from the previous
    // item cannot override the speed for the newly selected item.
    mediaItem.listen((item) {
      _schedulePlaybackSpeedForCurrentItem();
      _osMetadataDebounce?.cancel();
      if (item != null && _playerInitializedCompleter.isCompleted) {
        // Keep UI metadata immediate. Coalesce notification artwork requests,
        // native queue hashing and desktop OS calls during a burst of skips.
        _osMetadataDebounce = Timer(
          const Duration(milliseconds: 120),
          () async {
            unawaited(
              _player.engine.updateOsMediaMetadata(
                title: item.title,
                artist: item.artist,
                album: item.album,
                artUrl: item.artUri?.toString(),
                duration: item.duration,
              ),
            );
            if (currentQueue.isNotEmpty) {
              unawaited(
                _player.engine.updateOsQueue(
                  queue: currentQueue,
                  currentIndex: currentIndex,
                ),
              );
            }
          },
        );
      }
      if (_radioStateSubject.value != null &&
          (item == null || !isRadioItem(item))) {
        _stopRadioPolling();
      }
    });

    _queueStateSub =
        Rx.combineLatest3<
              List<MediaItem>,
              PlaybackState,
              List<int>,
              QueueState
            >(queue, playbackState, _shuffleIndicesSubject, (
              queue,
              playbackState,
              shuffleIndices,
            ) {
              final validShuffleIndices =
                  playbackState.shuffleMode == AudioServiceShuffleMode.all &&
                      shuffleIndices.length == queue.length
                  ? shuffleIndices
                  : null;
              final source = queueSource?.source;
              final isUnboundedSource =
                  source == 'flow' ||
                  source == 'smartradio' ||
                  source == 'artist_smartradio' ||
                  source == 'mix' ||
                  source == 'track_mix_contextual' ||
                  source == 'smarttracklist';
              return QueueState(
                queue,
                playbackState.queueIndex,
                validShuffleIndices,
                playbackState.repeatMode,
                playbackState.shuffleMode,
                totalCount: queueSource?.totalCount,
                showPosition:
                    !isUnboundedSource && queueSource?.totalCount != null,
                canLoadMore: canLoadMoreQueue,
              );
            })
            .distinct()
            .listen(_queueStateSubject.add);

    // Propagate all events from the audio player to AudioService clients.
    _player.playerEventStream.listen((event) {
      _captureRadioStreamClock();
      _updateRadioPlayoutClock(
        playing: event.playing,
        processingState: event.processingState,
      );
      _broadcastState(event);
    }, onError: _playbackError);

    _player.errorStream.listen((error) {
      Logger.root.warning(
        'Player source failed at queue index $currentIndex: $error',
      );
      if (!_playbackRequested ||
          _requestedIndex >= 0 ||
          (error.index != null && error.index != currentIndex)) {
        return;
      }
      unawaited(_advanceAfterPlayerError(error.index ?? currentIndex));
    });

    // A media item can be published before just_audio has finished installing
    // its source. Reapply on ready so loading a normal track cannot restore a
    // podcast's old speed after the earlier reset.
    _player.processingStateStream.listen((state) {
      if (state == AudioProcessingState.ready) {
        _schedulePlaybackSpeedForCurrentItem();
      }
    });

    // Keep handler metadata and media controls derived from just_audio's active
    // playlist index. This avoids a separate, potentially stale song pointer.
    _player.currentIndexStream.listen((index) {
      if (_rearranging || index == null) return;
      int queueIndex = index;
      if (queueIndex < 0 || queueIndex >= currentQueue.length) return;
      if (_requestedIndex >= 0 && queueIndex != _requestedIndex) return;
      if (_recoveringPlayerError && queueIndex != currentIndex) return;
      if (queueIndex != currentIndex) {
        Logger.root.info(
          'AudioService: natural track progression from $currentIndex to $queueIndex. Listened: $_currentTrackListenedSeconds seconds',
        );
        if (_currentTrackListenedSeconds >= 10 &&
            currentIndex >= 0 &&
            currentIndex < currentQueue.length) {
          _logListen(currentQueue[currentIndex], isNext: true);
        }
        _startListenSession();
        _completionArmedIndex = -1;
        _consecutiveSourceErrors = 0;
      }
      currentIndex = queueIndex;
      final activeItem = currentQueue[queueIndex];
      _publishMediaItem(activeItem);
      _schedulePlaybackSpeedForCurrentItem();
      unawaited(_addToHistory(activeItem));
      playbackState.add(playbackState.value.copyWith(queueIndex: queueIndex));
      if (queueIndex != _lastSavedQueueIndex) {
        _lastSavedQueueIndex = queueIndex;
        _lastSavedPositionMs = _player.position.inMilliseconds;
        unawaited(_saveQueueToFile());
      }
      if (currentQueue.length - queueIndex <= 3) {
        unawaited(_loadMoreAtQueueEnd());
      }
      // With just_audio's concatenated sources, a seamless track boundary can
      // change currentIndex without emitting another AudioProcessingState.ready.
      // Refresh the active stream details here as well so the quality badge
      // is populated for naturally advanced tracks.
      if (_player.processingState == AudioProcessingState.ready) {
        _onSelectedSourceReady(queueIndex);
      }
    });

    // Update mediaItem duration when player discovers track length (e.g. from stream)
    _player.durationStream.listen((playerDuration) {
      if (isRadioItem(mediaItem.value)) return;
      final playerIndex = _player.currentIndex;
      final sourceTag = _player.audioSource?.tag;
      final current = mediaItem.value;
      if (sourceTag is MediaItem) {
        if (current == null || sourceTag.id != current.id) return;
      } else if (playerIndex == null || playerIndex != currentIndex) {
        return;
      }
      if (playerDuration != null && playerDuration > Duration.zero) {
        final isPodcastEpisode =
            current?.extras?['show'] != null ||
            current?.extras?['showUrl'] != null;
        final shouldUsePlayerDuration =
            isPodcastEpisode ||
            current?.duration == null ||
            current?.duration == Duration.zero;
        if (current != null &&
            shouldUsePlayerDuration &&
            current.duration != playerDuration) {
          final updated = current.copyWith(duration: playerDuration);
          if (currentIndex >= 0 && currentIndex < currentQueue.length) {
            final queuedItem = currentQueue[currentIndex];
            if (queuedItem.id == current.id) {
              currentQueue[currentIndex] = updated;
              // Do not re-emit a brand-new `List.unmodifiable(currentQueue)`
              // on duration discovery — it forces O(N) queue comparisons and
              // full `_DesktopQueueTab` rebuilds on every track skip.
              unawaited(_saveQueueToFile());
            }
          }
          _publishMediaItem(updated);
        }
        if (currentIndex >= 0 && currentIndex < currentQueue.length) {
          final activeExtras = currentQueue[currentIndex].extras;
          if (activeExtras?['qualityBitrate'] == null ||
              activeExtras?['qualityBitrate'] == 0) {
            unawaited(_updateActiveStreamMetadata(currentIndex));
          }
        }
      }
    });

    _player.processingStateStream.listen((state) {
      Logger.root.fine(
        'AudioService: _player processingStateStream emitted: $state (repeatMode=${playbackState.value.repeatMode}, handlingCompletion=$_isHandlingCompletion)',
      );
      if (state == AudioProcessingState.ready) {
        // A damaged stream may briefly become ready after each retry. Keep
        // its retry budget until a different track is selected.
        _onSelectedSourceReady(currentIndex);
      }
      if (state == AudioProcessingState.completed) {
        _handlePlayerCompleted();
      }
    });

    // Throttle position updates to avoid spamming the main thread
    _player.positionStream.throttleTime(const Duration(seconds: 1)).listen((
      position,
    ) {
      if (_captureRadioStreamClock()) {
        unawaited(_broadcastState(_player.playerEvent));
      }
      // Safety net: if the completed event was dropped (e.g. it raced the
      // arming of the new source), pick the track end up on the next tick.
      if (_player.processingState == AudioProcessingState.completed) {
        _handlePlayerCompleted();
      }
      if (mediaItem.value == null || !playbackState.value.playing) {
        return;
      }

      // A signed URL prepared at the start of a long song may expire before
      // the transition. Refresh it near the end while the current song plays.
      final duration = _player.duration ?? mediaItem.value?.duration;
      if (!isRadio &&
          duration != null &&
          duration > Duration.zero &&
          position <= duration) {
        final remaining = duration - position;
        if (remaining <= const Duration(seconds: 30)) {
          unawaited(
            _precacheNextTrack(
              currentIndex,
              minimumValidity: DateTime.now().add(
                remaining + const Duration(seconds: 20),
              ),
            ),
          );
        }
      }

      _currentTrackListenedSeconds++;

      // History entries may be created as soon as a track is selected. Keep
      // Last.fm scrobbling separate from that, and submit once the configured
      // percentage of the track has actually been listened to.
      final activeItem = mediaItem.value;
      if (activeItem != null &&
          _lastThresholdHistoryTrackId != activeItem.id &&
          _lastFmScrobbleThresholdReached(activeItem)) {
        _lastThresholdHistoryTrackId = activeItem.id;
        unawaited(_addToHistory(activeItem));
      }

      final positionMs = position.inMilliseconds;
      if (currentIndex != _lastSavedQueueIndex ||
          (positionMs - _lastSavedPositionMs).abs() >= 10000) {
        _lastSavedQueueIndex = currentIndex;
        _lastSavedPositionMs = positionMs;
        unawaited(_saveQueueToFile());
      }

      final dur = mediaItem.value?.duration;
      final isEpisode =
          mediaItem.value?.extras?['show'] != null ||
          mediaItem.value?.extras?['showUrl'] != null ||
          queueSource?.source?.startsWith('show') == true ||
          (dur != null && dur > const Duration(minutes: 10));

      // Partial checkpoints for podcasts / long audio / radios every 60 seconds
      if ((isEpisode || isRadioItem(mediaItem.value) || isRadio) &&
          _currentTrackListenedSeconds >= 15) {
        if ((position.inSeconds - _lastLoggedPartialPositionSeconds).abs() >=
            60) {
          _lastLoggedPartialPositionSeconds = position.inSeconds;
          _logListen(mediaItem.value!, isPartial: true);
        }
      }
    });
  }

  void _schedulePlaybackSpeedForCurrentItem() {
    _playbackSpeedUpdateTail = _playbackSpeedUpdateTail.catchError((_) {}).then(
      (_) async {
        // Read after prior updates complete: if the active item changed
        // while setSpeed was in flight, the newest item's preference wins.
        final activeItem =
            currentIndex >= 0 && currentIndex < currentQueue.length
            ? currentQueue[currentIndex]
            : mediaItem.value;
        final isPodcast =
            activeItem?.extras?['show'] != null ||
            activeItem?.extras?['showUrl'] != null;
        // When following a Club as a listener, let the Club's synced speed
        // govern podcast speed instead of overriding with local preference.
        if (ClubService.instance.isClubListener) return;
        final targetSpeed = isPodcast ? cache.podcastPlaybackSpeed : 1.0;
        if ((_player.speed - targetSpeed).abs() > 0.001) {
          await _player.setSpeed(targetSpeed);
        }
      },
    );
  }

  bool _isHandlingCompletion = false;

  /// True when the player is parked at the very end of the selected track.
  /// A stale completion from a failed reload always reports position ~0, so
  /// this is a safe alternative to the "armed" flag.
  bool _playerAtTrackEnd() {
    final duration = _player.duration ?? mediaItem.value?.duration;
    if (duration == null || duration <= Duration.zero) return false;
    final position = _player.position;
    return position > Duration.zero &&
        position >= duration - const Duration(seconds: 2);
  }

  /// Advance (or repeat) after the selected source finished naturally.
  void _handlePlayerCompleted() {
    if (_isHandlingCompletion ||
        !_playbackRequested ||
        _requestedIndex >= 0 ||
        _player.currentIndex != currentIndex) {
      return;
    }
    if (_completionArmedIndex != currentIndex && !_playerAtTrackEnd()) return;
    _completionArmedIndex = -1;
    _isHandlingCompletion = true;
    final completedIndex = currentIndex;
    final Future<void> action;
    if (playbackState.value.repeatMode == AudioServiceRepeatMode.one) {
      _handleTrackRestart();
      action = _player.seek(Duration.zero).then((_) {
        if (currentIndex == completedIndex &&
            _player.currentIndex == completedIndex) {
          _completionArmedIndex = completedIndex;
        }
        unawaited(_player.play());
      });
    } else {
      action = skipToNext();
    }
    // The watchdog guarantees a hung skip can never block later completions.
    unawaited(
      action
          .timeout(const Duration(seconds: 20), onTimeout: () {})
          .catchError((Object error, StackTrace stack) {
            Logger.root.warning(
              'Could not advance after track completion: $error',
              error,
              stack,
            );
          })
          .whenComplete(() => _isHandlingCompletion = false),
    );
  }

  /// Mirrors the active remote Saturn Connect output device's playback state
  /// directly onto this handler so the player UI stays live-synced without
  /// playing audio locally.
  void applyRemoteConnectState({
    required bool playing,
    required bool buffering,
    required Duration position,
    required double speed,
    required AudioServiceShuffleMode shuffleMode,
    required AudioServiceRepeatMode repeatMode,
    required int queueIndex,
    MediaItem? currentItem,
  }) {
    MediaItem? targetItem;
    var queueMutated = false;
    if (currentItem != null && isRadioItem(currentItem)) {
      final radioItem = currentItem.copyWith(
        displayTitle: currentItem.displayTitle ?? currentItem.title,
        displaySubtitle: currentItem.displaySubtitle ?? currentItem.artist,
        extras: {
          ...?currentItem.extras,
          'isRadio': true,
          if (currentItem.id.startsWith('radio:'))
            'radioId': currentItem.id.substring('radio:'.length),
        },
      );
      if (currentQueue.length != 1 || currentQueue.first.id != radioItem.id) {
        currentQueue = [radioItem];
        currentIndex = 0;
        queueSource = QueueSource(
          id: radioItem.extras?['radioId']?.toString() ?? radioItem.id,
          text: radioItem.artist ?? radioItem.title,
          source: 'radio',
        );
        queueMutated = true;
        targetItem = radioItem;
      } else {
        currentIndex = 0;
        final existing = currentQueue.first;
        final changed =
            existing.title != radioItem.title ||
            existing.artist != radioItem.artist ||
            existing.album != radioItem.album ||
            existing.artUri != radioItem.artUri ||
            existing.displayTitle != radioItem.displayTitle ||
            existing.displaySubtitle != radioItem.displaySubtitle ||
            existing.duration != radioItem.duration ||
            existing.extras?['qualityFormat'] !=
                radioItem.extras?['qualityFormat'] ||
            existing.extras?['qualityBitrate'] !=
                radioItem.extras?['qualityBitrate'] ||
            existing.extras?['caption'] != radioItem.extras?['caption'];
        if (changed) {
          final mergedExtras = <String, dynamic>{
            ...?existing.extras,
            ...?radioItem.extras,
            'isRadio': true,
          };
          final existingCaption = existing.extras?['caption']?.toString();
          final radioCaption = radioItem.extras?['caption']?.toString();
          if (existing.title == radioItem.title &&
              existing.artUri == radioItem.artUri &&
              (radioCaption == null || radioCaption.isEmpty) &&
              existingCaption != null &&
              existingCaption.isNotEmpty) {
            mergedExtras['caption'] = existingCaption;
          }
          if (existing.artUri != radioItem.artUri) {
            mergedExtras.remove('saturnOriginalArtUri');
          }
          final merged = existing.copyWith(
            title: radioItem.title,
            artist: radioItem.artist,
            album: radioItem.album,
            artUri: radioItem.artUri,
            duration: radioItem.duration,
            displayTitle: radioItem.displayTitle,
            displaySubtitle: radioItem.displaySubtitle,
            displayDescription: radioItem.displayDescription,
            extras: mergedExtras,
          );
          currentQueue[0] = merged;
          queueMutated = true;
          targetItem = merged;
        } else {
          targetItem = existing;
        }
      }
    } else if (currentQueue.isNotEmpty &&
        queueIndex >= 0 &&
        queueIndex < currentQueue.length) {
      currentIndex = queueIndex;
      var qItem = currentQueue[queueIndex];
      if (currentItem == null || currentItem.id == qItem.id) {
        if (currentItem != null) {
          final remoteFormat = currentItem.extras?['qualityFormat'];
          final remoteBitrate = currentItem.extras?['qualityBitrate'];
          final remoteCaption = currentItem.extras?['caption'];
          final remoteDuration = currentItem.duration;
          final durationUpdated =
              remoteDuration != null &&
              remoteDuration > Duration.zero &&
              remoteDuration != qItem.duration;
          final qualityUpdated =
              remoteFormat != qItem.extras?['qualityFormat'] ||
              remoteBitrate != qItem.extras?['qualityBitrate'];
          final captionUpdated =
              remoteCaption != null &&
              remoteCaption != qItem.extras?['caption'];
          if (durationUpdated || qualityUpdated || captionUpdated) {
            final mergedExtras = <String, dynamic>{
              ...?qItem.extras,
              ...?currentItem.extras,
            };
            if (remoteFormat != null) {
              mergedExtras['qualityFormat'] = remoteFormat;
            }
            if (remoteBitrate != null) {
              mergedExtras['qualityBitrate'] = remoteBitrate;
            }
            final existingCaption = qItem.extras?['caption']?.toString();
            final remoteCaptionStr = remoteCaption?.toString();
            if ((remoteCaptionStr == null || remoteCaptionStr.isEmpty) &&
                existingCaption != null &&
                existingCaption.isNotEmpty) {
              mergedExtras['caption'] = existingCaption;
            }
            qItem = qItem.copyWith(
              duration: durationUpdated ? remoteDuration : qItem.duration,
              extras: mergedExtras,
            );
            currentQueue[queueIndex] = qItem;
            queueMutated = true;
          }
        }
        targetItem = qItem;
      } else {
        targetItem = currentItem;
      }
    } else if (currentItem != null) {
      targetItem = currentItem;
    }

    if (queueMutated) {
      queue.add(List.unmodifiable(currentQueue));
    }

    if (targetItem != null) {
      final prev = mediaItem.value;
      final prevArt =
          (prev?.extras?['saturnOriginalArtUri'] as String?) ??
          prev?.artUri?.toString();
      final targetArt =
          (targetItem.extras?['saturnOriginalArtUri'] as String?) ??
          targetItem.artUri?.toString();
      final itemChanged =
          prev?.id != targetItem.id ||
          prev?.title != targetItem.title ||
          prev?.artist != targetItem.artist ||
          prev?.album != targetItem.album ||
          prevArt != targetArt ||
          prev?.displayTitle != targetItem.displayTitle ||
          prev?.displaySubtitle != targetItem.displaySubtitle ||
          prev?.duration != targetItem.duration ||
          prev?.extras?['qualityFormat'] !=
              targetItem.extras?['qualityFormat'] ||
          prev?.extras?['qualityBitrate'] !=
              targetItem.extras?['qualityBitrate'] ||
          prev?.extras?['caption'] != targetItem.extras?['caption'];
      if (itemChanged) {
        _publishMediaItem(targetItem);
      }
    }

    _shuffleModeEnabled = shuffleMode != AudioServiceShuffleMode.none;
    playbackState.add(
      playbackState.value.copyWith(
        playing: playing,
        processingState: buffering
            ? AudioProcessingState.buffering
            : AudioProcessingState.ready,
        updatePosition: position,
        bufferedPosition: position,
        speed: speed,
        shuffleMode: shuffleMode,
        repeatMode: repeatMode,
        queueIndex: currentQueue.isNotEmpty
            ? queueIndex.clamp(0, currentQueue.length - 1)
            : queueIndex,
      ),
    );
    // Keep OS media notifications (MPRIS, SMTC, Now Playing, Android Media3,
    // Web MediaSession) alive and in sync while controlling another output device.
    if (_playerInitializedCompleter.isCompleted) {
      unawaited(
        _player.engine.updateOsPlaybackState(
          playing: playing,
          buffering: buffering,
          position: position,
          isRemote: true,
        ),
      );
    }
  }

  Future<void> play() async {
    if (ClubService.instance.isListenerPlaybackLocked) {
      await ClubService.instance.resumeAsListener();
      return;
    }
    final connect = SaturnConnectService.instance;
    if (!ClubService.instance.isInClub && connect.isControllingRemoteDevice) {
      connect.optimisticRemotePlayback(playing: true);
      connect.sendRemoteCommand({'kind': 'play'});
      return;
    }
    Logger.root.info('AudioService: play callback received');
    // A cold Android media-resumption callback can arrive while _init is still
    // waiting for app settings and the proxy. Do not touch the late player
    // field until that startup work has finished.
    await _playerInitializedCompleter.future;
    _playbackRequested = true;
    if (_consecutiveSourceErrors >= _maxConsecutiveSourceErrors) {
      _consecutiveSourceErrors = 0;
    }
    if (currentQueue.isEmpty) {
      await _ensureQueueLoaded();
    }
    if (!_playbackRequested) return;
    if (currentQueue.isEmpty && cache.history.isNotEmpty) {
      await playFromTrackList(
        [cache.history.last],
        cache.history.last.id!,
        QueueSource(source: 'history', id: 'resume', text: 'Resumed'),
      );
      return;
    }
    if (currentQueue.isEmpty) {
      _playbackRequested = false;
      return;
    }
    final activeItem = mediaItem.value;
    if (activeItem != null && activeItem.id != _loggedTrackId) {
      _addToHistory(activeItem);
    }
    final isRadioActive = isRadioItem(activeItem) || isRadio;
    if (isRadioActive) {
      if (activeItem != null &&
          (radioState == null || _radioStationItem == null)) {
        final stationId =
            (activeItem.extras?['radioId'] as String?) ??
            (activeItem.id.startsWith('radio:')
                ? activeItem.id.substring('radio:'.length)
                : activeItem.id);
        final pId =
            (activeItem.extras?['platformId'] as String?) ??
            PlatformManager.instance.active.platformId;
        final stationName =
            (activeItem.extras?['radioTitle'] as String?) ??
            activeItem.displaySubtitle ??
            activeItem.artist ??
            activeItem.title;
        _radioStationItem = activeItem;
        _radioStateSubject.add(
          RadioState(
            stationId: stationId,
            stationName: stationName,
            platformId: pId,
          ),
        );
      }
      if (_radioSubscription == null) {
        _startRadioPolling();
      }
    }
    if (_player.playing) return;
    if (isRadioActive) {
      await _playTrackAtIndex(currentIndex, autoPlay: true);
      return;
    }
    if (_player.processingState == AudioProcessingState.completed ||
        _playerAtTrackEnd()) {
      await _playTrackAtIndex(
        currentIndex,
        position: Duration.zero,
        autoPlay: true,
      );
      return;
    }

    // Verify the local audio engine actually has the currently displayed track
    // loaded. After mirroring a remote Saturn Connect device (e.g. phone media
    // resumption) and then stopping it, mediaItem/currentIndex can reflect the
    // remote track while _player still holds a stale track from before.
    final expectedItem =
        activeItem ??
        (currentIndex >= 0 && currentIndex < currentQueue.length
            ? currentQueue[currentIndex]
            : null);
    final loadedSource = _player.audioSource;
    final playerDesynced =
        loadedSource == null ||
        _player.currentIndex != currentIndex ||
        (expectedItem != null && loadedSource.tag.id != expectedItem.id);
    if (playerDesynced) {
      final rawPos = playbackState.value.updatePosition;
      final duration = expectedItem?.duration;
      final targetPos =
          (rawPos > Duration.zero &&
              (duration == null ||
                  duration <= Duration.zero ||
                  rawPos < duration))
          ? rawPos
          : Duration.zero;
      if (expectedItem != null) {
        final inQueueAtCurrent =
            currentIndex >= 0 &&
            currentIndex < currentQueue.length &&
            currentQueue[currentIndex].id == expectedItem.id;
        if (inQueueAtCurrent) {
          await _playTrackAtIndex(
            currentIndex,
            position: targetPos,
            autoPlay: true,
          );
          return;
        }
        final foundIdx = currentQueue.indexWhere(
          (item) => item.id == expectedItem.id,
        );
        if (foundIdx != -1) {
          await _playTrackAtIndex(
            foundIdx,
            position: targetPos,
            autoPlay: true,
          );
          return;
        }
        await _loadQueueAtIndex([expectedItem], 0, position: targetPos);
        await _player.play();
        return;
      }
      if (currentIndex >= 0 && currentIndex < currentQueue.length) {
        await _playTrackAtIndex(
          currentIndex,
          position: targetPos,
          autoPlay: true,
        );
        return;
      }
    }

    await _player.play();
    ClubService.instance.notifyLocalPlaybackAction();
  }

  Future<void> playFromMediaId(
    String mediaId, [
    Map<String, dynamic>? extras,
  ]) async {
    if (ClubService.instance.isListenerPlaybackLocked) {
      return;
    }
    await _ensureQueueLoaded();
    // Check if the mediaId is for Android Auto
    if (mediaId.startsWith(AndroidAuto.prefix)) {
      // Forward the event to Android Auto
      await _androidAuto.playItem(mediaId);
      return;
    }

    // Handle other mediaIds by playing the item at index
    final index = currentQueue.indexWhere((item) => item.id == mediaId);
    if (index != -1) {
      final targetItem = currentQueue[index];
      if (isRadioItem(targetItem) &&
          mediaItem.value?.id == targetItem.id &&
          _radioSubscription == null) {
        _startRadioPolling();
      }
      await _playTrackAtIndex(
        index,
        position: index == currentIndex ? _player.position : Duration.zero,
      );
      if (isRadioItem(targetItem) &&
          mediaItem.value?.id == targetItem.id &&
          _radioSubscription == null) {
        _startRadioPolling();
      }
    } else if (currentQueue.isEmpty) {
      // History is only a fallback when there is no saved queue. Replacing a
      // restored queue here turns Android resumption into a one-track queue.
      final historyIndex = cache.history.indexWhere(
        (item) => item.id == mediaId,
      );
      if (historyIndex != -1) {
        await playFromTrackList(
          [cache.history[historyIndex]],
          cache.history[historyIndex].id!,
          QueueSource(source: 'history', id: 'resume', text: 'Resumed'),
        );
      } else {
        Logger.root.severe(
          'playFromMediaId: MediaItem not found for mediaId: $mediaId',
        );
      }
    } else {
      Logger.root.warning(
        'playFromMediaId: Ignoring stale media ID $mediaId; '
        'keeping the restored queue (${currentQueue.length} items)',
      );
    }
  }

  /// Called by Android when the user taps the media resumption notification
  /// while the app is fully closed. We must load the saved queue here so that
  /// the subsequent play() call has something to play.
  ///
  /// audio_service exposes prepare and prepareFromMediaId as distinct resume
  /// callbacks. Restore the queue before Android asks the handler to play.
  Future<void> prepare() async {
    Logger.root.info('AudioService: prepare() called (media resumption)');
    await _ensureQueueLoaded();
  }

  Future<void> prepareFromMediaId(
    String mediaId, [
    Map<String, dynamic>? extras,
  ]) async {
    await _ensureQueueLoaded();
    var index = currentQueue.indexWhere((item) => item.id == mediaId);
    if (index < 0 && currentQueue.isEmpty) {
      index = cache.history.indexWhere((item) => item.id == mediaId);
      if (index >= 0) {
        final item = cache.history[index].toMediaItem();
        queueSource = QueueSource(
          source: 'history',
          id: 'resume',
          text: 'Resumed',
        );
        await _loadQueueAtIndex([item], 0);
        return;
      }
    }
    if (index >= 0 && index < currentQueue.length) {
      await _playTrackAtIndex(
        index,
        position: index == currentIndex ? _player.position : Duration.zero,
        autoPlay: false,
      );
    } else if (currentQueue.isNotEmpty) {
      Logger.root.warning(
        'prepareFromMediaId: Ignoring stale media ID $mediaId; '
        'keeping the restored queue (${currentQueue.length} items)',
      );
    }
  }

  Future<void> playMediaItem(MediaItem mediaItem) async {
    final track = Track.fromMediaItem(mediaItem);
    await playFromTrackList(
      [track],
      track.id ?? mediaItem.id,
      QueueSource(
        id: mediaItem.id,
        text: mediaItem.title,
        source: 'media_item',
      ),
    );
  }

  bool get isPlaybackRequested => _playbackRequested;

  Future<void> _ensureQueueLoaded() async {
    await _playerInitializedCompleter.future;
    if (!_queueReadyCompleter.isCompleted) await loadQueueFromFile();
    await _queueReadyCompleter.future;
  }

  /// Always pauses the local audio engine without routing to Saturn Connect
  /// (used when yielding or transferring playback to another device).
  Future<void> pauseLocalPlayback() async {
    _playbackRequested = false;
    if (_player.playing) {
      await _player.pause();
    }
  }

  /// Resumes local audio directly without going through Club listener locks or
  /// Saturn Connect remote-control forwarding. Used by [ClubService] when
  /// syncing a listener to the host's live playback state.
  Future<void> playLocalPlayback() async {
    await _playerInitializedCompleter.future;
    _playbackRequested = true;
    if (_player.playing) return;
    if (_player.processingState == AudioProcessingState.idle ||
        _player.processingState == AudioProcessingState.error ||
        _player.audioSource == null) {
      if (currentIndex >= 0 && currentIndex < currentQueue.length) {
        await _playTrackAtIndex(currentIndex, autoPlay: true);
      }
      return;
    }
    await _player.play();
    ClubService.instance.notifyLocalPlaybackAction();
  }

  /// Seeks local audio directly without going through Club listener locks or
  /// Saturn Connect remote-control forwarding.
  Future<void> seekLocalPlayback(Duration position) async {
    await _playerInitializedCompleter.future;
    if (_player.processingState == AudioProcessingState.idle ||
        _player.audioSource == null) {
      return;
    }
    await _player.seek(position);
  }

  /// Mirrors the Club's repeat mode and shuffle indicator onto the local
  /// player without re-shuffling locally (the Host's exact queue order arrives
  /// via `club_queue_state`).
  Future<void> syncClubShuffleAndRepeat({
    required bool shuffle,
    required AudioServiceRepeatMode repeatMode,
  }) async {
    await _playerInitializedCompleter.future;
    final desiredShuffle = shuffle
        ? AudioServiceShuffleMode.all
        : AudioServiceShuffleMode.none;
    _shuffleModeEnabled = shuffle;
    if (playbackState.value.repeatMode != repeatMode ||
        playbackState.value.shuffleMode != desiredShuffle) {
      playbackState.add(
        playbackState.value.copyWith(
          repeatMode: repeatMode,
          shuffleMode: desiredShuffle,
        ),
      );
    }
    final loopMode = switch (repeatMode) {
      AudioServiceRepeatMode.one => LoopMode.one,
      AudioServiceRepeatMode.all ||
      AudioServiceRepeatMode.group => LoopMode.all,
      AudioServiceRepeatMode.none => LoopMode.off,
    };
    await _player.setLoopMode(loopMode);
  }

  /// Replaces the local queue order to match [tracks] (with [activeIndex]
  /// pointing at the currently playing track) without interrupting Deck A.
  /// Used by [ClubService] when the Host/DJ shuffles, reorders, removes, or
  /// adds tracks in the Club queue.
  Future<void> replaceQueueKeepingCurrent(
    List<Track> tracks,
    int activeIndex, {
    Map<String, String>? showUrlsById,
  }) async {
    if (tracks.isEmpty) return;
    await _playerInitializedCompleter.future;
    final clampedIdx = activeIndex.clamp(0, tracks.length - 1);

    final existingItemsById = <String, MediaItem>{};
    for (final item in currentQueue) {
      existingItemsById.putIfAbsent(item.id, () => item);
    }
    final existingSourcesById = <String, SaturnAudioSource>{};
    for (final s in _player.audioSources) {
      existingSourcesById.putIfAbsent(s.tag.id, () => s);
    }

    final newQueue = <MediaItem>[];
    final newSources = <SaturnAudioSource>[];
    for (final t in tracks) {
      final id = t.id;
      if (id == null || id.isEmpty) continue;
      var item = existingItemsById[id] ?? t.toMediaItem();
      final showUrl = showUrlsById?[id];
      if (showUrl != null &&
          showUrl.isNotEmpty &&
          item.extras?['showUrl'] == null) {
        item = item.copyWith(
          extras: {...?item.extras, 'showUrl': showUrl},
        );
      }
      newQueue.add(item);
      newSources.add(
        existingSourcesById[id] ??
            SaturnAudioSource(
              uri: Uri(scheme: 'saturn-unresolved', path: item.id),
              tag: item,
            ),
      );
    }
    if (newQueue.isEmpty) return;
    final safeIdx = clampedIdx.clamp(0, newQueue.length - 1);

    _rearranging = true;
    try {
      currentQueue = newQueue;
      currentIndex = safeIdx;
      _updateShuffleIndices();
      await _player.reorderSourcesKeepingCurrent(
        newSources,
        currentIndex: safeIdx,
      );
      queue.add(List.unmodifiable(currentQueue));
      playbackState.add(playbackState.value.copyWith(queueIndex: safeIdx));
    } finally {
      _rearranging = false;
    }
  }

  Future<void> pause() async {
    if (ClubService.instance.isListenerPlaybackLocked) {
      await ClubService.instance.pauseAsListener();
      return;
    }
    final connect = SaturnConnectService.instance;
    if (!ClubService.instance.isInClub && connect.isControllingRemoteDevice) {
      connect.optimisticRemotePlayback(playing: false);
      connect.sendRemoteCommand({'kind': 'pause'});
      return;
    }
    final isRadioActive = isRadioItem(mediaItem.value) || isRadio;
    _playbackRequested = false;
    _currentTrackPauseCount++;
    if (_currentTrackListenedSeconds >= 5 && mediaItem.value != null) {
      _logListen(mediaItem.value!, isPartial: true);
    }
    if (!Platform.isAndroid && !Platform.isIOS) {
      // Never make the pause wait on the Discord IPC connection.
      unawaited(
        DiscordRPCService.getInstance()
            .then((rpc) => rpc.clearRPC())
            .catchError((Object _) {}),
      );
    }
    if (isRadioActive) {
      _resetRadioStreamClock();
      _radioSubscription?.cancel();
      _radioSubscription = null;
      _radioFallbackTimer?.cancel();
      _radioFallbackTimer = null;
      _radioRefreshInFlight = false;
      _radioSongStart = null;
      await _player.stop();
      unawaited(_broadcastState(_player.playerEvent));
      unawaited(_saveQueueToFile());
      return;
    }
    await _player.pause();
    ClubService.instance.notifyLocalPlaybackAction();
    unawaited(_saveQueueToFile());
  }

  Future<void> stop() async {
    if (ClubService.instance.isListenerPlaybackLocked) {
      await ClubService.instance.pauseAsListener();
      return;
    }
    _playbackRequested = false;
    Logger.root.info('stopping player');
    if (_currentTrackListenedSeconds >= 5 && mediaItem.value != null) {
      _logListen(mediaItem.value!, isPartial: true);
    }
    final isRadioActive = isRadioItem(mediaItem.value) || isRadio;
    if (isRadioActive) {
      _stopRadioPolling();
    }
    await _saveQueueToFile(flush: true);
    await _player.stop();
    if (!Platform.isIOS) {
      final rpc = await DiscordRPCService.getInstance();
      unawaited(rpc.clearRPC());
    }
    playbackState.add(
      playbackState.value.copyWith(
        playing: false,
        processingState: AudioProcessingState.idle,
      ),
    );
    Logger.root.info('queue saved');
  }

  Future<bool> playing() async {
    return (_player.playing);
  }

  Future<Duration> position() async {
    final position = _player.position;
    return (position);
  }

  Future<void> addQueueItem(MediaItem mediaItem) async {
    await addQueueItems([mediaItem]);
  }

  Future<void> addQueueItems(List<MediaItem> mediaItems) {
    if (ClubService.instance.isListenerPlaybackLocked) {
      if (mediaItems.length == 1) {
        ClubService.instance.handleListenerMediaItemTap(mediaItems.first);
      } else {
        Fluttertoast.showToast(
          msg: 'Only the host or DJs can modify the queue in a club'.i18n,
        );
      }
      return Future.value();
    }
    return _addQueueItems(mediaItems);
  }

  Future<void> _addQueueItems(
    List<MediaItem> mediaItems, {
    int? expectedQueueGeneration,
  }) async {
    mediaItems = mediaItems
        .where((item) => !_isExcludedQueueLivestreamItem(item))
        .toList();
    if (mediaItems.isEmpty) return;
    if (_player.audioSource == null) {
      final combined = [...currentQueue, ...mediaItems];
      currentQueue = combined;
      _updateShuffleIndices();
      final sources = await _itemsToSources(currentQueue);
      if (expectedQueueGeneration != null &&
          expectedQueueGeneration != _queueGeneration) {
        return;
      }
      await _player.setAudioSources(sources);
      currentIndex = 0;
    } else {
      if (expectedQueueGeneration != null &&
          expectedQueueGeneration != _queueGeneration) {
        return;
      }
      final appendAt = currentQueue.length;
      currentQueue.addAll(mediaItems);
      _preShuffleQueue?.addAll(mediaItems);
      _updateShuffleIndices();
      final sources = await _itemsToSources(mediaItems);
      if (expectedQueueGeneration != null &&
          expectedQueueGeneration != _queueGeneration) {
        return;
      }
      for (var i = 0; i < mediaItems.length; i++) {
        currentQueue[appendAt + i] = mediaItems[i];
      }
      if (sources.isNotEmpty) await _player.addAudioSources(sources);
    }
    queue.add(List.unmodifiable(currentQueue));
    _lastQueueLoadAtLength = -1;
    _updateShuffleIndices();
    playbackState.add(playbackState.value.copyWith(queueIndex: currentIndex));
    // Queue paging may append the next track after the current source became
    // ready. Re-run the one-track pre-cache so that newly available next item
    // is resolved before just_audio needs to open its local proxy URL.
    if (_player.audioSource != null && currentIndex >= 0) {
      unawaited(_precacheNextTrack(currentIndex));
    }
  }

  Future<void> insertQueueItem(int index, MediaItem mediaItem) async {
    if (ClubService.instance.isListenerPlaybackLocked) {
      ClubService.instance.handleListenerMediaItemTap(mediaItem);
      return;
    }
    if (index == -1) index = currentIndex + 1;
    index = index.clamp(0, currentQueue.length);
    final source = await _getTrackAudioSource(mediaItem);
    if (source == null) return;
    final updatedItem = source.tag;
    _rearranging = true;
    try {
      final hadPlayerQueue = _player.audioSource != null;
      final hadShuffle =
          _shuffleModeEnabled && _shuffleIndices.length == currentQueue.length;
      currentQueue.insert(index, updatedItem);
      _preShuffleQueue?.add(updatedItem);
      if (hadShuffle) {
        // Queue indices at/after the insert point move up by one; the new
        // track is played straight after the current one.
        _shuffleIndices = _shuffleIndices
            .map((i) => i >= index ? i + 1 : i)
            .toList();
        if (index <= currentIndex) currentIndex++;
        final pos = _shuffleIndices.indexOf(currentIndex);
        _shuffleIndices.insert(
          pos >= 0 ? pos + 1 : _shuffleIndices.length,
          index,
        );
      } else if (index <= currentIndex && hadPlayerQueue) {
        currentIndex++;
      }
      _updateShuffleIndices();
      if (!hadPlayerQueue) {
        await _player.setAudioSources(await _itemsToSources(currentQueue));
        currentIndex = 0;
      } else {
        playbackState.add(
          playbackState.value.copyWith(queueIndex: currentIndex),
        );
        await _player.insertAudioSource(index, source);
      }
      queue.add(List.unmodifiable(currentQueue));
    } finally {
      _rearranging = false;
    }
  }

  Future<void> updateQueue(List<MediaItem> queue) async {
    if (ClubService.instance.isListenerPlaybackLocked) return;
    _queueGeneration++;
    _pendingQueueSources = null;
    _lastQueueLoadAtLength = -1;
    currentQueue = List<MediaItem>.from(queue);
    _queueShuffled = false;
    _preShuffleQueue = null;
    this.queue.add(List.unmodifiable(currentQueue));
    currentIndex = 0;
    _shuffleIndices = [];
    _updateShuffleIndices();
    if (currentQueue.isEmpty) {
      if (mediaItem.hasValue) mediaItem.add(null);
      await _player.clearAudioSources();
      currentIndex = 0;
      playbackState.add(playbackState.value.copyWith(queueIndex: 0));
      return;
    }
    final sources = await _itemsToSources(currentQueue);
    this.queue.add(List.unmodifiable(currentQueue));
    _rearranging = true;
    try {
      await _player.setAudioSources(sources);
    } finally {
      _rearranging = false;
    }
    currentIndex = 0;
    playbackState.add(playbackState.value.copyWith(queueIndex: 0));
  }

  Future<void> clearQueue() async {
    if (ClubService.instance.isListenerPlaybackLocked) return;
    _queueGeneration++;
    _pendingQueueSources = null;
    _lastQueueLoadAtLength = -1;
    currentQueue.clear();
    _queueShuffled = false;
    _preShuffleQueue = null;
    currentIndex = 0;
    queue.add([]);
    _updateShuffleIndices();
    queueSource = null;

    playbackState.add(playbackState.value.copyWith(queueIndex: 0));
    mediaItem.add(null);
    emptied = true;
    await _player.clearAudioSources();
    await removeSavedQueueFile();
  }

  Future<void> removeQueueItem(MediaItem mediaItem) async {
    final idx = currentQueue.indexOf(mediaItem);
    if (idx != -1) {
      await removeQueueItemAt(idx);
    }
  }

  Future<void> removeQueueItemAt(int index) async {
    if (ClubService.instance.isListenerPlaybackLocked) return;
    final connect = SaturnConnectService.instance;
    if (connect.isControllingRemoteDevice) {
      connect.sendRemoteCommand({'kind': 'queue_remove', 'index': index});
      return;
    }
    if (index < 0 || index >= currentQueue.length) return;
    _rearranging = true;
    try {
      final removedCurrent = currentIndex == index;
      _preShuffleQueue?.remove(currentQueue[index]);
      currentQueue.removeAt(index);
      if (_shuffleIndices.isNotEmpty) {
        _shuffleIndices = _shuffleIndices
            .where((i) => i != index)
            .map((i) => i > index ? i - 1 : i)
            .toList();
      }
      if (!removedCurrent && currentIndex > index) currentIndex--;
      queue.add(List.unmodifiable(currentQueue));
      _updateShuffleIndices();
      if (removedCurrent) {
        if (currentIndex < currentQueue.length) {
          await _playTrackAtIndex(currentIndex);
        } else if (currentQueue.isNotEmpty) {
          await _playTrackAtIndex(currentQueue.length - 1);
        } else {
          await stop();
        }
      } else {
        playbackState.add(
          playbackState.value.copyWith(queueIndex: currentIndex),
        );
        await _player.removeAudioSourceAt(index);
      }
    } finally {
      _rearranging = false;
    }
  }

  Future<void> moveQueueItem(int oldIndex, int newIndex) async {
    if (ClubService.instance.isListenerPlaybackLocked) return;
    final connect = SaturnConnectService.instance;
    if (connect.isControllingRemoteDevice) {
      connect.sendRemoteCommand({
        'kind': 'queue_move',
        'oldIndex': oldIndex,
        'newIndex': newIndex,
      });
      return;
    }
    if (oldIndex < 0 || oldIndex >= currentQueue.length) return;
    if (newIndex < 0 || newIndex >= currentQueue.length) return;
    _rearranging = true;
    try {
      int remap(int i) {
        if (i == oldIndex) return newIndex;
        var j = i;
        if (j > oldIndex) j--;
        if (j >= newIndex) j++;
        return j;
      }

      final item = currentQueue.removeAt(oldIndex);
      currentQueue.insert(newIndex, item);
      if (_shuffleIndices.isNotEmpty) {
        _shuffleIndices = _shuffleIndices.map(remap).toList();
      }
      currentIndex = remap(currentIndex);
      queue.add(List.unmodifiable(currentQueue));
      _updateShuffleIndices();
      playbackState.add(playbackState.value.copyWith(queueIndex: currentIndex));
      if (_player.audioSource != null) {
        await _player.moveAudioSource(oldIndex, newIndex);
      }
      unawaited(_saveQueueToFile());
      ClubService.instance.notifyLocalQueueChanged();
    } finally {
      _rearranging = false;
    }
  }

  Future<void> skipToNext() async {
    if (ClubService.instance.isListenerPlaybackLocked) return;
    final connect = SaturnConnectService.instance;
    if (connect.isControllingRemoteDevice) {
      int? nextIdx;
      if (currentQueue.isNotEmpty) {
        if (currentIndex + 1 < currentQueue.length) {
          nextIdx = currentIndex + 1;
        } else if (playbackState.value.repeatMode ==
            AudioServiceRepeatMode.all) {
          nextIdx = 0;
        }
      }
      connect.optimisticRemotePlayback(currentIndex: nextIdx, positionMs: 0);
      connect.sendRemoteCommand({'kind': 'next'});
      return;
    }
    if (currentQueue.isEmpty) return;
    final nextIndex = currentIndex + 1;
    if (nextIndex < currentQueue.length) {
      await _playTrackAtIndex(nextIndex, autoPlay: true);
      ClubService.instance.notifyLocalPlaybackAction(overridePositionMs: 0);
      return;
    }
    if (playbackState.value.repeatMode == AudioServiceRepeatMode.all) {
      await _playTrackAtIndex(0, autoPlay: true);
      ClubService.instance.notifyLocalPlaybackAction(overridePositionMs: 0);
      return;
    }

    final previousLength = currentQueue.length;
    await _loadMoreAtQueueEnd(force: true);
    if (currentQueue.length > previousLength) {
      await skipToNext();
    } else {
      await stop();
    }
  }

  Future<void> skipToPrevious() async {
    if (ClubService.instance.isListenerPlaybackLocked) return;
    final connect = SaturnConnectService.instance;
    if (connect.isControllingRemoteDevice) {
      if (syncedPosition.inSeconds > 5) {
        connect.optimisticRemotePlayback(positionMs: 0);
      } else {
        final prevIdx = currentQueue.isEmpty
            ? null
            : (currentIndex > 0 ? currentIndex - 1 : currentQueue.length - 1);
        connect.optimisticRemotePlayback(currentIndex: prevIdx, positionMs: 0);
      }
      connect.sendRemoteCommand({'kind': 'previous'});
      return;
    }
    if (currentQueue.isEmpty) return;
    if (_player.position.inSeconds > 5 &&
        _player.processingState != AudioProcessingState.idle) {
      _handleTrackRestart();
      if (_player.processingState == AudioProcessingState.loading) {
        await _playTrackAtIndex(currentIndex, autoPlay: true);
      } else {
        await _player.seek(Duration.zero);
        ClubService.instance.notifyLocalSeek(Duration.zero);
      }
      return;
    }
    final previousIndex = currentIndex > 0
        ? currentIndex - 1
        : currentQueue.length - 1;
    await _playTrackAtIndex(previousIndex, autoPlay: true);
    ClubService.instance.notifyLocalPlaybackAction(overridePositionMs: 0);
  }

  Future<void> skipToQueueItem(int index) async {
    if (ClubService.instance.isListenerPlaybackLocked) return;
    final connect = SaturnConnectService.instance;
    if (connect.isControllingRemoteDevice) {
      connect.optimisticRemotePlayback(currentIndex: index, positionMs: 0);
      connect.sendRemoteCommand({'kind': 'jump_to_index', 'index': index});
      return;
    }
    if (index < 0 || index >= currentQueue.length) return;
    if (index == currentIndex &&
        (_player.processingState == AudioProcessingState.completed ||
            _player.processingState == AudioProcessingState.idle ||
            _playerAtTrackEnd())) {
      await _playTrackAtIndex(index, position: Duration.zero, autoPlay: true);
      ClubService.instance.notifyLocalPlaybackAction(overridePositionMs: 0);
      return;
    }
    await _playTrackAtIndex(index, autoPlay: true);
    ClubService.instance.notifyLocalPlaybackAction(overridePositionMs: 0);
  }

  Future<void> seek(Duration position) async {
    if (ClubService.instance.isListenerPlaybackLocked) return;
    final connect = SaturnConnectService.instance;
    if (!ClubService.instance.isInClub && connect.isControllingRemoteDevice) {
      connect.optimisticRemotePlayback(positionMs: position.inMilliseconds);
      connect.sendRemoteCommand({
        'kind': 'seek',
        'positionMs': position.inMilliseconds,
      });
      return;
    }
    _currentTrackSeekCount++;
    // Treat seeking back to the beginning after listening to at least half the
    // track as a restart so the completed listen is logged and the replay gets
    // a fresh session ID.
    final trackDur = mediaItem.value?.duration;
    final halfSeconds = (trackDur != null && trackDur > Duration.zero)
        ? trackDur.inSeconds / 2.0
        : 30.0;
    if (position.inSeconds <= 3 &&
        _player.position.inSeconds > 5 &&
        _currentTrackListenedSeconds >= halfSeconds) {
      _handleTrackRestart();
    }
    // After the queue ended (or a stop) the native player is idle and would
    // silently ignore seek(). Reload the selected track at that position.
    if (_player.processingState == AudioProcessingState.idle &&
        currentQueue.isNotEmpty &&
        currentIndex >= 0 &&
        currentIndex < currentQueue.length &&
        !isRadioItem(mediaItem.value)) {
      await _playTrackAtIndex(
        currentIndex,
        position: position,
        autoPlay: _playbackRequested,
      );
      return;
    }
    await _player.seek(position);
    ClubService.instance.notifyLocalSeek(position);
  }

  Future<void> setRepeatMode(AudioServiceRepeatMode repeatMode) async {
    if (ClubService.instance.isListenerPlaybackLocked) return;
    final connect = SaturnConnectService.instance;
    if (connect.isControllingRemoteDevice) {
      final modeStr = switch (repeatMode) {
        AudioServiceRepeatMode.one => 'one',
        AudioServiceRepeatMode.all || AudioServiceRepeatMode.group => 'all',
        AudioServiceRepeatMode.none => 'none',
      };
      connect.optimisticRemotePlayback(repeatMode: modeStr);
      connect.sendRemoteCommand({'kind': 'set_repeat', 'mode': modeStr});
      return;
    }
    playbackState.add(playbackState.value.copyWith(repeatMode: repeatMode));
    // SaturnPlaylistPlayer holds the full queue, so pass LoopMode.all directly
    // to enable seamless Deck B preloading and equal-power crossfade when
    // wrapping from the last track back to track 0.
    final loopMode = switch (repeatMode) {
      AudioServiceRepeatMode.one => LoopMode.one,
      AudioServiceRepeatMode.all ||
      AudioServiceRepeatMode.group => LoopMode.all,
      AudioServiceRepeatMode.none => LoopMode.off,
    };
    await _player.setLoopMode(loopMode);
  }

  Future<void> setShuffleMode(AudioServiceShuffleMode shuffleMode) async {
    if (ClubService.instance.isListenerPlaybackLocked) return;
    final connect = SaturnConnectService.instance;
    if (connect.isControllingRemoteDevice) {
      final enabled = shuffleMode == AudioServiceShuffleMode.all;
      connect.optimisticRemotePlayback(shuffle: enabled);
      connect.sendRemoteCommand({'kind': 'set_shuffle', 'enabled': enabled});
      return;
    }
    _shuffleModeEnabled = shuffleMode == AudioServiceShuffleMode.all;
    if (_shuffleModeEnabled &&
        (queueSource?.source == 'playlist_page' ||
            queueSource?.source == 'favorites_page' ||
            queueSource?.source == 'show_page_partial' ||
            queueSource?.source == 'libraryshuffle')) {
      _preparingQueueForShuffle = true;
      try {
        while (canLoadMoreQueue) {
          final previousLength = currentQueue.length;
          await _loadMoreAtQueueEnd();
          if (currentQueue.length == previousLength) break;
        }
      } finally {
        _preparingQueueForShuffle = false;
      }
    }

    await _player.setShuffleModeEnabled(false);

    if (currentQueue.isNotEmpty) {
      final currentItem =
          currentIndex >= 0 && currentIndex < currentQueue.length
          ? currentQueue[currentIndex]
          : null;
      if (_shuffleModeEnabled && !_queueShuffled) {
        // Shuffle = reorder the queue itself: playing track first, rest random.
        _preShuffleQueue = List<MediaItem>.from(currentQueue);
        final rest = List<MediaItem>.from(currentQueue);
        if (currentItem != null) rest.removeAt(currentIndex);
        rest.shuffle();
        currentQueue = [?currentItem, ...rest];
        currentIndex = 0;
        _queueShuffled = true;
      } else if (!_shuffleModeEnabled && _queueShuffled) {
        final original = _preShuffleQueue ?? currentQueue;
        final known = original.map((e) => e.id).toSet();
        final byId = {for (final item in currentQueue) item.id: item};
        // Keep refreshed metadata and anything added while shuffled.
        currentQueue = [
          ...original.map((e) => byId[e.id] ?? e),
          ...currentQueue.where((e) => !known.contains(e.id)),
        ];
        final restored = currentItem == null
            ? -1
            : currentQueue.indexWhere((e) => e.id == currentItem.id);
        currentIndex = restored >= 0 ? restored : 0;
        _preShuffleQueue = null;
        _queueShuffled = false;
      }
      if (_player.audioSource != null) {
        // Reuse already-built SaturnAudioSources in O(N) without re-running
        // file I/O, DB checks, or interrupting Deck A playback.
        final existingById = <String, SaturnAudioSource>{
          for (final s in _player.audioSources) s.tag.id: s,
        };
        final missing = <MediaItem>[];
        for (final item in currentQueue) {
          if (!existingById.containsKey(item.id)) {
            missing.add(item);
          }
        }
        if (missing.isNotEmpty) {
          final built = await _itemsToSources(missing);
          for (final s in built) {
            existingById[s.tag.id] = s;
          }
        }
        final reorderedSources = [
          for (final item in currentQueue) ?existingById[item.id],
        ];
        _rearranging = true;
        try {
          await _player.reorderSourcesKeepingCurrent(
            reorderedSources,
            currentIndex: currentIndex,
          );
        } finally {
          _rearranging = false;
        }
      }
      queue.add(List.unmodifiable(currentQueue));
    }

    _updateShuffleIndices();
    playbackState.add(
      playbackState.value.copyWith(
        queueIndex: currentIndex,
        shuffleMode: shuffleMode,
      ),
    );
    unawaited(_saveQueueToFile());
  }

  void _updateShuffleIndices() {
    // Shuffling reorders the queue itself, so no separate index map is kept.
    _shuffleIndices = [];
    _shuffleIndicesSubject.add(const []);
  }

  Future<void> saveQueueToFile({bool flush = false}) =>
      _saveQueueToFile(flush: flush);

  Future<void> onTaskRemoved() async {
    // Android may remove the Activity task while audio is still playing.
    // Keep the started media service and its player alive in that case; the
    // audio_service foreground notification owns their lifecycle. When
    // playback is stopped, dispose normally so the saved queue can be resumed.
    if (_playbackRequested || _player.playing) return;
    await dispose();
  }

  Future<void> onNotificationDeleted() async {
    // Android can remove the notification while a failed source is being
    // retried. The handler must stay alive until that recovery completes.
    if (_playbackRequested) return;
    await dispose();
  }

  Future<List<MediaItem>> getChildren(
    String parentMediaId, [
    Map<String, dynamic>? options,
  ]) async {
    if (parentMediaId == AudioService.recentRootId) {
      if (cache.history.isNotEmpty) {
        return [cache.history.last.toMediaItem()];
      }
      return [];
    }
    //Android audio callback
    return _androidAuto.getScreen(parentMediaId);
  }

  final Map<String, BehaviorSubject<Map<String, dynamic>>> _childrenSubjects =
      {};

  ValueStream<Map<String, dynamic>> subscribeToChildren(String parentMediaId) {
    return _childrenSubjects.putIfAbsent(
      parentMediaId,
      () => BehaviorSubject.seeded(<String, dynamic>{}),
    );
  }

  Future<List<MediaItem>> _searchAndroidAutoMedia(String query) async {
    try {
      final platform = PlatformManager.instance.isInitialized
          ? PlatformManager.instance.active
          : PlatformRegistry.instance.allPlatforms.first;
      final results = await platform.search(query);
      final tracks = results.tracks ?? const <Track>[];
      return tracks.take(20).map((t) {
        final item = t.toMediaItem();
        return item.copyWith(
          id: '${AndroidAuto.prefix}track_${t.platformId}_${t.id}',
          playable: true,
        );
      }).toList();
    } catch (e, st) {
      Logger.root.warning('Android Auto search failed for "$query"', e, st);
      return const [];
    }
  }

  String? _lastAndroidAutoPlatformId;

  void _onPlatformChangedForAndroidAuto() {
    if (!PlatformManager.instance.isInitialized) return;
    final current = PlatformManager.instance.activePlatformId;
    if (current == _lastAndroidAutoPlatformId) return;
    _lastAndroidAutoPlatformId = current;
    notifyChildrenChanged('root');
  }

  void notifyChildrenChanged([String parentMediaId = 'root']) {
    _childrenSubjects[parentMediaId]?.add(<String, dynamic>{});
    if (!kIsWeb && Platform.isAndroid) {
      unawaited(AndroidMediaBridge.notifyChildrenChanged(parentMediaId));
    }
  }

  //----------------------------------------------
  // Start internal methods native to AudioHandler
  //----------------------------------------------

  Future<void> _startSession() async {
    Logger.root.info('starting Saturn unified Rust audio engine...');
    configureDesktopAudioPlayer();

    _player = SaturnPlaylistPlayer(
      sourceResolver: (item) => _resolveDirectAudioSource(item),
    );
    await _player.initialize(appTitle: appTitle, appId: 's.s.saturn');
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      // Mobile uses system media volume rather than an in-app slider. Default
      // to a calmer -6 dB internal gain (0.7 on the quadratic curve = 0.49
      // linear) and let users optionally boost across the remaining 0.3 range.
      final targetVol = _mobileEffectiveVolume;
      if (settings.playerVolume != targetVol) {
        settings.playerVolume = targetVol;
        unawaited(settings.save());
      }
      await _player.setVolume(targetVol);
    } else {
      await _player.setVolume(settings.playerVolume.clamp(0.0, 1.0).toDouble());
    }
    await _player.engine.setIgnoreInterruptions(settings.ignoreInterruptions);
    await _loadEmptyPlaylist();
    Logger.root.info('Saturn audio engine initialized!');
  }

  DateTime? _bufferingStartedAt;
  String? _bufferingItemId;
  bool? _lastOsBuffering;
  bool? _lastOsShuffle;
  AudioServiceRepeatMode? _lastOsRepeatMode;
  double? _lastOsVolume;

  /// Broadcasts the current state to all clients.
  Future<void> _broadcastState(SaturnPlayerEvent event) async {
    // While mirroring another active Saturn Connect output device, do not let
    // the paused local player's periodic events overwrite mirrored remote state.
    if (SaturnConnectService.instance.isControllingRemoteDevice &&
        !_player.playing) {
      return;
    }
    final keepAlive = _recoveringPlayerError && _playbackRequested;
    final playing = _player.playing || keepAlive;

    final isRadioActive = isRadioItem(mediaItem.value) || isRadio;
    if (isRadioActive && mediaItem.value != null) {
      final current = mediaItem.value!;
      final duration = hasRadioClock && _player.playing
          ? radioState?.nowPlaying?.duration
          : null;
      if (current.duration != duration) {
        setMetadata(current.copyWith(duration: duration));
      }
    }
    final radioPosition = isRadioActive && hasRadioClock
        ? syncedPosition
        : Duration.zero;
    final bufferedAhead = _player.bufferedPosition - _player.position;
    var radioBufferedPosition =
        radioPosition +
        (bufferedAhead > Duration.zero ? bufferedAhead : Duration.zero);
    final radioDuration = mediaItem.value?.duration;
    if (radioDuration != null && radioBufferedPosition > radioDuration) {
      radioBufferedPosition = radioDuration;
    }

    var controls = [
      if (!isRadioActive) MediaControl.skipToPrevious,
      if (playing) MediaControl.pause else MediaControl.play,
      if (!isRadioActive) MediaControl.skipToNext,
      const MediaControl(
        androidIcon: 'drawable/ic_action_stop',
        label: 'stop',
        action: MediaAction.stop,
      ),
    ];

    final Set<MediaAction> systemActions = {
      if (!isRadioActive) ...[
        MediaAction.seek,
        MediaAction.seekForward,
        MediaAction.seekBackward,
        MediaAction.setShuffleMode,
        MediaAction.setRepeatMode,
      ],
    };

    final nextState = playbackState.value.copyWith(
      controls: controls,
      systemActions: systemActions,
      androidCompactActionIndices: isRadioActive
          ? const [0, 1]
          : const [0, 1, 2],
      processingState: _requestedIndex >= 0
          ? AudioProcessingState.loading
          : keepAlive && _player.processingState == AudioProcessingState.idle
          ? AudioProcessingState.buffering
          : (isRadioActive &&
                _player.processingState == AudioProcessingState.idle)
          ? AudioProcessingState.ready
          : (_player.audioSource == null &&
                currentQueue.isNotEmpty &&
                !_player.playing)
          ? AudioProcessingState.ready
          : _player.processingState,
      playing: playing,
      updatePosition: _requestedIndex >= 0
          ? Duration.zero
          : isRadioActive
          ? radioPosition
          : _player.position,
      bufferedPosition: _requestedIndex >= 0
          ? Duration.zero
          : isRadioActive
          ? (hasRadioClock && playing ? radioBufferedPosition : Duration.zero)
          : _player.bufferedPosition,
      speed:
          isRadioActive && _player.processingState != AudioProcessingState.ready
          ? 0.0
          : _player.speed,
      queueIndex: currentIndex,
    );

    final waitingForAudio =
        nextState.processingState == AudioProcessingState.buffering;
    if (waitingForAudio && _bufferingStartedAt == null) {
      _bufferingStartedAt = DateTime.now();
      _bufferingItemId = mediaItem.value?.id;
      Logger('PlaybackDiagnostics').info(
        'Buffering started: provider=${mediaItem.value?.extras?['platformId']} '
        'track=$_bufferingItemId format=${_player.audioSource?.format} '
        'source=${_player.audioSource?.uri.scheme} '
        'bufferedAheadMs=${(_player.bufferedPosition - _player.position).inMilliseconds}',
      );
    } else if (!waitingForAudio && _bufferingStartedAt != null) {
      Logger('PlaybackDiagnostics').info(
        'Buffering ended: track=$_bufferingItemId '
        'durationMs=${DateTime.now().difference(_bufferingStartedAt!).inMilliseconds} '
        'state=${nextState.processingState.name}',
      );
      _bufferingStartedAt = null;
    }

    final prev = playbackState.value;
    final stateUnchanged =
        prev.playing == nextState.playing &&
        prev.processingState == nextState.processingState &&
        prev.queueIndex == nextState.queueIndex &&
        prev.speed == nextState.speed &&
        prev.updatePosition == nextState.updatePosition &&
        prev.controls.length == nextState.controls.length &&
        prev.systemActions.length == nextState.systemActions.length &&
        (!nextState.playing ||
            !DesktopWindowState.instance.isRenderingActive ||
            prev.bufferedPosition == nextState.bufferedPosition);
    if (!stateUnchanged) playbackState.add(nextState);
    final osBuffering =
        nextState.processingState == AudioProcessingState.loading ||
        nextState.processingState == AudioProcessingState.buffering;
    // A selection can publish loading directly before this listener runs.
    // Compare with the last OS update too so that transition is never swallowed.
    if (!stateUnchanged || _lastOsBuffering != osBuffering) {
      if (_playerInitializedCompleter.isCompleted) {
        _lastOsBuffering = osBuffering;
        unawaited(
          _player.engine.updateOsPlaybackState(
            playing: nextState.playing,
            buffering: osBuffering,
            position: nextState.updatePosition,
            isRemote: SaturnConnectService.instance.isControllingRemoteDevice,
          ),
        );
        final nextShuffle =
            nextState.shuffleMode != AudioServiceShuffleMode.none;
        final nextVolume = _player.volume;
        if (_lastOsShuffle != nextShuffle ||
            _lastOsRepeatMode != nextState.repeatMode ||
            _lastOsVolume != nextVolume) {
          _lastOsShuffle = nextShuffle;
          _lastOsRepeatMode = nextState.repeatMode;
          _lastOsVolume = nextVolume;
          unawaited(
            _player.engine.updateOsModes(
              shuffle: nextShuffle,
              repeatMode: nextState.repeatMode,
              volume: nextVolume,
            ),
          );
        }
      }
    }

    if (!Platform.isIOS && mediaItem.value != null) {
      final activeItem = mediaItem.value!;
      final positionMs = _player.position.inMilliseconds;
      if (!playing) {
        _rpcUpdateDebounce?.cancel();
        _rpcUpdateDebounce = null;
        if (_lastRpcPlaying != false) {
          final rpc = await DiscordRPCService.getInstance();
          rpc.clearRPC();
          _lastRpcPlaying = false;
          _lastRpcStartTimeMs = null;
        }
      } else {
        // Ignore transient ticks during crossfade/gapless deck promotion where
        // the incoming deck reports position 0 before mediaItem/currentIndex
        // finishes switching from the old track to the new track.
        final loadedSourceId = _player.audioSource?.tag.id;
        if (loadedSourceId != null && loadedSourceId != activeItem.id) {
          return;
        }
        final currentStartTimeMs =
            DateTime.now().millisecondsSinceEpoch - positionMs;
        final trackOrPlayChanged =
            _lastRpcTrackId != activeItem.id ||
            _lastRpcPlaying != true ||
            _lastRpcStartTimeMs == null;
        final positionJumped =
            !trackOrPlayChanged &&
            (_lastRpcStartTimeMs! - currentStartTimeMs).abs() > 3000;

        if (trackOrPlayChanged || positionJumped) {
          // Debounce position-only jumps (350ms) so crossfade deck-promotion
          // resets never publish the old song at 0:00 right before the new
          // track's mediaItem arrives. Coalesce track changes briefly (120ms)
          // to avoid burning Discord's presence rate limit on rapid skips.
          final delay = positionJumped
              ? const Duration(milliseconds: 350)
              : const Duration(milliseconds: 120);
          _rpcUpdateDebounce?.cancel();
          _rpcUpdateDebounce = Timer(delay, () {
            final current = mediaItem.value;
            if (current == null || !_player.playing) return;
            final srcId = _player.audioSource?.tag.id;
            if (srcId != null && srcId != current.id) return;
            final freshPosMs = _player.position.inMilliseconds;
            _lastRpcTrackId = current.id;
            _lastRpcPlaying = true;
            _lastRpcStartTimeMs =
                DateTime.now().millisecondsSinceEpoch - freshPosMs;
            unawaited(_updateDiscordRPC(current));
          });
        }
      }
    }
  }

  Future<void> _loadEmptyPlaylist() async {
    try {
      Logger.root.info('Loading empty playlist...');
      await _player.clearAudioSources();
      currentQueue = [];
      queue.add([]);
      mediaItem.add(null);
    } catch (e) {
      Logger.root.severe('Error loading empty playlist: $e');
    }
  }

  Future<List<SaturnAudioSource>> _itemsToSources(
    List<MediaItem> mediaItems,
  ) async {
    // A restored queue can contain hundreds of items. Share these platform
    // lookups instead of sending one storage and connectivity call per item.
    final storageDirectory = kIsWeb
        ? Future<Directory?>.value(null)
        : (Platform.isAndroid || Platform.isIOS
              ? getExternalStorageDirectory()
              : getFlavorSupportDirectory());
    Future<int>? cachedQualityCode;
    Future<int> qualityCode() => cachedQualityCode ??= _preferredQualityCode();
    // Resolve in chunks and yield between them. Firing hundreds of file
    // checks at once floods the event loop with completions and drops frames.
    const chunkSize = 24;
    final resolved = <SaturnAudioSource?>[];
    for (var start = 0; start < mediaItems.length; start += chunkSize) {
      final end = math.min(start + chunkSize, mediaItems.length);
      resolved.addAll(
        await Future.wait(
          mediaItems
              .sublist(start, end)
              .map(
                (item) => _getTrackAudioSource(
                  item,
                  storageDirectory: storageDirectory,
                  qualityCode: qualityCode,
                ),
              ),
        ),
      );
      if (end < mediaItems.length) await Future<void>.delayed(Duration.zero);
    }
    final missing = resolved.indexWhere((source) => source == null);
    if (missing >= 0) {
      throw StateError(
        'Could not create audio source for ${mediaItems[missing].id}',
      );
    }
    for (var i = 0; i < resolved.length; i++) {
      final source = resolved[i]!;
      mediaItems[i] = source.tag;
    }
    return resolved.cast<SaturnAudioSource>();
  }

  /// Resolves a direct CDN [SaturnAudioSource] (with inline Rust Blowfish key
  /// for Deezer, or direct CDN URL + headers for YTM/SoundCloud/NeuroKaraoke)
  /// right at play time so audio bytes bypass Dart's local `StreamProxyServer`
  /// when possible. Uses the registered stream proxy if direct resolution
  /// fails, and keeps [_getTrackAudioSource] for local and DRM-backed sources.
  Future<SaturnAudioSource?> _resolveDirectAudioSource(
    MediaItem mediaItem,
  ) async {
    try {
      // Offline / local / direct show URLs already bypass the proxy
      final baseSource = await _getTrackAudioSource(mediaItem);
      if (baseSource == null) return null;
      if (baseSource.uri.scheme == 'file' ||
          baseSource.uri.host != '127.0.0.1' ||
          baseSource.isDrmProtected) {
        return baseSource;
      }

      final platformId = mediaItem.extras?['platformId'] as String? ?? 'deezer';
      final platform = PlatformRegistry.instance.get(platformId);
      if (platform == null) return baseSource;

      final qualityCode = await _preferredQualityCode();
      final quality = switch (qualityCode) {
        1 => AudioQuality.MP3_128,
        9 => AudioQuality.FLAC,
        _ => AudioQuality.MP3_320,
      };
      final track = Track.fromMediaItem(mediaItem);
      final provider = platform.getStreamProvider();

      final direct = await provider.resolveDirectStream(track, quality);
      if (direct != null && direct.url.isNotEmpty) {
        final extras = Map<String, dynamic>.from(mediaItem.extras ?? {});
        extras['qualityFormat'] = direct.format;
        if (direct.bitrate != null) extras['qualityBitrate'] = direct.bitrate;
        if (direct.loudnessDb != null && direct.loudnessDb!.isFinite) {
          extras['loudnessDb'] = direct.loudnessDb;
        }
        final updated = mediaItem.copyWith(extras: extras);
        _syncResolvedQualityMetadata(updated);
        return PlatformAudioSourceFactory.forUri(
          Uri.parse(direct.url),
          updated,
          headers: direct.headers,
          blowfishStripeKey: direct.blowfishStripeKey,
          loudnessDb: direct.loudnessDb,
        );
      }

      // YouTube Music, SoundCloud (non-DRM), etc.: resolve direct CDN URL + headers
      final resp = await provider.getStream(track, quality);
      final parsedUri = Uri.tryParse(resp.url);
      if (parsedUri != null &&
          (parsedUri.scheme == 'https' || parsedUri.scheme == 'http') &&
          parsedUri.host != '127.0.0.1') {
        final extras = Map<String, dynamic>.from(mediaItem.extras ?? {});
        if (resp.format?.isNotEmpty == true) {
          extras['qualityFormat'] = resp.format;
        }
        if (resp.bitrate != null && resp.bitrate! > 0) {
          extras['qualityBitrate'] = resp.bitrate;
        }
        final lufs = resp.meta['loudnessDb'];
        if (lufs is num && lufs.isFinite) {
          extras['loudnessDb'] = lufs.toDouble();
        }
        final updated = mediaItem.copyWith(extras: extras);
        _syncResolvedQualityMetadata(updated);
        final drmLicenseUrl = resp.meta['drmLicenseUrl'] as String?;
        final rawDrmHeaders = resp.meta['drmLicenseHeaders'];
        final drmHeaders = rawDrmHeaders is Map
            ? rawDrmHeaders.map(
                (key, value) => MapEntry(key.toString(), value.toString()),
              )
            : const <String, String>{};
        final drmConfig =
            (drmLicenseUrl != null && drmLicenseUrl.isNotEmpty)
            ? StreamDrmConfiguration(
                licenseUrl: drmLicenseUrl,
                licenseHeaders: drmHeaders,
              )
            : null;
        return SaturnAudioSource(
          uri: parsedUri,
          tag: updated,
          headers: resp.requestHeaders,
          format: resp.format,
          drm: drmConfig,
          loudnessDb: (lufs is num && lufs.isFinite)
              ? lufs.toDouble()
              : PlatformAudioSourceFactory.forUri(
                  parsedUri,
                  updated,
                ).loudnessDb,
        );
      }
      // A provider can fail direct CDN resolution (for example a temporary
      // Deezer license/API error). The placeholder `/lazy/` URL is not a
      // listening route; bind the stream proxy and return its registered
      // `/stream/` URL so callers get a real upstream response/error instead
      // of a connection-refused error from an unbound localhost port.
      return await _getProxyAudioSource(mediaItem, qualityCode);
    } catch (e) {
      final platformId = mediaItem.extras?['platformId']?.toString();
      if (e is StreamUnavailableException && platformId == 'soundcloud') {
        final message = e.message.toLowerCase();
        if (message.contains('go+') || message.contains('drm-encrypted')) {
          final isGoPlus = message.contains('go+');
          final unavailableOnPlatforms = isGoPlus
              ? [Track.unavailableOnAllPlatforms]
              : Track.playbackPlatformIds
                    .where(
                      (platform) => platform != 'android' && platform != 'web',
                    )
                    .toList();
          final unavailableItem = mediaItem.copyWith(
            extras: {
              ...?mediaItem.extras,
              'unavailable':
                  unavailableOnPlatforms.contains(
                    Track.unavailableOnAllPlatforms,
                  ) ||
                  unavailableOnPlatforms.contains(
                    Track.currentPlaybackPlatformId,
                  ),
              'unavailableOnPlatforms': unavailableOnPlatforms,
              'unavailableReason': isGoPlus ? 'go_plus' : 'drm',
              'skipPlaybackAttempt': isGoPlus,
            },
          );
          _syncUnavailableMetadata(unavailableItem);
          return SaturnAudioSource(
            uri: Uri(scheme: 'saturn-unavailable', path: unavailableItem.id),
            tag: unavailableItem,
          );
        }
      }
      Logger.root.fine('Direct CDN resolution fell back to proxy: $e');
      if (kIsWeb) return null;
      try {
        return await _getProxyAudioSource(mediaItem);
      } catch (proxyError, stackTrace) {
        Logger.root.warning(
          'Could not prepare stream proxy fallback: $proxyError',
          proxyError,
          stackTrace,
        );
        return _getTrackAudioSource(mediaItem);
      }
    }
  }

  Future<SaturnAudioSource?> _getProxyAudioSource(
    MediaItem mediaItem, [
    int? requestedQualityCode,
  ]) async {
    if (kIsWeb) return _getTrackAudioSource(mediaItem);
    await StreamProxyServer.instance.start();
    final qualityCode = requestedQualityCode ?? await _preferredQualityCode();
    final streamUri = StreamProxyServer.instance.streamUriFor(
      mediaItem,
      qualityCode,
    );
    final extras = Map<String, dynamic>.from(mediaItem.extras ?? {});
    extras['streamUrl'] = streamUri.toString();
    return PlatformAudioSourceFactory.forUri(
      streamUri,
      mediaItem.copyWith(extras: extras),
    );
  }

  Future<SaturnAudioSource?> _getTrackAudioSource(
    MediaItem mediaItem, {
    Future<Directory?>? storageDirectory,
    Future<int> Function()? qualityCode,
  }) async {
    final platformId = Track.fromMediaItem(mediaItem).platformId;
    File? f;
    var offlineExists = false;
    if (!kIsWeb) {
      //Check if offline
      final Directory? directory =
          await (storageDirectory ??
              (Platform.isAndroid || Platform.isIOS
                  ? getExternalStorageDirectory()
                  : getFlavorSupportDirectory()));
      if (directory != null) {
        final offlinePath = p.join(directory.path, 'offline/');
        f = File(p.join(offlinePath, platformId, mediaItem.id));
        final legacyFile = File(p.join(offlinePath, mediaItem.id));
        offlineExists = await f.exists();
        if (!offlineExists && await legacyFile.exists()) {
          f = legacyFile;
          offlineExists = true;
        }
      }
    }
    if (offlineExists && f != null) {
      // Offline stream
      try {
        await downloadManager.recoverOfflineTrackMetadata(
          Track.fromMediaItem(mediaItem),
        );
      } catch (error, stackTrace) {
        Logger('AudioPlayerHandler').warning(
          'Could not repair offline metadata for ${mediaItem.id}: $error',
          error,
          stackTrace,
        );
      }
      final currentExtras = Map<String, dynamic>.from(mediaItem.extras ?? {});
      currentExtras['streamUrl'] = Uri.file(f.path).toString();
      final fileInfo = await FormatUtils.resolveStreamInfo(
        Uri.file(f.path).toString(),
        durationSeconds: mediaItem.duration?.inSeconds,
      );
      final downloadedQuality = await downloadManager.getOfflineTrackQuality(
        platformId,
        mediaItem.id,
      );
      final fileFormat = fileInfo['format'] as String?;
      final fileBitrate = fileInfo['bitrate'];
      final formatWasDetected = fileInfo['formatDetected'] == true;
      final storedFormat =
          downloadedQuality?['resolvedFormat'] as String? ??
          currentExtras['qualityFormat'] as String?;
      final storedBitrate =
          downloadedQuality?['resolvedBitrate'] ??
          currentExtras['qualityBitrate'];
      final fileCodec =
          platformId == 'youtube_music' &&
              (fileFormat == 'OGG' || fileFormat == 'WEBM')
          ? 'OPUS'
          : fileFormat;
      // For offline playback, the saved file is authoritative. In particular,
      // YTM files can be WebM/Opus even when old stored metadata says MP3.
      final resolvedFormat = formatWasDetected
          ? fileCodec
          : storedFormat?.isNotEmpty == true
          ? storedFormat
          : null;
      final resolvedBitrate = fileBitrate is num && fileBitrate > 0
          ? fileBitrate
          : storedBitrate;
      if (resolvedFormat != null && resolvedFormat.isNotEmpty) {
        currentExtras['qualityFormat'] = resolvedFormat.toUpperCase();
        if (resolvedBitrate is num && resolvedBitrate > 0) {
          currentExtras['qualityBitrate'] = resolvedBitrate.round();
        } else {
          currentExtras.remove('qualityBitrate');
        }
      } else {
        final qualityIndex = downloadedQuality?['quality'];
        final selectedQuality =
            qualityIndex is int &&
                qualityIndex >= 0 &&
                qualityIndex < AudioQuality.values.length
            ? AudioQuality.values[qualityIndex]
            : null;
        switch (selectedQuality) {
          case AudioQuality.FLAC:
            currentExtras['qualityFormat'] = 'FLAC';
            currentExtras['qualityBitrate'] = 1411;
            break;
          case AudioQuality.MP3_320:
            currentExtras['qualityFormat'] = 'MP3';
            currentExtras['qualityBitrate'] = 320;
            break;
          case AudioQuality.MP3_128:
            currentExtras['qualityFormat'] = 'MP3';
            currentExtras['qualityBitrate'] = 128;
            break;
          default:
            currentExtras.remove('qualityFormat');
            currentExtras.remove('qualityBitrate');
        }
      }
      final updatedMediaItem = mediaItem.copyWith(extras: currentExtras);
      return PlatformAudioSourceFactory.forUri(
        Uri.file(f.path),
        updatedMediaItem,
      );
    }

    //Live radio stream (resolve URL on demand if restored from disk/Connect without radioUrl)
    if (isRadioItem(mediaItem)) {
      String? url = mediaItem.extras?['radioUrl'] as String?;
      if (url == null || url.isEmpty) {
        final stationId =
            (mediaItem.extras?['radioId'] as String?) ??
            (mediaItem.id.startsWith('radio:')
                ? mediaItem.id.substring('radio:'.length)
                : mediaItem.id);
        final pId =
            (mediaItem.extras?['platformId'] as String?) ??
            PlatformManager.instance.active.platformId;
        final platform =
            PlatformRegistry.instance.get(pId) ??
            PlatformManager.instance.active;
        try {
          url = await platform.getRadioStreamUrl(stationId);
        } catch (e) {
          Logger.root.warning(
            'Failed to resolve radio stream URL for $stationId: $e',
          );
        }
      }
      if (url == null || url.isEmpty) {
        return null;
      }
      final currentExtras = Map<String, dynamic>.from(mediaItem.extras ?? {});
      currentExtras['radioUrl'] = url;
      if (currentExtras['qualityFormat'] == null) {
        final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
        final urlLower = url.toLowerCase();
        var format = 'MP3';
        int bitrate = 128;
        if (path.endsWith('.m4a') ||
            path.endsWith('.mp4') ||
            path.endsWith('.aac') ||
            urlLower.contains('aac') ||
            urlLower.contains('m3u8') ||
            urlLower.contains('hls')) {
          format = 'AAC';
          bitrate = 128;
        } else if (path.endsWith('.opus') || path.endsWith('.ogg')) {
          format = 'OPUS';
          bitrate = 128;
        } else if (path.endsWith('.flac')) {
          format = 'FLAC';
          bitrate = 0;
        }
        currentExtras['qualityFormat'] = format;
        currentExtras['qualityBitrate'] = bitrate;
      }
      currentExtras['streamUrl'] = url;
      final updatedMediaItem = mediaItem.copyWith(extras: currentExtras);
      return PlatformAudioSourceFactory.forUri(
        Uri.parse(url),
        updatedMediaItem,
      );
    }

    //Show episode direct link
    if (mediaItem.extras?['showUrl'] != null) {
      final url = mediaItem.extras!['showUrl'] as String;
      final currentExtras = Map<String, dynamic>.from(mediaItem.extras ?? {});
      final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
      var format = 'MP3';
      if (path.endsWith('.m4a') || path.endsWith('.mp4')) {
        format = 'AAC';
      } else if (path.endsWith('.opus') || path.endsWith('.ogg')) {
        format = 'OPUS';
      } else if (path.endsWith('.flac')) {
        format = 'FLAC';
      }

      currentExtras['qualityFormat'] = format;
      if (format == 'MP3') {
        currentExtras['qualityBitrate'] =
            128; // Deezer episodes are usually 128kbps
      }
      currentExtras['streamUrl'] = url;
      final updatedMediaItem = mediaItem.copyWith(extras: currentExtras);
      return PlatformAudioSourceFactory.forUri(
        Uri.parse(url),
        updatedMediaItem,
      );
    }

    try {
      final platform = PlatformRegistry.instance.get(platformId);
      if (platform == null) return null;
      final sourceItem = mediaItem.copyWith(
        extras: {...?mediaItem.extras, 'platformId': platformId},
      );
      final directUri = platform.directPlaybackUri(
        Track.fromMediaItem(sourceItem),
      );
      if (directUri != null) {
        final currentExtras = Map<String, dynamic>.from(
          sourceItem.extras ?? {},
        );
        currentExtras['streamUrl'] = directUri.toString();
        final path = directUri.path.toLowerCase();
        if (path.endsWith('.opus') || path.endsWith('.ogg')) {
          currentExtras['qualityFormat'] = 'OPUS';
        } else if (path.endsWith('.mp3')) {
          currentExtras['qualityFormat'] = 'MP3';
        } else if (path.endsWith('.flac')) {
          currentExtras['qualityFormat'] = 'FLAC';
        }
        final updated = mediaItem.copyWith(extras: currentExtras);
        return PlatformAudioSourceFactory.forUri(directUri, updated);
      }
      final selectedQualityCode =
          await (qualityCode?.call() ?? _preferredQualityCode());
      final track = Track.fromMediaItem(sourceItem);
      final provider = platform.getStreamProvider();
      final probeHint = provider.playbackHint(
        track,
        Uri.parse('http://127.0.0.1/license'),
      );
      if (kIsWeb || probeHint?.drm == null) {
        // Normal playback resolves direct CDN URLs + inline Rust decryption in
        // `_resolveDirectAudioSource()` without binding a local HTTP proxy.
        final lazyUri = Uri.parse(
          'http://127.0.0.1/lazy/${Uri.encodeComponent(platformId)}/${Uri.encodeComponent(sourceItem.id)}?quality=$selectedQualityCode',
        );
        final currentExtras = Map<String, dynamic>.from(
          sourceItem.extras ?? {},
        );
        currentExtras['streamUrl'] = lazyUri.toString();
        return SaturnAudioSource(
          uri: lazyUri,
          tag: mediaItem.copyWith(extras: currentExtras),
        );
      }
      // Widevine DRM fallback: lazily bind the local loopback proxy only when
      // a DRM-protected track is actually queued.
      await StreamProxyServer.instance.start();
      final streamUri = StreamProxyServer.instance.streamUriFor(
        sourceItem,
        selectedQualityCode,
      );
      final currentExtras = Map<String, dynamic>.from(sourceItem.extras ?? {});
      currentExtras['streamUrl'] = streamUri.toString();

      final updated = mediaItem.copyWith(extras: currentExtras);
      return PlatformAudioSourceFactory.forProvider(
        provider: provider,
        track: track,
        streamUri: streamUri,
        licenseUri: StreamProxyServer.instance.licenseUriFor(
          sourceItem,
          selectedQualityCode,
        ),
        item: updated,
      );
    } catch (e, st) {
      Logger.root.warning('Failed to create local stream URL', e, st);
    }

    return null;
  }

  void _syncResolvedQualityMetadata(MediaItem updated) {
    if (currentIndex >= 0 &&
        currentIndex < currentQueue.length &&
        currentQueue[currentIndex].id == updated.id) {
      final mergedExtras = Map<String, dynamic>.from(
        currentQueue[currentIndex].extras ?? {},
      );
      if (updated.extras?['qualityFormat'] != null) {
        mergedExtras['qualityFormat'] = updated.extras!['qualityFormat'];
      }
      if (updated.extras?['qualityBitrate'] != null) {
        mergedExtras['qualityBitrate'] = updated.extras!['qualityBitrate'];
      }
      if (updated.extras?['loudnessDb'] != null) {
        mergedExtras['loudnessDb'] = updated.extras!['loudnessDb'];
      }
      final merged = currentQueue[currentIndex].copyWith(extras: mergedExtras);
      currentQueue[currentIndex] = merged;
      _publishMediaItem(merged);
    }
  }

  void _syncUnavailableMetadata(MediaItem updated) {
    var queueChanged = false;
    for (var index = 0; index < currentQueue.length; index++) {
      if (currentQueue[index].id == updated.id) {
        currentQueue[index] = updated;
        queueChanged = true;
      }
    }
    if (queueChanged) queue.add(List.unmodifiable(currentQueue));
    if (mediaItem.value?.id == updated.id) _publishMediaItem(updated);
  }

  Future<int> _preferredQualityCode() async {
    if (kIsWeb) {
      return settings.getQualityInt(settings.wifiQuality);
    }
    // Prefer mobile quality only when the connection is positively identified
    // as mobile. Unknown or unavailable connectivity should not block playback
    // or silently downgrade desktop/unknown networks.
    var quality = settings.wifiQuality;
    try {
      final connectivity = await Connectivity().checkConnectivity();
      if (!connectivity.contains(ConnectivityResult.wifi) &&
          !connectivity.contains(ConnectivityResult.ethernet) &&
          connectivity.contains(ConnectivityResult.mobile)) {
        quality = settings.mobileQuality;
      }
    } catch (error) {
      quality = settings.wifiQuality;
      Logger.root.fine(
        'Could not detect network type; using Wi-Fi playback quality: $error',
      );
    }
    return settings.getQualityInt(quality);
  }

  void _onSelectedSourceReady(int index) {
    if (_requestedIndex >= 0 ||
        index != currentIndex ||
        _player.currentIndex != index ||
        _player.processingState != AudioProcessingState.ready) {
      return;
    }
    _schedulePlaybackSpeedForCurrentItem();
    _streamMetadataTimer?.cancel();
    _streamMetadataTimer = null;
    _completionArmedIndex = index;
    if (index != _lastSavedQueueIndex) {
      _lastSavedQueueIndex = index;
      _lastSavedPositionMs = _player.position.inMilliseconds;
      unawaited(_saveQueueToFile());
    }
    unawaited(_updateActiveStreamMetadata(index));
    unawaited(_precacheNextTrack(index));
  }

  Future<void> _updateActiveStreamMetadata(int index) async {
    if (kIsWeb) return;
    if (index < 0 || index >= currentQueue.length) return;
    final item = currentQueue[index];
    if (item.extras?['showUrl'] != null || item.extras?['radioUrl'] != null) {
      return;
    }
    try {
      final streamUri = Uri.tryParse(
        item.extras?['streamUrl'] as String? ?? '',
      );
      if (streamUri?.scheme == 'https') {
        await _updateDirectStreamBitrate(item, index, streamUri!);
        return;
      }
      if (streamUri?.scheme == 'file') return;
      final quality =
          int.tryParse(streamUri?.queryParameters['quality'] ?? '') ??
          await _preferredQualityCode();
      final response = await StreamProxyServer.instance.precacheTrack(
        item,
        quality,
      );
      if (response == null || index >= currentQueue.length) return;
      if (currentQueue[index].id != item.id || currentIndex != index) return;
      if (response.requiresFormatProbe ||
          response.bitrate == null ||
          response.bitrate! <= 0) {
        unawaited(_resolveActiveStreamMetadata(item, quality, response, index));
      }

      final extras = Map<String, dynamic>.from(
        currentQueue[index].extras ?? {},
      );
      if (response.format?.isNotEmpty == true) {
        extras['qualityFormat'] = response.format;
      }
      if (response.bitrate != null && response.bitrate! > 0) {
        extras['qualityBitrate'] = response.bitrate;
      }
      final resolvedLoudness = response.meta['loudnessDb'];
      if (resolvedLoudness is num && resolvedLoudness.isFinite) {
        final lufs = resolvedLoudness.toDouble();
        extras['loudnessDb'] = lufs;
        if (_playerInitializedCompleter.isCompleted) {
          unawaited(_player.engine.setActiveTrackLoudness(lufs));
        }
      }
      if (extras['qualityFormat'] ==
              currentQueue[index].extras?['qualityFormat'] &&
          extras['qualityBitrate'] ==
              currentQueue[index].extras?['qualityBitrate'] &&
          extras['loudnessDb'] == currentQueue[index].extras?['loudnessDb']) {
        return;
      }
      final updated = currentQueue[index].copyWith(extras: extras);
      currentQueue[index] = updated;
      // Publish only active metadata. Re-emitting the queue here can prompt
      // media-session clients to rebuild their queue while playback is active.
      _publishMediaItem(updated);
      unawaited(_saveQueueToFile());
    } catch (error, stack) {
      Logger.root.fine(
        'Could not update active stream quality metadata: $error',
      );
      Logger.root.fine('$stack');
    }
  }

  Future<void> _updateDirectStreamBitrate(
    MediaItem item,
    int index,
    Uri streamUri,
  ) async {
    final existingBitrate = item.extras?['qualityBitrate'];
    if (existingBitrate is num && existingBitrate > 0) return;
    final track = Track.fromMediaItem(item);
    final platform = PlatformRegistry.instance.get(track.platformId);
    if (platform?.directPlaybackUri(track) != streamUri) return;

    final key = '${track.platformId}:${item.id}:$streamUri';
    if (_directBitrateKey != key) {
      _directBitrateKey = key;
      _directBitrateLookup = platform!.getStreamProvider().resolveBitrate(
        track,
        settings.mobileQuality,
      );
    }
    final bitrate = await _directBitrateLookup;
    if (bitrate == null || bitrate <= 0 || index >= currentQueue.length) {
      return;
    }
    if (currentIndex != index ||
        currentQueue[index].id != item.id ||
        currentQueue[index].extras?['streamUrl'] != streamUri.toString()) {
      return;
    }
    final extras = Map<String, dynamic>.from(currentQueue[index].extras ?? {});
    if (extras['qualityBitrate'] == bitrate) return;
    extras['qualityBitrate'] = bitrate;
    final updated = currentQueue[index].copyWith(extras: extras);
    currentQueue[index] = updated;
    _publishMediaItem(updated);
    unawaited(_saveQueueToFile());
  }

  Future<void> _resolveActiveStreamMetadata(
    MediaItem item,
    int quality,
    StreamResponse resolved,
    int index,
  ) async {
    if (index >= currentQueue.length ||
        currentIndex != index ||
        currentQueue[index].id != item.id) {
      return;
    }
    try {
      final effectiveItem =
          (item.duration != null && item.duration! > Duration.zero)
          ? item
          : (_player.duration != null && _player.duration! > Duration.zero
                ? item.copyWith(duration: _player.duration)
                : item);
      final metadata = await StreamProxyServer.instance.resolveStreamMetadata(
        effectiveItem,
        quality,
        resolved,
      );
      if (metadata == null ||
          index >= currentQueue.length ||
          currentIndex != index ||
          currentQueue[index].id != item.id) {
        return;
      }
      final extras = Map<String, dynamic>.from(
        currentQueue[index].extras ?? {},
      );
      final knownFormat =
          currentQueue[index].extras?['qualityFormat'] as String?;
      if (metadata.format?.isNotEmpty == true && knownFormat != 'FLAC 24-bit') {
        extras['qualityFormat'] = metadata.format;
      }
      if (metadata.bitrate != null && metadata.bitrate! > 0) {
        extras['qualityBitrate'] = metadata.bitrate;
      }
      if (extras['qualityFormat'] ==
              currentQueue[index].extras?['qualityFormat'] &&
          extras['qualityBitrate'] ==
              currentQueue[index].extras?['qualityBitrate']) {
        return;
      }
      final updated = currentQueue[index].copyWith(extras: extras);
      currentQueue[index] = updated;
      _publishMediaItem(updated);
      unawaited(_saveQueueToFile());
    } catch (error, stack) {
      Logger.root.fine('Could not resolve stream format metadata: $error');
      Logger.root.fine('$stack');
    }
  }

  Future<void> _precacheNextTrack(
    int currentQueueIndex, {
    DateTime? minimumValidity,
  }) async {
    final generation = _queueGeneration;
    if (currentQueueIndex < 0 || currentQueueIndex >= currentQueue.length) {
      return;
    }
    final repeatAll =
        playbackState.value.repeatMode == AudioServiceRepeatMode.all ||
        playbackState.value.repeatMode == AudioServiceRepeatMode.group;
    var nextIndex = currentQueueIndex + 1;
    if (_shuffleModeEnabled && _shuffleIndices.length == currentQueue.length) {
      final shufflePosition = _shuffleIndices.indexOf(currentQueueIndex);
      if (shufflePosition < 0) return;
      if (shufflePosition + 1 >= _shuffleIndices.length) {
        if (!repeatAll || _shuffleIndices.isEmpty) return;
        nextIndex = _shuffleIndices.first;
      } else {
        nextIndex = _shuffleIndices[shufflePosition + 1];
      }
    } else if (nextIndex >= currentQueue.length) {
      if (!repeatAll) return;
      nextIndex = 0;
    }
    await _precacheQueueItem(
      currentQueue[nextIndex],
      generation,
      minimumValidity: minimumValidity,
    );
  }

  Future<void> _precacheQueueItem(
    MediaItem item,
    int generation, {
    DateTime? minimumValidity,
  }) async {
    if (generation != _queueGeneration) return;
    if (item.extras?['showUrl'] != null || item.extras?['radioUrl'] != null) {
      return;
    }
    try {
      final sourceUri = Uri.tryParse(
        item.extras?['streamUrl'] as String? ?? '',
      );
      if (kIsWeb) return;
      if (sourceUri?.scheme == 'https' || sourceUri?.scheme == 'file') return;
      final quality =
          int.tryParse(sourceUri?.queryParameters['quality'] ?? '') ??
          await _preferredQualityCode();
      if (generation != _queueGeneration) return;
      if (_nextTrackPrefetchGeneration != generation) {
        _nextTrackPrefetchGeneration = generation;
        _nextTrackPrefetchAttempts.clear();
        _nextTrackAudioAttempts.clear();
      }
      final key = '${item.extras?['platformId']}:${item.id}:$quality';
      final previous = _nextTrackPrefetchAttempts[key];
      if (previous?.failed == true) return;
      if (previous != null &&
          (previous.expiresAt == null ||
              previous.expiresAt!.isAfter(
                minimumValidity ??
                    DateTime.now().add(const Duration(seconds: 20)),
              ))) {
        if (minimumValidity != null && _nextTrackAudioAttempts.add(key)) {
          final response = await StreamProxyServer.instance.precacheTrack(
            item,
            quality,
          );
          if (response != null) {
            unawaited(
              StreamProxyServer.instance.precacheAudio(item, quality, response),
            );
          }
        }
        return;
      }
      // Mark the request before awaiting it so repeated player events share
      // one attempt. A failed attempt is not retried in the background.
      _nextTrackPrefetchAttempts[key] = (expiresAt: null, failed: true);
      final response = await StreamProxyServer.instance.precacheTrack(
        item,
        quality,
        minimumValidity: minimumValidity,
      );
      if (generation == _queueGeneration && response != null) {
        _nextTrackPrefetchAttempts[key] = (
          expiresAt: response.expiresAt,
          failed:
              minimumValidity != null &&
              response.expiresAt != null &&
              !response.expiresAt!.isAfter(minimumValidity),
        );
        // Resolve the next URL early, but defer copying the full audio file
        // until the current track is near its end. Downloading up to 64 MiB
        // as soon as playback starts can compete with the active stream,
        // especially on mobile and on stable CDN URLs with no expiry.
        final canWarmAudioNow = minimumValidity != null;
        if (canWarmAudioNow && _nextTrackAudioAttempts.add(key)) {
          unawaited(
            StreamProxyServer.instance.precacheAudio(item, quality, response),
          );
        }
      }
    } catch (error, stack) {
      Logger.root.fine('Could not pre-resolve stream ${item.id}: $error');
      Logger.root.fine('$stack');
    }
  }

  Future<void> _startSourceLoad(
    List<SaturnAudioSource> sources,
    int index,
    int requestId, {
    Duration position = Duration.zero,
  }) {
    return _player
        .setAudioSources(
          sources,
          initialIndex: index,
          initialPosition: position,
        )
        .then((_) {
          if (requestId != _playRequestId) return;
          _pendingQueueSources = null;
          _requestedIndex = -1;
          _onSelectedSourceReady(index);
          unawaited(_broadcastState(_player.playerEvent));
        })
        .catchError((Object error, StackTrace stack) {
          if (requestId != _playRequestId) return;
          _pendingQueueSources = null;
          _requestedIndex = -1;
          unawaited(_broadcastState(_player.playerEvent));
          Logger.root.warning(
            'Could not load selected queue item $index: $error',
            error,
            stack,
          );
          if (_playbackRequested) {
            unawaited(_advanceAfterPlayerError(index));
          }
        });
  }

  bool _playerQueueCanSeekTo(int index) {
    if (_player.audioSource == null ||
        index < 0 ||
        index >= _player.sourceCount ||
        _player.sourceCount > currentQueue.length) {
      return false;
    }
    return _player.sourceAt(index).tag.id == currentQueue[index].id;
  }

  bool _playerQueueHasMatchingPrefix() {
    if (_player.audioSource == null ||
        _player.sourceCount > currentQueue.length) {
      return false;
    }
    // Queue paging publishes items before their sources finish appending.
    for (var i = 0; i < _player.sourceCount; i++) {
      if (_player.sourceAt(i).tag.id != currentQueue[i].id) return false;
    }
    return true;
  }

  Future<void> _playTrackAtIndex(
    int index, {
    Duration position = Duration.zero,
    bool autoPlay = true,
  }) async {
    if (index < 0 || index >= currentQueue.length) return;
    _playbackRequested = autoPlay;
    _consecutiveSourceErrors = 0;
    final requestId = ++_playRequestId;
    final bool trackChanged = currentIndex != index;
    bool loggedPrevious = false;
    if (trackChanged) {
      Logger.root.info(
        'AudioService: track changed from $currentIndex to $index. Listened: $_currentTrackListenedSeconds seconds',
      );
      if (currentIndex >= 0 && currentIndex < currentQueue.length) {
        final prevItem = currentQueue[currentIndex];
        final prevPlatformId =
            prevItem.extras?['platformId']?.toString() ??
            PlatformManager.instance.activePlatformId;
        final shouldLogInstantDeezerSkip =
            prevPlatformId == 'deezer' && _currentTrackStartTime != null;
        if (_currentTrackListenedSeconds >= 10 || shouldLogInstantDeezerSkip) {
          _logListen(
            prevItem,
            isNext: true,
            nextItemOverride: currentQueue[index],
          );
          loggedPrevious = true;
        }
      }
      _startListenSession();
    }
    _requestedIndex = index;
    _completionArmedIndex = -1;
    currentIndex = index;
    final item = currentQueue[index];
    if (trackChanged && !loggedPrevious && autoPlay) {
      _logTrackStart(item);
    }
    var targetPosition = position;
    if (targetPosition == Duration.zero) {
      final isEpisode =
          item.extras?['show'] != null ||
          item.extras?['showUrl'] != null ||
          queueSource?.source?.startsWith('show') == true;
      if (isEpisode) {
        final rawOffset = item.extras?['offset'];
        final offsetSeconds = rawOffset is int
            ? rawOffset
            : (rawOffset is String ? int.tryParse(rawOffset) : null);
        final isHeard = item.extras?['isHeard'] == true;
        if (!isHeard && offsetSeconds != null && offsetSeconds > 5) {
          final totalSeconds = item.duration?.inSeconds ?? 0;
          if (totalSeconds == 0 || offsetSeconds < totalSeconds - 10) {
            targetPosition = Duration(seconds: offsetSeconds);
          }
        }
      }
    }
    _player.preparePendingTrack(
      position: targetPosition,
      duration: item.duration,
    );
    playbackState.add(
      playbackState.value.copyWith(
        queueIndex: index,
        processingState: AudioProcessingState.loading,
        updatePosition: targetPosition,
        bufferedPosition: Duration.zero,
      ),
    );
    if (isRadioItem(item)) _resetRadioStreamClock();
    _publishMediaItem(item);
    // A track jump should not block on a slow previous network load so a newer
    // selection can immediately replace it.
    final previousCommand = Future<void>.value();

    final command = previousCommand.catchError((_) {}).then((_) async {
      // Media buttons (especially watch controllers) can issue several skips
      // while an earlier seek is still completing. Let only the newest request
      // touch the player, and let it run after any already-issued seek settles.
      if (requestId != _playRequestId) return;
      try {
        // Keep playWhenReady true during a skip. Pausing here exits Android's
        // media foreground service and releases its wake lock. A cellular
        // stream may then lose background access before the new source loads.
        if (!autoPlay && _player.playing) {
          await _player.pause();
          if (requestId != _playRequestId) return;
        }
        final pendingSources = _pendingQueueSources;
        final playerPos = index;
        // just_audio ignores seeks while loading. Replace that load with the
        // latest requested item instead of waiting for it to finish.
        var canSeekLoadedQueue = _playerQueueCanSeekTo(playerPos);
        if (!canSeekLoadedQueue &&
            pendingSources == null &&
            _playerQueueHasMatchingPrefix() &&
            playerPos >= _player.sourceCount) {
          // New MediaItems are published before their sources finish appending.
          // Wait for that append rather than rebuilding the loaded prefix.
          try {
            await _player.sequenceStateStream
                .firstWhere(
                  (_) =>
                      requestId != _playRequestId ||
                      _playerQueueCanSeekTo(playerPos),
                )
                .timeout(const Duration(seconds: 20));
          } on TimeoutException {
            final activeIndex = _player.currentIndex;
            if (requestId == _playRequestId &&
                activeIndex != null &&
                activeIndex >= 0 &&
                activeIndex < currentQueue.length) {
              currentIndex = activeIndex;
              _publishMediaItem(currentQueue[activeIndex]);
              playbackState.add(
                playbackState.value.copyWith(queueIndex: activeIndex),
              );
            }
            throw TimeoutException(
              'Timed out waiting for queue source $playerPos to be appended',
            );
          }
          if (requestId != _playRequestId) return;
          canSeekLoadedQueue = _playerQueueCanSeekTo(playerPos);
        }
        if (canSeekLoadedQueue &&
            _player.processingState != AudioProcessingState.idle &&
            playerPos >= 0) {
          await _player.seek(
            targetPosition,
            index: playerPos,
            autoPlay: autoPlay,
          );
          if (requestId != _playRequestId) return;
          _pendingQueueSources = null;
          _requestedIndex = -1;
          _onSelectedSourceReady(index);
          unawaited(_broadcastState(_player.playerEvent));
        } else if (!canSeekLoadedQueue ||
            pendingSources != null ||
            playerPos < 0 ||
            _player.audioSource == null ||
            _player.processingState == AudioProcessingState.loading ||
            (canSeekLoadedQueue &&
                _player.processingState == AudioProcessingState.idle)) {
          // Reuse existing sources when interrupting a native load. Queue
          // paging appends new sources separately above.
          final List<SaturnAudioSource> sources;
          if (pendingSources != null) {
            sources = await pendingSources;
          } else if (_playerQueueHasMatchingPrefix()) {
            sources = List<SaturnAudioSource>.of(_player.audioSources);
          } else {
            sources = await _itemsToSources(currentQueue);
          }
          if (requestId != _playRequestId) return;
          final sourceLoad = _startSourceLoad(
            sources,
            index,
            requestId,
            position: targetPosition,
          );
          if (!autoPlay) {
            // Android sends prepareFromMediaId and play as separate callbacks
            // for media resumption. Finish installing the saved source before
            // prepare returns, or the following play callback can race the
            // setAudioSources operation and be dropped by just_audio.
            await sourceLoad;
            if (requestId != _playRequestId) return;
          } else {
            unawaited(sourceLoad);
          }
        } else {
          await _player.seek(
            targetPosition,
            index: playerPos,
            autoPlay: autoPlay,
          );
          if (requestId != _playRequestId) return;
          _requestedIndex = -1;
          _onSelectedSourceReady(index);
          unawaited(_broadcastState(_player.playerEvent));
        }
        if (autoPlay) {
          unawaited(_player.play());
          _addToHistory(item);
        } else {
          await _player.pause();
        }
        _saveQueueToFile();
      } catch (e, st) {
        if (requestId != _playRequestId) return;
        _requestedIndex = -1;
        Logger.root.severe('Error selecting queue item $index: $e', e, st);
        rethrow;
      }
    });
    _playCommandTail = command;
    await command;
  }

  /// Load new queue of MediaItems & play given index & position
  Future<void> _loadQueueAtIndex(
    List<MediaItem> newQueue,
    int index, {
    Duration position = Duration.zero,
    bool deferSourceResolution = false,
  }) async {
    _queueGeneration++;
    _pendingQueueSources = null;
    _lastQueueLoadAtLength = -1;
    currentQueue = List<MediaItem>.from(newQueue);
    queue.add(List.unmodifiable(currentQueue));
    _shuffleModeEnabled = false;
    _queueShuffled = false;
    _preShuffleQueue = null;
    await _player.setShuffleModeEnabled(false);
    if (currentQueue.isEmpty) {
      _updateShuffleIndices();
      await _player.clearAudioSources();
      mediaItem.add(null);
      return;
    }
    _updateShuffleIndices();
    final target = index.clamp(0, currentQueue.length - 1);
    final requestId = ++_playRequestId;
    _consecutiveSourceErrors = 0;
    _requestedIndex = target;
    _completionArmedIndex = -1;
    currentIndex = target;
    _rearranging = true;
    try {
      final sources = deferSourceResolution
          ? [
              for (final item in currentQueue)
                SaturnAudioSource(
                  uri: Uri(scheme: 'saturn-unresolved', path: item.id),
                  tag: item,
                ),
            ]
          : await _itemsToSources(currentQueue);
      queue.add(List.unmodifiable(currentQueue));
      _publishMediaItem(currentQueue[target]);
      await _player.setAudioSources(
        sources,
        initialIndex: target,
        initialPosition: position,
        preload: false,
      );
      queue.add(List.unmodifiable(currentQueue));
    } catch (_) {
      // A failed load must not leave a pending request behind: while
      // _requestedIndex is set, natural progression and completion are ignored.
      if (requestId == _playRequestId) _requestedIndex = -1;
      rethrow;
    } finally {
      _rearranging = false;
    }
    if (requestId != _playRequestId) return;
    _requestedIndex = -1;
    if (!deferSourceResolution) _onSelectedSourceReady(target);
    _updateShuffleIndices();
    _publishMediaItem(currentQueue[target]);
    playbackState.add(
      playbackState.value.copyWith(
        queueIndex: target,
        updatePosition: position,
      ),
    );
    // Stream URLs and quality metadata are resolved after the source is ready.
    if (currentQueue.length - target <= 3) unawaited(_loadMoreAtQueueEnd());
  }

  Future<void> _loadQueueAndPlayAtIndex(
    QueueSource newQueueSource,
    List<MediaItem> newQueue,
    int index, {
    int? sourceItemsConsumed,
    bool fromConnect = false,
    Duration? position,
  }) async {
    if (newQueue.isEmpty || index < 0 || index >= newQueue.length) return;
    final connect = SaturnConnectService.instance;
    if (connect.isControllingRemoteDevice && !fromConnect) {
      currentQueue = List<MediaItem>.from(newQueue);
      currentIndex = index;
      queueSource = newQueueSource;
      queue.add(List.unmodifiable(currentQueue));
      _publishMediaItem(currentQueue[index]);
      connect.sendRemotePlayQueue(newQueue, index, queueSource: newQueueSource);
      return;
    }
    if (newQueueSource.source == 'radio') {
      _resetRadioStreamClock();
      _radioSongStart = null;
    } else {
      _stopRadioPolling();
    }
    _queueGeneration++;
    _lastQueueLoadAtLength = -1;
    _queueSourceExhausted = false;
    _playbackRequested = true;
    if (_sortedPlaylistQueueId != newQueueSource.id) {
      _sortedPlaylistQueueId = null;
      _sortedPlaylistQueueTracks = null;
    }
    queueSource = newQueueSource;
    _queueSourceOffset = sourceItemsConsumed ?? newQueue.length;
    if (_sortedPlaylistQueueId == newQueueSource.id &&
        (_sortedPlaylistQueueTracks?.length ?? 0) <= _queueSourceOffset) {
      _queueSourceExhausted = true;
    }
    _shuffleModeEnabled = false;
    _queueShuffled = false;
    _preShuffleQueue = null;
    currentQueue = List<MediaItem>.from(newQueue);
    queue.add(List.unmodifiable(currentQueue));
    final requestId = ++_playRequestId;
    _consecutiveSourceErrors = 0;
    _requestedIndex = index;
    _completionArmedIndex = -1;
    currentIndex = index;
    _publishMediaItem(currentQueue[index]);
    playbackState.add(
      playbackState.value.copyWith(
        queueIndex: index,
        shuffleMode: AudioServiceShuffleMode.none,
        processingState: AudioProcessingState.loading,
      ),
    );
    var initialPosition = position ?? Duration.zero;
    final targetItem = currentQueue[index];
    final isEpisode =
        targetItem.extras?['show'] != null ||
        targetItem.extras?['showUrl'] != null ||
        newQueueSource.source?.startsWith('show') == true;
    if (position == null && isEpisode) {
      final rawOffset = targetItem.extras?['offset'];
      final offsetSeconds = rawOffset is int
          ? rawOffset
          : (rawOffset is String ? int.tryParse(rawOffset) : null);
      final isHeard = targetItem.extras?['isHeard'] == true;
      if (!isHeard && offsetSeconds != null && offsetSeconds > 5) {
        final totalSeconds = targetItem.duration?.inSeconds ?? 0;
        if (totalSeconds == 0 || offsetSeconds < totalSeconds - 10) {
          initialPosition = Duration(seconds: offsetSeconds);
        }
      }
    }

    final sourceSetup = _itemsToSources(currentQueue);
    _pendingQueueSources = sourceSetup;
    try {
      final sources = await sourceSetup;
      if (requestId != _playRequestId) return;
      queue.add(List.unmodifiable(currentQueue));
      _publishMediaItem(currentQueue[index]);
      await _player.setShuffleModeEnabled(false);
      if (requestId != _playRequestId) return;
      _updateShuffleIndices();
      // The selected item is already visible. Start the native load and let
      // the user replace it immediately if they skip again.
      final sourceLoad = _startSourceLoad(
        sources,
        index,
        requestId,
        position: initialPosition,
      );
      _startListenSession();
      _logTrackStart(currentQueue[index]);
      unawaited(_player.play());
      // A Connect handoff must confirm the installed position, rather than
      // publishing the previous player's position while its load is pending.
      if (fromConnect) {
        await sourceLoad;
        if (requestId != _playRequestId) return;
      } else {
        unawaited(sourceLoad);
      }
      if (currentQueue.length - index <= 3) unawaited(_loadMoreAtQueueEnd());
    } catch (error, stack) {
      if (requestId == _playRequestId) {
        _pendingQueueSources = null;
        _requestedIndex = -1;
        _playbackRequested = false;
        playbackState.add(
          playbackState.value.copyWith(
            processingState: AudioProcessingState.idle,
          ),
        );
        Logger.root.warning('Could not start selected queue', error, stack);
      }
      rethrow;
    }
  }

  /// Attempt to load more tracks when queue ends
  Future<bool> _loadMoreAtQueueEnd({bool force = false}) async {
    final pending = _queueEndRequest;
    if (pending != null) {
      await pending;
      return currentQueue.length > _lastQueueLoadAtLength;
    }
    if (force) {
      _queueSourceExhausted = false;
      _lastQueueLoadAtLength = -1;
    }
    if (_queueSourceExhausted ||
        _lastQueueLoadAtLength == currentQueue.length) {
      return false;
    }
    final lengthBefore = currentQueue.length;
    _lastQueueLoadAtLength = lengthBefore;
    final Future<void> request = _onQueueEnd();
    _queueEndRequest = request;
    try {
      await request;
      final added = currentQueue.length > lengthBefore;
      if (!added) {
        _queueSourceExhausted = true;
      }
      return added;
    } catch (error, stack) {
      _queueSourceExhausted = true;
      Logger.root.warning(
        'Failed to extend playback queue: $error',
        error,
        stack,
      );
      return false;
    } finally {
      if (identical(_queueEndRequest, request)) _queueEndRequest = null;
    }
  }

  Future<void> _onQueueEnd() async {
    //Flow
    final source = queueSource;
    if (source == null) return;
    final generation = _queueGeneration;

    String targetId = source.id ?? '';
    String platformId = currentQueue.isEmpty
        ? PlatformManager.instance.active.platformId
        : currentQueue.first.extras?['platformId'] as String? ??
              PlatformManager.instance.active.platformId;

    if (targetId.startsWith('local:')) {
      targetId = targetId.substring('local:'.length);
      platformId = 'local';
    } else if (source.source == 'platform_history_page' &&
        targetId.contains('|')) {
      final prefix = targetId.substring(0, targetId.indexOf('|'));
      if (PlatformRegistry.instance.get(prefix) != null) {
        platformId = prefix;
      }
    } else if (targetId.contains(':') && !targetId.startsWith('local_')) {
      final colonIndex = targetId.indexOf(':');
      final prefix = targetId.substring(0, colonIndex);
      if (PlatformRegistry.instance.get(prefix) != null) {
        platformId = prefix;
        targetId = targetId.substring(colonIndex + 1);
      }
    }

    final platform =
        PlatformRegistry.instance.get(platformId) ??
        PlatformManager.instance.active;
    List<Track> tracks = [];
    List<MediaItem> showItems = [];
    bool? showHasMore;
    int consumedPageCount = 0;
    if (source.source == 'flow') {
      final flowType =
          (targetId.isEmpty ||
              targetId == 'flow' ||
              targetId.startsWith('flow:'))
          ? null
          : targetId;
      tracks = await platform.getFlow(type: flowType);
    }
    if (source.source == 'smartradio' || source.source == 'artist_smartradio') {
      tracks = await platform.getSmartRadio(targetId);
    }
    if (source.source == 'libraryshuffle') {
      tracks = await platform.getLibraryShuffle(start: _queueSourceOffset);
    }
    if (source.source == 'mix' || source.source == 'track_mix_contextual') {
      tracks = await platform.getMix(targetId);
    }
    if (source.source == 'smarttracklist') {
      try {
        final stl = await platform.getSmartTrackList(targetId);
        final rawTracks = stl.tracks ?? [];
        if (_queueSourceOffset < rawTracks.length) {
          tracks = rawTracks.skip(_queueSourceOffset).take(100).toList();
          consumedPageCount = tracks.length;
        } else {
          tracks = await platform.getMix(targetId);
        }
      } catch (_) {
        tracks = await platform.getMix(targetId);
      }
    }

    final isFavorites =
        source.source == 'favorites_page' ||
        targetId == platform.favoritesQueueSource.id ||
        source.id == platform.favoritesQueueSource.id;
    if (isFavorites) {
      final page = await platform.getFavoriteTracks(
        start: _queueSourceOffset,
        limit: _preparingQueueForShuffle ? 1000 : 100,
        sort: source.sort,
      );
      tracks = page.tracks;
      consumedPageCount = tracks.length;
      if (page.totalCount != null &&
          (queueSource?.totalCount == null ||
              page.totalCount! > queueSource!.totalCount!)) {
        queueSource?.totalCount = page.totalCount;
      }
      if (!page.hasMore) {
        _queueSourceExhausted = true;
      }
    } else if (source.source == 'platform_history_page') {
      final separator = (source.id ?? '').indexOf('|');
      var cursor = separator < 0 ? '' : source.id!.substring(separator + 1);
      if (cursor.isEmpty) {
        _queueSourceExhausted = true;
        return;
      }
      for (
        var skippedEmptyPages = 0;
        skippedEmptyPages < 10;
        skippedEmptyPages++
      ) {
        final page = await platform.getHistoryTracks(cursor: cursor);
        tracks = page.tracks;
        consumedPageCount += tracks.length;
        source.id = '$platformId|${page.nextCursor ?? ''}';
        if (page.nextCursor == null) _queueSourceExhausted = true;
        if (tracks.isNotEmpty || page.nextCursor == null) break;
        cursor = page.nextCursor!;
      }
    } else if (source.source == 'playlist_page' && targetId.isNotEmpty) {
      final pageSize = _preparingQueueForShuffle ? 1000 : 100;
      final isLocal = targetId.startsWith('local_') || platformId == 'local';
      final sort = source.sort;
      final needsSort =
          sort != null && (sort.reverse || sort.type != SortType.DEFAULT);
      if (needsSort) {
        var allTracks = _sortedPlaylistQueueId == source.id
            ? _sortedPlaylistQueueTracks
            : null;
        if (allTracks == null) {
          if (isLocal) {
            final localId = targetId.startsWith('local_')
                ? targetId.substring('local_'.length)
                : targetId;
            final playlist = await downloadManager.getFullLocalPlaylist(
              localId,
            );
            allTracks = playlist?.tracks ?? [];
          } else {
            final playlist = await platform.getFullPlaylist(targetId);
            allTracks = playlist.tracks ?? [];
          }
          allTracks = (allTracks).applySorting(sort);
          _sortedPlaylistQueueId = source.id;
          _sortedPlaylistQueueTracks = allTracks;
        }
        final sortedTracks = allTracks;
        tracks = sortedTracks.skip(_queueSourceOffset).take(pageSize).toList();
        consumedPageCount = tracks.length;
        if (_queueSourceOffset + consumedPageCount >= sortedTracks.length) {
          _queueSourceExhausted = true;
        }
      } else if (isLocal) {
        final cleanId = targetId.startsWith('local_')
            ? targetId.substring('local_'.length)
            : targetId;
        final res = await _getLocalPlaylistPage(
          cleanId,
          _queueSourceOffset,
          pageSize,
        );
        tracks = res.tracks;
        consumedPageCount = res.consumedCount;
      } else {
        tracks = await platform.getPlaylistTracks(
          targetId,
          _queueSourceOffset,
          nb: pageSize,
        );
        consumedPageCount = tracks.length;
      }
    }
    if (source.source == 'show_page_partial' && targetId.isNotEmpty) {
      final page = await platform.getShowEpisodesPage(
        targetId,
        start: currentQueue.length,
        limit: _preparingQueueForShuffle ? 1000 : 50,
      );
      final fallbackShow = Show(
        id: targetId,
        name: source.text,
        platformId: platformId,
      );
      showItems = page.episodes
          .map((episode) => episode.toMediaItem(episode.show ?? fallbackShow))
          .toList();
      showHasMore = page.hasMore;
    }
    if (generation != _queueGeneration || !identical(source, queueSource)) {
      return;
    }
    final sourcePageCount = tracks.length;
    if (isFavorites ||
        source.source == 'playlist_page' ||
        source.source == 'libraryshuffle') {
      _queueSourceOffset += consumedPageCount > 0
          ? consumedPageCount
          : sourcePageCount;
    }
    // Deduplicate tracks already in queue with the same id
    final queueIds = currentQueue
        .map((item) => '${item.extras?['platformId']}\u0000${item.id}')
        .toSet();
    tracks.removeWhere(
      (track) =>
          _isExcludedQueueLivestream(track) ||
          queueIds.contains('${track.platformId}\u0000${track.id}'),
    );
    final extraTracks = tracks.map<MediaItem>((t) => t.toMediaItem()).toList()
      ..addAll(
        showItems.where(
          (item) => !queueIds.contains('$platformId\u0000${item.id}'),
        ),
      );
    if ((consumedPageCount == 0 && sourcePageCount == 0) ||
        extraTracks.isEmpty) {
      _queueSourceExhausted = true;
      _lastQueueLoadAtLength = currentQueue.length;
    }
    if (extraTracks.isEmpty &&
        (consumedPageCount > 0 || sourcePageCount > 0) &&
        (isFavorites ||
            source.source == 'platform_history_page' ||
            source.source == 'playlist_page' ||
            source.source == 'libraryshuffle' ||
            source.source == 'smarttracklist' ||
            source.source == 'flow' ||
            source.source == 'smartradio' ||
            source.source == 'artist_smartradio' ||
            source.source == 'mix' ||
            source.source == 'track_mix_contextual')) {
      // Consume pages containing only live streams or duplicates and keep
      // looking for finite tracks so the queue doesn't stop prematurely.
      _queueSourceExhausted = false;
      _lastQueueLoadAtLength = -1;
      await _onQueueEnd();
      return;
    }
    await _addQueueItems(extraTracks, expectedQueueGeneration: generation);
    if (showHasMore == false && generation == _queueGeneration) {
      _queueSourceExhausted = true;
      _lastQueueLoadAtLength = currentQueue.length;
    }
  }

  Future<({List<Track> tracks, int consumedCount})> _getLocalPlaylistPage(
    String playlistId,
    int start,
    int limit,
  ) async {
    final cleanId = playlistId.startsWith('local_')
        ? playlistId.substring('local_'.length)
        : playlistId;
    final localPlaylist = await downloadManager.localPlaylistManager
        .getPlaylist(cleanId);
    if (localPlaylist == null || start >= localPlaylist.trackIds.length) {
      return (tracks: <Track>[], consumedCount: 0);
    }

    final pageIds = localPlaylist.trackIds.skip(start).take(limit).toList();
    final tracks = await downloadManager.loadLocalPlaylistTracks(
      localPlaylist,
      start: start,
      limit: limit,
    );
    return (tracks: tracks, consumedCount: pageIds.length);
  }

  Future<void> _advanceAfterPlayerError(int failedIndex) async {
    if (_recoveringPlayerError) return;
    _recoveringPlayerError = true;
    unawaited(_broadcastState(_player.playerEvent));
    final requestId = _playRequestId;
    try {
      // Error events can arrive after a controller has already selected a new
      // item. Debounce them and verify the failing source is still current.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (failedIndex >= 0 && failedIndex < queue.value.length) {
        final failedItem = queue.value[failedIndex];
        if (failedItem.extras?['unavailable'] == true) {
          Logger.root.warning(
            'Skipping permanently unavailable track: ${failedItem.title}',
          );
          _consecutiveSourceErrors = 0;
          if (failedIndex < queue.value.length - 1) {
            unawaited(skipToNext());
          } else {
            _playbackRequested = false;
            _completionArmedIndex = -1;
            if (requestId == _playRequestId) await _player.pause();
          }
          return;
        }
      }
      for (; _consecutiveSourceErrors < _maxConsecutiveSourceErrors;) {
        if (requestId != _playRequestId ||
            !_playbackRequested ||
            _requestedIndex >= 0 ||
            failedIndex != currentIndex) {
          return;
        }
        _consecutiveSourceErrors++;
        // Wait for a seek already started by a skip command before retrying.
        await _playCommandTail.catchError((_) {});
        await Future<void>.delayed(
          Duration(milliseconds: 150 * _consecutiveSourceErrors),
        );
        if (requestId != _playRequestId || !_playbackRequested) return;
        try {
          final retryPosition = _player.position;
          final retrySources = List<SaturnAudioSource>.of(_player.audioSources);
          if (isRadioItem(mediaItem.value)) {
            _resetRadioStreamClock();
          } else if (failedIndex >= 0 && failedIndex < currentQueue.length) {
            final failedItem = currentQueue[failedIndex];
            final oldUri = Uri.tryParse(
              failedItem.extras?['streamUrl'] as String? ?? '',
            );
            final quality =
                int.tryParse(oldUri?.queryParameters['quality'] ?? '') ??
                await _preferredQualityCode();
            if (oldUri?.scheme != 'file' &&
                failedItem.extras?['radioUrl'] == null &&
                failedItem.extras?['showUrl'] == null) {
              StreamProxyServer.instance.invalidateResolvedTrack(
                failedItem,
                quality,
              );
            }
            final refreshedSource = await _getTrackAudioSource(
              failedItem,
              qualityCode: () async => quality,
            );
            if (refreshedSource == null) {
              throw StateError(
                'Could not rebuild stream source for ${failedItem.id}',
              );
            }
            if (failedIndex >= retrySources.length) {
              retrySources
                ..clear()
                ..addAll(await _itemsToSources(currentQueue));
            } else {
              retrySources[failedIndex] = refreshedSource;
            }
            currentQueue[failedIndex] = refreshedSource.tag;
            queue.add(List.unmodifiable(currentQueue));
          }
          await _player.setAudioSources(
            retrySources,
            initialIndex: failedIndex < 0 ? 0 : failedIndex,
            initialPosition: retryPosition,
          );
          if (requestId != _playRequestId || !_playbackRequested) return;
          // play() completes when playback finishes, so do not await it here.
          unawaited(_player.play());
          return;
        } catch (error, stack) {
          Logger.root.warning(
            'Could not retry queue item $failedIndex '
            '(attempt $_consecutiveSourceErrors): $error',
            error,
            stack,
          );
        }
      }
      Logger.root.warning(
        'Keeping queue item $failedIndex selected after '
        '$_consecutiveSourceErrors source errors; it can be retried manually.',
      );
      _playbackRequested = false;
      _completionArmedIndex = -1;
      if (requestId == _playRequestId) await _player.pause();
    } finally {
      _recoveringPlayerError = false;
      unawaited(_broadcastState(_player.playerEvent));
    }
  }

  void _playbackError(dynamic err, StackTrace stacktrace) {
    Logger.root.severe('Playback Error from audioservice: ${err.code}', err);
    if (err.code == 'abort' && err.message == 'Connection aborted') {
      return;
    }
    _onError(err, stacktrace);
  }

  void _onError(
    PlatformException err,
    StackTrace stacktrace, {
    bool stopService = false,
  }) {
    Logger.root.severe('Error from audioservice: ${err.code}', err);
    if (stopService) stop();
  }

  Future<void> _addToHistory(MediaItem item) async {
    if (!_player.playing) return;
    final isRadio = isRadioItem(item);
    final radioTrackId = item.extras?['radioTrackId'] as String?;
    // Radio queue entries represent a station until the service supplies the
    // currently playing song. Never save or scrobble that placeholder.
    if (isRadio && (radioTrackId == null || radioTrackId.isEmpty)) return;

    final historyTrack = Track.fromMediaItem(item);
    final historyId = historyTrack.id ?? item.id;
    if (_scrobblenautReady &&
        _loggedTrackId != historyId &&
        _lastFmScrobbleThresholdReached(item)) {
      Logger.root.info('scrobbling track $historyId to recently LastFM');
      final platformId = item.extras?['platformId'] as String?;
      final platform = platformId == null
          ? null
          : PlatformRegistry.instance.get(platformId);
      final scrobble =
          platform?.scrobbleMetadata(item) ??
          ScrobbleMetadata(
            title: item.title,
            artist: item.artist ?? '',
            album: item.album,
          );
      final scrobbleKey =
          '${scrobble.artist.trim().toLowerCase()}\u0000'
          '${scrobble.title.trim().toLowerCase()}';
      final now = DateTime.now().toUtc();
      final previousScrobble = _recentLastFmScrobbles[scrobbleKey];
      if (previousScrobble != null &&
          now.difference(previousScrobble) < _lastFmDuplicateScrobbleCooldown) {
        _loggedTrackId = historyId;
        Logger.root.fine(
          'Skipping duplicate Last.fm scrobble for ${scrobble.artist} - '
          '${scrobble.title}',
        );
      } else {
        // Set both guards before awaiting the network request. Radio metadata
        // can trigger overlapping callbacks for the same song.
        _loggedTrackId = historyId;
        _recentLastFmScrobbles[scrobbleKey] = now;
        try {
          await _scrobblenaut?.track.scrobble(
            track: scrobble.title,
            artist: scrobble.artist,
            album: scrobble.album,
          );
        } catch (error, stack) {
          // Allow a later playback callback to retry a transient Last.fm
          // failure, while keeping the early assignment above as a duplicate
          // guard for concurrent playback callbacks.
          if (_loggedTrackId == historyId) _loggedTrackId = null;
          if (_recentLastFmScrobbles[scrobbleKey] == now) {
            _recentLastFmScrobbles.remove(scrobbleKey);
          }
          Logger.root.warning(
            'Could not scrobble ${item.id} to Last.fm',
            error,
            stack,
          );
        }
      }
    }

    if (cache.history.isNotEmpty && cache.history.last.id == historyId) return;
    Logger.root.info('adding track $historyId to recently played history');
    cache.history.add(historyTrack);
    cache.scheduleSave();
  }

  bool _lastFmScrobbleThresholdReached(MediaItem item) {
    final duration = item.duration ?? _player.duration;
    if (duration == null || duration <= Duration.zero) return true;

    final threshold = settings.lastFMScrobbleThresholdPercent.clamp(1, 100);
    return _currentTrackListenedSeconds * 100 >= duration.inSeconds * threshold;
  }

  Future<void> refreshDiscordRPC() async {
    if (Platform.isIOS) return;
    _lastRpcTrackId = null;
    _lastRpcPlaying = null;
    _lastRpcStartTimeMs = null;
    final rpc = await DiscordRPCService.getInstance();
    if (!settings.enableDiscordRPC) {
      await rpc.clearRPC();
      return;
    }
    // Ensure IPC connection + ACTIVITY_JOIN subscription is active even when
    // nothing is playing yet (e.g. right after toggling Enable Discord RPC on).
    rpc.initialize();
    final item = mediaItem.value;
    if (item == null || !_player.playing) {
      await rpc.clearRPC();
      return;
    }
    await _updateDiscordRPC(item);
  }

  Map<String, String> _rpcExtraValues(MediaItem item, Duration? duration) {
    final extras = item.extras ?? const <String, dynamic>{};
    String artists = item.artist ?? '';
    try {
      final raw = extras['artists'];
      if (raw is String && raw.isNotEmpty && raw != 'null') {
        final names = (jsonDecode(raw) as List)
            .map((a) => (a as Map)['name']?.toString() ?? '')
            .where((n) => n.isNotEmpty)
            .toList();
        if (names.isNotEmpty) {
          artists = names.join(settings.artistSeparator);
        }
      }
    } catch (_) {}
    final date = (extras['releaseDate'] as String?) ?? '';
    String fmt(Duration? d) => d == null
        ? ''
        : '${d.inMinutes}:${d.inSeconds.remainder(60).toString().padLeft(2, '0')}';
    final format = extras['qualityFormat']?.toString() ?? '';
    final bitrate = extras['qualityBitrate'];
    return {
      'artists': artists,
      'date': date,
      'year': date.split('-').first,
      'duration': fmt(duration),
      'trackNumber': extras['trackNumber']?.toString() ?? '',
      'discNumber': extras['discNumber']?.toString() ?? '',
      'quality': [format, if (bitrate != null) '${bitrate}kbps']
          .where((e) => e.isNotEmpty)
          .join(' '),
    };
  }

  String? _resolveRpcArtistImage(MediaItem item) {
    if (!settings.discordRpcShowArtistPic) return null;
    final raw = item.extras?['artists'];
    if (raw is! String || raw.isEmpty || raw == 'null') return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List || decoded.isEmpty) return null;
      for (final entry in decoded) {
        if (entry is! Map) continue;
        final pic = entry['picture'];
        if (pic is! Map) continue;
        final direct =
            (pic['thumbUrl'] ?? pic['fullUrl'])?.toString().trim() ?? '';
        if (direct.isNotEmpty && direct != 'null') {
          final uri = Uri.tryParse(direct);
          return uri == null
              ? direct
              : SoundCloudRelay.publicUri(uri).toString();
        }
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<void> _updateDiscordRPC(MediaItem item) async {
    try {
      final rpc = await DiscordRPCService.getInstance();
      final platformId = item.extras?['platformId'] as String?;
      final platform = platformId != null
          ? PlatformRegistry.instance.get(platformId)
          : null;
      final platformName = platform?.platformName;
      final shareUrl = platform?.getShareUrl('track', item.id);

      final duration = effectiveDuration;
      final bool radio = isRadioItem(item) || isRadio;

      final isPlaying = _player.playing;

      if (!isPlaying) {
        rpc.clearRPC();
        return;
      }

      final artistImage = _resolveRpcArtistImage(item);
      final rpcArtUri = Uri.tryParse(
        (item.extras?['saturnOriginalArtUri'] as String?) ??
            item.artUri?.toString() ??
            '',
      );
      rpc.updateRPC(
        item.title,
        item.artist ?? '',
        rpcArtUri == null ? '' : SoundCloudRelay.publicUri(rpcArtUri).toString(),
        item.album ?? '',
        platformName: platformName,
        shareUrl: shareUrl,
        artistImage: artistImage,
        extraValues: _rpcExtraValues(item, duration),
        timestamps: RPCTimestamps(
          start:
              DateTime.now().millisecondsSinceEpoch -
              _player.position.inMilliseconds,
          end: (!radio && duration != null)
              ? DateTime.now().millisecondsSinceEpoch +
                    (duration - _player.position).inMilliseconds
              : null,
        ),
      );
    } catch (e) {
      Logger.root.warning('Failed to update Discord RPC: $e');
    }
  }

  // Get queue save file path
  Future<String> _getQueueFilePath() async {
    Directory? directory = await getFlavorSupportDirectory();
    return p.join(directory.path, 'playback.json');
  }

  Future<void>? _queueSaveFuture;
  bool _queueSaveDirty = false;
  bool _queueSaveFlushRequested = false;
  final Expando<String> _queueItemJsonCache = Expando<String>('queueItemJson');

  String _encodedQueueItem(MediaItem item) => _queueItemJsonCache[item] ??=
      jsonEncode(MediaItemConverter.mediaItemToMap(item));

  // Export queue to JSON. Requests are coalesced: skips, metadata updates and
  // position ticks can fire many saves, but only one write runs at a time,
  // every caller awaiting this Future waits until the latest snapshot is
  // written to disk, and writes use a temp file + rename so shutdown cannot
  // leave a partially written playback.json. Only fsync (flush: true) on
  // shutdown so periodic saves never stall disk I/O during playback.
  Timer? _queueSaveDebounce;

  Future<void> _saveQueueToFile({bool flush = false}) {
    if (currentIndex == 0 && queue.value.isEmpty) return Future<void>.value();
    _queueSaveDirty = true;
    if (flush) {
      _queueSaveFlushRequested = true;
      _queueSaveDebounce?.cancel();
      _queueSaveDebounce = null;
      final inFlight = _queueSaveFuture;
      if (inFlight != null) return inFlight;
      final future = _runQueueSaveLoop();
      _queueSaveFuture = future;
      return future;
    }
    if (_queueSaveFuture != null) return _queueSaveFuture!;
    // Debounce routine saves (skip, rewind, 10s ticks) so rapid skipping on a
    // large shuffled queue never joins/writes multi-MB JSON on every click.
    _queueSaveDebounce?.cancel();
    _queueSaveDebounce = Timer(const Duration(milliseconds: 1500), () {
      _queueSaveDebounce = null;
      if (_queueSaveFuture == null && _queueSaveDirty) {
        _queueSaveFuture = _runQueueSaveLoop();
      }
    });
    return Future<void>.value();
  }

  static Future<void> _writeQueueInBackground(
    String path,
    String rest,
    List<String> itemStrings,
    bool shouldFlush,
  ) => runInBackground(() {
    final encoded =
        '${rest.substring(0, rest.length - 1)},"queue":[${itemStrings.join(',')}]}';
    final tmpFile = File('$path.tmp');
    tmpFile.writeAsStringSync(encoded, flush: shouldFlush);
    try {
      tmpFile.renameSync(path);
    } catch (_) {
      File(path).writeAsStringSync(encoded, flush: shouldFlush);
      if (tmpFile.existsSync()) {
        tmpFile.deleteSync();
      }
    }
  });

  Future<void> _runQueueSaveLoop() async {
    try {
      while (_queueSaveDirty) {
        _queueSaveDirty = false;
        final shouldFlush = _queueSaveFlushRequested;
        _queueSaveFlushRequested = false;
        // Collect per-item cached JSON strings on the main isolate, then join
        // and write to disk inside a background isolate so multi-MB shuffled
        // queues never stall UI frames.
        final List<String> itemStrings;
        final String rest;
        try {
          itemStrings = [
            for (final item in currentQueue) _encodedQueueItem(item),
          ];
          rest = jsonEncode(<String, dynamic>{
            'index': currentIndex,
            'position': _player.position.inMilliseconds,
            'queueSource': (queueSource ?? QueueSource()).toJson(),
            'sourceOffset': _queueSourceOffset,
            'loopMode': playbackState.value.repeatMode.index,
          });
        } catch (error, stack) {
          Logger.root.warning('Could not encode queue: $error', error, stack);
          continue;
        }
        try {
          if (kIsWeb) {
            final encoded =
                '${rest.substring(0, rest.length - 1)},"queue":[${itemStrings.join(',')}]}';
            await WebBackend.writeState('playback', encoded);
          } else {
            final path = await _getQueueFilePath();
            await _writeQueueInBackground(path, rest, itemStrings, shouldFlush);
          }
        } catch (error, stack) {
          Logger.root.warning('Could not save queue: $error', error, stack);
        }
      }
    } finally {
      _queueSaveFuture = null;
    }
  }

  //----------------------------------------------------------------------------------------------
  // Start app specific public methods.
  // Candidates for refactoring to "customAction"s to be called from the UI (PlayerHelper class)?
  //----------------------------------------------------------------------------------------------

  Future<void> waitForPlayerInitialization() async {
    await _playerInitializedCompleter.future;
  }

  Future<void> dispose() => _disposeRequest ??= _disposeInternal();

  Future<void> _disposeInternal() async {
    _osMetadataDebounce?.cancel();
    await _unavailableStreamSub.cancel();
    await _offlineTracksRemovedSub.cancel();
    await _connectivitySub.cancel();
    await _osControlSub?.cancel();
    _osControlSub = null;
    await _playerVolumeSub?.cancel();
    _playerVolumeSaveTimer?.cancel();
    if (_playerVolumeSavePending) await settings.save();
    _streamMetadataTimer?.cancel();
    _queueStateSub?.cancel();
    await _shuffleIndicesSubject.close();
    await stop();
    await _player.dispose();
    if (!kIsWeb) {
      await StreamProxyServer.instance.stop();
    }
  }

  static Future<Map<String, dynamic>> _decodeQueueJsonInBackground(
    String raw,
  ) => runInBackground(() => Map<String, dynamic>.from(jsonDecode(raw) as Map));

  //Restore queue & playback info from path. Keep one in-flight restore so
  //startup and Android media-resumption callbacks cannot race to replace it.
  Future<void> loadQueueFromFile() =>
      _queueLoadRequest ??= _loadQueueFromFile();

  Future<void> _loadQueueFromFile() async {
    Logger.root.info('looking for saved queue file...');
    try {
      String? content;
      if (kIsWeb) {
        content = WebBackend.readState('playback');
      } else {
        File f = File(await _getQueueFilePath());
        if (await f.exists()) {
          content = await f.readAsString();
        }
      }
      if (content != null && content.isNotEmpty) {
        Logger.root.info('saved queue file found, loading...');
        final Map<String, dynamic> json = await _decodeQueueJsonInBackground(
          content,
        );
        List<MediaItem> savedQueue = (json['queue'] ?? []).map<MediaItem>((mi) {
          var item = MediaItemConverter.mediaItemFromMap(mi);
          final restoredPlatformId =
              item.extras?['platformId'] as String? ?? 'deezer';
          if (item.extras?['platformId'] == null) {
            item = item.copyWith(
              extras: {...?item.extras, 'platformId': restoredPlatformId},
            );
          }
          if (!isRadioItem(item)) return item;
          final stationName = item.extras?['radioTitle'];
          if (stationName is! String || stationName.isEmpty) return item;
          return item.copyWith(
            artist: 'Live Radio'.i18n,
            displaySubtitle: 'Live Radio'.i18n,
            extras: {...?item.extras, 'displayArtistName': 'Live Radio'.i18n},
          );
        }).toList();
        final int savedIndex = json['index'] ?? 0;
        final consumedQueueLength = savedQueue.length;
        final Duration lastPos = Duration(milliseconds: json['position'] ?? 0);
        queueSource = QueueSource.fromJson(json['queueSource'] ?? {});
        if (queueSource?.source != 'radio') {
          savedQueue.removeWhere(_isExcludedQueueLivestreamItem);
        }
        final lastIndex = savedIndex
            .clamp(0, savedQueue.isEmpty ? 0 : savedQueue.length - 1)
            .toInt();
        final loopModeIndex = json['loopMode'] ?? 0;
        final repeatMode = loopModeIndex < AudioServiceRepeatMode.values.length
            ? AudioServiceRepeatMode.values[loopModeIndex]
            : AudioServiceRepeatMode.none;
        await setRepeatMode(repeatMode);
        //Restore queue & Broadcast
        await StartupDiagnostics.measure(
          'queueRestore',
          () => _loadQueueAtIndex(
            savedQueue,
            lastIndex,
            position: lastPos,
            deferSourceResolution: true,
          ),
        );
        _queueSourceOffset =
            (json['sourceOffset'] as int?) ?? consumedQueueLength;
        if (savedQueue.isNotEmpty &&
            lastIndex >= 0 &&
            lastIndex < savedQueue.length) {
          final active = savedQueue[lastIndex];
          if (isRadioItem(active)) {
            _radioStationItem = active;
            _radioStateSubject.add(
              RadioState(
                stationId:
                    active.extras?['radioId'] ??
                    active.id.replaceFirst('radio:', ''),
                stationName: active.extras?['radioTitle'] ?? active.title,
                platformId:
                    active.extras?['platformId'] ??
                    PlatformManager.instance.activePlatformId,
              ),
            );
            // A restored station item can be published before play() is
            // called. Subscribe now so Neuro21 metadata/socket updates resume
            // with the restored session instead of waiting for pause/play.
            _startRadioPolling();
          } else if (!_playbackRequested &&
              !SaturnConnectService.instance.isControllingRemoteDevice) {
            // Warm the active track's stream & PCM buffer in the background so
            // clicking Play after app open starts immediately without buffering.
            unawaited(_player.prebufferCurrentPaused());
          }
        }
        // Rebuild sources using current provider/proxy URLs, then persist the
        // regenerated MediaItem tags so stale proxy ports are not restored
        // again on the next launch.
        unawaited(_saveQueueToFile());
        Logger.root.info('saved queue loaded from file!');
      }
    } catch (error, stack) {
      Logger.root.warning(
        'Could not restore the saved playback queue: $error',
        error,
        stack,
      );
    } finally {
      // Always signal that the queue-load attempt is complete, even if it failed or
      // no file existed — so play() doesn't block forever waiting.
      if (!_queueReadyCompleter.isCompleted) {
        _queueReadyCompleter.complete();
      }
    }
  }

  Future removeSavedQueueFile() async {
    String path = await _getQueueFilePath();
    File f = File(path);
    if (await f.exists()) {
      await f.delete();
      Logger.root.info('saved queue file removed!');
    }
  }

  Future authorizeLastFM() async {
    if (settings.lastFMPassword == null) return;
    String username = settings.lastFMUsername ?? '';
    String password = settings.lastFMPassword ?? '';
    try {
      LastFM lastFM = await LastFM.authenticateWithPasswordHash(
        apiKey: settings.lastFMAPIKey ?? '',
        apiSecret: settings.lastFMAPISecret ?? '',
        username: username,
        passwordHash: password,
      );
      _scrobblenaut = Scrobblenaut(lastFM: lastFM);
      _scrobblenautReady = true;
    } catch (e) {
      Logger.root.severe('Error authorizing LastFM: $e');
      Fluttertoast.showToast(msg: 'Authorization error!'.i18n);
    }
  }

  Future<void> disableLastFM() async {
    _scrobblenaut = null;
    _scrobblenautReady = false;
  }

  Future toggleShuffle() async {
    await setShuffleMode(
      _shuffleModeEnabled
          ? AudioServiceShuffleMode.none
          : AudioServiceShuffleMode.all,
    );
  }

  LoopMode getLoopMode() {
    // Map AudioServiceRepeatMode to LoopMode for UI compatibility
    switch (playbackState.value.repeatMode) {
      case AudioServiceRepeatMode.one:
        return LoopMode.one;
      case AudioServiceRepeatMode.all:
        return LoopMode.all;
      default:
        return LoopMode.off;
    }
  }

  //Repeat toggle
  Future changeRepeat() async {
    //Change to next repeat type
    switch (playbackState.value.repeatMode) {
      case AudioServiceRepeatMode.one:
        setRepeatMode(AudioServiceRepeatMode.none);
        break;
      case AudioServiceRepeatMode.all:
        setRepeatMode(AudioServiceRepeatMode.one);
        break;
      default:
        setRepeatMode(AudioServiceRepeatMode.all);
        break;
    }
  }

  Future<void> updateQueueQuality() async {
    if (currentQueue.isEmpty) return;
    final wasPlaying = _player.playing;
    final index = currentIndex.clamp(0, currentQueue.length - 1);
    final position = _player.position;
    await _player.pause();
    _resolvedQualityMetadata(currentQueue);
    _rearranging = true;
    try {
      final sources = await _itemsToSources(currentQueue);
      queue.add(List.unmodifiable(currentQueue));
      await _player.setAudioSources(
        sources,
        initialIndex: index,
        initialPosition: position,
      );
    } finally {
      _rearranging = false;
    }
    currentIndex = index;
    _publishMediaItem(currentQueue[index]);
    playbackState.add(playbackState.value.copyWith(queueIndex: index));
    if (wasPlaying) unawaited(_player.play());
  }

  void _resolvedQualityMetadata(List<MediaItem> items) {
    for (var i = 0; i < items.length; i++) {
      final extras = Map<String, dynamic>.from(items[i].extras ?? {});
      extras.remove('qualityFormat');
      extras.remove('qualityBitrate');
      items[i] = items[i].copyWith(extras: extras);
    }
    queue.add(List.unmodifiable(items));
  }

  //Play track from album
  Future playFromAlbum(Album album, String trackId) async {
    await playFromTrackList(
      album.tracks ?? [],
      trackId,
      QueueSource(
        id: album.id,
        text: album.title,
        source: 'album_page',
        totalCount: album.tracks?.length,
      ),
    );
  }

  //Play mix by track
  Future playMix(
    String trackId,
    String trackTitle, {
    String? platformId,
    Track? seedTrack,
  }) async {
    final platform = platformId == null
        ? PlatformManager.instance.active
        : PlatformManager.instance.getPlatform(platformId);
    final tracks = await platform.getMix(trackId);
    if (tracks.isEmpty) {
      final cleanSeedId = trackId.startsWith('RDAMVM')
          ? trackId.substring(6)
          : trackId;
      final seed = seedTrack ?? await platform.getTrack(cleanSeedId);
      await playFromTrackList(
        [seed],
        seed.id ?? cleanSeedId,
        QueueSource(id: trackId, text: trackTitle, source: 'homepage'),
      );
      return;
    }
    final String cleanSeedVideoId = trackId.startsWith('RDAMVM')
        ? trackId.substring(6)
        : (trackId.startsWith('radio:') ? trackId.substring(6) : trackId);
    final String radioSeedId = 'radio:$cleanSeedVideoId';
    Track? matchedFromMix;
    for (final track in tracks) {
      if (track.id == radioSeedId ||
          track.id == trackId ||
          track.id == cleanSeedVideoId) {
        matchedFromMix = track;
        break;
      }
    }
    // Speed Dial lockups omit live badges for 24/7 YouTube stations, while
    // getMix() (watch next) includes the liveBadge and tags them as `radio:`.
    // Prefer the resolved `radio:` entry so stations enter live radio mode.
    final Track resolvedSeed =
        (matchedFromMix?.id?.startsWith('radio:') == true)
            ? matchedFromMix!
            : (seedTrack ?? matchedFromMix ?? tracks.first);

    final isSeedTrackMatch =
        seedTrack != null ||
        resolvedSeed.id == trackId ||
        resolvedSeed.id == cleanSeedVideoId ||
        resolvedSeed.id == radioSeedId;
    final mixQueue = <Track>[resolvedSeed];
    for (var i = 0; i < tracks.length; i++) {
      final t = tracks[i];
      if (t.id != resolvedSeed.id) {
        mixQueue.add(t);
      }
    }
    await playFromTrackList(
      mixQueue,
      resolvedSeed.id ?? trackId,
      QueueSource(
        id: trackId,
        text: isSeedTrackMatch
            ? ('Mix based on'.i18n + ' $trackTitle')
            : trackTitle,
        source: 'track_mix_contextual',
      ),
    );
  }

  //Play from artist top tracks
  Future playFromTopTracks(
    List<Track> tracks,
    String trackId,
    Artist artist,
  ) async {
    await playFromTrackList(
      tracks,
      trackId,
      QueueSource(
        id: artist.id,
        text: 'Top ${artist.name}',
        source: 'artist_top',
      ),
    );
  }

  Future playFromPlaylist(
    Playlist playlist,
    String trackId, {
    Sorting? sort,
    int? initialTrackLimit,
  }) async {
    final isLocal =
        playlist.platformId == 'local' ||
        (playlist.id?.startsWith('local_') ?? false);
    final cleanId = playlist.id?.startsWith('local_') == true
        ? playlist.id!.substring('local_'.length)
        : (playlist.id ?? '');
    final queueId = isLocal
        ? 'local_$cleanId'
        : '${playlist.platformId}:${playlist.id}';
    final tracks = playlist.tracks ?? [];
    final needsSort =
        sort != null && (sort.reverse || sort.type != SortType.DEFAULT);
    if (!needsSort && _sortedPlaylistQueueId == queueId) {
      _sortedPlaylistQueueId = null;
      _sortedPlaylistQueueTracks = null;
    }
    if (needsSort && initialTrackLimit != null) {
      final selectedIndex = tracks.indexWhere((track) => track.id == trackId);
      if (selectedIndex < 0) return;
      _sortedPlaylistQueueId = queueId;
      _sortedPlaylistQueueTracks = List<Track>.unmodifiable(tracks);
      final pageLength = selectedIndex + 1 > initialTrackLimit
          ? selectedIndex + 1
          : initialTrackLimit;
      final initialTracks = tracks.take(pageLength).toList();
      await playFromTrackList(
        initialTracks,
        trackId,
        QueueSource(
          id: queueId,
          text: playlist.title,
          source: 'playlist_page',
          sort: sort,
          totalCount: playlist.trackCount,
        ),
      );
      return;
    }
    await playFromTrackList(
      tracks,
      trackId,
      QueueSource(
        id: queueId,
        text: playlist.title,
        source: 'playlist_page',
        sort: sort,
        totalCount: playlist.trackCount,
      ),
    );
  }

  //Play episode from show, load whole show as queue
  Future playShowEpisode(
    Show show,
    List<ShowEpisode> episodes, {
    int index = 0,
    bool loadMore = false,
  }) async {
    if (ClubService.instance.isListenerPlaybackLocked) {
      Fluttertoast.showToast(
        msg: 'Only the host or DJs can change playback in a club'.i18n,
      );
      return;
    }
    QueueSource showQueueSource = QueueSource(
      id: show.id,
      text: show.name,
      source: loadMore ? 'show_page_partial' : 'show_page',
    );

    //Generate media items
    List<MediaItem> episodeQueue = episodes
        .map<MediaItem>((e) => e.toMediaItem(e.show ?? show))
        .toList();

    // Check if queue is the same by comparing MediaItem IDs
    bool isSameQueue =
        queueSource?.id != null &&
        showQueueSource.id == queueSource!.id &&
        showQueueSource.source == queueSource!.source &&
        episodeQueue.length == currentQueue.length &&
        episodeQueue.asMap().entries.every(
          (entry) => entry.value.id == currentQueue[entry.key].id,
        );

    if (isSameQueue) {
      await _replayOrSkipToQueueItem(index);
    } else {
      //Load and play
      await _loadQueueAndPlayAtIndex(showQueueSource, episodeQueue, index);
    }
  }

  /// Load a track list into the queue at [index] and [position] without
  /// starting playback (used by Saturn Connect to restore another device's
  /// queue when connecting or receiving a paused transfer).
  Future<void> restoreQueueFromTrackList(
    List<Track> tracks,
    int index,
    QueueSource trackQueueSource, {
    Duration position = Duration.zero,
    Map<String, String>? showUrlsById,
  }) async {
    _stopRadioPolling();
    final isRadioQueue =
        (tracks.length == 1 && tracks.first.id?.startsWith('radio:') == true) ||
        (trackQueueSource.source == 'radio' &&
            tracks.isNotEmpty &&
            tracks.first.id?.startsWith('radio:') == true);
    final List<MediaItem> mediaItems;
    if (isRadioQueue) {
      final radioTrack = tracks.first;
      final base = radioTrack.toMediaItem();
      final radioId = radioTrack.id!.substring('radio:'.length);
      mediaItems = [
        base.copyWith(
          displayTitle: base.displayTitle ?? base.title,
          displaySubtitle: base.displaySubtitle ?? base.artist,
          extras: {
            ...?base.extras,
            'isRadio': true,
            'radioId': radioId,
            'radioTitle': trackQueueSource.text ?? base.artist ?? base.title,
          },
        ),
      ];
    } else {
      mediaItems = tracks
          .where((track) => !_isExcludedQueueLivestream(track))
          .map<MediaItem>((track) {
            final mi = track.toMediaItem();
            final showUrl = showUrlsById?[mi.id];
            if (showUrl != null && showUrl.isNotEmpty) {
              return mi.copyWith(extras: {...?mi.extras, 'showUrl': showUrl});
            }
            return mi;
          })
          .toList();
    }
    if (mediaItems.isEmpty) return;
    if (!_queueReadyCompleter.isCompleted) {
      _queueReadyCompleter.complete();
    }
    queueSource = trackQueueSource;
    _queueSourceExhausted = true;
    _queueSourceOffset = mediaItems.length;
    await _loadQueueAtIndex(
      mediaItems,
      index.clamp(0, mediaItems.length - 1),
      position: position,
    );
    saveQueueToFile();
  }

  //Load tracks as queue, play track id, set queue source
  Future playFromTrackList(
    List<Track> tracks,
    String trackId,
    QueueSource trackQueueSource, {
    bool fromConnect = false,
    Duration? initialPosition,
    int? initialIndex,
    Map<String, String>? showUrlsById,
  }) async {
    if (!fromConnect && ClubService.instance.isListenerPlaybackLocked) {
      Track? tapped;
      for (final t in tracks) {
        if (t.id == trackId) {
          tapped = t;
          break;
        }
      }
      tapped ??= tracks.isNotEmpty ? tracks.first : null;
      if (tapped != null && tapped.id?.startsWith('radio:') != true) {
        ClubService.instance.handleListenerTrackTap(tapped);
      } else {
        Fluttertoast.showToast(
          msg: 'Only the host or DJs can change playback in a club'.i18n,
        );
      }
      return;
    }
    Track? liveTrack;
    for (final track in tracks) {
      if (track.id == trackId) {
        liveTrack = track;
        break;
      }
    }
    final selectedLiveTrack = liveTrack;
    if (selectedLiveTrack != null &&
        selectedLiveTrack.id?.startsWith('radio:') == true) {
      await playRadio(
        id: selectedLiveTrack.id!.substring('radio:'.length),
        title: selectedLiveTrack.title ?? '',
        description: selectedLiveTrack.artistString,
        artUrl:
            selectedLiveTrack.albumArt?.full ??
            selectedLiveTrack.albumArt?.thumb,
        platformId: selectedLiveTrack.platformId,
        fromConnect: fromConnect,
      );
      return;
    }
    _stopRadioPolling();
    //Generate media items
    final trackQueue = tracks
        .where((track) => !_isExcludedQueueLivestream(track))
        .map<MediaItem>((track) {
          final mi = track.toMediaItem();
          final showUrl = showUrlsById?[mi.id];
          if (showUrl != null && showUrl.isNotEmpty) {
            return mi.copyWith(extras: {...?mi.extras, 'showUrl': showUrl});
          }
          return mi;
        })
        .toList();

    if (trackQueue.isNotEmpty) {
      final platformId =
          trackQueue.first.extras?['platformId'] as String? ??
          PlatformManager.instance.active.platformId;
      final platform = PlatformRegistry.instance.get(platformId);
      final isFavoritesQueue =
          platform != null &&
          (trackQueueSource.source == 'favorites_page' ||
              trackQueueSource.id == platform.favoritesQueueSource.id);
      final isMixedFavoritesQueue =
          trackQueueSource.source == 'favorites_mixed' ||
          trackQueueSource.id == 'favorites_mixed';
      if (isMixedFavoritesQueue) {
        var sum = 0;
        var resolvedAny = false;
        for (final p in PlatformRegistry.instance.allPlatforms) {
          if (!p.capabilities.supportsLibrarySync) continue;
          try {
            if (!await p.isLoggedIn()) continue;
            final count = await p.getFavoriteTrackCount();
            if (count != null) {
              sum += count;
              resolvedAny = true;
            }
          } catch (error) {
            Logger.root.fine(
              'Could not resolve favorite track count for ${p.platformId}: $error',
            );
          }
        }
        final resolvedCount = resolvedAny
            ? (sum > trackQueue.length ? sum : trackQueue.length)
            : trackQueue.length;
        if (trackQueueSource.totalCount == null ||
            resolvedCount > trackQueueSource.totalCount!) {
          trackQueueSource.totalCount = resolvedCount;
        }
      } else if (isFavoritesQueue) {
        final sort = trackQueueSource.sort;
        final fullListWasLoaded =
            sort != null && (sort.reverse || sort.type != SortType.DEFAULT);
        int? resolvedCount;
        if (fullListWasLoaded) {
          // Sorted favorites are materialized in full before they are
          // reordered, so this is the exact collection size.
          resolvedCount = trackQueue.length;
        } else {
          try {
            resolvedCount = await platform.getFavoriteTrackCount();
          } catch (error) {
            Logger.root.fine('Could not resolve favorite track count: $error');
          }
        }
        if (resolvedCount != null &&
            (trackQueueSource.totalCount == null ||
                resolvedCount > trackQueueSource.totalCount!)) {
          trackQueueSource.totalCount = resolvedCount;
        }
      }
    }

    // If tapping a song from the same source (or from a playlist/album already
    // loaded in a synced Club queue), jump to that song inside the existing
    // queue instead of rebuilding and nuking any manually queued additions.
    if (!fromConnect && currentQueue.isNotEmpty) {
      final sameSource =
          queueSource?.id != null && trackQueueSource.id == queueSource!.id;
      bool sameClubQueue = false;
      if (!sameSource &&
          ClubService.instance.isConnected &&
          ClubService.instance.canControlPlayback &&
          queueSource?.source == 'club' &&
          trackQueue.isNotEmpty) {
        final currentIds = currentQueue.map((m) => m.id).toSet();
        final needed = trackQueue.length == 1 ? 1 : 2;
        var matches = 0;
        for (final item in trackQueue) {
          if (currentIds.contains(item.id)) {
            matches++;
            if (matches >= needed) {
              sameClubQueue = true;
              break;
            }
          }
        }
      }
      if (sameSource || sameClubQueue) {
        final existingIdx = currentQueue.indexWhere((m) => m.id == trackId);
        if (existingIdx != -1) {
          await _replayOrSkipToQueueItem(existingIdx);
          return;
        }
      }
    }

    final resolvedIndex =
        (initialIndex != null &&
                initialIndex >= 0 &&
                initialIndex < trackQueue.length &&
                trackQueue[initialIndex].id == trackId)
            ? initialIndex
            : trackQueue.indexWhere((m) => m.id == trackId);

    //Load and play
    await _loadQueueAndPlayAtIndex(
      trackQueueSource,
      trackQueue,
      resolvedIndex,
      sourceItemsConsumed: tracks.length,
      fromConnect: fromConnect,
      position: initialPosition,
    );
  }

  Future<void> _replayOrSkipToQueueItem(int index) async {
    if (index < 0 || index >= currentQueue.length) return;
    if (SaturnConnectService.instance.isControllingRemoteDevice) {
      await skipToQueueItem(index);
      return;
    }
    // A completed/idle player may still have the same queue installed, but a
    // normal queue seek does not reliably restart its final item. Reinstall
    // that item at zero so tapping it behaves like a fresh play request.
    if (_player.processingState == AudioProcessingState.completed ||
        _player.processingState == AudioProcessingState.idle ||
        (index == currentIndex && _playerAtTrackEnd())) {
      await _playTrackAtIndex(index, position: Duration.zero, autoPlay: true);
      return;
    }
    await skipToQueueItem(index);
  }

  //Load smart track list as queue, start from beginning
  Future playFromSmartTrackList(SmartTrackList stl) async {
    //Load from API if no tracks
    if ((stl.tracks?.length ?? 0) == 0) {
      if (settings.offlineMode) {
        Fluttertoast.showToast(
          msg: "Offline mode, can't play flow or smart track lists.".i18n,
          gravity: ToastGravity.BOTTOM,
          toastLength: Toast.LENGTH_SHORT,
        );
        return;
      }

      //Flow songs cannot be accessed by smart track list call
      if (stl.id == 'flow') {
        stl.tracks = await PlatformManager.instance.active.getFlow(
          type: stl.flowType,
        );
      } else {
        stl = await PlatformManager.instance.active.getSmartTrackList(
          stl.id ?? '',
        );
      }
    }
    final isFlow = stl.id == 'flow';
    final flowType = stl.flowType?.trim();
    QueueSource queueSource = QueueSource(
      id: isFlow
          ? ((flowType != null && flowType.isNotEmpty)
                ? '${stl.platformId}:$flowType'
                : 'flow:${stl.platformId}')
          : stl.id,
      source: isFlow ? 'flow' : 'smarttracklist',
      text:
          stl.title ??
          (isFlow ? 'Flow'.i18n : 'Smart track list'.i18n),
    );
    await playFromTrackList(
      stl.tracks ?? [],
      stl.tracks?[0].id ?? '',
      queueSource,
    );
  }

  void _logTrackStart(MediaItem item) {
    if (settings.offlineMode) return;
    final logPlatformId =
        item.extras?['platformId']?.toString() ??
        PlatformManager.instance.activePlatformId;
    if (!settings.isListenLoggingEnabled(logPlatformId)) return;
    final isEpisode =
        item.extras?['show'] != null ||
        queueSource?.source?.startsWith('show_page') == true;
    final platform = PlatformManager.instance.getPlatform(logPlatformId);
    unawaited(platform.logTrackStart(item.id, isEpisode: isEpisode));
  }

  void _logListen(
    MediaItem item, {
    bool isPartial = false,
    bool isNext = false,
    MediaItem? nextItemOverride,
  }) {
    Logger.root.info(
      'AudioService: _logListen called for ${item.id}, isPartial: $isPartial, isNext: $isNext',
    );
    final logPlatformId =
        item.extras?['platformId']?.toString() ??
        PlatformManager.instance.activePlatformId;
    if (!settings.isListenLoggingEnabled(logPlatformId)) {
      Logger.root.info(
        'AudioService: _logListen aborted because listen logging is disabled for $logPlatformId (global=${settings.logListen})',
      );
      return;
    }
    final dur = item.duration;
    final pos = _player.position;

    // A listen is partial if explicitly requested (e.g., periodic heartbeat)
    // or if the total time listened is less than 75% of the track duration.
    final bool computedPartial =
        isPartial ||
        (dur != null && dur > Duration.zero
            ? _currentTrackListenedSeconds < (dur.inSeconds * 0.75)
            : true);

    String? nextId;
    String? nextType;
    final MediaItem? nextItem =
        nextItemOverride ??
        (currentIndex + 1 < currentQueue.length
            ? currentQueue[currentIndex + 1]
            : null);
    if (nextItem != null) {
      nextId = nextItem.id;
      final nextSrc = nextItem.extras?['show'];
      nextType = nextSrc != null ? 'episode' : 'song';
    }

    final format =
        item.extras?['qualityFormat'] as String? ??
        (settings.wifiQuality == AudioQuality.FLAC
            ? 'FLAC'
            : settings.wifiQuality == AudioQuality.MP3_320
            ? 'MP3_320'
            : 'MP3_128');

    String? trackOwnerId;
    final navArtistsRaw = item.extras?['navigableArtists'];
    if (navArtistsRaw != null && navArtistsRaw != 'null') {
      try {
        final decoded = navArtistsRaw is String
            ? jsonDecode(navArtistsRaw)
            : navArtistsRaw;
        if (decoded is List && decoded.isNotEmpty) {
          final first = decoded.first;
          if (first is Map && first['id'] != null) {
            trackOwnerId = first['id'].toString();
          }
        }
      } catch (_) {}
    }
    if (trackOwnerId == null) {
      final artistsRaw = item.extras?['artists'];
      if (artistsRaw != null && artistsRaw != 'null') {
        try {
          final decoded = artistsRaw is String
              ? jsonDecode(artistsRaw)
              : artistsRaw;
          if (decoded is List && decoded.isNotEmpty) {
            final first = decoded.first;
            if (first is Map && first['id'] != null) {
              trackOwnerId = first['id'].toString();
            }
          }
        } catch (_) {}
      }
    }

    Map<String, dynamic>? logPayload;
    final rawLogPayload = item.extras?['logPayload'];
    if (rawLogPayload is Map) {
      logPayload = Map<String, dynamic>.from(rawLogPayload);
    } else if (rawLogPayload is String && rawLogPayload.isNotEmpty) {
      try {
        final decoded = jsonDecode(rawLogPayload);
        if (decoded is Map) {
          logPayload = Map<String, dynamic>.from(decoded);
        }
      } catch (_) {}
    }

    final details = ListenLogDetails(
      listenDuration: Duration(seconds: _currentTrackListenedSeconds),
      position: pos,
      trackDuration: dur,
      isPartial: computedPartial,
      seekCount: _currentTrackSeekCount,
      pauseCount: _currentTrackPauseCount,
      isNext: isNext,
      isShuffle: playbackState.value.shuffleMode == AudioServiceShuffleMode.all,
      format: format,
      streamId: _currentTrackStreamId,
      nextTrackId: nextId,
      nextTrackType: nextType,
      timestamp:
          _currentTrackStartTime ??
          DateTime.now().subtract(
            Duration(seconds: _currentTrackListenedSeconds),
          ),
      listenTimestamp: DateTime.now(),
      trackOwnerId: trackOwnerId,
      queueIndex: currentIndex >= 0 ? currentIndex : null,
      payload: logPayload,
    );

    final pId = item.extras?['platformId'] as String?;
    final platform = pId != null
        ? PlatformManager.instance.getPlatform(pId)
        : PlatformManager.instance.active;

    final record = <String, dynamic>{
      'trackId': item.id,
      'platformId': platform.platformId,
      'queueSource': queueSource?.toJson(),
      'details': _listenLogDetailsToJson(details),
    };
    unawaited(_submitOrQueueListenLog(record));
  }

  Map<String, dynamic> _listenLogDetailsToJson(ListenLogDetails details) => {
    'listenDurationMs': details.listenDuration?.inMilliseconds,
    'positionMs': details.position?.inMilliseconds,
    'trackDurationMs': details.trackDuration?.inMilliseconds,
    'isPartial': details.isPartial,
    'seekCount': details.seekCount,
    'pauseCount': details.pauseCount,
    'isNext': details.isNext,
    'isShuffle': details.isShuffle,
    'format': details.format,
    'streamId': details.streamId,
    'nextTrackId': details.nextTrackId,
    'nextTrackType': details.nextTrackType,
    'timestamp': details.timestamp?.toIso8601String(),
    'listenTimestamp': details.listenTimestamp?.toIso8601String(),
    'trackOwnerId': details.trackOwnerId,
    'queueIndex': details.queueIndex,
    if (details.payload != null) 'payload': details.payload,
  };

  ListenLogDetails _listenLogDetailsFromJson(Map<String, dynamic> json) =>
      ListenLogDetails(
        listenDuration: _durationFromListenLog(json['listenDurationMs']),
        position: _durationFromListenLog(json['positionMs']),
        trackDuration: _durationFromListenLog(json['trackDurationMs']),
        isPartial: json['isPartial'] as bool? ?? false,
        seekCount: json['seekCount'] as int? ?? 0,
        pauseCount: json['pauseCount'] as int? ?? 0,
        isNext: json['isNext'] as bool?,
        isShuffle: json['isShuffle'] as bool?,
        format: json['format'] as String?,
        streamId: json['streamId'] as String?,
        nextTrackId: json['nextTrackId'] as String?,
        nextTrackType: json['nextTrackType'] as String?,
        timestamp: DateTime.tryParse(json['timestamp'] as String? ?? ''),
        listenTimestamp: DateTime.tryParse(
          json['listenTimestamp'] as String? ?? '',
        ),
        trackOwnerId: json['trackOwnerId'] as String?,
        queueIndex: json['queueIndex'] as int?,
        payload: json['payload'] is Map
            ? Map<String, dynamic>.from(json['payload'] as Map)
            : null,
      );

  Duration? _durationFromListenLog(dynamic milliseconds) =>
      milliseconds is num ? Duration(milliseconds: milliseconds.round()) : null;

  Future<void> _submitOrQueueListenLog(Map<String, dynamic> record) async {
    var online = false;
    try {
      final results = await Connectivity().checkConnectivity();
      online = results.any((result) => result != ConnectivityResult.none);
    } catch (error) {
      Logger.root.fine(
        'Could not check connectivity before listen log: $error',
      );
    }
    if (!online || settings.offlineMode) {
      cache.pendingListenLogs.add(record);
      await cache.save();
      Logger.root.info(
        'Queued offline listen log for ${record['platformId']}:${record['trackId']}',
      );
      return;
    }
    try {
      await _sendListenLog(record);
    } catch (error, stack) {
      cache.pendingListenLogs.add(record);
      await cache.save();
      Logger.root.warning(
        'Listen logging failed; queued for retry: $error',
        error,
        stack,
      );
    }
    unawaited(_flushPendingListenLogs());
  }

  Future<void> _flushPendingListenLogs() async {
    // Android may construct the audio handler for a media-resume callback
    // before prepareRun() has loaded settings and cache. The handler's player
    // startup already waits for this gate; pending-log retries must do so too.
    if (Platform.isAndroid) await _androidRuntimeReady.future;
    if (_flushingPendingListenLogs || settings.offlineMode) return;
    List<ConnectivityResult> results;
    try {
      results = await Connectivity().checkConnectivity();
    } catch (error) {
      Logger.root.fine(
        'Could not check connectivity for listen log retry: $error',
      );
      return;
    }
    if (!results.any((result) => result != ConnectivityResult.none)) return;
    _flushingPendingListenLogs = true;
    var flushedAny = false;
    try {
      while (cache.pendingListenLogs.isNotEmpty && !settings.offlineMode) {
        final record = cache.pendingListenLogs.first;
        try {
          await _sendListenLog(record);
          cache.pendingListenLogs.removeAt(0);
          flushedAny = true;
        } catch (error, stack) {
          Logger.root.warning(
            'Could not submit queued listen log; will retry later: $error',
            error,
            stack,
          );
          break;
        }
      }
    } finally {
      if (flushedAny) {
        await cache.save();
      }
      _flushingPendingListenLogs = false;
    }
  }

  Future<void> _sendListenLog(Map<String, dynamic> record) async {
    final trackId = record['trackId'] as String;
    final platformId = record['platformId'] as String;
    final queueJson = record['queueSource'];
    final detailsJson = record['details'];
    final queue = queueJson is Map
        ? QueueSource.fromJson(Map<String, dynamic>.from(queueJson))
        : null;
    final details = detailsJson is Map
        ? _listenLogDetailsFromJson(Map<String, dynamic>.from(detailsJson))
        : null;
    final platform = PlatformManager.instance.getPlatform(platformId);
    Logger.root.info(
      'AudioService: logging listen for $trackId to platform $platformId',
    );
    await platform.logListen(trackId, queue, details: details);
  }

  Future<void> retryPendingListenLogs() => _flushPendingListenLogs();
}

/// True when two items would render identically in the player UI, so that
/// metadata-only updates (quality badge, etc.) don't rebuild whole screens.
bool mediaItemDisplayEquals(MediaItem? a, MediaItem? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  return a.id == b.id &&
      a.title == b.title &&
      a.displayTitle == b.displayTitle &&
      a.artist == b.artist &&
      a.displaySubtitle == b.displaySubtitle &&
      a.album == b.album &&
      a.artUri == b.artUri &&
      a.duration == b.duration &&
      a.extras?['thumb'] == b.extras?['thumb'] &&
      a.extras?['isRadio'] == b.extras?['isRadio'];
}

class QueueState {
  static const QueueState empty = QueueState(
    [],
    0,
    [],
    AudioServiceRepeatMode.none,
    AudioServiceShuffleMode.none,
    totalCount: 0,
    canLoadMore: false,
    showPosition: true,
  );

  final List<MediaItem> queue;
  final int? queueIndex;
  final List<int>? shuffleIndices;
  final AudioServiceRepeatMode repeatMode;
  final AudioServiceShuffleMode shuffleMode;
  final int? totalCount;
  final bool canLoadMore;
  final bool showPosition;

  const QueueState(
    this.queue,
    this.queueIndex,
    this.shuffleIndices,
    this.repeatMode,
    this.shuffleMode, {
    this.totalCount,
    this.canLoadMore = false,
    this.showPosition = true,
  });

  // Same items are usually the very same instances; avoid deep MediaItem
  // comparisons (extras maps) on every playback-state emission.
  static bool _sameQueue(List<MediaItem> a, List<MediaItem> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i]) && a[i] != b[i]) return false;
    }
    return true;
  }

  List<int> get indices =>
      shuffleIndices ?? List.generate(queue.length, (i) => i);

  int queueIndexAt(int displayIndex) {
    final shuffled = shuffleIndices;
    if (shuffled != null &&
        displayIndex >= 0 &&
        displayIndex < shuffled.length) {
      return shuffled[displayIndex];
    }
    return displayIndex;
  }

  int displayIndexOf(int targetQueueIndex) {
    final shuffled = shuffleIndices;
    if (shuffled != null) {
      return shuffled.indexOf(targetQueueIndex);
    }
    return targetQueueIndex;
  }

  int get currentOrderIndex {
    final current = queueIndex ?? 0;
    final shuffled = shuffleIndices;
    return shuffled == null ? current : shuffled.indexOf(current);
  }

  bool get hasPrevious => queue.isNotEmpty;

  bool get hasNext =>
      repeatMode != AudioServiceRepeatMode.none ||
      (currentOrderIndex >= 0 &&
          currentOrderIndex + 1 < (shuffleIndices?.length ?? queue.length)) ||
      canLoadMore;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is QueueState &&
          runtimeType == other.runtimeType &&
          _sameQueue(queue, other.queue) &&
          queueIndex == other.queueIndex &&
          listEquals(shuffleIndices, other.shuffleIndices) &&
          repeatMode == other.repeatMode &&
          shuffleMode == other.shuffleMode &&
          totalCount == other.totalCount &&
          canLoadMore == other.canLoadMore &&
          showPosition == other.showPosition;

  @override
  int get hashCode => Object.hash(
    Object.hashAll(queue),
    queueIndex,
    shuffleIndices == null ? null : Object.hashAll(shuffleIndices!),
    repeatMode,
    shuffleMode,
    totalCount,
    canLoadMore,
    showPosition,
  );
}
