import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import '../../api/definitions.dart';
import '../lyrics_provider.dart';
import 'genius_cloudflare.dart';

const _lyricsBlockElements = {'div', 'p', 'li', 'section', 'h1', 'h2', 'h3'};

const _skippedLyricsTags = {
  'script',
  'style',
  'noscript',
  'svg',
  'button',
  'select',
  'option',
  'input',
  'textarea',
  'form',
  'nav',
  'header',
  'footer',
  'aside',
  'iframe',
};

final _skippedLyricsAttrPattern = RegExp(
  r'(?:lyricsheader|translation|dropdown|contributor|songbio|readmore|'
  r'inread|primis|advert|promo|sidebar|toolbar|rightrail|embed)',
  caseSensitive: false,
);

final _standaloneLanguageLinePattern = RegExp(
  r'^(?:arabic|bengali|chinese|mandarin|czech|danish|dutch|english|finnish|'
  r'french|german|greek|hebrew|hindi|hungarian|indonesian|italian|japanese|'
  r'korean|norwegian|persian|polish|portuguese|romanian|russian|serbian|'
  r'spanish|swedish|thai|turkish|ukrainian|vietnamese|romanization|'
  r'romanized|transliteration|espa[nñ]ol|portugu[eê]s|polski|fran[cç]ais|'
  r'deutsch|italiano|nederlands|t[uü]rk[cç]e|bahasa\s+indonesia|'
  r'ti[eế]ng\s+vi[eệ]t|русский|українська|日本語|한국어|中文|العربية|हिन्दी|'
  r'ภาษาไทย|עברית|ελληνικά|svenska|čeština|română|magyar|فارسی|srpski|'
  r'hrvatski|suomi|dansk|norsk)(?:\s*\([^)]*\))?$',
  caseSensitive: false,
);

bool _shouldSkipLyricsElement(dom.Element element, {required bool isRoot}) {
  if (isRoot) return false;
  final tag = element.localName?.toLowerCase();
  if (tag != null && _skippedLyricsTags.contains(tag)) return true;

  if (element.attributes['data-exclude-from-selection']?.toLowerCase() ==
      'true') {
    return true;
  }
  if (element.attributes['aria-hidden']?.toLowerCase() == 'true') {
    return true;
  }

  for (final entry in element.attributes.entries) {
    final key = entry.key.toString().toLowerCase();
    if (key == 'class' ||
        key == 'id' ||
        key == 'role' ||
        key.startsWith('data-')) {
      if (_skippedLyricsAttrPattern.hasMatch(entry.value)) {
        return true;
      }
    }
  }
  return false;
}

