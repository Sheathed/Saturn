import 'package:material_ui/material_ui.dart';

import '../api/definitions.dart';
import '../platform/music_platform.dart';
import '../translations.i18n.dart';

/// Special platform filter value representing all logged-in platforms combined.
const String kAllPlatformsFilterId = 'all';

/// Normalizes a track's [addedDate] into UTC epoch milliseconds.
///
/// - Values in `[1_000_000_000, 10_000_000_000)` are Unix seconds (e.g. Deezer
///   `DATE_ADD`) and are scaled to milliseconds.
/// - Values `>= 10_000_000_000` are already Unix milliseconds (e.g. SoundCloud
///   `created_at`, YouTube Data API `publishedAt`, NeuroKaraoke `createdAt`).
/// - Smaller non-null values (e.g. synthetic list indices `0, 1, 2...`) are
///   treated as undated (`null`) so they do not sort as 1970 timestamps.
int? normalizeAddedDateMs(int? raw) {
  if (raw == null || raw < 1000000000) return null;
  if (raw < 10000000000) return raw * 1000;
  return raw;
}

/// Merges favorite track lists from multiple platforms into a single sorted list.
///
/// - For [SortType.DEFAULT] and [SortType.DATE_ADDED]: tracks with real
///   normalized timestamps are sorted chronologically newest-first; tracks
///   without timestamps follow in their original newest-first order (never
///   fake-interleaved across unrelated years).
/// - For [SortType.ALPHABETIC] and [SortType.ARTIST]: sorts globally across all
///   platforms.
List<Track> mergeMixedTracks(
  List<List<Track>> perPlatformLists,
  Sorting sort,
) {
  final seen = <String>{};
  final all = <Track>[];
  for (final list in perPlatformLists) {
    for (final track in list) {
      final id = track.id;
      if (id == null || id.isEmpty || seen.add('${track.platformId}:$id')) {
        all.add(track);
      }
    }
  }
  if (all.isEmpty) return all;

  switch (sort.type) {
    case SortType.ALPHABETIC:
      all.sort(
        (a, b) => (a.title ?? '').toLowerCase().compareTo(
          (b.title ?? '').toLowerCase(),
        ),
      );
      return sort.reverse ? all.reversed.toList() : all;
    case SortType.ARTIST:
      all.sort(
        (a, b) => (a.artists?.firstOrNull?.name ?? '').toLowerCase().compareTo(
          (b.artists?.firstOrNull?.name ?? '').toLowerCase(),
        ),
      );
      return sort.reverse ? all.reversed.toList() : all;
    case SortType.DATE_ADDED:
    case SortType.DEFAULT:
    default:
      final dated = <({Track track, int ts})>[];
      final undated = <Track>[];
      for (final track in all) {
        final ts = normalizeAddedDateMs(track.addedDate);
        if (ts != null) {
          dated.add((track: track, ts: ts));
        } else {
          undated.add(track);
        }
      }
      // Match Deezer's convention on Library Tracks: `reverse: true` shows
      // newest-first, `reverse: false` shows oldest-first. Undated tracks
      // always stay at the bottom so reversing never floats them to the top.
      dated.sort(
        (a, b) =>
            sort.reverse ? b.ts.compareTo(a.ts) : a.ts.compareTo(b.ts),
      );
      return [
        ...dated.map((e) => e.track),
        ...undated,
      ];
  }
}

/// Round-robin interleaves ranked lists (`#0` from each, then `#1`, etc.).
List<T> interleaveRanked<T>(Iterable<List<T>> lists) {
  final nonEmpty = lists.where((l) => l.isNotEmpty).toList();
  if (nonEmpty.isEmpty) return const [];
  if (nonEmpty.length == 1) return List<T>.from(nonEmpty.first);

  final out = <T>[];
  var maxLen = 0;
  for (final list in nonEmpty) {
    if (list.length > maxLen) maxLen = list.length;
  }
  for (var i = 0; i < maxLen; i++) {
    for (final list in nonEmpty) {
      if (i < list.length) {
        out.add(list[i]);
      }
    }
  }
  return out;
}

/// Combines per-platform [SearchResults] into a single [SearchResults]
/// filtered by [selectedPlatformId] (or rank-interleaved across all platforms
/// when [selectedPlatformId] is [kAllPlatformsFilterId]).
SearchResults combineSearchResults(
  Map<String, SearchResults> resultsByPlatform, {
  required List<String> platformOrder,
  String selectedPlatformId = kAllPlatformsFilterId,
}) {
  if (selectedPlatformId != kAllPlatformsFilterId) {
    return resultsByPlatform[selectedPlatformId] ?? SearchResults();
  }

  final ordered = <SearchResults>[];
  for (final id in platformOrder) {
    final res = resultsByPlatform[id];
    if (res != null) ordered.add(res);
  }
  for (final entry in resultsByPlatform.entries) {
    if (!platformOrder.contains(entry.key)) {
      ordered.add(entry.value);
    }
  }

  return SearchResults(
    tracks: interleaveRanked(ordered.map((r) => r.tracks ?? const <Track>[])),
    albums: interleaveRanked(ordered.map((r) => r.albums ?? const <Album>[])),
    artists: interleaveRanked(
      ordered.map((r) => r.artists ?? const <Artist>[]),
    ),
    playlists: interleaveRanked(
      ordered.map((r) => r.playlists ?? const <Playlist>[]),
    ),
    setlists: interleaveRanked(
      ordered.map((r) => r.setlists ?? const <Playlist>[]),
    ),
    shows: interleaveRanked(ordered.map((r) => r.shows ?? const <Show>[])),
    episodes: interleaveRanked(
      ordered.map((r) => r.episodes ?? const <ShowEpisode>[]),
    ),
    radios: interleaveRanked(
      ordered.map((r) => r.radios ?? const <LiveRadio>[]),
    ),
  );
}

/// Horizontal platform filter chip strip (`All` + each logged-in platform).
/// Renders nothing when fewer than 2 platforms are available.
class PlatformFilterBar extends StatelessWidget {
  const PlatformFilterBar({
    required this.platforms,
    required this.selectedPlatformId,
    required this.onSelected,
    this.padding = const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    super.key,
  });

  final List<MusicPlatform> platforms;
  final String selectedPlatformId;
  final ValueChanged<String> onSelected;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    if (platforms.length <= 1) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final isAll = selectedPlatformId == kAllPlatformsFilterId;

    return SizedBox(
      height: 46,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: padding,
        children: [
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ChoiceChip(
              avatar: Icon(
                Icons.layers_rounded,
                size: 16,
                color: isAll
                    ? theme.colorScheme.onPrimaryContainer
                    : theme.colorScheme.onSurfaceVariant,
              ),
              label: Text('All'.i18n),
              selected: isAll,
              onSelected: (_) {
                if (!isAll) onSelected(kAllPlatformsFilterId);
              },
            ),
          ),
          for (final platform in platforms)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: ChoiceChip(
                avatar: platform.buildPlatformIcon(
                  size: 16,
                  color: selectedPlatformId == platform.platformId
                      ? theme.colorScheme.onPrimaryContainer
                      : theme.colorScheme.onSurfaceVariant,
                ),
                label: Text(platform.platformName),
                selected: selectedPlatformId == platform.platformId,
                onSelected: (_) {
                  if (selectedPlatformId != platform.platformId) {
                    onSelected(platform.platformId);
                  }
                },
              ),
            ),
        ],
      ),
    );
  }
}
