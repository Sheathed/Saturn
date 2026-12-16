import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:rxdart/rxdart.dart';
import 'package:saturn/api/definitions.dart';
import 'package:saturn/service/audio_engine/saturn_playlist_player.dart';
import 'package:saturn/service/audio_service.dart';
import 'package:saturn/service/saturn_connect_service.dart';
import 'package:saturn/settings.dart';

class _Player implements SaturnPlaylistPlayer {
  @override
  bool get playing => false;
  @override
  Stream<bool> get playingStream => const Stream.empty();
  @override
  Stream<Duration?> get durationStream => const Stream.empty();
  @override
  Stream<double> get volumeStream => const Stream.empty();
  @override
  double get volume => 0.2;
  @override
  Duration get position => Duration.zero;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Handler implements AudioPlayerHandler {
  @override
  final player = _Player();
  @override
  final playbackState = BehaviorSubject<PlaybackState>.seeded(PlaybackState());
  @override
  final queue = BehaviorSubject<List<MediaItem>>.seeded([]);
  @override
  final mediaItem = BehaviorSubject<MediaItem?>.seeded(null);
  @override
  QueueSource? get queueSource => null;
  @override
  Duration? get effectiveDuration => null;

  List<Track>? lastRestoredTracks;
  QueueSource? lastRestoredSource;
  MediaItem? lastRemoteItem;

  @override
  Future<void> restoreQueueFromTrackList(
    List<Track> tracks,
    int index,
    QueueSource trackQueueSource, {
    Duration position = Duration.zero,
  }) async {
    lastRestoredTracks = tracks;
    lastRestoredSource = trackQueueSource;
    queue.add(tracks.map((t) => t.toMediaItem()).toList());
  }

  @override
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
    lastRemoteItem = currentItem;
    if (currentItem != null) {
      mediaItem.add(currentItem);
    }
    playbackState.add(
      playbackState.value.copyWith(
        playing: playing,
        processingState: buffering
            ? AudioProcessingState.buffering
            : AudioProcessingState.ready,
        updatePosition: position,
        speed: speed,
        queueIndex: queueIndex,
      ),
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'remote buffering cannot claim the controller or flicker output selection',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final socketReady = Completer<WebSocket>();
      final messages = <Map<String, dynamic>>[];
      server.listen((request) async {
        final ws = await WebSocketTransformer.upgrade(request);
        socketReady.complete(ws);
        var sentHello = false;
        ws.listen((raw) {
          final message = jsonDecode(raw as String) as Map<String, dynamic>;
          messages.add(message);
          if (!sentHello && message['type'] == 'clock_sync') {
            sentHello = true;
            ws.add(
              jsonEncode({
                'type': 'hello',
                'devices': [
                  {
                    'id': 'output',
                    'name': 'Output',
                    'online': true,
                    'canPlayAudio': true,
                  },
                ],
                'playback': {
                  'activeDeviceId': 'output',
                  'playing': true,
                  'volume': 0.8,
                },
              }),
            );
          }
        });
      });
      settings = Settings.fromJson({
        'connectServerUrl': 'http://127.0.0.1:${server.port}',
        'connectDeviceToken': 'test',
        'connectDeviceId': 'controller',
        'connectSyncSettings': false,
        'connectSyncHistory': false,
        'connectSyncPlaylists': false,
      })..preventSave = true;
      final handler = _Handler();
      GetIt.I.registerSingleton<AudioPlayerHandler>(handler);
      final connect = SaturnConnectService.instance;
      Future<void> waitFor(bool Function() predicate) async {
        if (predicate()) return;
        final ready = Completer<void>();
        void listener() {
          if (predicate() && !ready.isCompleted) ready.complete();
        }

        connect.addListener(listener);
        try {
          await ready.future.timeout(const Duration(seconds: 3));
        } finally {
          connect.removeListener(listener);
        }
        await Future<void>.delayed(Duration.zero);
      }

      addTearDown(() async {
        settings.connectDeviceToken = null;
        await connect.signOut();
        await server.close(force: true);
        await GetIt.I.reset();
        await handler.playbackState.close();
        await handler.queue.close();
        await handler.mediaItem.close();
      });
      connect.initialize();
      final ws = await socketReady.future;
      await waitFor(() => connect.isControllingRemoteDevice);
      expect(connect.isRemoteOutputSelected, isTrue);
      for (final buffering in [true, false, true, false]) {
        ws.add(
          jsonEncode({
            'type': 'playback_state',
            'playback': {
              'activeDeviceId': 'output',
              'playing': true,
              'buffering': buffering,
              'volume': 0.8,
              'serverTimestampMs': DateTime.now().millisecondsSinceEpoch,
            },
          }),
        );
        await waitFor(() => connect.remotePlayback.buffering == buffering);
        expect(connect.isControllingRemoteDevice, isTrue);
        expect(connect.isRemoteOutputSelected, isTrue);
        expect(connect.isConnected, isTrue);
        expect(connect.remotePlayback.volume, 0.8);
      }
      connect.optimisticRemotePlayback(playing: false);
      expect(connect.isRemotePauseStale, isFalse);
      expect(connect.isControllingRemoteDevice, isTrue);
      expect(connect.isRemoteOutputSelected, isTrue);
      await Future<void>.delayed(Duration.zero);
      expect(messages.where((m) => m['type'] == 'playback_update'), isEmpty);

      // Radio queue_state replaces the old queue with the singular radio item
      // and live radio metadata updates propagate updated title & album art.
      ws.add(
        jsonEncode({
          'type': 'queue_state',
          'queue': {
            'queueRev': 2,
            'currentIndex': 0,
            'queueSource': {
              'id': 'neurokaraoke',
              'text': 'Neuro Karaoke',
              'source': 'radio',
            },
            'items': [
              {
                'id': 'radio:neurokaraoke',
                'platformId': 'neurokaraoke',
                'title': 'Song A',
                'artist': 'Neuro Karaoke',
                'artUrl': 'https://cdn.example.com/song-a.jpg',
              },
            ],
          },
        }),
      );
      await handler.queue
          .firstWhere((q) => q.isNotEmpty)
          .timeout(const Duration(seconds: 3));
      expect(handler.lastRestoredTracks, hasLength(1));
      expect(handler.lastRestoredTracks!.first.id, 'radio:neurokaraoke');
      expect(handler.lastRestoredSource?.source, 'radio');

      ws.add(
        jsonEncode({
          'type': 'playback_state',
          'playback': {
            'activeDeviceId': 'output',
            'playing': true,
            'buffering': false,
            'queueRev': 3,
            'currentIndex': 0,
            'volume': 0.8,
            'serverTimestampMs': DateTime.now().millisecondsSinceEpoch,
            'currentTrack': {
              'id': 'radio:neurokaraoke',
              'platformId': 'neurokaraoke',
              'title': 'Song B',
              'artist': 'Neuro Karaoke',
              'artUrl': 'https://cdn.example.com/song-b.jpg',
            },
          },
        }),
      );
      await waitFor(() => handler.lastRemoteItem?.title == 'Song B');
      expect(handler.lastRemoteItem?.extras?['isRadio'], isTrue);
      expect(
        handler.lastRemoteItem?.artUri?.toString(),
        'https://cdn.example.com/song-b.jpg',
      );
    },
  );
}
