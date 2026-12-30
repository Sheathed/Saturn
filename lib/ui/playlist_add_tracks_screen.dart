import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../api/cache.dart';
import '../api/definitions.dart';
import '../api/download.dart';
import '../platform/platform_manager.dart';
import '../platform/platform_registry.dart';
import '../translations.i18n.dart';
import '../utils/logging.dart';
import 'elements.dart';
import 'mobile_scrollbar.dart';
import 'tiles.dart';
import 'toast.dart';

class _TrackSourceTab {
  final String id;
  final String title;
  List<Track>? tracks;
  bool loading;
  final Future<List<Track>> Function()? loader;
  final Future<List<Track>> Function()? onRefresh;

  _TrackSourceTab({
    required this.id,
    required this.title,
    this.tracks,
    this.loader,
    this.onRefresh,
  }) : loading = false;
}

/// Full-screen / modal track picker for adding songs to a playlist.
///
/// Mirrors Deezer's Playlist Assistant layout (centered header, search pill,
/// horizontal source filter chips, and track table / list with instant add
/// actions) while working across all platforms and local playlists.
class PlaylistAddTracksScreen extends StatefulWidget {
  final Playlist playlist;
  final ValueChanged<Track>? onTrackAdded;
  final ValueChanged<Track>? onTrackRemoved;

  const PlaylistAddTracksScreen({
    super.key,
    required this.playlist,
    this.onTrackAdded,
    this.onTrackRemoved,
  });

  @override
  State<PlaylistAddTracksScreen> createState() =>
      _PlaylistAddTracksScreenState();
}

class _PlaylistAddTracksScreenState extends State<PlaylistAddTracksScreen> {
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _pageScrollController = ScrollController();
  final ScrollController _chipsScrollController = ScrollController();
  Timer? _searchDebounce;

  late int _trackCount;
  late Duration _totalDuration;
  final Set<String> _existingTrackKeys = <String>{};
  final Set<String> _pendingTrackKeys = <String>{};

  bool _initializingTabs = true;
  final List<_TrackSourceTab> _tabs = [];
  int _selectedTabIndex = 0;

  bool _searching = false;
  bool _refreshingTab = false;
  List<Track> _searchResults = const [];
  String _activeQuery = '';

  bool get _isLocalPlaylist =>
      widget.playlist.platformId == 'local' ||
      (widget.playlist.id?.startsWith('local_') ?? false);

  bool _matchesFavoritesId(String? id, String? favId) {
    if (id == null || id.isEmpty || favId == null || favId.isEmpty) {
      return false;
    }
    return id == favId || id == 'VL$favId';
  }

  bool get _isFavoritesPlaylist {
    if (_isLocalPlaylist) return false;
    final favId = PlatformManager.instance
        .getPlatform(widget.playlist.platformId)
        .favoritesPlaylistId;
    return _matchesFavoritesId(widget.playlist.id, favId);
  }

  String get _localPlaylistId {
    final id = widget.playlist.id ?? '';
    return id.startsWith('local_') ? id.substring(6) : id;
  }

  String _trackKey(Track track) => '${track.platformId}:${track.id ?? ''}';

