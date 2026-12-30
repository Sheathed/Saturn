import '../utils/app_config.dart';
import 'dart:async';
import 'dart:convert';
import 'package:universal_io/io.dart';

import 'package:flutter/foundation.dart';
import '../utils/background_run.dart';
import '../utils/web_backend.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:path/path.dart' as p;

import '../api/definitions.dart';
import '../platform/platform_manager.dart';
import '../service/saturn_connect_service.dart';

part 'cache.g.dart';

late Cache cache;

//Cache for miscellaneous things
@JsonSerializable()
class Cache {
  @JsonKey(includeFromJson: false, includeToJson: false)
  final ValueNotifier<int> trackFavoriteRevision = ValueNotifier<int>(0);

  //Map of platform ID to ID's of tracks that are in library
  @JsonKey(defaultValue: {})
  Map<String, List<String>> platformLibraryTracks = {};

  //Map of platform ID to ID's of playlists that are in library
  @JsonKey(defaultValue: {})
  Map<String, List<String>> platformLibraryPlaylists = {};

  //Track ID of logged track, to prevent duplicates
  @JsonKey(includeFromJson: false)
  @JsonKey(includeToJson: false)
  String? loggedTrackId;

  @JsonKey(defaultValue: [])
  List<Track> history = [];

  /// Listen events that could not be submitted while the app was offline.
  @JsonKey(defaultValue: [])
  List<Map<String, dynamic>> pendingListenLogs = [];

  //All sorting cached
  @JsonKey(defaultValue: [])
  List<Sorting> sorts = [];

  @JsonKey(defaultValue: 1.0)
  double podcastPlaybackSpeed = 1.0;

  //Sleep timer
  @JsonKey(includeFromJson: false)
  @JsonKey(includeToJson: false)
  DateTime? sleepTimerTime;
  @JsonKey(includeFromJson: false)
  @JsonKey(includeToJson: false)
  StreamSubscription? sleepTimer;

  //Search history
  @JsonKey(
    name: 'searchHistory2',
    toJson: _searchHistoryToJson,
    fromJson: _searchHistoryFromJson,
  )
  List<SearchHistoryItem>? searchHistory;

  //If download threads warning was shown
  @JsonKey(defaultValue: false)
  bool threadsWarning = false;

  //Last time update check
  @JsonKey(defaultValue: 0)
  int? lastUpdateCheck;

  @JsonKey(includeFromJson: false)
  @JsonKey(includeToJson: false)
  bool wakelock = false;

  Cache({
    Map<String, List<String>>? platformLibraryTracks,
    Map<String, List<String>>? platformLibraryPlaylists,
  }) {
    if (platformLibraryTracks != null) {
      this.platformLibraryTracks = platformLibraryTracks;
    }
    if (platformLibraryPlaylists != null) {
      this.platformLibraryPlaylists = platformLibraryPlaylists;
    }
  }

  // Get active platform's library tracks list, initializing if necessary
  @JsonKey(includeFromJson: false, includeToJson: false)
  List<String> get activeLibraryTracks {
    final pid = PlatformManager.instance.activePlatformId;
    return platformLibraryTracks.putIfAbsent(pid, () => <String>[]);
  }

  set activeLibraryTracks(List<String> tracks) {
    final pid = PlatformManager.instance.activePlatformId;
    platformLibraryTracks[pid] = tracks;
    notifyTrackFavoritesChanged();
  }

  void notifyTrackFavoritesChanged() {
    trackFavoriteRevision.value++;
  }

  @JsonKey(includeFromJson: false, includeToJson: false)
  final Map<String, Set<String>> _favoriteTrackSetCache = {};
  @JsonKey(includeFromJson: false, includeToJson: false)
  final Map<String, int> _favoriteTrackSetLength = {};

  //Wrapper to test if track is favorite against cache in O(1)
  bool checkTrackFavorite(Track t) {
    final tracks = platformLibraryTracks[t.platformId];
    // Once a platform's library is cached, that list is authoritative. This
    // lets an optimistic favorite change override stale Track.favorite data.
    if (tracks != null) {
      final pid = t.platformId;
      var set = _favoriteTrackSetCache[pid];
      if (set == null || _favoriteTrackSetLength[pid] != tracks.length) {
        set = tracks.toSet();
        _favoriteTrackSetCache[pid] = set;
        _favoriteTrackSetLength[pid] = tracks.length;
      }
      return set.contains(t.id);
    }
    return t.favorite ?? false;
  }

