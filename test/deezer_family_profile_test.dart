import 'package:flutter_test/flutter_test.dart';
import 'package:saturn/platform/deezer/deezer_api.dart';

void main() {
  group('DeezerFamilyProfile parsing', () {
    test(
      'filters independent accounts when onlySwitchable is true and trims names',
      () {
        final rawResults = [
          {
            'USER_ID': '1001',
            'BLOG_NAME': 'Admin User',
            'USER_PICTURE': '0123456789abcdef0123456789abcdef',
            'IS_KID': false,
            'PARENT_ID': null,
            'EXTRA_FAMILY': {'IS_LOGGABLE_AS': true, 'CAPTION': 'Admin'},
          },
          {
            'USER_ID': '1002',
            'BLOG_NAME': 'Member One ',
            'USER_PICTURE': '',
            'IS_KID': false,
            'PARENT_ID': 1001,
            'EXTRA_FAMILY': {'IS_LOGGABLE_AS': true, 'CAPTION': ''},
          },
          {
            'USER_ID': '1003',
            'BLOG_NAME': 'Kid Profile',
            'USER_PICTURE': '',
            'IS_KID': true,
            'PARENT_ID': 1001,
            'EXTRA_FAMILY': {'IS_LOGGABLE_AS': true, 'CAPTION': ''},
          },
          {
            'USER_ID': '1004',
            'BLOG_NAME': 'Independent Member',
            'USER_PICTURE': 'abcdef0123456789abcdef0123456789',
            'IS_KID': false,
            'PARENT_ID': 1001,
            'EXTRA_FAMILY': {
              'IS_LOGGABLE_AS': false,
              'CAPTION': 'Independent account',
            },
          },
        ];

        final switchable = DeezerAPI.parseFamilyProfiles(rawResults);
        expect(switchable.map((p) => p.id), ['1001', '1002', '1003']);
        expect(switchable[0].isAdmin, isTrue);
        expect(switchable[0].avatarUrl, contains('/images/user/0123456789abcdef0123456789abcdef/'));
        expect(switchable[1].name, 'Member One');
        expect(switchable[1].avatarUrl, isNull);
        expect(switchable[1].isAdmin, isFalse);
        expect(switchable[2].isKid, isTrue);

        final allProfiles = DeezerAPI.parseFamilyProfiles(
          rawResults,
          onlySwitchable: false,
        );
        expect(allProfiles.length, 4);
        expect(allProfiles.last.isLoggableAs, isFalse);
      },
    );
  });

  group('DeezerAPI.extractCookieFromSetCookieHeader', () {
    test('extracts sid and arl from comma-joined Set-Cookie headers with dates', () {
      const header =
          'sid=fr1234567890abcdef; path=/; domain=.deezer.com; HttpOnly, '
          'dzr_uniq_id=dzr_uniq_id_fr000; expires=Thu, 16-Dec-2027 21:16:00 GMT; path=/; domain=.deezer.com, '
          'arl=new_arl_token_value_12345; expires=Mon, 14-Jun-2027 21:16:00 GMT; path=/; domain=.deezer.com; secure; HttpOnly, '
          'account_id=1002; path=/';

      expect(
        DeezerAPI.extractCookieFromSetCookieHeader(header, 'sid'),
        'fr1234567890abcdef',
      );
      expect(
        DeezerAPI.extractCookieFromSetCookieHeader(header, 'arl'),
        'new_arl_token_value_12345',
      );
      expect(
        DeezerAPI.extractCookieFromSetCookieHeader(header, 'missing'),
        isNull,
      );
    });

    test('ignores deleted cookies and prefers subsequent non-deleted value', () {
      const header =
          'arl=deleted; expires=Thu, 01-Jan-1970 00:00:01 GMT; path=/, '
          'arl=fresh_arl_value; path=/; HttpOnly';

      expect(
        DeezerAPI.extractCookieFromSetCookieHeader(header, 'arl'),
        'fresh_arl_value',
      );
    });
  });
}
