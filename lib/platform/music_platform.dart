import 'dart:typed_data';

import 'package:saturn/service/saturn_audio_models.dart';
import 'package:material_ui/material_ui.dart';

import '../api/definitions.dart';
import 'download_metadata.dart';
import 'platform_capabilities.dart';
import 'song_recognition.dart';
import 'stream_provider.dart';
import 'platform_settings.dart';

/// Represents a link parsed from a platform URL.
class PlatformLinkResponse {
  final PlatformLinkType type;
  final String id;
  final String platformId;

  const PlatformLinkResponse({
    required this.type,
    required this.id,
    required this.platformId,
  });
}

enum PlatformLinkType { track, album, artist, playlist }

/// A named collection of suggested tracks for adding to a playlist (e.g.
/// "Suggested tracks", "Favourite tracks", "Top tracks", or another playlist).
class PlaylistSuggestionSource {
  final String id;
  final String title;
  final List<Track> tracks;
  final Future<List<Track>> Function()? onRefresh;

  const PlaylistSuggestionSource({
    required this.id,
    required this.title,
    required this.tracks,
    this.onRefresh,
  });
}

/// A page from the tracks library. Unlike playlist pages, this carries the
/// provider's authoritative total when one is available.
class TrackPageResponse {
  final List<Track> tracks;
  final bool hasMore;
  final int? totalCount;

  const TrackPageResponse({
    required this.tracks,
    required this.hasMore,
    this.totalCount,
  });
}

/// Metadata sent to Last.fm when a track is scrobbled.
class ScrobbleMetadata {
  final String title;
  final String artist;
  final String? album;

  const ScrobbleMetadata({
    required this.title,
    required this.artist,
    this.album,
  });
}

/// One page of a platform's listening history. Cursors are opaque to the UI.
class HistoryTrackPage {
  final List<Track> tracks;
  final String? nextCursor;

  const HistoryTrackPage({required this.tracks, this.nextCursor});
}

/// Defines a platform-specific quick access item for the search screen.
class QuickAccessItem {
  final String title;
  final Widget icon;
  final Color color;
  final void Function(BuildContext context) onTap;

  const QuickAccessItem({
    required this.title,
    required this.icon,
    required this.color,
    required this.onTap,
  });
}

/// An app-icon shortcut that a platform can expose on mobile launchers.
class PlatformAppShortcut {
  final String id;
  final String title;
  final String icon;

  const PlatformAppShortcut({
    required this.id,
    required this.title,
    required this.icon,
  });
}

enum ArtistPageSectionPosition {
  top,
  beforeTracks,
  afterTracks,
  afterAlbums,
  end,
}

class ArtistPageSection {
  final ArtistPageSectionPosition position;
  final String title;
  final int previewLimit;
  final bool showMore;
  final Future<List<dynamic>> Function(int? limit) loadItems;
  final List<dynamic> Function()? getCachedItems;
  final Widget Function(BuildContext context, dynamic item, List<dynamic> items)
  itemBuilder;

  const ArtistPageSection({
    required this.position,
    required this.title,
    required this.loadItems,
    required this.itemBuilder,
    this.previewLimit = 5,
    this.showMore = true,
    this.getCachedItems,
  });
}

Future<List<dynamic>> artistPageSectionItems<T>(
  List<T> items,
  int? limit,
) async => List<dynamic>.of(limit == null ? items : items.take(limit));

/// Extensible data model for track details pages.
class TrackPageData {
  final Track track;
  final String? bio;
  final Album? album;
  final Lyrics? lyrics;
  final String? lyricsWriters;
  final String? lyricsCopyright;
  final List<Track>? similarTracks;
  final List<TrackPageChipGroup>? chipGroups;
  final TrackCommunityRating? rating;
  final Map<String, dynamic>? details;
  final Map<String, String>? credits;
  final String? disclaimer;
  final String? disclaimerUpdatedDate;
  final String? disclaimerUpdatedBy;
  final Map<String, dynamic>? custom;

  const TrackPageData({
    required this.track,
    this.bio,
    this.album,
    this.lyrics,
    this.lyricsWriters,
    this.lyricsCopyright,
    this.similarTracks,
    this.chipGroups,
    this.rating,
    this.details,
    this.credits,
    this.disclaimer,
    this.disclaimerUpdatedDate,
    this.disclaimerUpdatedBy,
    this.custom,
  });
}

