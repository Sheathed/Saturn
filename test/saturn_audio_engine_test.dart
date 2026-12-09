import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:saturn/service/audio_engine/saturn_audio_core_ffi.dart';
import 'package:saturn/service/audio_engine/saturn_playlist_player.dart';
import 'package:saturn/service/saturn_audio_models.dart';
import 'package:saturn/service/discord_presence/saturn_discord_presence.dart';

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
      final out1 = ffi.decryptDeezerChunk(key, input);
      final out2 = ffi.decryptDeezerChunk(key, input);
      expect(out1.length, 2048);
      expect(out1, equals(out2));
      expect(out1, isNot(equals(input)));
    });
  });

  group('SaturnPlaylistPlayer', () {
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
    });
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
  });
}