  /// Updates a favorite track ID in the cache belonging to its own platform.
  void updateTrackFavorite(Track track, {required bool favorite}) {
    final id = track.id;
    if (id == null || id.isEmpty) return;
    final wasFavorite = checkTrackFavorite(track);
    final tracks = platformLibraryTracks.putIfAbsent(
      track.platformId,
      () => <String>[],
    );
    if (favorite) {
      if (!tracks.contains(id)) tracks.add(id);
    } else {
      tracks.removeWhere((trackId) => trackId == id);
    }
    _favoriteTrackSetCache.remove(track.platformId);
    _favoriteTrackSetLength.remove(track.platformId);
    if (wasFavorite != favorite) notifyTrackFavoritesChanged();
  }

  // Get active platform's library playlists list, initializing if necessary
  @JsonKey(includeFromJson: false, includeToJson: false)
  List<String> get activeLibraryPlaylists {
    final pid = PlatformManager.instance.activePlatformId;
    return platformLibraryPlaylists.putIfAbsent(pid, () => <String>[]);
  }

  set activeLibraryPlaylists(List<String> playlists) {
    final pid = PlatformManager.instance.activePlatformId;
    platformLibraryPlaylists[pid] = playlists;
  }

  //Wrapper to test if playlist is favorite against cache
  bool checkPlaylistFavorite(Playlist p) {
    final playlists = platformLibraryPlaylists[p.platformId];
    return playlists?.contains(p.id) ?? (p.library == true);
  }

  //Add to history
  void addToSearchHistory(dynamic item) async {
    searchHistory ??= [];

    // Remove duplicate
    int i = searchHistory!.indexWhere((e) => e.data.id == item.id);
    if (i != -1) {
      searchHistory!.removeAt(i);
    }

    if (item is Track) {
      searchHistory!.add(SearchHistoryItem(item, SearchHistoryItemType.TRACK));
    }
    if (item is Album) {
      searchHistory!.add(SearchHistoryItem(item, SearchHistoryItemType.ALBUM));
    }
    if (item is Artist) {
      searchHistory!.add(SearchHistoryItem(item, SearchHistoryItemType.ARTIST));
    }
    if (item is Playlist) {
      searchHistory!.add(
        SearchHistoryItem(item, SearchHistoryItemType.PLAYLIST),
      );
    }
    if (item is LiveRadio) {
      searchHistory!.add(SearchHistoryItem(item, SearchHistoryItemType.RADIO));
    }

    if (searchHistory!.length > 50) {
      searchHistory!.removeAt(0);
    }

    await save();
    SaturnConnectService.instance.notifyLocalSearchHistoryChanged();
  }

  /// Compact, credential-free search history payload for Saturn Connect.
  List<Map<String, dynamic>> exportSearchHistoryForSync({bool full = true}) {
    final serialized = _searchHistoryToJson(searchHistory);
    final selected = full || serialized.isEmpty
        ? serialized
        : serialized.skip(serialized.length - 1);
    final entries = <Map<String, dynamic>>[];
    for (final raw in selected) {
      final typeIndex = raw['type'];
      if (typeIndex is! int ||
          typeIndex < 0 ||
          typeIndex >= SearchHistoryItemType.values.length ||
          raw['data'] is! Map) {
        continue;
      }
      final type = SearchHistoryItemType.values[typeIndex];
      final data = Map<String, dynamic>.from(raw['data'] as Map);
      final id = data['id']?.toString();
      if (id == null || id.isEmpty) continue;
      final platformId = data['platformId']?.toString() ?? 'deezer';
      entries.add({
        'type': type.name.toLowerCase(),
        'platformId': platformId,
        'itemId': id,
        'data': _sanitizeSearchHistoryData(data),
      });
    }
    return entries;
  }