class TrackPageChipGroup {
  final String title;
  final List<String> chips;

  const TrackPageChipGroup({required this.title, required this.chips});
}

class TrackCommunityRating {
  final int totalVotes;
  final String? date;
  final int masterpiece;
  final int amazing;
  final int good;
  final int bad;

  const TrackCommunityRating({
    required this.totalVotes,
    this.date,
    this.masterpiece = 0,
    this.amazing = 0,
    this.good = 0,
    this.bad = 0,
  });
}

enum TrackPageSectionType {
  featuredAlbum,
  bio,
  tags,
  rating,
  details,
  credits,
  disclaimer,
  lyrics,
  similarTracks,
}

class TrackPageSection {
  final TrackPageSectionType? type;
  final String? title;
  final Widget Function(BuildContext context)? builder;

  /// A custom platform-provided section widget.
  const TrackPageSection({
    this.title,
    required Widget Function(BuildContext context) this.builder,
  }) : type = null;

  /// A built-in [TrackDetails] section rendered from [TrackPageData].
  const TrackPageSection.standard(TrackPageSectionType this.type)
    : title = null,
      builder = null;
}

/// Result of a login attempt.
class AuthResult {
  final bool success;
  final String? error;

  const AuthResult.success() : success = true, error = null;
  const AuthResult.failure(this.error) : success = false;
}

/// What a live radio station is playing right now.
class RadioNowPlaying {
  /// Song on air, or null when unknown.
  final Track? track;

  /// When the station started the song, on the device clock. The player
  /// accounts for its stream buffer before showing progress and synced lyrics.
  /// Null if the station can't tell.
  final DateTime? startedAt;

  /// Title to show instead of the default "artist - title" composition.
  final String? displayTitle;

  const RadioNowPlaying({this.track, this.startedAt, this.displayTitle});
}

/// The abstract interface every music platform plugin must implement.
/// Deezer and SoundCloud each provide a concrete class.
///
/// Capability flags (via [capabilities]) tell the UI and download pipeline
abstract class MusicPlatform {
  List<Playlist>? _cachedUserPlaylists;
  SortType? _cachedUserPlaylistSortType;
  bool _cachedUserPlaylistReverse = false;
  String _cachedUserPlaylistQuery = '';
  int _userPlaylistCacheGeneration = 0;
  final Map<String, List<Track>> _sortedPlaylistTrackCache = {};

  /// Clears a playlist's sorted snapshot after its contents change.
  void invalidatePlaylistTracksCache([String? playlistId]) {
    if (playlistId == null) {
      _sortedPlaylistTrackCache.clear();
    } else {
      _sortedPlaylistTrackCache.removeWhere(
        (key, _) => key.startsWith('$playlistId:'),
      );
    }
  }

  /// Clears the sorted playlist snapshot after a playlist/library mutation.
  void invalidateUserPlaylistsCache() {
    _userPlaylistCacheGeneration++;
    _cachedUserPlaylists = null;
    _cachedUserPlaylistSortType = null;
    _cachedUserPlaylistReverse = false;
    _cachedUserPlaylistQuery = '';
  }
  // ---------------------------------------------------------------------------
  // Identity
  // ---------------------------------------------------------------------------

  /// Stable machine identifier, e.g. "deezer", "soundcloud".
  String get platformId;

  /// Human-readable display name, e.g. "Deezer", "SoundCloud".
  String get platformName;

  /// Allows a platform to convert display metadata into Last.fm metadata.
  /// Platforms can use this for feeds whose display title contains the artist
  /// or whose playback artist differs from the original recording artist.
  ScrobbleMetadata scrobbleMetadata(MediaItem item) => ScrobbleMetadata(
    title: item.title,
    artist: item.artist ?? item.displaySubtitle ?? '',
    album: item.album,
  );

  /// Icon to show in the platform switcher.
  IconData get platformIcon;

  /// Optional Widget to use instead of the icon font.
  Widget buildPlatformIcon({double size = 24, Color? color}) {
    return Icon(platformIcon, size: size, color: color);
  }

  /// What this platform supports.
  PlatformCapabilities get capabilities;

  /// Settings models to be rendered in the platform-specific settings screen.
  List<PlatformSetting> get settings => [];