  bool _isTrackInPlaylist(Track track) {
    if (_existingTrackKeys.contains(_trackKey(track))) return true;
    if (_isFavoritesPlaylist) {
      return cache.checkTrackFavorite(track);
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    final initialTracks = widget.playlist.tracks ?? const <Track>[];
    _trackCount = widget.playlist.trackCount ?? initialTracks.length;
    if (widget.playlist.duration != null &&
        widget.playlist.duration! > Duration.zero) {
      _totalDuration = widget.playlist.duration!;
    } else {
      var sum = Duration.zero;
      for (final t in initialTracks) {
        sum += t.duration ?? Duration.zero;
      }
      _totalDuration = sum;
    }
    for (final t in initialTracks) {
      if (t.id != null && t.id!.isNotEmpty) {
        _existingTrackKeys.add(_trackKey(t));
      }
    }
    unawaited(_loadSources());
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchController.dispose();
    _pageScrollController.dispose();
    _chipsScrollController.dispose();
    super.dispose();
  }

  List<Track> _historyTracksForPlatform(String? platformId) {
    final seen = <String>{};
    final result = <Track>[];
    for (final t in cache.history.reversed) {
      if (t.id == null || t.id!.isEmpty) continue;
      if (platformId != null && t.platformId != platformId) continue;
      final key = _trackKey(t);
      if (seen.add(key)) {
        result.add(t);
      }
      if (result.length >= 50) break;
    }
    return result;
  }

  Future<void> _loadSources() async {
    final tabs = <_TrackSourceTab>[];
    final targetPlatform = _isLocalPlaylist
        ? PlatformManager.instance.active
        : PlatformManager.instance.getPlatform(widget.playlist.platformId);
    final playlistId = widget.playlist.id ?? '';

    final favoritesId = targetPlatform.favoritesPlaylistId;
    final isEditingFavorites =
        !_isLocalPlaylist && _matchesFavoritesId(playlistId, favoritesId);

    bool isFavoritesDuplicateTitle(String title) {
      final lower = title.trim().toLowerCase();
      return lower == 'loved tracks' ||
          lower == 'favourite tracks' ||
          lower == 'favorite tracks' ||
          lower == 'liked music' ||
          lower == 'liked songs';
    }

    // 1. Platform-native playlist suggestions (Deezer Playlist Assistant,
    //    YouTube Music Suggestions shelf, etc.)
    if (!_isLocalPlaylist && playlistId.isNotEmpty) {
      try {
        final nativeSources = await targetPlatform.getPlaylistSuggestions(
          playlistId,
        );
        final hasNativeFavorites = nativeSources.any(
          (s) => s.id == 'favorite-tracks',
        );
        for (final src in nativeSources) {
          if (isEditingFavorites &&
              (src.id == 'favorite-tracks' ||
                  isFavoritesDuplicateTitle(src.title))) {
            continue;
          }
          if (hasNativeFavorites &&
              src.id != 'favorite-tracks' &&
              isFavoritesDuplicateTitle(src.title)) {
            continue;
          }
          tabs.add(
            _TrackSourceTab(
              id: src.id,
              title: src.title,
              tracks: src.tracks,
              onRefresh: src.onRefresh,
            ),
          );
        }
      } catch (e, st) {
        appLogger.warning(
          'Could not load native playlist suggestions for ${targetPlatform.platformId}',
          e,
          st,
        );
      }
    }

    // Deezer's PlaylistAssistant already returns Suggested, Favourite, Top,
    // and user playlists in one shot. For other platforms (or if Deezer
    // returned no sources), compose smart fallback tabs.
    final hasComprehensiveNativeTabs =
        targetPlatform.platformId == 'deezer' && tabs.length >= 2;

    if (!hasComprehensiveNativeTabs) {
      // Recently played / listening history
      final historyTracks = _historyTracksForPlatform(
        _isLocalPlaylist ? null : targetPlatform.platformId,
      );
      if (historyTracks.isNotEmpty) {
        tabs.add(
          _TrackSourceTab(
            id: 'recently-played',
            title: 'Recently played'.i18n,
            tracks: historyTracks,
          ),
        );
      }

      // Favourite tracks (lazy-loaded on selection)
      final addedFavoritesTab =
          !isEditingFavorites && targetPlatform.capabilities.supportsLibrarySync;
      if (addedFavoritesTab) {
        tabs.add(
          _TrackSourceTab(
            id: 'favorite-tracks',
            title: 'Favourite tracks'.i18n,
            loader: () async {
              final favs = await targetPlatform.getAllFavoriteTracks();
              final hasAddedDates = favs.any((t) => (t.addedDate ?? 0) > 0);
              if (hasAddedDates) {
                final sorted = List<Track>.of(favs)
                  ..sort(
                    (a, b) => (b.addedDate ?? 0).compareTo(a.addedDate ?? 0),
                  );
                return sorted.take(100).toList();
              }
              return favs.take(100).toList();
            },
          ),
        );
      }

      // User's other playlists on this platform (lazy-loaded per chip)
      try {
        final playlists = await targetPlatform.getUserPlaylists();
        int added = 0;
        for (final pl in playlists) {
          final plId = pl.id ?? '';
          final plTitle = (pl.title ?? '').trim();
          if (plId.isEmpty || plTitle.isEmpty) continue;
          if (!_isLocalPlaylist && plId == playlistId) continue;
          if (_matchesFavoritesId(plId, favoritesId)) {
            continue;
          }
          if ((addedFavoritesTab || isEditingFavorites) &&
              isFavoritesDuplicateTitle(plTitle)) {
            continue;
          }
          tabs.add(
            _TrackSourceTab(
              id: 'playlist:$plId',
              title: plTitle,
              loader: () async {
                final page = await targetPlatform.getPlaylistTracksPage(
                  id: plId,
                  start: 0,
                  limit: 60,
                );
                return page.tracks;
              },
            ),
          );
          added++;
          if (added >= 8) break;
        }
      } catch (e) {
        appLogger.fine(
          'Could not load user playlists for Add Tracks chips: $e',
        );
      }

      // Also include other local playlists when editing a local playlist
      if (_isLocalPlaylist) {
        try {
          final locals = await downloadManager.localPlaylistManager
              .getAllPlaylists();
          for (final lp in locals) {
            if (lp.id == _localPlaylistId || lp.trackIds.isEmpty) continue;
            tabs.add(
              _TrackSourceTab(
                id: 'local:${lp.id}',
                title: lp.title,
                loader: () => downloadManager.loadLocalPlaylistTracks(
                  lp,
                  start: 0,
                  limit: 60,
                ),
              ),
            );
          }
        } catch (_) {}
      }
    }

    if (!mounted) return;
    setState(() {
      _tabs
        ..clear()
        ..addAll(tabs);
      _selectedTabIndex = 0;
      _initializingTabs = false;
    });

    if (_tabs.isNotEmpty) {
      unawaited(_ensureTabLoaded(0));
    }
  }

  Future<void> _ensureTabLoaded(int index) async {
    if (index < 0 || index >= _tabs.length) return;
    final tab = _tabs[index];
    if (tab.tracks != null || tab.loading || tab.loader == null) return;
    setState(() => tab.loading = true);
    try {
      final loaded = await tab.loader!();
      if (!mounted) return;
      setState(() {
        tab.tracks = loaded;
        tab.loading = false;
      });
    } catch (e, st) {
      appLogger.warning('Failed to load tracks for tab ${tab.id}', e, st);
      if (!mounted) return;
      setState(() {
        tab.tracks = const [];
        tab.loading = false;
      });
    }
  }

  Future<void> _refreshCurrentTab() async {
    if (_selectedTabIndex < 0 || _selectedTabIndex >= _tabs.length) return;
    final tab = _tabs[_selectedTabIndex];
    if (tab.onRefresh == null || _refreshingTab) return;
    setState(() => _refreshingTab = true);
    try {
      final refreshed = await tab.onRefresh!();
      if (!mounted) return;
      setState(() {
        tab.tracks = refreshed;
        _refreshingTab = false;
      });
    } catch (e, st) {
      appLogger.warning('Failed to refresh suggestions tab ${tab.id}', e, st);
      if (!mounted) return;
      setState(() => _refreshingTab = false);
    }
  }

  void _onSearchChanged(String raw) {
    final query = raw.trim();
    _searchDebounce?.cancel();
    if (query.isEmpty) {
      setState(() {
        _activeQuery = '';
        _searching = false;
        _searchResults = const [];
      });
      return;
    }
    setState(() {
      _activeQuery = query;
      _searching = true;
    });
    _searchDebounce = Timer(const Duration(milliseconds: 350), () {
      unawaited(_performSearch(query));
    });
  }

  Future<void> _performSearch(String query) async {
    try {
      final results = <Track>[];
      if (_isLocalPlaylist) {
        final loggedInPlatforms =
            await PlatformRegistry.instance.loggedInPlatforms;
        final platforms = loggedInPlatforms.isNotEmpty
            ? loggedInPlatforms
            : [PlatformManager.instance.active];
        final responses = await Future.wait(
          platforms.map((p) async {
            try {
              final r = await p.search(query);
              return r.tracks ?? const <Track>[];
            } catch (_) {
              return const <Track>[];
            }
          }),
        );
        // Interleave results across logged-in platforms
        final maxLen = responses.fold<int>(
          0,
          (m, list) => list.length > m ? list.length : m,
        );
        for (int i = 0; i < maxLen && results.length < 60; i++) {
          for (final list in responses) {
            if (i < list.length) {
              results.add(list[i]);
            }
          }
        }
      } else {
        final platform = PlatformManager.instance.getPlatform(
          widget.playlist.platformId,
        );
        final r = await platform.search(query);
        results.addAll(r.tracks ?? const <Track>[]);
      }

      if (!mounted || _activeQuery != query) return;
      setState(() {
        _searchResults = results;
        _searching = false;
      });
    } catch (e, st) {
      appLogger.warning('Add Tracks search failed for "$query"', e, st);
      if (!mounted || _activeQuery != query) return;
      setState(() {
        _searchResults = const [];
        _searching = false;
      });
    }
  }

  Future<void> _toggleTrack(Track track) async {
    final trackId = track.id;
    if (trackId == null || trackId.isEmpty) return;
    final key = _trackKey(track);
    if (_pendingTrackKeys.contains(key)) return;

    final isRemoving = _isTrackInPlaylist(track);
    setState(() => _pendingTrackKeys.add(key));
    try {
      if (isRemoving) {
        if (_isLocalPlaylist) {
          await downloadManager.localPlaylistManager.removeTrackFromPlaylist(
            _localPlaylistId,
            '${track.platformId}:$trackId',
          );
        } else if (_isFavoritesPlaylist) {
          final platform = PlatformManager.instance.getPlatform(
            widget.playlist.platformId,
          );
          await platform.removeFavoriteTrack(trackId);
          cache.updateTrackFavorite(track, favorite: false);
        } else {
          await PlatformManager.instance
              .getPlatform(widget.playlist.platformId)
              .removeFromPlaylist(trackId, widget.playlist.id!);
        }

        if (!mounted) return;
        setState(() {
          _pendingTrackKeys.remove(key);
          _existingTrackKeys.remove(key);
          if (_trackCount > 0) _trackCount -= 1;
          final nextDuration =
              _totalDuration - (track.duration ?? Duration.zero);
          _totalDuration = nextDuration.isNegative
              ? Duration.zero
              : nextDuration;
        });
        widget.onTrackRemoved?.call(track);
      } else {
        if (_isLocalPlaylist) {
          await downloadManager.localPlaylistManager.addTracksToPlaylist(
            _localPlaylistId,
            ['${track.platformId}:$trackId'],
          );
        } else if (_isFavoritesPlaylist) {
          final platform = PlatformManager.instance.getPlatform(
            widget.playlist.platformId,
          );
          await platform.addFavoriteTrack(trackId);
          cache.updateTrackFavorite(track, favorite: true);
        } else {
          await PlatformManager.instance
              .getPlatform(widget.playlist.platformId)
              .addToPlaylist(trackId, widget.playlist.id!);
        }

        if (!mounted) return;
        setState(() {
          _pendingTrackKeys.remove(key);
          _existingTrackKeys.add(key);
          _trackCount += 1;
          _totalDuration += track.duration ?? Duration.zero;
        });
        widget.onTrackAdded?.call(track);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _pendingTrackKeys.remove(key));
      }
      await Fluttertoast.showToast(
        msg: isRemoving
            ? 'Could not remove track: $e'
            : 'Could not add track: $e',
      );
    }
  }