  /// Merge remote entries into local history, preserving the server's order
  /// for shared entries and keeping local-only entries.
  Future<void> mergeSearchHistoryFromSync(List<dynamic> entries) async {
    searchHistory ??= [];
    final remote = entries.whereType<Map>().toList()
      ..sort(
        (a, b) =>
            ((a['updatedAtMs'] as num?)?.toInt() ?? 0).compareTo(
              (b['updatedAtMs'] as num?)?.toInt() ?? 0,
            ),
      );
    var changed = false;
    for (final raw in remote) {
      final typeName = raw['type']?.toString().toUpperCase();
      final typeIndex = SearchHistoryItemType.values.indexWhere(
        (type) => type.name == typeName,
      );
      final rawData = raw['data'];
      if (typeIndex < 0 || rawData is! Map) continue;
      final data = Map<String, dynamic>.from(rawData);
      final itemId = raw['itemId']?.toString();
      if (itemId == null || itemId.isEmpty) continue;
      data['id'] = itemId;
      data['platformId'] = raw['platformId']?.toString() ?? 'deezer';
      try {
        final item = _searchHistoryItemFromJson({
          'type': typeIndex,
          'data': data,
        });
        final key = _searchHistorySyncKey(item);
        searchHistory!.removeWhere((existing) => _searchHistorySyncKey(existing) == key);
        searchHistory!.add(item);
        changed = true;
      } catch (_) {
        // Ignore entries written by unsupported or malformed clients.
      }
    }
    if (!changed) return;
    if (searchHistory!.length > 50) {
      searchHistory!.removeRange(0, searchHistory!.length - 50);
    }
    await save();
  }

  static String _searchHistorySyncKey(SearchHistoryItem item) {
    final data = item.data;
    String? platformId;
    String? id;
    try {
      platformId = data.platformId?.toString();
      id = data.id?.toString();
    } catch (_) {}
    return '${item.type.name}:${platformId ?? 'deezer'}:${id ?? ''}';
  }

  static Map<String, dynamic> _sanitizeSearchHistoryData(
    Map<String, dynamic> data,
  ) => _sanitizeSearchHistoryValue(data) as Map<String, dynamic>;

  static Object? _sanitizeSearchHistoryValue(Object? value) {
    if (value is List) {
      return value.map(_sanitizeSearchHistoryValue).toList();
    }
    if (value is Map) {
      return Map<String, dynamic>.fromEntries(
        value.entries.where((entry) {
          final key = entry.key.toString();
          return !RegExp(
            r'(token|secret|password|playbackdetails|credential|authorization|license|cookie|transcodings|lyrics|fallback|contributors|toptracks|similarartists|playlists|albums|tracks|highlight)',
            caseSensitive: false,
          ).hasMatch(key);
        }).map(
          (entry) => MapEntry(
            entry.key.toString(),
            _sanitizeSearchHistoryValue(entry.value),
          ),
        ),
      );
    }
    return value;
  }

  //Save, load
  static Future<String> getPath() async {
    return p.join((await getFlavorSupportDirectory()).path, 'metacache.json');
  }

  static Future wipe() async {
    if (kIsWeb) {
      await WebBackend.deleteState('metacache');
      return;
    }
    String cacheFilePath = await Cache.getPath();
    if (await File(cacheFilePath).exists()) {
      await File(cacheFilePath).delete();
    }
  }

  static Future<Cache> load() async {
    if (kIsWeb) {
      final raw = WebBackend.readState('metacache');
      if (raw == null || raw.isEmpty) {
        final c = Cache();
        await c.save();
        return c;
      }
      try {
        return Cache.fromJson(jsonDecode(raw));
      } catch (_) {
        return Cache();
      }
    }
    File file = File(await Cache.getPath());
    //Doesn't exist, create new
    if (!(await file.exists())) {
      Cache c = Cache();
      await c.save();
      return c;
    }
    Map<String, dynamic> cacheJson = {};
    String fileContent = await file.readAsString();
    if (fileContent.isNotEmpty) {
      cacheJson = jsonDecode(fileContent);
    }
    final loaded = Cache.fromJson(cacheJson);
    if (loaded.history.isNotEmpty) {
      loaded.history = loaded.history.map(trimHistoryTrack).toList();
    }
    return loaded;
  }

  /// Strips heavy/duplicate sub-objects (`lyrics`, `fallback`, `navigableArtists`)
  /// from history entries so `metacache.json` and Dart heap stay lean.
  static Track trimHistoryTrack(Track t) {
    return Track(
      id: t.id,
      platformId: t.platformId,
      title: t.title,
      album: t.album == null
          ? null
          : Album(
              id: t.album!.id,
              platformId: t.album!.platformId,
              title: t.album!.title,
              art: t.album!.art,
            ),
      artists: t.artists
          ?.map(
            (a) => Artist(
              id: a.id,
              platformId: a.platformId,
              name: a.name,
            ),
          )
          .toList(growable: false),
      duration: t.duration,
      albumArt: t.albumArt,
      trackNumber: t.trackNumber,
      diskNumber: t.diskNumber,
      explicit: t.explicit,
      favorite: t.favorite,
    );
  }

  bool _saving = false;
  bool _saveAgain = false;
  Timer? _saveDebounce;

