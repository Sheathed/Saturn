import '../saturn_audio_models.dart';

/// Hardware audio output device exposed by the native engine.
class AudioOutputDevice {
  final String id;
  final String name;

  const AudioOutputDevice({required this.id, required this.name});
}

/// Immutable playback snapshot emitted by a [SaturnAudioEngine].
class AudioEngineSnapshot {
  final AudioProcessingState processingState;
  final bool playing;
  final Duration position;
  final Duration bufferedPosition;
  final Duration? duration;
  final double speed;
  final double volume;
  final int? sampleRate;

  const AudioEngineSnapshot({
    this.processingState = AudioProcessingState.idle,
    this.playing = false,
    this.position = Duration.zero,
    this.bufferedPosition = Duration.zero,
    this.duration,
    this.speed = 1.0,
    this.volume = 1.0,
    this.sampleRate,
  });
}

/// Audible Icecast/Shoutcast in-band ICY `StreamTitle` event emitted at the
/// exact decoded PCM frame where the title takes effect at the output mixer.
class IcyMetadataEvent {
  final String title;

  /// `true` when this event marks a song-to-song transition during continuous
  /// playback (i.e. audible 0:00 of the new track), `false` for the initial
  /// title heard when joining a stream mid-song.
  final bool isTransition;

  /// Stream playback position when this transition became audible.
  final Duration streamPosition;

  const IcyMetadataEvent({
    required this.title,
    required this.isTransition,
    required this.streamPosition,
  });
}

enum OsMediaControlAction {
  play,
  pause,
  togglePlayPause,
  stop,
  next,
  previous,
  seek,
  raiseWindow,
  quit,
  setShuffle,
  setRepeat,
  setVolume,
  skipToQueueItem,
  duck,
  unduck,
}

class OsMediaControlEvent {
  final OsMediaControlAction action;
  final Duration? seekPosition;
  final bool? shuffleEnabled;
  final AudioServiceRepeatMode? repeatMode;
  final double? volume;
  final int? queueIndex;

  const OsMediaControlEvent(
    this.action, {
    this.seekPosition,
    this.shuffleEnabled,
    this.repeatMode,
    this.volume,
    this.queueIndex,
  });
}

/// Unified Saturn-owned playback backend contract.
///
/// Implemented by:
/// - `RustAudioEngine` (`saturn_audio_core` via `dart:ffi` on Linux, Windows, macOS, Android non-DRM)
/// - `AndroidDrmEngine` (thin AndroidX Media3 ExoPlayer fallback strictly for Widevine DRM SoundCloud tracks)
/// - `HybridAudioEngine` (routes non-DRM to Rust and DRM tracks to Media3 on Android)
abstract class SaturnAudioEngine {
  Future<void> initialize({required String appTitle, String? appId});

  bool get playing;
  AudioProcessingState get processingState;
  Duration get position;
  Duration get bufferedPosition;
  Duration? get duration;
  double get speed;
  double get volume;

  Stream<AudioEngineSnapshot> get stateStream;
  Stream<void> get trackCompletedStream;

  /// Fires when the engine seamlessly promotes the preloaded next track
  /// (gapless or crossfade) into the active deck.
  Stream<void> get nextTrackTransitionStream;

  Stream<String> get errorStream;
  Stream<OsMediaControlEvent> get osControlEvents;

  /// Fires when an Icecast/ICY livestream's audible `StreamTitle` updates at
  /// the exact PCM frame being mixed to the output device.
  Stream<IcyMetadataEvent> get icyMetadataStream;

  /// Load and optionally start playing [source] on the primary deck.
  Future<void> setTrack(
    SaturnAudioSource source, {
    Duration initialPosition = Duration.zero,
    bool autoPlay = false,
  });

  /// Preload [source] onto the secondary deck for gapless / crossfade transitions.
  /// Pass `null` to clear any preloaded next track.
  /// Returns `false` if the engine deferred the update (e.g. a crossfade into
  /// the existing Deck B is already in progress).
  Future<bool> setNextTrack(SaturnAudioSource? source);

  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(Duration position);
  Future<void> setVolume(double volume);
  Future<void> setSpeed(double speed);

  /// DSP & Output controls
  Future<void> setCrossfadeSeconds(double seconds);
  Future<void> setNormalization({
    required bool enabled,
    required double targetLufs,
  });
  Future<void> setActiveTrackLoudness(double? loudnessDb);
  Future<void> setEqualizer({
    required bool enabled,
    required List<double> bandGainsDb,
  });
  Future<void> setExclusiveMode(bool enabled);
  Future<void> setBitPerfectMode(bool enabled);

  /// Enumerate selectable hardware output devices (empty on mobile/web).
  Future<List<AudioOutputDevice>> listOutputDevices() async => const [];

  /// Select a hardware output device (`null` or empty = System Default).
  Future<void> setOutputDevice(String? deviceId) async {}

  /// Whether the active output sink is currently running in hardware exclusive mode.
  bool get isExclusiveActive => false;

  /// Presentation-aligned FFT bands (`0.0..1.0`) using the output timing reported by the backend.
  List<double> getVisualizerBands({int bandCount = 32});

  /// Stop native spectrum capture immediately when no visualizer is visible.
  void setVisualizerActive(bool active);

  /// OS media control metadata & state updates (souvlaki on desktop, Media3 on Android).
  Future<void> updateOsMediaMetadata({
    required String title,
    String? artist,
    String? album,
    String? artUrl,
    Duration? duration,
  });

  Future<void> updateOsPlaybackState({
    required bool playing,
    required Duration position,
    bool isRemote = false,
    bool buffering = false,
  });

  Future<void> updateOsModes({
    required bool shuffle,
    required AudioServiceRepeatMode repeatMode,
    required double volume,
  });

  /// Push the active queue window to OS media controls (WearOS / Android Auto).
  Future<void> updateOsQueue({
    required List<MediaItem> queue,
    required int currentIndex,
  }) async {}

  /// Configure whether mobile OS audio focus / interruptions should be ignored.
  Future<void> setIgnoreInterruptions(bool ignore) async {}

  Future<void> dispose();
}