  /// Refreshes any account-backed platform settings from the remote service
  /// when the Platforms settings screen is opened.
  Future<void> refreshSettings() async {}

  /// Quick access items to display on the search screen for this platform.
  List<QuickAccessItem> get searchQuickAccessItems => [];

  /// Platform-specific app-icon shortcuts. The app reserves one of two slots
  /// for the generic Favorites shortcut when library sync is supported.
  List<PlatformAppShortcut> get appShortcuts => const [];

  /// Handles an [appShortcuts] action selected from the app icon.
  Future<void> handleAppShortcut(String id) async {}

  /// Extra entries a platform wants appended to the default context menus
  /// (track, album, artist, playlist, show). [item] is the model object the
  /// menu was opened for.
  List<Widget> getExtraMenuOptions(BuildContext context, Object item) =>
      const [];

  /// Optional platform-specific sections to append to an artist detail page.
  List<ArtistPageSection> buildArtistPageSections(
    BuildContext? context,
    Artist artist,
  ) => const [];

  /// Optional ordered list of sections to render on the track details page.
  /// Platforms can mix built-in [TrackPageSection.standard] entries with custom
  /// [TrackPageSection] widgets in any order. When empty, [TrackDetails] uses
  /// its default section order from [TrackPageData].
  List<TrackPageSection> buildTrackPageSections(
    BuildContext context,
    Track track,
    TrackPageData? data,
  ) => const [];

  /// Fetches platform-specific extended track details (bio, tags, rating, etc.).
  Future<TrackPageData?> getTrackPageData(String trackId) async => null;

  // ---------------------------------------------------------------------------
  // Auth
  // ---------------------------------------------------------------------------

  Future<bool> isLoggedIn();

  /// Authenticate using platform-specific [credentials].
  Future<AuthResult> login(Map<String, dynamic> credentials);

  Future<void> logout();

  /// Gets the currently logged in user ID, if available.
  String? get currentUserId;

  /// Gets the currently logged in user name, if available.
  String? get currentUserName;

  /// The playlist ID representing user's favorite tracks, if applicable.
  String? get favoritesPlaylistId => null;

  List<Track>? _cachedSortedFavorites;
  Sorting? _cachedSort;

  /// Drop the in-memory sorted favorites snapshot after a library mutation.
  void invalidateFavoriteTracksCache() {
    _cachedSortedFavorites = null;
    _cachedSort = null;
  }

  /// Returns all favorite tracks for the user (unpaginated).
  /// Subclasses can override this to return their full favorites list directly.
  Future<List<Track>> getAllFavoriteTracks() async {
    final favId = favoritesPlaylistId;
    if (favId != null) {
      final p = await getFullPlaylist(favId);
      return p.tracks ?? [];
    }
    return [];
  }

  /// Gets favorite tracks for the currently active user.
  /// When [sort] is active, fetches [getAllFavoriteTracks], applies [applySorting],
  /// and returns the requested page slice.
  Future<TrackPageResponse> getFavoriteTracks({
    int start = 0,
    int limit = 100,
    Sorting? sort,
  }) async {
    final needsSort =
        sort != null && (sort.reverse || sort.type != SortType.DEFAULT);
    if (needsSort) {
      if (start == 0 ||
          _cachedSortedFavorites == null ||
          _cachedSort?.type != sort.type ||
          _cachedSort?.reverse != sort.reverse) {
        _cachedSortedFavorites =
            (await getAllFavoriteTracks()).applySorting(sort);
        _cachedSort = Sorting(
          type: sort.type,
          reverse: sort.reverse,
          sourceType: sort.sourceType,
          id: sort.id,
        );
      }
      final all = _cachedSortedFavorites!;
      final reportedCount = await getFavoriteTrackCount();
      // A provider can return a page-sized or otherwise stale count. The
      // sorted snapshot is the complete liked-track collection, so it is the
      // minimum trustworthy total whenever it is larger.
      final totalCount = reportedCount == null || reportedCount < all.length
          ? all.length
          : reportedCount;
      return TrackPageResponse(
        tracks: all.skip(start).take(limit).toList(),
        hasMore: all.length > start + limit,
        totalCount: totalCount,
      );
    }
    _cachedSortedFavorites = null;
    _cachedSort = null;
    final favId = favoritesPlaylistId;
    if (favId != null) {
      final tracks = await getPlaylistTracks(favId, start, nb: limit + 1);
      return TrackPageResponse(
        tracks: tracks.take(limit).toList(),
        hasMore: tracks.length > limit,
        totalCount: await getFavoriteTrackCount(),
      );
    }
    final all = await getAllFavoriteTracks();
    return TrackPageResponse(
      tracks: all.skip(start).take(limit).toList(),
      hasMore: all.length > start + limit,
      totalCount: all.length,
    );
  }

