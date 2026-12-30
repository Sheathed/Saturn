import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:saturn/api/definitions.dart';
import 'package:saturn/lyrics/providers/genius.dart';
import 'package:saturn/lyrics/providers/genius_cloudflare.dart';

void main() {
  group('GeniusLyricsProvider', () {
    final provider = GeniusLyricsProvider();

    test(
      'strips data-exclude-from-selection headers and translation dropdowns on non-English lyrics',
      () {
        const html = '''
<html>
  <body>
    <div data-lyrics-container="true">
      <div data-exclude-from-selection="true" class="LyricsHeader__Container-sc-123">
        <div>3 Contributors</div>
        <div class="TranslationsDropdown__Menu-sc-456">
          <span>Translations</span>
          <a href="https://genius.com/Genius-spanish-translations-ninajirachi-and-porter-robinson-wannacry-traduccion-al-espanol-lyrics">Español</a>
          <a href="https://genius.com/Genius-brasil-traducoes-ninajirachi-and-porter-robinson-wannacry-traducao-em-portugues-lyrics">Português</a>
          <a href="https://genius.com/Genius-polska-tlumaczenia-ninajirachi-and-porter-robinson-wannacry-polskie-tlumaczenie-lyrics">Polski</a>
        </div>
        <h2>Ninajirachi &amp; Porter Robinson - WannaCry (Русский перевод) Lyrics</h2>
      </div>
      [Перевод песни Ninajirachi &amp; Porter Robinson — «WannaCry»]<br><br>
      [Куплет 1: Ninajirachi]<br>
      Я побывала везде, прошла через каждую незащищённую дверь<br>
      Ты узнаешь, что я была там, ты увидишь знаки на стене
      <div class="InreadAd__Container-sc-789">You might also like</div>
    </div>
  </body>
</html>
''';

        final lyrics = provider.parseLyricsForTest(html);
        expect(lyrics.errorMessage, isNull);
        expect(lyrics.unsyncedLyrics, isNotNull);
        expect(lyrics.unsyncedLyrics, isNot(contains('Español')));
        expect(lyrics.unsyncedLyrics, isNot(contains('Português')));
        expect(lyrics.unsyncedLyrics, isNot(contains('Polski')));
        expect(lyrics.unsyncedLyrics, isNot(contains('Contributors')));
        expect(lyrics.unsyncedLyrics, isNot(contains('WannaCry (Русский перевод) Lyrics')));
        expect(lyrics.unsyncedLyrics, isNot(contains('You might also like')));
        expect(
          lyrics.unsyncedLyrics,
          startsWith('[Перевод песни Ninajirachi & Porter Robinson — «WannaCry»]'),
        );
        expect(lyrics.unsyncedLyrics, contains('[Куплет 1: Ninajirachi]'));
        expect(
          lyrics.unsyncedLyrics,
          contains('Я побывала везде, прошла через каждую незащищённую дверь'),
        );

        final track = Track(
          id: '1',
          title: 'WannaCry',
          artists: [Artist(id: 'a1', name: 'Ninajirachi')],
        );
        final translations = provider.parseTranslationLinksForTest(
          html,
          track,
          'https://genius.com/Genius-russian-translations-ninajirachi-and-porter-robinson-wannacry-lyrics',
        );
        expect(translations.length, 3);
        expect(
          translations.map((c) => c.language).toSet(),
          containsAll(['Spanish', 'Portuguese', 'Polish']),
        );
      },
    );

    test(
      'falls back to text-level header stripping when Genius omits exclude attributes',
      () {
        const html =
            '<html><body><div data-lyrics-container="true">'
            '<div>5 Contributors</div>'
            '<div>Translations</div>'
            '<div>Español</div>'
            '<div>Português</div>'
            '<div>Polski</div>'
            '<div>Ninajirachi &amp; Porter Robinson - WannaCry (Русский перевод) Lyrics</div>'
            '<div>[Куплет 1: Ninajirachi]</div>'
            '<div>Я побывала везде</div>'
            '<div>You might also like</div>'
            '<div>12Embed</div>'
            '</div></body></html>';

        final lyrics = provider.parseLyricsForTest(html);
        expect(lyrics.errorMessage, isNull);
        expect(
          lyrics.unsyncedLyrics,
          '[Куплет 1: Ninajirachi]\nЯ побывала везде',
        );
      },
    );

    test(
      'preserves untitled first verses and language words inside actual lyrics',
      () {
        const html =
            '<html><body><div data-lyrics-container="true">'
            '<div data-exclude-from-selection="true">'
            '<div>10 Contributors</div>'
            '<div>Some Song Lyrics</div>'
            '</div>'
            'First line without a bracketed heading<br>'
            'Español<br><br>'
            '[Chorus]<br>'
            'Chorus line here'
            '</div></body></html>';

        final lyrics = provider.parseLyricsForTest(html);
        expect(lyrics.errorMessage, isNull);
        expect(
          lyrics.unsyncedLyrics,
          'First line without a bracketed heading\nEspañol\n\n[Chorus]\nChorus line here',
        );
      },
    );
  });

  group('GeniusCloudflare', () {
    test('detects Cloudflare challenges via header and error body markers', () {
      expect(
        GeniusCloudflare.isChallengeForTest(
          http.Response(
            '<html><body>ok</body></html>',
            403,
            headers: {'cf-mitigated': 'challenge'},
          ),
        ),
        isTrue,
      );
      expect(
        GeniusCloudflare.isChallengeForTest(
          http.Response('<html><script>window._cf_chl_opt={};</script></html>', 403),
        ),
        isTrue,
      );
      expect(
        GeniusCloudflare.isChallengeForTest(
          http.Response('<title>Attention Required! | Cloudflare</title>', 403),
        ),
        isTrue,
      );
      expect(
        GeniusCloudflare.isChallengeForTest(
          http.Response(
            '<html><script>challenge-platform</script></html>',
            200,
          ),
        ),
        isFalse,
      );
      expect(
        GeniusCloudflare.isChallengeForTest(http.Response('Not Found', 404)),
        isFalse,
      );
    });

    test('decodes JS string results across platform encodings', () {
      expect(GeniusCloudflare.decodeJsStringForTest('"clear"'), 'clear');
      expect(GeniusCloudflare.decodeJsStringForTest('clear'), 'clear');
      expect(GeniusCloudflare.decodeJsStringForTest('null'), isNull);
      expect(GeniusCloudflare.decodeJsStringForTest('undefined'), isNull);
      expect(
        GeniusCloudflare.decodeJsStringForTest(r'"{\"meta\":{\"status\":200}}"'),
        '{"meta":{"status":200}}',
      );
    });
  });
}
