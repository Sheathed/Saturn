import '../api/definitions.dart';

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
/// - Deduplicates by `(platformId, id)`.
/// - For [SortType.DEFAULT] and [SortType.DATE_ADDED]: matches Deezer's
///   convention (`reverse: true` = newest-first, `reverse: false` = oldest-first)
///   while always keeping undated tracks at the bottom.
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

/// Round-robin interleaves [items] across platforms while preserving each
/// platform's relative order. Used for [SortType.DEFAULT] in All Platforms view
/// so items from different platforms are mixed together rather than grouped
/// one platform after another.
List<T> interleaveByPlatform<T>(
  List<T> items,
  String Function(T) platformOf,
) {
  if (items.length <= 1) return items;
  final buckets = <String, List<T>>{};
  for (final item in items) {
    buckets.putIfAbsent(platformOf(item), () => <T>[]).add(item);
  }
  if (buckets.length <= 1) return items;

  final lists = buckets.values.toList();
  final result = <T>[];
  var index = 0;
  while (result.length < items.length) {
    for (final list in lists) {
      if (index < list.length) {
        result.add(list[index]);
      }
    }
    index++;
  }
  return result;
}
