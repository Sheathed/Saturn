import 'package:flutter/foundation.dart';

import '../platform/stream_provider.dart';

/// Saturn-owned media item representation, replacing `package:audio_service`'s
/// `MediaItem` with an identical ergonomic API across UI and platform layers.
class MediaItem {
  final String id;
  final String title;
  final String? album;
  final String? artist;
  final String? genre;
  final Duration? duration;
  final Uri? artUri;
  final Map<String, String>? artHeaders;
  final bool? playable;
  final String? displayTitle;
  final String? displaySubtitle;
  final String? displayDescription;
  final dynamic rating;
  final Map<String, dynamic>? extras;

  const MediaItem({
    required this.id,
    required this.title,
    this.album,
    this.artist,
    this.genre,
    this.duration,
    this.artUri,
    this.artHeaders,
    this.playable = true,
    this.displayTitle,
    this.displaySubtitle,
    this.displayDescription,
    this.rating,
    this.extras,
  });

  MediaItem copyWith({
    String? id,
    String? title,
    String? album,
    String? artist,
    String? genre,
    Duration? duration,
    Uri? artUri,
    Map<String, String>? artHeaders,
    bool? playable,
    String? displayTitle,
    String? displaySubtitle,
    String? displayDescription,
    dynamic rating,
    Map<String, dynamic>? extras,
  }) {
    return MediaItem(
      id: id ?? this.id,
      title: title ?? this.title,
      album: album ?? this.album,
      artist: artist ?? this.artist,
      genre: genre ?? this.genre,
      duration: duration ?? this.duration,
      artUri: artUri ?? this.artUri,
      artHeaders: artHeaders ?? this.artHeaders,
      playable: playable ?? this.playable,
      displayTitle: displayTitle ?? this.displayTitle,
      displaySubtitle: displaySubtitle ?? this.displaySubtitle,
      displayDescription: displayDescription ?? this.displayDescription,
      rating: rating ?? this.rating,
      extras: extras ?? this.extras,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MediaItem &&
          id == other.id &&
          title == other.title &&
          album == other.album &&
          artist == other.artist &&
          genre == other.genre &&
          duration == other.duration &&
          artUri == other.artUri &&
          playable == other.playable &&
          displayTitle == other.displayTitle &&
          displaySubtitle == other.displaySubtitle &&
          displayDescription == other.displayDescription &&
          mapEquals(extras, other.extras);

  @override
  int get hashCode => Object.hash(
    id,
    title,
    album,
    artist,
    genre,
    duration,
    artUri,
    playable,
    displayTitle,
    displaySubtitle,
    displayDescription,
  );

  @override
  String toString() => 'MediaItem(id: $id, title: $title, artist: $artist)';
}

enum AudioProcessingState {
  idle,
  loading,
  buffering,
  ready,
  completed,
  error,
}

enum AudioServiceRepeatMode { none, one, all, group }

enum AudioServiceShuffleMode { none, all, group }

enum LoopMode { off, one, all }

enum MediaAction {
  stop,
  pause,
  play,
  rewind,
  skipToPrevious,
  skipToNext,
  fastForward,
  setRating,
  seek,
  playPause,
  playFromMediaId,
  playFromSearch,
  skipToQueueItem,
  playFromUri,
  prepare,
  prepareFromMediaId,
  prepareFromSearch,
  prepareFromUri,
  setRepeatMode,
  setShuffleMode,
  seekBackward,
  seekForward,
  setSpeed,
  custom,
}

class MediaControl {
  final String androidIcon;
  final String label;
  final MediaAction action;

  const MediaControl({
    required this.androidIcon,
    required this.label,
    required this.action,
  });

  static const play = MediaControl(
    androidIcon: 'drawable/ic_play',
    label: 'Play',
    action: MediaAction.play,
  );
  static const pause = MediaControl(
    androidIcon: 'drawable/ic_pause',
    label: 'Pause',
    action: MediaAction.pause,
  );
  static const stop = MediaControl(
    androidIcon: 'drawable/ic_stop',
    label: 'Stop',
    action: MediaAction.stop,
  );
  static const skipToNext = MediaControl(
    androidIcon: 'drawable/ic_skip_next',
    label: 'Next',
    action: MediaAction.skipToNext,
  );
  static const skipToPrevious = MediaControl(
    androidIcon: 'drawable/ic_skip_previous',
    label: 'Previous',
    action: MediaAction.skipToPrevious,
  );
  static const rewind = MediaControl(
    androidIcon: 'drawable/ic_rewind',
    label: 'Rewind',
    action: MediaAction.rewind,
  );
  static const fastForward = MediaControl(
    androidIcon: 'drawable/ic_fast_forward',
    label: 'Fast forward',
    action: MediaAction.fastForward,
  );
}

class PlaybackState {
  final List<MediaControl> controls;
  final Set<MediaAction> systemActions;
  final List<int>? androidCompactActionIndices;
  final AudioProcessingState processingState;
  final bool playing;
  final Duration updatePosition;
  final Duration bufferedPosition;
  final double speed;
  final DateTime updateTime;
  final int? errorCode;
  final String? errorMessage;
  final AudioServiceRepeatMode repeatMode;
  final AudioServiceShuffleMode shuffleMode;
  final bool preload;
  final int? queueIndex;
  final bool captioningEnabled;

  PlaybackState({
    this.controls = const [],
    this.systemActions = const {},
    this.androidCompactActionIndices,
    this.processingState = AudioProcessingState.idle,
    this.playing = false,
    this.updatePosition = Duration.zero,
    this.bufferedPosition = Duration.zero,
    this.speed = 1.0,
    DateTime? updateTime,
    this.errorCode,
    this.errorMessage,
    this.repeatMode = AudioServiceRepeatMode.none,
    this.shuffleMode = AudioServiceShuffleMode.none,
    this.preload = false,
    this.queueIndex,
    this.captioningEnabled = false,
  }) : updateTime = updateTime ?? DateTime.now();

  /// Interpolated playback position at the current wall-clock time.
  Duration get position {
    if (playing && processingState == AudioProcessingState.ready) {
      final elapsedMs = DateTime.now().difference(updateTime).inMilliseconds;
      if (elapsedMs > 0) {
        final scaled = (elapsedMs * speed).round();
        return updatePosition + Duration(milliseconds: scaled);
      }
    }
    return updatePosition;
  }

  PlaybackState copyWith({
    List<MediaControl>? controls,
    Set<MediaAction>? systemActions,
    List<int>? androidCompactActionIndices,
    AudioProcessingState? processingState,
    bool? playing,
    Duration? updatePosition,
    Duration? bufferedPosition,
    double? speed,
    DateTime? updateTime,
    int? errorCode,
    String? errorMessage,
    AudioServiceRepeatMode? repeatMode,
    AudioServiceShuffleMode? shuffleMode,
    bool? preload,
    int? queueIndex,
    bool? captioningEnabled,
  }) {
    return PlaybackState(
      controls: controls ?? this.controls,
      systemActions: systemActions ?? this.systemActions,
      androidCompactActionIndices:
          androidCompactActionIndices ?? this.androidCompactActionIndices,
      processingState: processingState ?? this.processingState,
      playing: playing ?? this.playing,
      updatePosition: updatePosition ?? this.updatePosition,
      bufferedPosition: bufferedPosition ?? this.bufferedPosition,
      speed: speed ?? this.speed,
      updateTime: updateTime ?? DateTime.now(),
      errorCode: errorCode ?? this.errorCode,
      errorMessage: errorMessage ?? this.errorMessage,
      repeatMode: repeatMode ?? this.repeatMode,
      shuffleMode: shuffleMode ?? this.shuffleMode,
      preload: preload ?? this.preload,
      queueIndex: queueIndex ?? this.queueIndex,
      captioningEnabled: captioningEnabled ?? this.captioningEnabled,
    );
  }
}

/// Constants compatible with Android Auto / MediaBrowser root IDs.
class AudioService {
  static const String browsableRootId = 'root';
  static const String recentRootId = 'recent';
}

/// Media source descriptor fed into [SaturnAudioEngine].
class SaturnAudioSource {
  final Uri uri;
  final MediaItem tag;
  final Map<String, String> headers;
  final String? format;
  final StreamDrmConfiguration? drm;

  /// Optional 16-byte Blowfish-CBC stripe key for inline stream decryption.
  final List<int>? blowfishStripeKey;

  /// Optional source loudness metadata in dB.
  final double? loudnessDb;

  const SaturnAudioSource({
    required this.uri,
    required this.tag,
    this.headers = const {},
    this.format,
    this.drm,
    this.blowfishStripeKey,
    this.loudnessDb,
  });

  bool get isDrmProtected => drm != null && drm!.licenseUrl.isNotEmpty;

  bool get isHls =>
      (format?.toUpperCase() == 'HLS') ||
      uri.path.toLowerCase().endsWith('.m3u8');

  bool get isDash =>
      (format?.toUpperCase() == 'DASH') ||
      uri.path.toLowerCase().endsWith('.mpd');

  SaturnAudioSource copyWith({
    Uri? uri,
    MediaItem? tag,
    Map<String, String>? headers,
    String? format,
    StreamDrmConfiguration? drm,
    List<int>? blowfishStripeKey,
    double? loudnessDb,
  }) {
    return SaturnAudioSource(
      uri: uri ?? this.uri,
      tag: tag ?? this.tag,
      headers: headers ?? this.headers,
      format: format ?? this.format,
      drm: drm ?? this.drm,
      blowfishStripeKey: blowfishStripeKey ?? this.blowfishStripeKey,
      loudnessDb: loudnessDb ?? this.loudnessDb,
    );
  }
}