  /// Returns the provider's authoritative favourites count when available.
  /// This is deliberately part of the tracks-library contract, not playlist
  /// pagination.
  Future<int?> getFavoriteTrackCount() async {
    final id = favoritesPlaylistId;
    if (id == null) return null;
    final playlist = await getPlaylist(id, limit: 1);
    return playlist.trackCount;
  }

  /// Builds the login UI widget for this platform.
  Widget buildLoginWidget({required VoidCallback onSuccess});

  // ---------------------------------------------------------------------------
  // Search
  // ---------------------------------------------------------------------------

  Future<SearchResults> search(String query);
  Future<List<String>> searchSuggestions(String query);

  // ---------------------------------------------------------------------------
  // Content fetching
  // ---------------------------------------------------------------------------

  Future<Track> getTrack(String id);
  Future<List<Track>> getTracks(List<String> ids);
  Future<Album> getAlbum(String id);
  Future<Artist> getArtist(String id);
  Future<List<Track>> getArtistTopTracks(String artistId);

  /// Fetch a playlist.  Implementations should respect [limit] where possible.
  Future<Playlist> getPlaylist(String id, {int limit = 100});
  Future<Playlist> getFullPlaylist(String id);

  /// Returns a page from a playlist, applying [sort] to its complete contents
  /// before slicing. Platforms may override this to use native sort/pagination.
  Future<PaginatedTrackList> getPlaylistTracksPage({
    required String id,
    int start = 0,
    int limit = 25,
    Sorting? sort,
  }) async {
    final needsSort =
        sort != null && (sort.reverse || sort.type != SortType.DEFAULT);
    final pageStart = start < 0 ? 0 : start;
    final pageLimit = limit < 1 ? 1 : limit;
    List<Track> all;
    if (needsSort) {
      final activeSort = sort;
      final cacheKey = '$id:${activeSort.type.name}:${activeSort.reverse}';
      all = _sortedPlaylistTrackCache[cacheKey] ??= (await getFullPlaylist(id))
          .tracks
          ?.applySorting(activeSort) ?? [];
    } else {
      final page = await getPlaylistTracks(id, pageStart, nb: pageLimit + 1);
      return PaginatedTrackList(
        tracks: page.take(pageLimit).toList(),
        hasMore: page.length > pageLimit,
      );
    }
    return PaginatedTrackList(
      tracks: all.skip(pageStart).take(pageLimit).toList(),
      hasMore: all.length > pageStart + pageLimit,
    );
  }

  /// Fetch lyrics. Returns an error [Lyrics] if unsupported.
  Future<Lyrics> getLyrics(String trackId);

  /// Formats the search query used for third-party lyric providers.
  /// Subclasses can override this to optimize searches for their specific platform.
  String getLyricsSearchQuery(Track track) {
    final artistStr = track.artistString ?? '';
    return '${track.title} $artistStr'.trim();
  }

  String getShareUrl(String type, String id);

  // ---------------------------------------------------------------------------
  // Library (read)
  // ---------------------------------------------------------------------------

  Future<List<Playlist>> getUserPlaylists();

