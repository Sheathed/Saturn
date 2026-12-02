import 'package:flutter_test/flutter_test.dart';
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
  });
}
