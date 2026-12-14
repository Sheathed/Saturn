import 'package:flutter/foundation.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import '../../api/definitions.dart';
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
    final candidates = await getLyricsCandidates(
      track,
      searchTerms: searchTerms,
    );
    if (candidates.isEmpty) {
      return Lyrics(errorMessage: 'No Genius matches found');
    }
    return loadLyricsCandidate(track, candidates.first);
  }

  @override
  Future<List<LyricsCandidate>> getLyricsCandidates(
    Track track, {
    String? searchTerms,
  }) async {
    final title = (track.title ?? '').trim();
    final artist = (track.artistString ?? '').trim();
    final query = searchTerms?.trim().isNotEmpty == true
        ? searchTerms!.trim()
        : '$title $artist'.trim();
    if (query.isEmpty) return const [];

    try {
      final searchUri = Uri.https('genius.com', '/search', {'q': query});
      final markup = await GeniusCloudflare.renderedPage(searchUri);
      if (markup == null || markup.isEmpty) return const [];
      return _parseSearchResults(markup, track).take(8).toList();
    } catch (error) {
      debugPrint('[GeniusProvider] Search failed: $error');
      return const [];
    }
  }

  @override
  Future<Lyrics> loadLyricsCandidate(
    Track track,
    LyricsCandidate candidate,
  ) async {
    final uri = Uri.tryParse(candidate.id);
    if (uri == null || !_isGeniusUri(uri)) {
      return Lyrics(errorMessage: 'Genius returned an invalid song link');
    }
    try {
      final markup = await GeniusCloudflare.renderedPage(uri);
      if (markup == null || markup.isEmpty) {
        return Lyrics(errorMessage: 'Could not load the Genius song page');
      }
      return _parseLyrics(markup);
    } catch (error) {
      debugPrint('[GeniusProvider] Lyrics load failed: $error');
      return Lyrics(errorMessage: 'Error fetching Genius lyrics: $error');
    }
  }

  List<LyricsCandidate> _parseSearchResults(String markup, Track track) {
    final document = html_parser.parse(markup);
    final expectedTitle = _normalizeMatchText(track.title ?? '');
    final expectedTitleWords = expectedTitle
        .split(' ')
        .where((w) => w.isNotEmpty)
        .toSet();
    final results = <LyricsCandidate>[];
    final seen = <String>{};

    for (final anchor in document.querySelectorAll('a[href]')) {
      final href = anchor.attributes['href'];
      if (href == null) continue;
      final parsed = Uri.tryParse(href);
      if (parsed == null) continue;
      final uri = parsed.hasScheme
          ? parsed
          : Uri.https('genius.com', parsed.path);
      if (!_isGeniusUri(uri) ||
          !uri.path.toLowerCase().endsWith('-lyrics') ||
          !seen.add(uri.toString())) {
        continue;
      }

      final slug = uri.pathSegments.isEmpty
          ? ''
          : uri.pathSegments.last.replaceFirst(
              RegExp(r'-lyrics$', caseSensitive: false),
              '',
            );
      final title = anchor.text
          .replaceAll(RegExp(r'\s+'), ' ')
          .replaceFirst(RegExp(r'\s+Lyrics$', caseSensitive: false), '')
          .trim();
      final contextText = _resultContext(anchor);
      final searchable = _normalizeMatchText('$slug $title $contextText');

      // Genius may include unrelated recommendations beside the query results.
      // Keep results related to the requested song so a trending link cannot
      // silently become the lyrics for the current track.
      if (expectedTitleWords.isNotEmpty &&
          !expectedTitleWords.any(searchable.split(' ').contains)) {
        continue;
      }

      final displayTitle = title.isEmpty ? _humanizeSlug(slug) : title;
      final displayArtist = _artistFromContext(contextText, displayTitle);
      results.add(
        LyricsCandidate(
          id: uri.toString(),
          providerId: id,
          title: displayTitle,
          artist: displayArtist.isEmpty
              ? (track.artistString ?? '')
              : displayArtist,
          album: null,
          duration: null,
          lyrics: Lyrics(id: uri.toString()),
        ),
      );
    }
    return results;
  }

  Lyrics _parseLyrics(String markup) {
    final document = html_parser.parse(markup);
    final containers = document.querySelectorAll(
      '[data-lyrics-container="true"]',
    );
    if (containers.isEmpty) {
      return Lyrics(errorMessage: 'Could not parse lyrics from Genius');
    }

    var text = _normalizeLyrics(containers.map(_lyricsNodeText).join('\n\n'));
    text = text
        .replaceFirst(RegExp(r'^\d*\s*Contributors?[^\n]*\n*'), '')
        .replaceFirst(RegExp(r'^[^\n]*?Lyrics\n+'), '')
        .replaceFirst(RegExp(r'\d*\s*Embed$'), '')
        .trim();
    if (text.isEmpty) {
      return Lyrics(errorMessage: 'Parsed Genius lyrics were empty');
    }
    return Lyrics(syncedLyrics: null, unsyncedLyrics: text);
  }

  String _artistFromContext(String context, String title) {
    var artist = context;
    if (title.isNotEmpty) {
      artist = artist.replaceFirst(title, '');
    }
    artist = artist
        .replaceAll(RegExp(r'\bLyrics\b', caseSensitive: false), '')
        .replaceFirst(RegExp(r'^[-–—|• ]+'), '')
        .trim();
    return artist;
  }

  String _resultContext(dom.Element anchor) {
    dom.Node? node = anchor.parent;
    var best = '';
    for (var depth = 0; depth < 4 && node != null; depth++) {
      final text = (node is dom.Element ? node.text : '')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
      if (text.isNotEmpty && text.length <= 240 && text.length > best.length) {
        best = text;
      }
      if (text.length > 240) break;
      node = node.parent;
    }
    return best;
  }

  String _humanizeSlug(String slug) =>
      slug.replaceAll('-', ' ').replaceAll(RegExp(r'\s+'), ' ').trim();

  String _normalizeMatchText(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'\([^)]*\)|\[[^]]*\]'), ' ')
      .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ');

  bool _isGeniusUri(Uri uri) =>
      uri.scheme == 'https' &&
      (uri.host == 'genius.com' || uri.host.endsWith('.genius.com'));
}