  /// Returns the user's playlists sorted across the full library, then paged.
  /// Platforms with native sorted pagination can override this method.
  Future<PaginatedPlaylistList> getUserPlaylistsPage({
    int start = 0,
    int limit = 100,
    Sorting? sort,
    String query = '',
    bool refresh = false,
  }) async {
    final sortType = sort?.type ?? SortType.DEFAULT;
    final reverse = sort?.reverse ?? false;
    final normalizedQuery = query.trim().toLowerCase();
    final shouldLoad = refresh ||
        _cachedUserPlaylists == null ||
        _cachedUserPlaylistSortType != sortType ||
        _cachedUserPlaylistReverse != reverse ||
        _cachedUserPlaylistQuery != normalizedQuery;
    if (shouldLoad) {
      final generation = _userPlaylistCacheGeneration;
      final all = await getUserPlaylists();
      final sorted = all.applyPlaylistSorting(sort, query: normalizedQuery);
      if (generation == _userPlaylistCacheGeneration) {
        _cachedUserPlaylists = sorted;
        _cachedUserPlaylistSortType = sortType;
        _cachedUserPlaylistReverse = reverse;
        _cachedUserPlaylistQuery = normalizedQuery;
      }
      final pageEnd = (start < 0 ? 0 : start) + (limit < 1 ? 1 : limit);
      final pageStart = start < 0 ? 0 : start;
      return PaginatedPlaylistList(
        playlists: sorted.skip(pageStart).take(limit < 1 ? 1 : limit).toList(),
        hasMore: sorted.length > pageEnd,
      );
    }

    final all = _cachedUserPlaylists!;
    final pageStart = start < 0 ? 0 : start;
    final pageLimit = limit < 1 ? 1 : limit;
    return PaginatedPlaylistList(
      playlists: all.skip(pageStart).take(pageLimit).toList(),
      hasMore: all.length > pageStart + pageLimit,
    );
  }

  Future<List<Album>> getUserAlbums();
  Future<List<Artist>> getUserArtists();
  Future<List<Show>> getUserShows();

  /// Returns a list of favourite track IDs (for quick in-memory lookup).
  Future<List<String>?> getFavoriteTrackIds();
  Future<List<String>?> getFavoritePlaylistIds();

  /// Optional signed-in listening history, newest play first.
  Future<HistoryTrackPage> getHistoryTracks({
    String? cursor,
    int limit = 50,
  }) async => const HistoryTrackPage(tracks: []);

  /// Returns the QueueSource to use when playing favorites.
  QueueSource get favoritesQueueSource => QueueSource(
    id: 'favorites_$platformId',
    text: 'Favorites',
    source: 'favorites_page',
  );

  // ---------------------------------------------------------------------------
  // Library mutations (favourites)
  // ---------------------------------------------------------------------------

  Future<void> addFavoriteTrack(String id);
  Future<void> removeFavoriteTrack(String id);
  Future<void> addFavoriteAlbum(String id);
  Future<void> removeFavoriteAlbum(String id);
  Future<void> addFavoriteArtist(String id);
  Future<void> removeFavoriteArtist(String id);

  /// Dislikes a track to improve algorithmic recommendations (Flow/Radio).
  Future<void> dislikeTrack(String id);

  // ---------------------------------------------------------------------------
  // Playlist mutations
  // ---------------------------------------------------------------------------

  Future<void> addFavoritePlaylist(String id);
  Future<void> removeFavoritePlaylist(String id);

  Future<String> createPlaylist(
    String title, {
    String description = '',
    int status = 0,
    List<String> trackIds = const [],
  });
  Future<void> updatePlaylist(
    String id,
    String title, {
    String description = '',
    int status = 0,
  });
  Future<void> deletePlaylist(String id);
  Future<void> addToPlaylist(String trackId, String playlistId);
  Future<void> removeFromPlaylist(String trackId, String playlistId);

  /// Returns platform-native suggested track sources for adding tracks to
  /// [playlistId] (e.g. Deezer's Playlist Assistant or YouTube Music's
  /// playlist suggestions). Platforms without a native endpoint return empty
  /// and the UI falls back to listening history, favorites, and user playlists.
  Future<List<PlaylistSuggestionSource>> getPlaylistSuggestions(
    String playlistId,
  ) async => const [];

  /// Optional custom screen for adding tracks to [playlist] (e.g., Deezer's
  /// "My MP3s" uploader). Returning `null` uses the default
  /// `PlaylistAddTracksScreen`.
  ///
  /// The returned screen may invoke [onTrackAdded]/[onTrackRemoved] and/or pop
  /// with `true` to signal that the playlist should reload.
  Widget? buildPlaylistAddTracksScreen(
    BuildContext context,
    Playlist playlist, {
    ValueChanged<Track>? onTrackAdded,
    ValueChanged<Track>? onTrackRemoved,
  }) => null;

  /// Optional custom label for the top "Add tracks" row in editable playlists.
  String? playlistAddTracksLabel(Playlist playlist) => null;

  /// Optional custom icon for the top "Add tracks" row in editable playlists.
  IconData? playlistAddTracksIcon(Playlist playlist) => null;

