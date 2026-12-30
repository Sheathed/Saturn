import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:metatagger/metatagger.dart';
import 'package:saturn/api/definitions.dart';
import 'package:saturn/api/download_isolate.dart';
import 'package:saturn/platform/download_metadata.dart';
import 'package:saturn/settings.dart';

PlatformDownloadMetadata _metadata() => PlatformDownloadMetadata(
  track: Track(id: '1', title: 'Song'),
  title: 'Song',
  album: 'Album',
  artists: const ['Artist'],
);

Lyrics _translatedWordSyncedLyrics() => Lyrics(
  unsyncedLyrics: 'こんにちは\n世界',
  unsyncedTranslatedLyrics: 'Hello\nWorld',
  syncedLyrics: [
    SynchronizedLyric(
      offset: const Duration(seconds: 1, milliseconds: 230),
      text: 'こんにちは',
      translatedText: 'Hello',
      words: [
        LyricWord(
          offset: const Duration(seconds: 1, milliseconds: 230),
          duration: const Duration(milliseconds: 500),
          text: 'こん',
        ),
        LyricWord(
          offset: const Duration(seconds: 1, milliseconds: 730),
          duration: const Duration(milliseconds: 500),
          text: 'にちは',
        ),
      ],
    ),
    SynchronizedLyric(
      offset: const Duration(seconds: 5),
      text: '...',
    ),
    SynchronizedLyric(
      offset: const Duration(seconds: 8, milliseconds: 500),
      text: '世界',
      translatedText: 'World',
    ),
  ],
);

