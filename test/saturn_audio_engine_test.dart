import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:saturn/service/audio_engine/saturn_audio_core_ffi.dart';
import 'package:saturn/service/audio_engine/saturn_audio_engine.dart';
import 'package:saturn/service/audio_engine/saturn_playlist_player.dart';
import 'package:saturn/service/saturn_audio_models.dart';
import 'package:saturn/platform/stream_provider.dart';
import 'package:saturn/service/discord_presence/saturn_discord_presence.dart';
import 'package:saturn/utils/rpc_service.dart';

class _FakeAudioEngine implements SaturnAudioEngine {
  bool _playing = false;
  AudioProcessingState _state = AudioProcessingState.idle;
  Duration _position = Duration.zero;
  SaturnAudioSource? lastTrack;
  final loadedTrackIds = <String>[];
  bool? lastAutoPlay;

  final _stateCtrl = StreamController<AudioEngineSnapshot>.broadcast();
  final _doneCtrl = StreamController<void>.broadcast();
  final _nextCtrl = StreamController<void>.broadcast();
  final _errCtrl = StreamController<String>.broadcast();
  final _osCtrl = StreamController<OsMediaControlEvent>.broadcast();

  @override
  bool get playing => _playing;
  @override
  AudioProcessingState get processingState => _state;
  @override
  Duration get position => _position;
  @override
  Duration get bufferedPosition => Duration.zero;
  @override
  Duration? get duration => lastTrack?.tag.duration;
  @override
  double get speed => 1.0;
  @override
  double get volume => 1.0;
  @override
  Stream<AudioEngineSnapshot> get stateStream => _stateCtrl.stream;
  @override
  Stream<void> get trackCompletedStream => _doneCtrl.stream;
  @override
  Stream<void> get nextTrackTransitionStream => _nextCtrl.stream;
  @override
  Stream<String> get errorStream => _errCtrl.stream;
  @override
  Stream<OsMediaControlEvent> get osControlEvents => _osCtrl.stream;
  @override
  Stream<IcyMetadataEvent> get icyMetadataStream => const Stream.empty();

  @override
  Future<void> initialize({required String appTitle, String? appId}) async {}
  @override
  Future<void> setTrack(
    SaturnAudioSource source, {
    Duration initialPosition = Duration.zero,
    bool autoPlay = false,
  }) async {
    loadedTrackIds.add(source.tag.id);
    lastTrack = source;
    lastAutoPlay = autoPlay;
    _playing = autoPlay;
    _state = AudioProcessingState.ready;
    _position = initialPosition;
    _stateCtrl.add(
      AudioEngineSnapshot(
        processingState: _state,
        playing: _playing,
        position: _position,
        duration: source.tag.duration,
      ),
    );
  }

  @override
  Future<bool> setNextTrack(SaturnAudioSource? source) async => true;
  @override
  Future<void> play() async {
    _playing = true;
  }

  @override
  Future<void> pause() async {
    _playing = false;
  }

  @override
  Future<void> stop() async {
    _playing = false;
    _state = AudioProcessingState.idle;
  }

  @override
  Future<void> seek(Duration position) async {
    _position = position;
  }

  @override
  Future<void> setVolume(double volume) async {}
  @override
  Future<void> setSpeed(double speed) async {}
  @override
  Future<void> setCrossfadeSeconds(double seconds) async {}
  @override
  Future<void> setEqualizer({
    required bool enabled,
    required List<double> bandGainsDb,
  }) async {}
  @override
  Future<void> setNormalization({
    required bool enabled,
    required double targetLufs,
  }) async {}
  @override
  Future<void> setActiveTrackLoudness(double? loudnessDb) async {}
  @override
  Future<void> setBitPerfectMode(bool enabled) async {}
  @override
  Future<void> setExclusiveMode(bool enabled) async {}
  @override
  Future<List<AudioOutputDevice>> listOutputDevices() async => const [];
  @override
  Future<void> setOutputDevice(String? deviceId) async {}
  @override
  bool get isExclusiveActive => false;
  @override
  void setVisualizerActive(bool active) {}