String _lyricsNodeText(dom.Node node, {bool isRoot = false}) {
  if (node is dom.Text) return node.data;
  if (node is dom.Element) {
    if (_shouldSkipLyricsElement(node, isRoot: isRoot)) return '';
    if (node.localName == 'br') return '\n';
  }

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

String _stripLeadingHeaderLines(String lyrics) {
  final lines = lyrics.split('\n');
  var index = 0;
  final contributorsLine = RegExp(
    r'^\d*\s*contributors?(?:\b.*)?$',
    caseSensitive: false,
  );
  final translationsLabel = RegExp(r'^translations?$', caseSensitive: false);
  final titleLyricsHeader = RegExp(r'^.{1,200}\s+lyrics$', caseSensitive: false);
  final ticketPromoLine = RegExp(
    r'^(?:see\s+.+\s+live|get\s+tickets\s+as\s+low\s+as\b.*)$',
    caseSensitive: false,
  );

  while (index < lines.length) {
    final line = lines[index].trim();
    if (line.isEmpty ||
        contributorsLine.hasMatch(line) ||
        translationsLabel.hasMatch(line) ||
        _standaloneLanguageLinePattern.hasMatch(line) ||
        titleLyricsHeader.hasMatch(line) ||
        ticketPromoLine.hasMatch(line)) {
      index++;
      continue;
    }
    break;
  }
  return lines.sublist(index).join('\n').trim();
}

String _stripInlineGeniusJunk(String lyrics) {
  final promoLine = RegExp(
    r'^(?:you\s+might\s+also\s+like|see\s+.+\s+live|'
    r'get\s+tickets\s+as\s+low\s+as\b.*)$',
    caseSensitive: false,
  );
  final filtered = lyrics
      .split('\n')
      .where((line) => !promoLine.hasMatch(line.trim()))
      .join('\n');
  return _normalizeLyrics(filtered);
}

String _stripGeniusPreamble(String lyrics) {
  final cleaned = _stripLeadingHeaderLines(lyrics);
  final readMore = RegExp(
    r'\bread\s+more\b',
    caseSensitive: false,
  ).firstMatch(cleaned);
  final sectionHeading = RegExp(
    r'^\s*\[(?:intro|verse|pre[- ]?chorus|chorus|refrain|hook|bridge|'
    r'outro|interlude|instrumental|post[- ]?chorus|part\s+\d+)[^\]]*\]\s*$',
    caseSensitive: false,
    multiLine: true,
  ).firstMatch(cleaned);

  if (readMore != null &&
      readMore.start < 1500 &&
      (sectionHeading == null || readMore.start < sectionHeading.start)) {
    return _stripLeadingHeaderLines(cleaned.substring(readMore.end).trim());
  }
  if (sectionHeading != null && sectionHeading.start > 0) {
    final beforeHeading = cleaned.substring(0, sectionHeading.start);
    final looksLikePreamble = RegExp(
      r'\b(?:contributors?|translations?|lyrics|read\s+more)\b',
      caseSensitive: false,
    ).hasMatch(beforeHeading);
    if (looksLikePreamble) {
      return cleaned.substring(sectionHeading.start).trim();
    }
  }
  return cleaned;
}

class GeniusLyricsProvider extends LyricsProvider {
  final Map<String, List<LyricsCandidate>> _relatedCandidates = {};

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
      final searchUri = Uri.https('genius.com', '/api/search/multi', {
        'q': query,
      });
      final response = await GeniusCloudflare.fetchPage(searchUri);
      if (response == null || response.isEmpty) {
        debugPrint('[GeniusProvider] Search returned no response body');
        return const [];
      }
      final candidates = _parseSearchResults(response, track);
      debugPrint(
        '[GeniusProvider] Search parsed ${candidates.length} candidate(s)',
      );
      return candidates;
    } catch (error) {
      debugPrint('[GeniusProvider] Search or response parsing failed: $error');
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
      final markup = await GeniusCloudflare.fetchPage(uri);
      if (markup == null || markup.isEmpty) {
        debugPrint('[GeniusProvider] Song page returned no response body');
        return Lyrics(errorMessage: 'Could not load the Genius song page');
      }
      final translations = _parseTranslationLinks(markup, track, candidate.id);
      _relatedCandidates[candidate.id] = translations;
      debugPrint(
        '[GeniusProvider] Found ${translations.length} related translation link(s)',
      );
      return _parseLyrics(markup);
    } catch (error) {
      debugPrint('[GeniusProvider] Lyrics load failed: $error');
      return Lyrics(errorMessage: 'Error fetching Genius lyrics: $error');
    }
  }

  @override
  Future<List<LyricsCandidate>> getRelatedLyricsCandidates(
    Track track,
    LyricsCandidate candidate,
  ) async => _relatedCandidates[candidate.id] ?? const [];

  List<LyricsCandidate> _parseSearchResults(String response, Track track) {
    final decoded = jsonDecode(response);
    if (decoded is! Map) return const [];
    final responseData = decoded['response'];
    if (responseData is! Map) return const [];
    final sections = responseData['sections'];
    if (sections is! List) {
      debugPrint('[GeniusProvider] Search JSON has no response.sections list');
      return const [];
    }
    debugPrint(
      '[GeniusProvider] Search JSON has ${sections.length} section(s): '
      '${sections.whereType<Map>().map((section) => section['type'] ?? 'unknown').join(', ')}',
    );

    final candidates = <LyricsCandidate>[];
    final seen = <String>{};

    for (final section in sections) {
      if (section is! Map) continue;
      final hits = section['hits'];
      if (hits is! List) continue;
      for (final hit in hits) {
        if (hit is! Map) continue;
        final result = hit['result'];
        if (result is! Map) continue;
        if (section['type'] != 'song' &&
            section['type'] != 'top_hit' &&
            result['type'] != 'song') {
          continue;
        }
        _addCandidate(result, track, candidates, seen);

        // Genius includes translations on some song search results. They are
        // real song pages, so expose them alongside the original match.
        final translations =
            result['translation_songs'] ?? result['translations'];
        if (translations is List) {
          for (final translation in translations) {
            if (translation is Map) {
              _addCandidate(translation, track, candidates, seen);
            }
          }
        }
        if (candidates.length >= 12) return candidates;
      }
    }
    return candidates;
  }

  void _addCandidate(
    Map result,
    Track track,
    List<LyricsCandidate> candidates,
    Set<String> seen,
  ) {
    final rawUrl = _firstString([result['url'], result['path']]);
    if (rawUrl is! String) return;
    final parsed = Uri.tryParse(rawUrl);
    if (parsed == null) return;
    final geniusUri = parsed.hasScheme
        ? parsed
        : Uri.https('genius.com', parsed.path);
    if (!_isGeniusUri(geniusUri)) return;
    final uri = geniusUri.replace(query: '', fragment: '');
    final id = uri.toString();
    if (!seen.add(id)) return;

    final title = _firstString([
      result['title_with_featured'],
      result['title'],
      result['full_title'],
    ]);
    final artist = _firstString([
      result['primary_artist_names'],
      result['artist_names'],
      if (result['primary_artists'] is List)
        (result['primary_artists'] as List)
            .whereType<Map>()
            .map((artist) => artist['name'])
            .whereType<String>()
            .join(', '),
      (result['primary_artist'] is Map)
          ? (result['primary_artist'] as Map)['name']
          : null,
    ]);
    if (title == null) return;
    candidates.add(
      LyricsCandidate(
        id: id,
        providerId: this.id,
        title: title,
        artist: artist ?? track.artistString ?? '',
        language: _languageFromText('$title ${artist ?? ''}'),
        lyrics: Lyrics(id: id),
      ),
    );
  }

  String? _firstString(List<Object?> values) {
    for (final value in values) {
      if (value is String && value.trim().isNotEmpty) return value.trim();
    }
    return null;
  }

  List<LyricsCandidate> _parseTranslationLinks(
    String markup,
    Track track,
    String currentId,
  ) {
    final document = html_parser.parse(markup);
    final candidates = <LyricsCandidate>[];
    final seen = <String>{currentId};
    final translationSlug = RegExp(
      r'(translation|traduccion|tradução|traduzione|traduction|'
      r'übersetzung|перевод)',
      caseSensitive: false,
    );

    for (final anchor in document.querySelectorAll('a[href]')) {
      final href = anchor.attributes['href'];
      if (href == null) continue;
      final parsed = Uri.tryParse(href);
      if (parsed == null) continue;
      final uri =
          (parsed.hasScheme ? parsed : Uri.https('genius.com', parsed.path))
              .replace(query: '', fragment: '');
      if (!_isGeniusUri(uri) || !uri.path.toLowerCase().endsWith('-lyrics')) {
        continue;
      }
      final id = uri.toString();
      if (seen.contains(id)) continue;

      final slug = uri.pathSegments.isEmpty ? '' : uri.pathSegments.last;
      final label = _firstString([
        anchor.attributes['aria-label'],
        anchor.attributes['title'],
        anchor.text.replaceAll(RegExp(r'\s+'), ' ').trim(),
      ]);
      final inTranslationDropdown = _insideTranslationDropdown(anchor);
      final explicitlyTranslated =
          translationSlug.hasMatch(slug) &&
          _matchesTrackTitle('$slug ${label ?? ''}', track.title ?? '');
      // Only take links from the dropdown itself. Some Genius pages also
      // render unrelated recommendations and romanized tracks nearby.
      if (!inTranslationDropdown && !explicitlyTranslated) continue;
      seen.add(id);

      final language = _translationLanguage(anchor, slug, label);
      final trackTitle = track.title?.trim();
      final title = trackTitle?.isNotEmpty == true
          ? trackTitle!
          : label ??
                slug
                    .replaceFirst(RegExp(r'-lyrics$', caseSensitive: false), '')
                    .replaceAll('-', ' ');
      candidates.add(
        LyricsCandidate(
          id: id,
          providerId: this.id,
          title: title,
          artist: track.artistString ?? '',
          language: language,
          lyrics: Lyrics(id: id),
        ),
      );
    }
    return candidates;
  }

  String? _translationLanguage(dom.Element anchor, String slug, String? label) {
    final fromLabel = _languageFromText(label ?? '');
    if (fromLabel != null) return fromLabel;

    final languageValue = _firstString([
      anchor.attributes['data-language'],
      anchor.attributes['data-translation-language'],
      anchor.attributes['hreflang'],
      anchor.attributes['lang'],
    ]);
    final language = languageValue == null
        ? null
        : _languageName(languageValue);
    if (language != null) return language;

    final labelMatch = RegExp(
      r'^(.+?)\s+(?:lyrics\s+)?translation$',
      caseSensitive: false,
    ).firstMatch(label ?? '');
    if (labelMatch != null) return _languageName(labelMatch.group(1)!);
    if (label != null &&
        !RegExp(r'\btranslation\b', caseSensitive: false).hasMatch(label) &&
        label.trim().length < 40) {
      final fromLabel = _languageName(label.trim());
      if (fromLabel != null) return fromLabel;
    }

    final beforeTranslation = slug.toLowerCase().split('translation').first;
    final words = beforeTranslation.split('-').where((word) => word.isNotEmpty);
    final languageToken = words.isEmpty ? null : words.last;
    return languageToken == null ? null : _languageName(languageToken);
  }

  String? _languageFromText(String value) {
    const patterns = <String, String>{
      'Arabic': r'\barabic\b|\barábico\b',
      'Bengali': r'\bbengali\b',
      'Chinese': r'\bchinese\b|\bmandarin\b|\b中文\b',
      'Dutch': r'\bdutch\b|\bnederlands\b',
      'English': r'\benglish\b|\binglés\b|\binglês\b',
      'French': r'\bfrench\b|\bfrançais\b|\bfrancés\b',
      'German': r'\bgerman\b|\bdeutsch\b|\balemán\b',
      'Hindi': r'\bhindi\b|\bहिन्दी\b',
      'Indonesian': r'\bindonesian\b|\bbahasa indonesia\b',
      'Italian': r'\bitalian\b|\bitaliano\b',
      'Japanese': r'\bjapanese\b|\b日本語\b',
      'Korean': r'\bkorean\b|\b한국어\b',
      'Polish': r'\bpolish\b|\bpolski\b',
      'Portuguese': r'\bportuguese\b|\bportugu[eê]s\b',
      'Russian': r'\brussian\b|\bрусский\b',
      'Spanish': r'\bspanish\b|\bespañol\b|\bespanol\b',
      'Thai': r'\bthai\b|\bภาษาไทย\b',
      'Turkish': r'\bturkish\b|\btürkçe\b',
      'Ukrainian': r'\bukrainian\b|\bукраїнська\b',
      'Vietnamese': r'\bvietnamese\b|\btiếng việt\b',
    };
    for (final entry in patterns.entries) {
      if (RegExp(entry.value, caseSensitive: false).hasMatch(value)) {
        return entry.key;
      }
    }
    return null;
  }

  String? _languageName(String value) {
    final normalized = value.trim().toLowerCase().replaceAll('_', '-');
    const names = {
      'ar': 'Arabic',
      'arabic': 'Arabic',
      'bn': 'Bengali',
      'bengali': 'Bengali',
      'zh': 'Chinese',
      'zh-cn': 'Chinese',
      'chinese': 'Chinese',
      'nl': 'Dutch',
      'dutch': 'Dutch',
      'en': 'English',
      'en-us': 'English',
      'english': 'English',
      'fr': 'French',
      'french': 'French',
      'de': 'German',
      'german': 'German',
      'hi': 'Hindi',
      'hindi': 'Hindi',
      'id': 'Indonesian',
      'indonesian': 'Indonesian',
      'it': 'Italian',
      'italian': 'Italian',
      'ja': 'Japanese',
      'japanese': 'Japanese',
      'ko': 'Korean',
      'korean': 'Korean',
      'pl': 'Polish',
      'polish': 'Polish',
      'pt': 'Portuguese',
      'pt-br': 'Brazilian Portuguese',
      'portuguese': 'Portuguese',
      'ru': 'Russian',
      'russian': 'Russian',
      'es': 'Spanish',
      'spanish': 'Spanish',
      'th': 'Thai',
      'thai': 'Thai',
      'tr': 'Turkish',
      'turkish': 'Turkish',
      'uk': 'Ukrainian',
      'ukrainian': 'Ukrainian',
      'vi': 'Vietnamese',
      'vietnamese': 'Vietnamese',
    };
    return names[normalized];
  }

  bool _insideTranslationDropdown(dom.Element anchor) {
    dom.Node? node = anchor;
    for (var depth = 0; depth < 4 && node is dom.Element; depth++) {
      final attributes = node.attributes.entries
          .map((entry) => '${entry.key} ${entry.value}')
          .join(' ')
          .toLowerCase();
      if (attributes.contains('translation')) {
        final text = node.text.replaceAll(RegExp(r'\s+'), ' ').trim();
        // Reject broad page sections whose generic translation attribute would
        // otherwise include unrelated recommendation links.
        return text.length <= 500;
      }
      node = node.parent;
    }
    return false;
  }

  bool _matchesTrackTitle(String candidateText, String trackTitle) {
    final titleWords = _normalizeMatchText(
      trackTitle,
    ).split(' ').where((word) => word.length >= 4).toSet();
    if (titleWords.isEmpty) return false;
    final candidateWords = _normalizeMatchText(
      candidateText,
    ).split(' ').toSet();
    return titleWords.any(candidateWords.contains);
  }

  String _normalizeMatchText(String value) => value
      .toLowerCase()
      .replaceAll(RegExp(r'[^\p{L}\p{N}]+', unicode: true), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();

  @visibleForTesting
  Lyrics parseLyricsForTest(String markup) => _parseLyrics(markup);

  @visibleForTesting
  List<LyricsCandidate> parseTranslationLinksForTest(
    String markup,
    Track track,
    String currentId,
  ) => _parseTranslationLinks(markup, track, currentId);

  Lyrics _parseLyrics(String markup) {
    final document = html_parser.parse(markup);
    final containers = document.querySelectorAll(
      '[data-lyrics-container="true"]',
    );
    if (containers.isEmpty) {
      debugPrint(
        '[GeniusProvider] Song HTML has no data-lyrics-container elements',
      );
      return Lyrics(errorMessage: 'Could not parse lyrics from Genius');
    }

    var text = _normalizeLyrics(
      containers
          .map((container) => _lyricsNodeText(container, isRoot: true))
          .join('\n\n'),
    );
    text = _stripInlineGeniusJunk(_stripGeniusPreamble(text))
        .replaceFirst(RegExp(r'\d*\s*Embed$', caseSensitive: false), '')
        .trim();
    if (text.isEmpty) {
      debugPrint('[GeniusProvider] Lyrics containers parsed to empty text');
      return Lyrics(errorMessage: 'Parsed Genius lyrics were empty');
    }
    return Lyrics(syncedLyrics: null, unsyncedLyrics: text);
  }

  bool _isGeniusUri(Uri uri) =>
      uri.scheme == 'https' &&
      (uri.host == 'genius.com' || uri.host.endsWith('.genius.com'));
}