void main() {
  group('resolveDownloadLyricsTranslationMode', () {
    test('returns none when download setting is none', () {
      expect(
        resolveDownloadLyricsTranslationMode({
          'downloadLyricsTranslationMode': DownloadLyricsTranslationMode.none,
          'lyricsTranslationVisibility': {'provider:netease': true},
        }, 'netease'),
        DownloadLyricsTranslationMode.none,
      );
    });

    test('defaults provider preference to enabled when unset', () {
      expect(
        resolveDownloadLyricsTranslationMode({
          'downloadLyricsTranslationMode':
              DownloadLyricsTranslationMode.newline,
          'lyricsTranslationVisibility': <String, bool>{},
        }, 'netease'),
        DownloadLyricsTranslationMode.newline,
      );
    });

    test('respects disabled provider preference for external providers', () {
      expect(
        resolveDownloadLyricsTranslationMode({
          'downloadLyricsTranslationMode':
              DownloadLyricsTranslationMode.newline,
          'lyricsTranslationVisibility': {'provider:netease': false},
        }, 'netease'),
        DownloadLyricsTranslationMode.none,
      );
    });

    test('respects disabled provider preference for platform sources', () {
      expect(
        resolveDownloadLyricsTranslationMode({
          'downloadLyricsTranslationMode':
              DownloadLyricsTranslationMode.translationOnly,
          'lyricsTranslationVisibility': {'platform:youtube_music': false},
        }, 'platform:youtube_music'),
        DownloadLyricsTranslationMode.none,
      );
    });
  });

  group('generateDownloadLrc', () {
    test('keeps enhanced word timing when translation mode is none', () {
      final lrc = generateDownloadLrc(
        _metadata(),
        _translatedWordSyncedLyrics(),
        enhanced: true,
        translationMode: DownloadLyricsTranslationMode.none,
      );
      expect(lrc, contains('[00:01.23]<00:01.23>こん<00:01.73>にちは<00:02.23>'));
      expect(lrc, isNot(contains('Hello')));
    });

    test('newline mode strips word sync and emits line-synced translation', () {
      final lrc = generateDownloadLrc(
        _metadata(),
        _translatedWordSyncedLyrics(),
        enhanced: true,
        translationMode: DownloadLyricsTranslationMode.newline,
      );
      expect(lrc, isNot(contains('<00:01.23>')));
      expect(
        lrc,
        contains(
          '[00:01.23]こんにちは\n'
          '[00:01.23]Hello\n'
          '[00:05.00]...\n'
          '[00:08.50]世界\n'
          '[00:08.50]World\n',
        ),
      );
    });

    test(
      'translation_only mode strips word sync and falls back when untranslated',
      () {
        final lrc = generateDownloadLrc(
          _metadata(),
          _translatedWordSyncedLyrics(),
          enhanced: true,
          translationMode: DownloadLyricsTranslationMode.translationOnly,
        );
        expect(lrc, isNot(contains('<00:01.23>')));
        expect(lrc, isNot(contains('こんにちは')));
        expect(
          lrc,
          contains(
            '[00:01.23]Hello\n'
            '[00:05.00]...\n'
            '[00:08.50]World\n',
          ),
        );
      },
    );

    test(
      'keeps enhanced word sync when lyrics have no translations at all',
      () {
        final untranslated = Lyrics(
          syncedLyrics: [
            SynchronizedLyric(
              offset: const Duration(seconds: 1),
              text: 'Hello',
              words: [
                LyricWord(
                  offset: const Duration(seconds: 1),
                  duration: const Duration(milliseconds: 500),
                  text: 'Hello',
                ),
              ],
            ),
          ],
        );
        final lrc = generateDownloadLrc(
          _metadata(),
          untranslated,
          enhanced: true,
          translationMode: DownloadLyricsTranslationMode.newline,
        );
        expect(lrc, contains('[00:01.00]<00:01.00>Hello<00:01.50>'));
      },
    );
  });

  group('formatDownloadUnsyncedLyrics', () {
    test('formats newline and translation_only modes', () {
      final lyrics = _translatedWordSyncedLyrics();
      expect(
        formatDownloadUnsyncedLyrics(
          lyrics,
          translationMode: DownloadLyricsTranslationMode.none,
        ),
        'こんにちは\n世界',
      );
      expect(
        formatDownloadUnsyncedLyrics(
          lyrics,
          translationMode: DownloadLyricsTranslationMode.translationOnly,
        ),
        'Hello\nWorld',
      );
      expect(
        formatDownloadUnsyncedLyrics(
          lyrics,
          translationMode: DownloadLyricsTranslationMode.newline,
        ),
        'こんにちは\nHello\n...\n世界\nWorld',
      );
    });

    test('falls back to syncedLyrics when unsyncedLyrics is missing', () {
      final syncedOnly = Lyrics(
        syncedLyrics: [
          SynchronizedLyric(
            offset: const Duration(seconds: 1),
            text: 'First line',
          ),
          SynchronizedLyric(offset: const Duration(seconds: 3), text: ''),
          SynchronizedLyric(
            offset: const Duration(seconds: 5),
            text: 'Second line',
          ),
        ],
      );
      expect(
        formatDownloadUnsyncedLyrics(
          syncedOnly,
          translationMode: DownloadLyricsTranslationMode.none,
        ),
        'First line\nSecond line',
      );
    });
  });

  group('embedMp3UnsyncedLyricsBytes', () {
    test('embeds standard ID3v2.4 USLT frame while preserving tags and audio', () async {
      // Minimal MP3 frame sync payload.
      final rawAudio = Uint8List.fromList([0xFF, 0xFB, 0x90, 0x00, 0x11, 0x22]);
      final tagged = await MetaTagger().writeTagsToBytes(rawAudio, [
        MetadataTag.text(CommonTags.title, 'Track Title'),
        MetadataTag.text(CommonTags.date, '2024-05-17'),
      ]);

      final withLyrics = embedMp3UnsyncedLyricsBytes(
        tagged,
        'Line one\nLine two',
      );

      // Verify ID3v2.4 header and synchsafe size.
      expect(ascii.decode(withLyrics.sublist(0, 3)), 'ID3');
      expect(withLyrics[3], 4);
      final bodySize =
          ((withLyrics[6] & 0x7F) << 21) |
          ((withLyrics[7] & 0x7F) << 14) |
          ((withLyrics[8] & 0x7F) << 7) |
          (withLyrics[9] & 0x7F);
      // Audio bytes are preserved intact right after the ID3 tag.
      expect(withLyrics.sublist(10 + bodySize), rawAudio);

      // Parse frames and verify TIT2, TDRC, and USLT are all present.
      final frameIds = <String>[];
      Uint8List? usltPayload;
      var cursor = 10;
      while (cursor + 10 <= 10 + bodySize && withLyrics[cursor] != 0) {
        final id = ascii.decode(withLyrics.sublist(cursor, cursor + 4));
        final size =
            ((withLyrics[cursor + 4] & 0x7F) << 21) |
            ((withLyrics[cursor + 5] & 0x7F) << 14) |
            ((withLyrics[cursor + 6] & 0x7F) << 7) |
            (withLyrics[cursor + 7] & 0x7F);
        frameIds.add(id);
        if (id == 'USLT') {
          usltPayload = withLyrics.sublist(cursor + 10, cursor + 10 + size);
        }
        cursor += 10 + size;
      }

      expect(frameIds, containsAll(['TIT2', 'TDRC', 'USLT']));
      expect(usltPayload, isNotNull);
      expect(usltPayload![0], 0x03); // UTF-8
      expect(ascii.decode(usltPayload.sublist(1, 4)), 'xxx');
      expect(usltPayload[4], 0x00); // Empty descriptor
      expect(utf8.decode(usltPayload.sublist(5)), 'Line one\nLine two');
    });
  });

  group('PlatformDownloadMetadata.fromTrack releaseDate', () {
    test('prefers valid override and ignores 0000-00-00 placeholders', () {
      final track = Track(
        id: '1',
        title: 'Song',
        album: Album(id: 'a1', title: 'Album', releaseDate: '0000-00-00'),
      );
      expect(
        PlatformDownloadMetadata.fromTrack(track).releaseDate,
        isNull,
      );
      expect(
        PlatformDownloadMetadata.fromTrack(
          track,
          releaseDate: '2023-11-04',
        ).releaseDate,
        '2023-11-04',
      );
    });
  });
}
