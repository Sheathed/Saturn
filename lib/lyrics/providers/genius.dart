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
      final selection = await GeniusCloudflare.chooseSong(searchUri);
      if (selection == null) return const [];
      final lyrics = _parseLyrics(selection.markup);
      if (!lyrics.isLoaded()) return const [];
      return [
        LyricsCandidate(
          id: selection.uri.toString(),
          providerId: id,
          title: track.title ?? name,
          artist: track.artistString ?? '',
          album: track.album?.title,
          duration: track.duration,
          lyrics: lyrics,
        ),
      ];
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

  bool _isGeniusUri(Uri uri) =>
      uri.scheme == 'https' &&
      (uri.host == 'genius.com' || uri.host.endsWith('.genius.com'));
}