  String _formatTotalDuration(Duration d) {
    final totalMinutes = d.inMinutes;
    if (totalMinutes <= 0) return '';
    final hours = totalMinutes ~/ 60;
    final mins = totalMinutes % 60;
    if (hours > 0) {
      return '$hours h $mins minutes';
    }
    return '$mins minutes';
  }

  String _subtitleSummary() {
    final trackLabel = '$_trackCount ${'tracks'.i18n}';
    final durLabel = _formatTotalDuration(_totalDuration);
    if (durLabel.isEmpty) return trackLabel;
    return '$trackLabel • $durLabel';
  }

  void _scrollChips(double delta) {
    if (!_chipsScrollController.hasClients) return;
    final target = (_chipsScrollController.offset + delta).clamp(
      0.0,
      _chipsScrollController.position.maxScrollExtent,
    );
    _chipsScrollController.animateTo(
      target,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
    );
  }

  void _onChipsPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_chipsScrollController.hasClients) {
      return;
    }
    final delta = event.scrollDelta.dy != 0
        ? event.scrollDelta.dy
        : event.scrollDelta.dx;
    if (delta == 0) return;
    final target = (_chipsScrollController.offset + delta).clamp(
      0.0,
      _chipsScrollController.position.maxScrollExtent,
    );
    _chipsScrollController.jumpTo(target);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isWide = MediaQuery.of(context).size.width >= 720;

    final isSearchingMode = _activeQuery.isNotEmpty;
    final currentTab =
        (!isSearchingMode &&
            _selectedTabIndex >= 0 &&
            _selectedTabIndex < _tabs.length)
        ? _tabs[_selectedTabIndex]
        : null;
    final tracks = isSearchingMode
        ? _searchResults
        : (currentTab?.tracks ?? const <Track>[]);
    final isLoadingList = isSearchingMode
        ? _searching
        : (_initializingTabs || (currentTab?.loading ?? false));

    return Scaffold(
      appBar: FreezerAppBar(
        '',
        leading: IconButton(
          icon: const Icon(Icons.close),
          tooltip: 'Close'.i18n,
          onPressed: () => Navigator.of(context).pop(),
        ),
        actions: [
          if (!isSearchingMode && currentTab?.onRefresh != null)
            IconButton(
              tooltip: 'Refresh suggestions'.i18n,
              onPressed: _refreshingTab ? null : _refreshCurrentTab,
              icon: _refreshingTab
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.refresh),
            ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1080),
          child: MobileScrollbar(
            controller: _pageScrollController,
            backgroundColor: theme.primaryColor,
            childBuilder: (scrollController, scrollPhysics) => ListView.builder(
              controller: scrollController,
              physics: scrollPhysics,
              padding: const EdgeInsets.only(bottom: 16),
              itemCount: 1 + (isLoadingList || tracks.isEmpty ? 1 : tracks.length),
              itemBuilder: (context, index) {
                if (index == 0) {
                  return Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: isWide ? 32 : 12,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Header: Playlist Title + Track count & Duration
                        Text(
                          widget.playlist.title ?? 'Add tracks'.i18n,
                          textAlign: TextAlign.center,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.headlineSmall?.copyWith(
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.3,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          _subtitleSummary(),
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.textTheme.bodySmall?.color?.withValues(
                              alpha: 0.7,
                            ),
                          ),
                        ),
                        const SizedBox(height: 20),

                        // Centered search pill
                        Center(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 520),
                            child: TextField(
                              controller: _searchController,
                              onChanged: _onSearchChanged,
                              textInputAction: TextInputAction.search,
                              decoration: InputDecoration(
                                hintText: 'Artists, tracks, albums...'.i18n,
                                prefixIcon: const Icon(Icons.search),
                                suffixIcon: _searchController.text.isNotEmpty
                                    ? IconButton(
                                        icon: const Icon(Icons.clear),
                                        onPressed: () {
                                          _searchController.clear();
                                          _onSearchChanged('');
                                        },
                                      )
                                    : null,
                                filled: true,
                                fillColor: colorScheme.surfaceContainerHighest
                                    .withValues(alpha: 0.45),
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                  vertical: 12,
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(14),
                                  borderSide: BorderSide.none,
                                ),
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 16),

                        // Filter chips row (hidden while searching)
                        if (!isSearchingMode && _tabs.isNotEmpty) ...[
                          SizedBox(
                            height: isWide ? 52 : 42,
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Expanded(
                                  child: Listener(
                                    onPointerSignal: _onChipsPointerSignal,
                                    child: ScrollConfiguration(
                                      behavior: ScrollConfiguration.of(context)
                                          .copyWith(
                                            dragDevices: const {
                                              PointerDeviceKind.touch,
                                              PointerDeviceKind.mouse,
                                              PointerDeviceKind.trackpad,
                                              PointerDeviceKind.stylus,
                                            },
                                          ),
                                      child: Scrollbar(
                                        controller: _chipsScrollController,
                                        thumbVisibility: isWide,
                                        interactive: true,
                                        child: ListView.separated(
                                          controller: _chipsScrollController,
                                          scrollDirection: Axis.horizontal,
                                          padding: EdgeInsets.fromLTRB(
                                            4,
                                            0,
                                            4,
                                            isWide ? 12 : 2,
                                          ),
                                          itemCount: _tabs.length,
                                          separatorBuilder: (_, _) =>
                                              const SizedBox(width: 8),
                                          itemBuilder: (context, chipIndex) {
                                            final tab = _tabs[chipIndex];
                                            final selected =
                                                chipIndex == _selectedTabIndex;
                                            return InkWell(
                                              borderRadius:
                                                  BorderRadius.circular(20),
                                              onTap: () {
                                                setState(
                                                  () => _selectedTabIndex =
                                                      chipIndex,
                                                );
                                                unawaited(
                                                  _ensureTabLoaded(chipIndex),
                                                );
                                              },
                                              child: AnimatedContainer(
                                                duration: const Duration(
                                                  milliseconds: 160,
                                                ),
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                      horizontal: 14,
                                                      vertical: 8,
                                                    ),
                                                decoration: BoxDecoration(
                                                  color: selected
                                                      ? theme.primaryColor
                                                            .withValues(
                                                              alpha: 0.16,
                                                            )
                                                      : Colors.transparent,
                                                  borderRadius:
                                                      BorderRadius.circular(20),
                                                  border: Border.all(
                                                    color: selected
                                                        ? theme.primaryColor
                                                        : theme.dividerColor
                                                              .withValues(
                                                                alpha: 0.5,
                                                              ),
                                                    width: selected ? 1.5 : 1.0,
                                                  ),
                                                ),
                                                child: Center(
                                                  child: Text(
                                                    tab.title,
                                                    style: theme
                                                        .textTheme
                                                        .bodyMedium
                                                        ?.copyWith(
                                                          fontWeight: selected
                                                              ? FontWeight.w600
                                                              : FontWeight
                                                                    .normal,
                                                          color: selected
                                                              ? theme
                                                                    .primaryColor
                                                              : null,
                                                        ),
                                                  ),
                                                ),
                                              ),
                                            );
                                          },
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                                if (isWide && _tabs.length > 3)
                                  Padding(
                                    padding: const EdgeInsets.only(left: 4),
                                    child: IconButton(
                                      visualDensity: VisualDensity.compact,
                                      icon: const Icon(Icons.chevron_right),
                                      onPressed: () => _scrollChips(220),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 8),
                        ],
                      ],
                    ),
                  );
                }

                if (isLoadingList) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 48.0),
                    child: Center(
                      child: CircularProgressIndicator(
                        color: theme.primaryColor,
                      ),
                    ),
                  );
                }

                if (tracks.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24.0,
                      vertical: 48.0,
                    ),
                    child: Center(
                      child: Text(
                        isSearchingMode
                            ? 'No tracks found'.i18n
                            : 'Search above to find tracks to add.'.i18n,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: theme.textTheme.bodyMedium?.color?.withValues(
                            alpha: 0.65,
                          ),
                        ),
                      ),
                    ),
                  );
                }

                final track = tracks[index - 1];
                final key = _trackKey(track);
                final isAdded = _isTrackInPlaylist(track);
                final isPending = _pendingTrackKeys.contains(key);
                return Padding(
                  padding: EdgeInsets.symmetric(horizontal: isWide ? 24 : 0),
                  child: TrackTile(
                    track,
                    showPlatformBadge: _isLocalPlaylist,
                    onTap: isPending ? null : () => _toggleTrack(track),
                    trailing: _buildAddButton(
                      context,
                      track,
                      isAdded: isAdded,
                      isPending: isPending,
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildAddButton(
    BuildContext context,
    Track track, {
    required bool isAdded,
    required bool isPending,
  }) {
    if (isPending) {
      return const SizedBox(
        width: 36,
        height: 36,
        child: Center(
          child: SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
        ),
      );
    }
    return IconButton(
      visualDensity: VisualDensity.compact,
      constraints: const BoxConstraints.tightFor(width: 36, height: 36),
      padding: EdgeInsets.zero,
      tooltip: isAdded ? 'Remove from playlist'.i18n : 'Add to playlist'.i18n,
      icon: isAdded
          ? Icon(
              Icons.check_circle,
              color: Theme.of(context).primaryColor,
              size: 20,
            )
          : const Icon(Icons.playlist_add, size: 22),
      onPressed: () => _toggleTrack(track),
    );
  }
}