  /// Whether normal catalog tracks can be added to [playlist] from the track
  /// context menu. Override to return `false` for special playlists like
  /// Deezer's "My MP3s" (which only accepts uploaded MP3 files).
  bool supportsAddingCatalogTracks(Playlist playlist) => true;

  // ---------------------------------------------------------------------------
  // Discovery
  // ---------------------------------------------------------------------------

  Future<HomePage> getHomePage();
  Widget getHomeWidget(BuildContext context);

  Listenable? get homeQuickAccessListenable => null;
  Future<List<HomePageItem>> getPinnedHomePageItems() async => [];
  bool get supportsHomeQuickAccessEditor => false;
  void openHomeQuickAccessEditor(BuildContext context) {}
  Widget buildHomeFlowItem(BuildContext context, HomePageItem item) =>
      const SizedBox.shrink();

  /// Builds homepage rows whose presentation belongs to a platform.
  /// Return null to let the shared homepage renderer handle [item].
  Widget? buildPlatformHomeItem(BuildContext context, HomePageItem item) =>
      null;

  /// Builds custom homepage sections whose presentation belongs to a platform.
  /// Return null to let the shared homepage renderer handle [section].
  Widget? buildPlatformHomeSection(
    BuildContext context,
    HomePageSection section,
  ) => null;

  /// Handles platform-specific home section links. Return false to use the
  /// shared channel navigation fallback.
  bool handleHomeSectionNavigation(
    BuildContext context,
    String path, {
    String? title,
  }) => false;

  bool isPlayableHomeSectionPath(String path) => false;

  /// Handles platform-specific home item playback. Return false to use the
  /// shared playback behavior.
  bool handleHomeItemTap(BuildContext context, HomePageItem item) => false;

  /// Get a curated generic explore/browse page.
  Future<HomePage> getExplorePage();
  Widget getExploreWidget(BuildContext context);
  Future<HomePage> getChannel(String target);
  Future<List<Track>> getFlow({String? type});
  Future<SmartTrackList> getSmartTrackList(String id);
  Future<List<Track>> getSmartRadio(String artistId);
  Future<List<Track>> getLibraryShuffle({int start = 0});
  Future<List<Track>> getMix(String trackId);

  // ---------------------------------------------------------------------------
  // Radio
  // ---------------------------------------------------------------------------

  /// Fetches a playable direct stream URL for a live radio station.
  Future<String?> getRadioStreamUrl(String id) => Future.value(null);

  /// Fetches the currently playing track for a live radio station, or null if unknown.
  Future<Track?> getRadioNowPlaying(String id) => Future.value(null);

  /// Streams the currently playing track for a live radio station.
  Stream<Track?> getRadioNowPlayingStream(String id) => Stream.empty();

  /// Like [getRadioNowPlayingStream], but may also carry when the song started
  /// so the player can show progress and play time-synced lyrics. Platforms
  /// that only know the track don't need to override this.
  Stream<RadioNowPlaying> getRadioInfoStream(String id) =>
      getRadioNowPlayingStream(
        id,
      ).map((track) => RadioNowPlaying(track: track));

  /// Whether [getRadioInfoStream] reports when songs start, enabling progress
  /// and time-synced lyrics for this platform's radio.
  bool get supportsRadioTiming => false;

  /// Platform-specific correction applied only to the displayed radio position.
  Duration radioPositionAdjustment(String stationId) => Duration.zero;

  // ---------------------------------------------------------------------------
  // Shows / podcasts
  // ---------------------------------------------------------------------------

  Future<List<ShowEpisode>> getShowEpisodes(String showId);
  Future<PaginatedShowEpisodeList> getShowEpisodesPage(
    String showId, {
    int start = 0,
    int limit = 50,
  });

  Future<bool> isFavoriteShow(String id);
  Future<void> addFavoriteShow(String id);
  Future<void> removeFavoriteShow(String id);

  /// Returns the signed-in user's profile picture URL on this platform, if available.
  /// Used by Listen Together / Clubs so users can pick an avatar from any logged-in platform.
  Future<String?> getUserAvatarUrl() async => null;

