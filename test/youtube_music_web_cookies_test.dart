import 'package:flutter_test/flutter_test.dart';
import 'package:saturn/platform/youtube_music/youtube_music_auth.dart';
import 'package:saturn/platform/youtube_music/youtube_music_web_cookies.dart';

void main() {
  group('YouTubeMusicWebCookies', () {
    test('parses ytmusicapi JSON with capitalized Cookie and headers', () {
      const browserJson = '''
{
  "Accept": "*/*",
  "Cookie": "SID=abc; SAPISID=xyz/123; __Secure-3PAPISID=xyz/123",
  "X-Goog-Visitor-Id": "CgtVisitor123"
}
''';
      final sanitized = YouTubeMusicWebCookies.sanitizeHeader(browserJson);
      expect(sanitized, 'SID=abc; SAPISID=xyz/123; __Secure-3PAPISID=xyz/123');
      expect(hasMusicSessionCookie(sanitized), isTrue);
      expect(
        YouTubeMusicWebCookies.extractVisitorData(browserJson),
        'CgtVisitor123',
      );
    });

    test('parses curl -H Cookie header and multi-line DevTools headers', () {
      const curl =
          "curl 'https://music.youtube.com/youtubei/v1/browse' -H 'Cookie: SAPISID=tok1; __Secure-3PSID=sid1'";
      expect(
        YouTubeMusicWebCookies.sanitizeHeader(curl),
        'SAPISID=tok1; __Secure-3PSID=sid1',
      );

      const rawHeaders = '''
Accept: */*
Cookie: SAPISID=tok2; SID=sid2
X-Goog-Visitor-Id: CgtHeaderVis
''';
      expect(
        YouTubeMusicWebCookies.sanitizeHeader(rawHeaders),
        'SAPISID=tok2; SID=sid2',
      );
      expect(
        YouTubeMusicWebCookies.extractVisitorData(rawHeaders),
        'CgtHeaderVis',
      );
    });

    test('parses Metrolist export with or without spaces around =', () {
      const metrolist = '''
***INNERTUBE COOKIE***=SAPISID=metro1; __Secure-3PAPISID=metro1
***VISITOR DATA***=CgtMetroVis
''';
      expect(
        YouTubeMusicWebCookies.sanitizeHeader(metrolist),
        'SAPISID=metro1; __Secure-3PAPISID=metro1',
      );
      expect(
        YouTubeMusicWebCookies.extractVisitorData(metrolist),
        'CgtMetroVis',
      );
    });

    test('wraps bare SAPISID token value', () {
      final sanitized = YouTubeMusicWebCookies.sanitizeHeader('rawTokenValue');
      expect(
        sanitized,
        'SAPISID=rawTokenValue; __Secure-3PAPISID=rawTokenValue',
      );
      expect(hasMusicSessionCookie(sanitized), isTrue);
    });
  });
}
