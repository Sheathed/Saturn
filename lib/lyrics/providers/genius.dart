import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:http/http.dart' as http;
import '../../api/definitions.dart';
import '../../translations.i18n.dart';
import '../lyrics_provider.dart';
import 'genius_cloudflare.dart';

const _lyricsBlockElements = {'div', 'p', 'li', 'section', 'h1', 'h2', 'h3'};

String _lyricsNodeText(dom.Node node) {
  if (node is dom.Text) return node.data;
  if (node is dom.Element && node.localName == 'br') return '\n';

  final text = node.nodes.map(_lyricsNodeText).join();
  if (node is dom.Element &&
      _lyricsBlockElements.contains(node.localName) &&
      text.trim().isNotEmpty) {
    final separator = node.localName == 'p' || node.localName == 'section'
        ? '\n\n'
        : '\n';
    return '$text$separator';
  }
  return text;
}

String _normalizeLyrics(String lyrics) {
  final lines = lyrics
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .replaceAll('\u00a0', ' ')
      .split('\n')
      .map((line) => line.replaceAll(RegExp(r'[\t ]+'), ' ').trim())
      .toList();

  final normalized = <String>[];
  var previousWasBlank = false;
  for (final line in lines) {
    final isBlank = line.isEmpty;
    if (isBlank && (normalized.isEmpty || previousWasBlank)) continue;
    normalized.add(line);
    previousWasBlank = isBlank;
  }
  return normalized.join('\n').trim();
}

class GeniusLyricsProvider extends LyricsProvider {
  @override
  String get id => 'genius';

  @override
  String get name => 'Genius';

  @override
  Future<Lyrics> getLyrics(Track track, {String? searchTerms}) async {
    final title = track.title ?? '';
    final artistStr = track.artistString ?? '';

    final query = searchTerms?.trim().isNotEmpty == true
        ? searchTerms!.trim()
        : '$title $artistStr'.trim();
    if (query.isEmpty) {
      return Lyrics(errorMessage: 'Empty query');
    }

    final searchUri = Uri.parse(
      'https://genius.com/api/search/multi?per_page=5&q=${Uri.encodeComponent(query)}',
    );
    try {
      final searchResponse = await _getWithChallengeRecovery(searchUri);

      if (searchResponse.statusCode != 200) {
        if (_isCloudflareChallenge(searchResponse)) {
          return Lyrics(
            errorMessage:
                'Genius Cloudflare verification could not be completed.'.i18n,
          );
        }
        return Lyrics(
          errorMessage: 'Genius search failed: ${searchResponse.statusCode}',
        );
      }

      final data = jsonDecode(searchResponse.body);
      final sections = data['response']['sections'] as List<dynamic>?;
      if (sections == null) return Lyrics(errorMessage: 'No results');

      final songSection = sections.firstWhere(
        (s) => s['type'] == 'song',
        orElse: () => null,
      );

      if (songSection == null || songSection['hits'].isEmpty) {
        return Lyrics(errorMessage: 'No song match found');
      }

      final hit = songSection['hits'][0]['result'];
      final String url = hit['url'];

      final lyricsUri = Uri.parse(url);
      if (!_isGeniusUri(lyricsUri)) {
        return Lyrics(
          errorMessage: 'Genius returned an invalid lyrics URL'.i18n,
        );
      }
      final lyricsResponse = await _getWithChallengeRecovery(lyricsUri);

      if (lyricsResponse.statusCode != 200) {
        if (_isCloudflareChallenge(lyricsResponse)) {
          return Lyrics(
            errorMessage:
                'Genius Cloudflare verification could not be completed.'.i18n,
          );
        }
        return Lyrics(errorMessage: 'Failed to fetch lyrics page');
      }

      final document = html_parser.parse(lyricsResponse.body);
      final containers = document.querySelectorAll(
        '[data-lyrics-container="true"]',
      );
      if (containers.isEmpty) {
        return Lyrics(errorMessage: 'Could not parse lyrics from page');
      }

      // Genius nests block elements inside each lyrics container. Regex that
      // stops at the first closing div truncates the rest of the song. Parse
      // the DOM so nested verse/line wrappers are traversed in full.
      var finalLyrics = _normalizeLyrics(
        containers.map(_lyricsNodeText).join('\n\n'),
      );

      // Clean up common Genius fluff at the top (e.g. "71 ContributorsTranslations...")
      finalLyrics = finalLyrics.replaceFirst(
        RegExp(r'^\d*\s*Contributors?[^\n]*\n*'),
        '',
      );

      // Some Genius pages start with "Song Name Lyrics"
      finalLyrics = finalLyrics.replaceFirst(RegExp(r'^[^\n]*?Lyrics\n+'), '');

      // Clean up "Embed" at the very end
      finalLyrics = finalLyrics
          .replaceFirst(RegExp(r'\d*\s*Embed$'), '')
          .trim();

      if (finalLyrics.isEmpty) {
        return Lyrics(errorMessage: 'Parsed lyrics were empty');
      }

      return Lyrics(
        syncedLyrics: null, // Genius rarely has synced lyrics via web scraper
        unsyncedLyrics: finalLyrics,
      );
    } catch (e) {
      debugPrint('[GeniusProvider] Error: $e');
      return Lyrics(errorMessage: 'Error fetching Genius lyrics: $e');
    }
  }

  Future<http.Response> _getWithChallengeRecovery(Uri uri) async {
    Future<http.Response> request() async {
      final headers = await GeniusCloudflare.requestHeaders(uri);
      return http
          .get(uri, headers: headers)
          .timeout(const Duration(seconds: 20));
    }

    var response = await request();
    if (!_isCloudflareChallenge(response)) return response;
    if (!await GeniusCloudflare.solve(uri)) return response;
    response = await request();
    return response;
  }

  bool _isCloudflareChallenge(http.Response response) {
    final headers = {
      for (final entry in response.headers.entries)
        entry.key.toLowerCase(): entry.value.toLowerCase(),
    };
    final body = response.body.toLowerCase();
    final explicitChallenge =
        headers['cf-mitigated'] == 'challenge' ||
        body.contains('challenge-platform') ||
        body.contains('cf-chl-') ||
        body.contains('just a moment...') ||
        body.contains('checking your browser') ||
        body.contains('verify you are human');
    return explicitChallenge ||
        ((response.statusCode == 403 || response.statusCode == 503) &&
            headers.containsKey('cf-ray'));
  }

  bool _isGeniusUri(Uri uri) =>
      uri.scheme == 'https' &&
      (uri.host == 'genius.com' || uri.host.endsWith('.genius.com'));
}