  /// Schedules a save shortly in the future, collapsing bursts of requests
  /// (e.g. rapid track skips) into one serialization + write.
  void scheduleSave({Duration delay = const Duration(seconds: 3)}) {
    _saveDebounce?.cancel();
    _saveDebounce = Timer(delay, () {
      _saveDebounce = null;
      unawaited(save());
    });
  }

  static Future<void> _writeCacheInBackground(
    String path,
    Map<String, dynamic> snapshot,
  ) => runInBackground(() {
    final encoded = jsonEncode(snapshot, toEncodable: Cache._encodeJsonModel);
    final tmp = File('$path.tmp');
    tmp.writeAsStringSync(encoded);
    tmp.renameSync(path);
  });

  /// Persists the cache. Concurrent calls are coalesced into one follow-up
  /// write so writes never overlap, and the file is replaced atomically.
  Future save() async {
    _saveAgain = true;
    if (_saving) return;
    _saving = true;
    try {
      while (_saveAgain) {
        _saveAgain = false;
        try {
          if (history.length > 500) {
            history.removeRange(0, history.length - 500);
          }
          if (history.isNotEmpty) {
            history = history.map(trimHistoryTrack).toList();
          }
          if (kIsWeb) {
            final encoded = jsonEncode(toJson(), toEncodable: _encodeJsonModel);
            await WebBackend.writeState('metacache', encoded);
          } else {
            final path = await Cache.getPath();
            final snapshot = toJson();
            await _writeCacheInBackground(path, snapshot);
          }
          SaturnConnectService.instance.notifyLocalHistoryChanged();
          SaturnConnectService.instance.notifyLocalSettingsChanged();
        } catch (e, stack) {
          // A failed save must not wedge future saves.
          // ignore: avoid_print
          print('Could not save cache: $e\n$stack');
        }
      }
    } finally {
      _saving = false;
    }
  }

  //JSON
  factory Cache.fromJson(Map<String, dynamic> json) => _$CacheFromJson(json);
  Map<String, dynamic> toJson() {
    threadsWarning = threadsWarning == true;
    return _$CacheToJson(this);
  }

  /// Cache fields include model objects inside lists and maps. The generated
  /// serializers leave some of those nested objects unconverted, so convert
  /// them at the JSON encoder boundary as well.
  static Object? _encodeJsonModel(Object? value) {
    try {
      return (value as dynamic).toJson();
    } on NoSuchMethodError catch (error) {
      throw JsonUnsupportedObjectError(value, cause: error);
    }
  }

  //Search History JSON
  static List<SearchHistoryItem> _searchHistoryFromJson(List<dynamic>? json) {
    return (json ?? [])
        .map<SearchHistoryItem?>((i) {
          try {
            return _searchHistoryItemFromJson(i);
          } catch (_) {
            return null;
          }
        })
        .whereType<SearchHistoryItem>()
        .toList();
  }

  static SearchHistoryItem _searchHistoryItemFromJson(
    Map<String, dynamic> json,
  ) {
    SearchHistoryItemType type = SearchHistoryItemType.values[json['type']];
    dynamic data;
    switch (type) {
      case SearchHistoryItemType.TRACK:
        data = Track.fromJson(json['data']);
        break;
      case SearchHistoryItemType.ALBUM:
        data = Album.fromJson(json['data']);
        break;
      case SearchHistoryItemType.ARTIST:
        data = Artist.fromJson(json['data']);
        break;
      case SearchHistoryItemType.PLAYLIST:
        data = Playlist.fromJson(json['data']);
        break;
      case SearchHistoryItemType.RADIO:
        data = LiveRadio.fromJson(json['data']);
        break;
    }
    return SearchHistoryItem(data, type);
  }

  static List<Map<String, dynamic>> _searchHistoryToJson(
    List<SearchHistoryItem>? data,
  ) => (data ?? [])
      .map<Map<String, dynamic>?>((i) {
        try {
          final serializedData = i.data is Map ? i.data : i.data?.toJson();
          if (serializedData == null) return null;
          return {'type': i.type.index, 'data': serializedData};
        } catch (_) {
          return null;
        }
      })
      .whereType<Map<String, dynamic>>()
      .toList();
}

@JsonSerializable()
class SearchHistoryItem {
  dynamic data;
  SearchHistoryItemType type;

  SearchHistoryItem(this.data, this.type);
}

enum SearchHistoryItemType { TRACK, ALBUM, ARTIST, PLAYLIST, RADIO }