  @override
  List<double> getVisualizerBands({int bandCount = 32}) =>
      List<double>.filled(bandCount, 0.0);
  @override
  Future<void> setIgnoreInterruptions(bool ignore) async {}

  void simulateMidStreamError(String message) {
    _playing = false;
    _state = AudioProcessingState.error;
    _stateCtrl.add(
      AudioEngineSnapshot(
        processingState: _state,
        playing: false,
        position: _position,
        duration: lastTrack?.tag.duration,
      ),
    );
    _errCtrl.add(message);
  }

  @override
  Future<void> updateOsMediaMetadata({
    required String title,
    String? artist,
    String? album,
    String? artUrl,
    Duration? duration,
  }) async {}
  @override
  Future<void> updateOsPlaybackState({
    required bool playing,
    required Duration position,
    bool isRemote = false,
    bool buffering = false,
  }) async {}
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
  Future<void> dispose() async {
    await _stateCtrl.close();
    await _doneCtrl.close();
    await _nextCtrl.close();
    await _errCtrl.close();
    await _osCtrl.close();
  }
}

void main() {
  group('SaturnAudioCoreFfi (Rust native engine)', () {
    test('loads native libsaturn_audio_core.so on Linux', () {
      if (!Platform.isLinux) return;
      final ffi = SaturnAudioCoreFfi.tryLoad();
      expect(ffi, isNotNull);
    });

    test('native Rust Blowfish-CBC decrypts 2048-byte stripe cleanly', () {
      if (!Platform.isLinux) return;
      final ffi = SaturnAudioCoreFfi.tryLoad()!;
      final key = Uint8List.fromList('0123456789abcdef'.codeUnits);
      final input = Uint8List.fromList(List.generate(2048, (i) => i % 251));
      final out1 = ffi.decryptBlowfishStripe(key, input);
      final out2 = ffi.decryptBlowfishStripe(key, input);
      expect(out1.length, 2048);
      expect(out1, equals(out2));
      expect(out1, isNot(equals(input)));
    });
  });

  group('SaturnPlaylistPlayer', () {
    test('a transferred position is installed with the source load', () async {
      final engine = _FakeAudioEngine();
      final resolving = Completer<SaturnAudioSource?>();
      final player = SaturnPlaylistPlayer(engine: engine, sourceResolver: (_) => resolving.future);
      await player.initialize(appTitle: 'test');
      final source = SaturnAudioSource(uri: Uri.parse('https://example.com/song.mp3'),
        tag: const MediaItem(id: '1', title: 'One'));
      final load = player.setAudioSources([source], initialPosition: const Duration(seconds: 65));
      await player.play();
      resolving.complete(source);
      await load;
      expect(engine.position, const Duration(seconds: 65));
      expect(engine.lastAutoPlay, isTrue);
      await player.dispose();
    });

    test('DRM HLS retains the native player seek path', () async {
      final engine = _FakeAudioEngine();
      final player = SaturnPlaylistPlayer(engine: engine);
      await player.initialize(appTitle: 'test');
      await player.setAudioSources([SaturnAudioSource(
        uri: Uri.parse('https://example.com/protected.m3u8'), format: 'HLS',
        drm: const StreamDrmConfiguration(licenseUrl: 'https://example.com/license'),
        tag: const MediaItem(id: 'drm', title: 'DRM'),
      )]);
      await player.play();
      await player.seek(const Duration(seconds: 40));
      expect(engine.loadedTrackIds, ['drm']);
      expect(engine.position, const Duration(seconds: 40));
      await player.dispose();
    });

    test('seeking clear HLS reopens the source at the requested offset', () async {
      final engine = _FakeAudioEngine();
      final player = SaturnPlaylistPlayer(engine: engine);
      await player.initialize(appTitle: 'test');
      await player.setAudioSources([SaturnAudioSource(
        uri: Uri.parse('https://example.com/playlist.m3u8'), format: 'HLS',
        tag: const MediaItem(id: 'hls', title: 'HLS'),
      )]);
      await player.play();
      await player.seek(const Duration(seconds: 40));
      expect(engine.loadedTrackIds, ['hls', 'hls']);
      expect(engine.position, const Duration(seconds: 40));
      expect(engine.lastAutoPlay, isTrue);
      await player.dispose();
    });

    test('restored placeholders resolve only the selected track and next deck', () async {
      final engine = _FakeAudioEngine();
      final resolved = <String>[];
      final player = SaturnPlaylistPlayer(
        engine: engine,
        sourceResolver: (item) async {
          resolved.add(item.id);
          return SaturnAudioSource(uri: Uri.parse('https://example.com/${item.id}.mp3'), tag: item);
        },
      );
      await player.initialize(appTitle: 'test');
      await player.setAudioSources(List.generate(100, (i) => SaturnAudioSource(
        uri: Uri(scheme: 'saturn-unresolved', path: '$i'),
        tag: MediaItem(id: '$i', title: '$i'),
      )), initialIndex: 17, preload: false);
      expect(resolved, isEmpty);
      expect(engine.loadedTrackIds, isEmpty);
      await player.play();
      await Future<void>.delayed(Duration.zero);
      expect(engine.lastTrack!.uri.scheme, 'https');
      expect(engine.loadedTrackIds, ['17']);
      expect(resolved, ['17', '18']);
      await player.dispose();
    });

    test('rapid selections resolve and load only the final track', () async {
      final engine = _FakeAudioEngine();
      final resolvedIds = <String>[];
      final player = SaturnPlaylistPlayer(
        engine: engine,
        sourceResolver: (item) async {
          resolvedIds.add(item.id);
          return null;
        },
      );
      await player.initialize(appTitle: 'test');
      final sources = List.generate(
        6,
        (i) => SaturnAudioSource(
          uri: Uri.parse('https://example.com/$i.flac'),
          tag: MediaItem(id: '$i', title: 'Track $i'),
        ),
      );
      await player.setAudioSources(sources, preload: false);
      final selections = <Future<void>>[];
      for (var i = 1; i < sources.length; i++) {
        selections.add(player.seek(Duration.zero, index: i, autoPlay: true));
        expect(player.currentIndex, i);
        await Future<void>.delayed(const Duration(milliseconds: 15));
      }
      await Future.wait(selections);
      expect(resolvedIds, ['5']);
      expect(engine.loadedTrackIds, ['5']);
      expect(engine.lastAutoPlay, isTrue);
      await player.dispose();
    });

    test('an older URL resolution cannot replace a newer selection', () async {
      final engine = _FakeAudioEngine();
      final pending = Completer<SaturnAudioSource?>();
      final started = Completer<void>();
      final sources = List.generate(
        3,
        (i) => SaturnAudioSource(
          uri: Uri.parse('https://example.com/$i.flac'),
          tag: MediaItem(id: '$i', title: 'Track $i'),
        ),
      );
      final player = SaturnPlaylistPlayer(
        engine: engine,
        sourceResolver: (item) async {
          if (item.id == '1') {
            started.complete();
            return pending.future;
          }
          return null;
        },
      );
      await player.initialize(appTitle: 'test');
      await player.setAudioSources(sources, preload: false);
      final oldSelection = player.seek(Duration.zero, index: 1, autoPlay: true);
      await started.future;
      await player.seek(Duration.zero, index: 2, autoPlay: true);
      pending.complete(sources[1]);
      await oldSelection;
      expect(engine.loadedTrackIds, ['2']);
      expect(player.currentIndex, 2);
      await player.dispose();
    });

    test('manages queue order, loop modes, and sources cleanly', () async {
      final player = SaturnPlaylistPlayer();
      final s1 = SaturnAudioSource(
        uri: Uri.parse('https://example.com/1.flac'),
        tag: const MediaItem(id: '1', title: 'Track 1'),
      );
      final s2 = SaturnAudioSource(
        uri: Uri.parse('https://example.com/2.flac'),
        tag: const MediaItem(id: '2', title: 'Track 2'),
      );
      final s3 = SaturnAudioSource(
        uri: Uri.parse('https://example.com/3.flac'),
        tag: const MediaItem(id: '3', title: 'Track 3'),
      );

      await player.setAudioSources([s1, s2], preload: false);
      expect(player.audioSources.length, 2);
      expect(player.currentIndex, 0);
      expect(player.audioSource?.tag.id, '1');

      await player.addAudioSources([s3]);
      expect(player.audioSources.length, 3);

      await player.moveAudioSource(2, 0);
      expect(player.audioSources.first.tag.id, '3');
      expect(player.currentIndex, 1);

      await player.setLoopMode(LoopMode.all);
      expect(player.loopMode, LoopMode.all);

      await player.removeAudioSourceAt(0);
      expect(player.audioSources.length, 2);
      expect(player.currentIndex, 0);

      await player.dispose();
    });

    test('lazy startup restore stays ready and resolves fresh source on play', () async {
      int resolveCalls = 0;
      final player = SaturnPlaylistPlayer(
        sourceResolver: (item) async {
          resolveCalls++;
          return SaturnAudioSource(
            uri: Uri.parse('https://fresh.example.com/${item.id}.flac'),
            tag: item,
          );
        },
      );
      final stale = SaturnAudioSource(
        uri: Uri.parse('https://expired.example.com/1.flac'),
        tag: const MediaItem(id: '1', title: 'Restored Track'),
      );

      await player.setAudioSources(
        [stale],
        initialIndex: 0,
        initialPosition: const Duration(seconds: 42),
        preload: false,
      );
      expect(player.processingState, AudioProcessingState.ready);
      expect(player.position, const Duration(seconds: 42));
      expect(resolveCalls, 0);

      await player.play();
      expect(resolveCalls, 1);
      expect(
        player.audioSource?.uri.toString(),
        'https://fresh.example.com/1.flac',
      );

        await player.dispose();
      },
    );

    test(
      'switching tracks with unawaited setAudioSources + play auto-starts without pausing',
      () async {
        final fake = _FakeAudioEngine();
        final completer = Completer<SaturnAudioSource?>();
        final player = SaturnPlaylistPlayer(
          engine: fake,
          sourceResolver: (_) => completer.future,
        );
        await player.initialize(appTitle: 'Saturn');

        final s1 = SaturnAudioSource(
          uri: Uri.parse('https://example.com/1.flac'),
          tag: const MediaItem(id: '1', title: 'Track 1'),
        );
        final s2 = SaturnAudioSource(
          uri: Uri.parse('https://example.com/2.flac'),
          tag: const MediaItem(id: '2', title: 'Track 2'),
        );

        // Mirrors AudioPlayerHandler._playTrackAtIndex:
        // unawaited(setAudioSources(..., preload: true)); unawaited(play());
        final loadFuture = player.setAudioSources(
          [s1, s2],
          initialIndex: 1,
          preload: true,
        );
        await player.play();

        expect(player.playing, isTrue);

        completer.complete(s2);
        await loadFuture;

        expect(fake.lastTrack?.tag.id, '2');
        expect(fake.lastAutoPlay, isTrue);
        expect(fake.playing, isTrue);
        expect(player.playing, isTrue);

        await player.dispose();
      },
    );
  });

  group('DiscordPresenceActivity', () {
    test('serializes Listening activity type and metadata', () {
      const activity = DiscordPresenceActivity(
        details: 'Song Title',
        state: 'Artist Name',
        timestamps: RPCTimestamps(start: 1000, end: 2000),
        assets: RPCAssets(largeImage: 'https://art', largeText: 'Album'),
        buttons: [RPCButton(label: 'Listen', url: 'https://saturn.kim/')],
        activityType: DiscordActivityType.listening,
      );
      final json = activity.toJson();
      expect(json['type'], 2);
      expect(json['details'], 'Song Title');
      expect(json['state'], 'Artist Name');
      expect((json['timestamps'] as Map)['start'], 1000);
      expect((json['buttons'] as List).length, 1);
    });

    test('serializes custom name override and formats placeholders', () {
      final formatted = DiscordRPCService.formatCustomTemplate(
        '{title} by {artist} ({album}) on {platform} [{app} v{version}]',
        songName: 'Russian Roulette',
        artist: 'Porter Robinson',
        album: 'SMILE! :D',
        platformName: 'Deezer',
        appName: 'Saturn',
        appVersion: '2.0.0',
      );
      expect(
        formatted,
        'Russian Roulette by Porter Robinson (SMILE! :D) on Deezer [Saturn v2.0.0]',
      );

      final activity = DiscordPresenceActivity(
        name: formatted,
        details: 'Russian Roulette',
        state: 'Porter Robinson',
        statusDisplayType: DiscordRPCService.statusDisplayTypeFromSetting(
          'custom',
        ),
      );
      final json = activity.toJson();
      expect(json['status_display_type'], 0);
      expect(json['name'], formatted);
    });

    test(
      'setAudioSources does not block on slow next-track resolution',
      () async {
        final fake = _FakeAudioEngine();
        final slowNextCompleter = Completer<SaturnAudioSource?>();
        final player = SaturnPlaylistPlayer(
          engine: fake,
          sourceResolver: (item) async {
            if (item.id == 'track-2') {
              return slowNextCompleter.future;
            }
            return SaturnAudioSource(
              uri: Uri.parse('https://example.com/${item.id}.flac'),
              tag: item,
            );
          },
        );
        await player.initialize(appTitle: 'Saturn Test');

        final sources = [
          SaturnAudioSource(
            uri: Uri.parse('https://example.com/track-1.flac'),
            tag: const MediaItem(
              id: 'track-1',
              title: 'Track 1',
              duration: Duration(seconds: 180),
            ),
          ),
          SaturnAudioSource(
            uri: Uri.parse('https://example.com/track-2.flac'),
            tag: const MediaItem(
              id: 'track-2',
              title: 'Track 2',
              duration: Duration(seconds: 200),
            ),
          ),
        ];

        // Must complete immediately without waiting for slowNextCompleter!
        await player
            .setAudioSources(sources, initialIndex: 0)
            .timeout(const Duration(seconds: 1));
        expect(player.processingState, AudioProcessingState.ready);
        expect(fake.lastTrack?.tag.id, 'track-1');

        slowNextCompleter.complete(sources[1]);
        await player.dispose();
      },
    );

    test(
      'mid-stream HTTP error transparently recovers instead of pausing',
      () async {
        final fake = _FakeAudioEngine();
        var resolveCount = 0;
        final player = SaturnPlaylistPlayer(
          engine: fake,
          sourceResolver: (item) async {
            resolveCount++;
            return SaturnAudioSource(
              uri: Uri.parse('https://example.com/${item.id}?v=$resolveCount'),
              tag: item,
            );
          },
        );
        await player.initialize(appTitle: 'Saturn Test');

        final src = SaturnAudioSource(
          uri: Uri.parse('https://example.com/track-1.flac'),
          tag: const MediaItem(
            id: 'track-1',
            title: 'Track 1',
            duration: Duration(seconds: 180),
          ),
        );

        await player.setAudioSources([src], initialIndex: 0);
        await player.play();
        await fake.seek(const Duration(seconds: 42));

        // Simulate Rust emitting snapshot(error, playing=false) followed by errorStream
        fake.simulateMidStreamError('Stream connection expired');
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(resolveCount, greaterThanOrEqualTo(2));
        expect(fake.playing, isTrue);
        expect(fake.lastAutoPlay, isTrue);
        expect(fake.position, const Duration(seconds: 42));
        await player.dispose();
      },
    );
  });
}