  /// Identify a song from 16 kHz mono signed 16-bit little-endian PCM audio.
  ///
  /// Defaults to the built-in keyless Shazam acoustic fingerprinter and
  /// resolves the match onto this platform via [resolveRecognizedTrack].
  /// Platforms with their own native recognition API can override this method.
  Future<SongRecognitionResult> recognizeSong(
    Uint8List pcm16Mono16k, {
    required int sampleDurationMs,
  }) async {
    final signature = await ShazamSignatureGenerator.fromI16Async(
      pcm16Mono16k,
    );
    final result = await ShazamRecognitionClient.recognize(
      signature: signature,
      sampleDurationMs: sampleDurationMs,
      platformId: platformId,
    );
    Track? matched;
    try {
      matched = await resolveRecognizedTrack(result);
    } catch (_) {}
    if (matched != null) {
      matched.platformId = platformId;
    }
    return result.copyWith(matchedTrack: matched);
  }

  /// Resolves a [SongRecognitionResult] to a playable [Track] on this platform.
  ///
  /// Defaults to searching this platform for [SongRecognitionResult.searchQuery].
  Future<Track?> resolveRecognizedTrack(SongRecognitionResult result) async {
    final query = result.searchQuery;
    if (query.isEmpty) return null;
    final searchRes = await search(query);
    final tracks = searchRes.tracks;
    if (tracks == null || tracks.isEmpty) return null;
    return SongRecognitionMatcher.findBestMatch(tracks, result);
  }

  // ---------------------------------------------------------------------------
  // Streaming
  // ---------------------------------------------------------------------------

  StreamProvider getStreamProvider();

  /// A public, stable stream URL that can be played without the local proxy.
  Uri? directPlaybackUri(Track track) => null;

  /// Metadata and quality choices exposed to the generic download pipeline.
  Future<PlatformDownloadMetadata> getDownloadMetadata(String trackId);
  List<DownloadQualityOption> get availableDownloadQualities;

  // ---------------------------------------------------------------------------
  // Deep-link parsing
  // ---------------------------------------------------------------------------

  /// Returns null if the URL doesn't belong to this platform.
  Future<PlatformLinkResponse?> parseLink(String url);

  // ---------------------------------------------------------------------------
  // Listen logging
  // ---------------------------------------------------------------------------

  Future<void> logListen(
    String trackId,
    QueueSource? queue, {
    ListenLogDetails? details,
  });

  /// Optional lightweight start-of-playback notification (e.g. Deezer's
  /// initial `log.listen` `next_media` ping when a fresh queue starts).
  Future<void> logTrackStart(String trackId, {bool isEpisode = false}) async {}

  // ---------------------------------------------------------------------------
  // Discography paging
  // ---------------------------------------------------------------------------

  Future<List<Album>> getDiscographyPage(
    String artistId, {
    int start = 0,
    int nb = 50,
  });

  Future<List<Track>> getPlaylistTracks(String id, int start, {int nb = 100});

  // ---------------------------------------------------------------------------
  // Android Auto
  // ---------------------------------------------------------------------------

  /// Optional platform-specific Android Auto media items for a given screen ID.
  /// If null is returned, Android Auto uses the default capability-based resolver.
  Future<List<MediaItem>?> getAndroidAutoItems(String parentId) async => null;

  /// Optional platform-specific handler for playing an Android Auto item.
  /// Returns true if handled.
  Future<bool> playAndroidAutoItem(String id) async => false;
}

/// Detailed playback statistics and metadata for rich listen logging.
class ListenLogDetails {
  final Duration? listenDuration;
  final Duration? position;
  final Duration? trackDuration;
  final bool isPartial;
  final int seekCount;
  final int pauseCount;
  final bool? isNext;
  final bool? isShuffle;
  final String? format;
  final String? streamId;
  final String? nextTrackId;
  final String? nextTrackType;
  final DateTime? timestamp;
  final DateTime? listenTimestamp;
  final String? trackOwnerId;
  final int? queueIndex;
  final Map<String, dynamic>? payload;

  const ListenLogDetails({
    this.listenDuration,
    this.position,
    this.trackDuration,
    this.isPartial = false,
    this.seekCount = 0,
    this.pauseCount = 0,
    this.isNext,
    this.isShuffle,
    this.format,
    this.streamId,
    this.nextTrackId,
    this.nextTrackType,
    this.timestamp,
    this.listenTimestamp,
    this.trackOwnerId,
    this.queueIndex,
    this.payload,
  });
}
