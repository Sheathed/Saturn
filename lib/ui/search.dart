import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import '../router/app_router.dart';
import 'package:silky_scroll/silky_scroll.dart';
import 'package:saturn/ui/smooth_scroll_config.dart';

import '../api/cache.dart';
import 'music_link_navigation.dart';
import '../platform/platform_manager.dart';
import '../platform/platform_registry.dart';
import '../api/definitions.dart';
import '../api/download.dart';
import '../service/audio_capture_service.dart';
import '../service/audio_service.dart';
import '../translations.i18n.dart';
import '../ui/elements.dart';
import '../ui/menu.dart';
import './error.dart';
import './song_recognition_sheet.dart';
import './tiles.dart';
import '../utils/logging.dart';

class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key});

  @override
  _SearchScreenState createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  String? _query;
  bool _offline = false;
  bool _loading = false;
  final TextEditingController _controller = TextEditingController();
  final FocusNode _keyboardListenerFocusNode = FocusNode();
  final FocusNode _textFieldFocusNode = FocusNode();
  List _suggestions = [];
  bool _cancel = false;
  bool _showCards = true;

  void _submit(BuildContext context, {String? query}) async {
    if (query != null) {
      _query = query;
    }

    //URL
    final submittedUrl = _query?.trim();
    if (submittedUrl != null &&
        RegExp(r'^https?://', caseSensitive: false).hasMatch(submittedUrl)) {
      setState(() => _loading = true);
      try {
        await openScreenByURL(submittedUrl);
      } catch (e) {
        if (kDebugMode) {
          appLogger.fine('Search result handling failed', e);
        }
      }
      setState(() => _loading = false);
      return;
    }

    context.push(
      '/search/results?q=${Uri.encodeComponent(_query ?? '')}&offline=$_offline',
    );
  }

  @override
  void initState() {
    _cancel = false;
    //Check for connectivity and enable offline mode
    Connectivity().checkConnectivity().then((res) {
      if (res.isEmpty || res.contains(ConnectivityResult.none)) {
        setState(() {
          _offline = true;
        });
      }
    });

    super.initState();
  }

  //Load search suggestions
  Future<List?> _loadSuggestions() async {
    if (_query == null || _query!.length < 2 || _query!.startsWith('http')) {
      return null;
    }
    String q = _query!;
    await Future.delayed(const Duration(milliseconds: 300));
    if (q != _query) return null;
    //Load
    late List sugg;
    try {
      sugg = await PlatformManager.instance.active.searchSuggestions(_query!);
    } catch (e) {
      if (kDebugMode) {
        appLogger.fine('Search result handling failed', e);
      }
    }

    if (!_cancel) setState(() => _suggestions = sugg);
    return sugg;
  }

  Widget _removeHistoryItemWidget(int index) {
    return IconButton(
      icon: Icon(Icons.close, semanticLabel: 'Remove'.i18n),
      onPressed: () async {
        cache.searchHistory?.removeAt(index);
        setState(() {});
        await cache.save();
      },
    );
  }

  Widget _historyTrailing(int index) {
    return _removeHistoryItemWidget(index);
  }

  @override
  void dispose() {
    _cancel = true;
    _textFieldFocusNode.dispose();
    _keyboardListenerFocusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar(
        'Search'.i18n,
        actions: <Widget>[
          IconButton(
            icon: Icon(Icons.file_download, semanticLabel: 'Download'.i18n),
            onPressed: () {
              context.push('/downloads');
            },
          ),
          IconButton(
          icon: const UpdateAwareSettingsIcon(),
            onPressed: () {
              context.push('/settings');
            },
          ),
          const PlatformToggleIcon(),
        ],
      ),
      body: FocusScope(
        child: SilkyListView(
          silkyConfig: silkyScrollConfig,
          children: <Widget>[
            Container(height: 4.0),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16.0),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Stack(
                      alignment: AlignmentDirectional.centerEnd,
                      children: [
                        KeyboardListener(
                          focusNode: _keyboardListenerFocusNode,
                          onKeyEvent: (event) {
                            // For Android TV: quit search textfield
                            if (event is KeyUpEvent) {
                              if (event.logicalKey ==
                                  LogicalKeyboardKey.arrowDown) {
                                _textFieldFocusNode.unfocus();
                              }
                            }
                          },
                          child: TextField(
                            cursorColor: Theme.of(context).primaryColor,
                            onChanged: (String s) {
                              setState(() {
                                _showCards = false;
                                _query = s;
                              });
                              _loadSuggestions();
                            },
                            onTap: () {
                              setState(() => _showCards = false);
                            },
                            focusNode: _textFieldFocusNode,
                            decoration: InputDecoration(
                              labelText: 'Search or paste URL'.i18n,
                              contentPadding:
                                  const EdgeInsetsDirectional.fromSTEB(
                                    12.0,
                                    16.0,
                                    44.0,
                                    16.0,
                                  ),
                              fillColor: Theme.of(
                                context,
                              ).bottomAppBarTheme.color,
                              filled: true,
                              focusedBorder: const OutlineInputBorder(
                                borderSide: BorderSide(color: Colors.grey),
                              ),
                              enabledBorder: const OutlineInputBorder(
                                borderSide: BorderSide(color: Colors.grey),
                              ),
                              floatingLabelStyle: TextStyle(
                                color: Theme.of(context).primaryColor,
                              ),
                            ),
                            controller: _controller,
                            textInputAction: TextInputAction.search,
                            onSubmitted: (String s) {
                              _submit(context, query: s);
                              _textFieldFocusNode.unfocus();
                            },
                          ),
                        ),
                        Focus(
                          canRequestFocus:
                              false, // Focus is moving to cross, and hangs out there,
                          descendantsAreFocusable:
                              false, // so we disable focusing on it at all
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              SizedBox(
                                width: 40.0,
                                child: IconButton(
                                  splashRadius: 20.0,
                                  icon: Icon(
                                    Icons.clear,
                                    semanticLabel: 'Clear'.i18n,
                                  ),
                                  onPressed: () {
                                    setState(() {
                                      _suggestions = [];
                                      _query = '';
                                    });
                                    _controller.clear();
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            Container(height: 8.0),
            ListTile(
              title: Text('Offline search'.i18n),
              leading: const Icon(Icons.offline_pin),
              trailing: Switch(
                value: _offline,
                onChanged: (v) {
                  setState(() => _offline = !_offline);
                },
              ),
            ),
            if (_loading)
              LinearProgressIndicator(
                color: Theme.of(context).primaryColor,
                backgroundColor: Theme.of(context).dividerColor,
              ),
            const FreezerDivider(),

            //"Browse" Cards
            if (_showCards) ...[
              Padding(
                padding: const EdgeInsets.symmetric(
                  vertical: 8.0,
                  horizontal: 16.0,
                ),
                child: Text(
                  'Quick access'.i18n,
                  style: const TextStyle(
                    fontSize: 20.0,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              Builder(
                builder: (context) {
                  final active = PlatformManager.instance.active;
                  final quickItems = active.searchQuickAccessItems;

                  final browseCard = SearchBrowseCard(
                    color: const Color(0xff2c4ea7),
                    text: 'Browse'.i18n,
                    icon: Image.asset('assets/browse_icon.png', width: 26.0),
                    onTap: () => Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (context) => Scaffold(
                          appBar: FreezerAppBar('Browse'.i18n),
                          body: PlatformManager.instance.active
                              .getExploreWidget(context),
                        ),
                      ),
                    ),
                  );

                  final allCards = [
                    ...quickItems.map(
                      (item) => SearchBrowseCard(
                        color: item.color,
                        text: item.title,
                        icon: item.icon,
                        onTap: () => item.onTap(context),
                      ),
                    ),
                    browseCard,
                  ];

                  final rows = <Widget>[];
                  for (int i = 0; i < allCards.length; i += 2) {
                    rows.add(
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12.0),
                        child: Row(
                          children: [
                            Expanded(child: allCards[i]),
                            const SizedBox(width: 8.0),
                            Expanded(
                              child: i + 1 < allCards.length
                                  ? allCards[i + 1]
                                  : const SizedBox.shrink(),
                            ),
                          ],
                        ),
                      ),
                    );
                    if (i + 2 < allCards.length) {
                      rows.add(const SizedBox(height: 4.0));
                    }
                  }

                  return Column(children: rows);
                },
              ),
            ],

            //History
            if (!_showCards &&
                (cache.searchHistory?.length ?? 0) > 0 &&
                (_query ?? '').length < 2)
              ...List.generate(
                cache.searchHistory!.length > 10
                    ? 10
                    : cache.searchHistory!.length,
                (int i) {
                  final actualIndex = cache.searchHistory!.length - 1 - i;
                  dynamic data = cache.searchHistory![actualIndex].data;
                  switch (cache.searchHistory![actualIndex].type) {
                    case SearchHistoryItemType.TRACK:
                      return TrackTile(
                        data,
                        showPlatformBadge: true,
                        onTap: () {
                          List<Track> queue = cache.searchHistory!
                              .where(
                                (h) => h.type == SearchHistoryItemType.TRACK,
                              )
                              .map<Track>((t) => t.data)
                              .toList();
                          GetIt.I<AudioPlayerHandler>().playFromTrackList(
                            queue,
                            data.id,
                            QueueSource(
                              text: 'Search history'.i18n,
                              source: 'searchhistory',
                              id: 'searchhistory',
                            ),
                          );
                        },
                        onHold: () {
                          MenuSheet m = MenuSheet();
                          m.defaultTrackMenu(data, context: context);
                        },
                        trailing: _historyTrailing(actualIndex),
                      );
                    case SearchHistoryItemType.ALBUM:
                      return AlbumTile(
                        data,
                        showPlatformBadge: true,
                        onTap: () => pushAlbum(context, data),
                        onHold: () {
                          MenuSheet m = MenuSheet();
                          m.defaultAlbumMenu(data, context: context);
                        },
                        trailing: _historyTrailing(actualIndex),
                      );
                    case SearchHistoryItemType.ARTIST:
                      return ArtistHorizontalTile(
                        data,
                        showPlatformBadge: true,
                        onTap: () => pushArtist(context, data),
                        onHold: () {
                          MenuSheet m = MenuSheet();
                          m.defaultArtistMenu(data, context: context);
                        },
                        trailing: _historyTrailing(actualIndex),
                      );
                    case SearchHistoryItemType.PLAYLIST:
                      return PlaylistTile(
                        data,
                        showPlatformBadge: true,
                        onTap: () => pushPlaylist(context, data),
                        onHold: () {
                          MenuSheet m = MenuSheet();
                          m.defaultPlaylistMenu(data, context: context);
                        },
                        trailing: _historyTrailing(actualIndex),
                      );
                    case SearchHistoryItemType.RADIO:
                      return LiveRadioListTile(
                        data,
                        showPlatformBadge: true,
                        onTap: () async {
                          await GetIt.I<AudioPlayerHandler>().playRadio(
                            id: data.id!,
                            title: data.title ?? '',
                            description: data.description,
                            artUrl: data.image?.full ?? data.image?.thumb,
                          );
                        },
                        trailing: _historyTrailing(actualIndex),
                      );
                  }
                },
              ),

            //Clear history
            if (cache.searchHistory != null && cache.searchHistory!.length > 2)
              ListTile(
                title: Text('Clear search history'.i18n),
                leading: const Icon(Icons.clear_all),
                onTap: () {
                  cache.searchHistory = [];
                  cache.save();
                  setState(() {});
                },
              ),

            // Song recognition (bottom of search page below actions)
            if (_showCards && AudioCaptureService.isSupported)
              Builder(
                builder: (context) {
                  final isAll = PlatformManager.instance.isAllPlatformsSelected;
                  final active = PlatformManager.instance.active;
                  final supported = isAll
                      ? PlatformRegistry.instance.allPlatforms.any(
                          (p) => p.capabilities.supportsSongRecognition,
                        )
                      : active.capabilities.supportsSongRecognition;
                  if (!supported) return const SizedBox.shrink();
                  return ListTile(
                    leading: const Icon(Icons.graphic_eq_rounded),
                    title: Text('Recognize song'.i18n),
                    subtitle: Text(
                      'Listen and identify music playing nearby'.i18n,
                    ),
                    onTap: () => showSongRecognitionSheet(
                      context,
                      platform: isAll ? null : active,
                    ),
                  );
                },
              ),

            //Suggestions
            ...List.generate(
              _suggestions.length,
              (i) => ListTile(
                title: Text(_suggestions[i]),
                leading: const Icon(Icons.search),
                onTap: () {
                  setState(() => _query = _suggestions[i]);
                  _submit(context);
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class SearchBrowseCard extends StatelessWidget {
  final Color color;
  final Widget? icon;
  final VoidCallback onTap;
  final String text;
  const SearchBrowseCard({
    super.key,
    required this.color,
    required this.onTap,
    required this.text,
    this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      color: color,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          width: double.infinity,
          height: 75,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12.0),
            child: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ?icon,
                  if (icon != null) const SizedBox(width: 8.0),
                  Flexible(
                    child: Text(
                      text,
                      textAlign: TextAlign.center,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 18.0,
                        fontWeight: FontWeight.bold,
                        color: (color.computeLuminance() > 0.5)
                            ? Colors.black
                            : Colors.white,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _HorizontalScrollableSection extends StatefulWidget {
  final List<Widget> children;
  final double height;
  static const double rowHeight = 206.0;

  const _HorizontalScrollableSection({
    required this.children,
    this.height = rowHeight,
  });

  @override
  State<_HorizontalScrollableSection> createState() =>
      _HorizontalScrollableSectionState();
}

class _HorizontalScrollableSectionState
    extends State<_HorizontalScrollableSection> {
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: widget.height,
      child: ScrollConfiguration(
        behavior: const MaterialScrollBehavior().copyWith(
          dragDevices: {
            PointerDeviceKind.touch,
            PointerDeviceKind.mouse,
            PointerDeviceKind.stylus,
            PointerDeviceKind.trackpad,
          },
        ),
        child: Scrollbar(
          controller: _scrollController,
          thumbVisibility: kIsWeb ||
              defaultTargetPlatform == TargetPlatform.windows ||
              defaultTargetPlatform == TargetPlatform.linux ||
              defaultTargetPlatform == TargetPlatform.macOS,
          child: SilkySingleChildScrollView(
            silkyConfig: silkyHorizontalScrollConfig,
            controller: _scrollController,
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.only(bottom: 10.0, left: 8.0, right: 8.0),
            physics: const AlwaysScrollableScrollPhysics(),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: widget.children,
            ),
          ),
        ),
      ),
    );
  }
}

class _HorizontalShowMoreCard extends StatelessWidget {
  final VoidCallback onTap;
  final bool compact;

  const _HorizontalShowMoreCard({
    required this.onTap,
    this.compact = false,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6.0, vertical: 4.0),
      child: Material(
        color: cs.surfaceContainerHighest.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(12.0),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox(
            width: compact ? 132.0 : 124.0,
            height: compact ? 86.0 : 156.0,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  Icons.arrow_forward_rounded,
                  size: compact ? 24.0 : 30.0,
                  color: cs.primary,
                ),
                const SizedBox(height: 6.0),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8.0),
                  child: Text(
                    'Show more'.i18n,
                    textAlign: TextAlign.center,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.0,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class SearchResultsScreen extends StatelessWidget {
  final String query;
  final bool? offline;

  const SearchResultsScreen(this.query, {super.key, this.offline});

  Future _search() async {
    if (offline ?? false) {
      return await downloadManager.search(query);
    }
    return await PlatformManager.instance.active.search(query);
  }

  List<Widget> _buildSection<T>({
    required BuildContext context,
    required String title,
    required List<T>? items,
    required Widget Function(T) builder,
    VoidCallback? onShowAll,
    bool hasMore = false,
    bool horizontal = false,
    double? horizontalHeight,
  }) {
    if (items == null || items.isEmpty) return [];

    final showMoreAction =
        onShowAll != null && (items.length > 3 || hasMore);
    List<Widget> content;
    if (horizontal) {
      final rowHeight =
          horizontalHeight ?? _HorizontalScrollableSection.rowHeight;
      content = [
        _HorizontalScrollableSection(
          height: rowHeight,
          children: [
            ...items.map((item) => builder(item)),
            if (showMoreAction)
              _HorizontalShowMoreCard(
                onTap: onShowAll,
                compact: rowHeight < 150.0,
              ),
          ],
        ),
      ];
    } else {
      content = [
        ...items.take(3).map((item) => builder(item)),
        if (showMoreAction)
          ListTile(
            title: Text('Show all ${title.toLowerCase()}'.i18n),
            onTap: onShowAll,
          ),
      ];
    }

    return [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 4.0),
        child: Text(
          title.i18n,
          textAlign: TextAlign.start,
          style: const TextStyle(fontSize: 20.0, fontWeight: FontWeight.bold),
        ),
      ),
      if (horizontal) Container(height: 4.0),
      ...content,
      const FreezerDivider(),
    ];
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar('Search Results'.i18n),
      body: FutureBuilder(
        future: _search(),
        builder: (BuildContext context, AsyncSnapshot snapshot) {
          if (!snapshot.hasData) {
            return Center(
              child: CircularProgressIndicator(
                color: Theme.of(context).primaryColor,
              ),
            );
          }
          if (snapshot.hasError) return const ErrorScreen();

          SearchResults results = snapshot.data;

          if (results.empty) {
            return Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const Icon(Icons.warning, size: 64),
                  Text('No results!'.i18n),
                ],
              ),
            );
          }

          return SilkyListView(
            silkyConfig: silkyScrollConfig,
            children: <Widget>[
              Container(height: 8.0),
              ..._buildSection<Track>(
                context: context,
                title: 'Tracks',
                items: results.tracks,
                builder: (t) => TrackTile(
                  t,
                  onTap: () {
                    cache.addToSearchHistory(t);
                    GetIt.I<AudioPlayerHandler>().playFromTrackList(
                      results.tracks!,
                      t.id ?? '',
                      QueueSource(
                        text: 'Search'.i18n,
                        id: query,
                        source: 'search_page',
                      ),
                    );
                  },
                  onHold: () {
                    MenuSheet m = MenuSheet();
                    m.defaultTrackMenu(t, context: context);
                  },
                ),
                hasMore: results.tracksHasMore,
                onShowAll: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) => TrackListScreen(
                        results.tracks!,
                        QueueSource(
                          id: query,
                          source: 'search_page',
                          text: 'Search'.i18n,
                        ),
                        initialCursor: results.tracksCursor,
                        initialHasMore: results.tracksHasMore,
                        loadMorePage: results.loadMoreTracks,
                      ),
                    ),
                  );
                },
              ),
              ..._buildSection<Album>(
                context: context,
                title: 'Albums',
                items: results.albums,
                builder: (a) => AlbumTile(
                  a,
                  onTap: () {
                    cache.addToSearchHistory(a);
                    pushAlbum(context, a);
                  },
                  onHold: () {
                    MenuSheet m = MenuSheet();
                    m.defaultAlbumMenu(a, context: context);
                  },
                ),
                hasMore: results.albumsHasMore,
                onShowAll: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) => AlbumListScreen(
                        results.albums!,
                        initialCursor: results.albumsCursor,
                        initialHasMore: results.albumsHasMore,
                        loadMorePage: results.loadMoreAlbums,
                      ),
                    ),
                  );
                },
              ),
              ..._buildSection<Artist>(
                context: context,
                title: 'Artists',
                horizontal: true,
                hasMore: results.artistsHasMore,
                items: results.artists,
                builder: (a) => ArtistTile(
                  a,
                  onTap: () {
                    cache.addToSearchHistory(a);
                    pushArtist(context, a);
                  },
                  onHold: () {
                    MenuSheet m = MenuSheet();
                    m.defaultArtistMenu(a, context: context);
                  },
                ),
                onShowAll: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) => ArtistListScreen(
                        results.artists!,
                        initialCursor: results.artistsCursor,
                        initialHasMore: results.artistsHasMore,
                        loadMorePage: results.loadMoreArtists,
                      ),
                    ),
                  );
                },
              ),
              ..._buildSection<Playlist>(
                context: context,
                title: 'Setlists',
                items: results.setlists,
                builder: (p) => PlaylistTile(
                  p,
                  onTap: () {
                    cache.addToSearchHistory(p);
                    pushPlaylist(context, p);
                  },
                  onHold: () {
                    MenuSheet m = MenuSheet();
                    m.defaultPlaylistMenu(p, context: context);
                  },
                ),
                onShowAll: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) =>
                          SearchResultPlaylists(results.setlists!),
                    ),
                  );
                },
              ),
              ..._buildSection<Playlist>(
                context: context,
                title: 'Playlists',
                items: results.playlists,
                builder: (p) => PlaylistTile(
                  p,
                  onTap: () {
                    cache.addToSearchHistory(p);
                    pushPlaylist(context, p);
                  },
                  onHold: () {
                    MenuSheet m = MenuSheet();
                    m.defaultPlaylistMenu(p, context: context);
                  },
                ),
                hasMore: results.playlistsHasMore,
                onShowAll: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) => SearchResultPlaylists(
                        results.playlists!,
                        initialCursor: results.playlistsCursor,
                        initialHasMore: results.playlistsHasMore,
                        loadMorePage: results.loadMorePlaylists,
                      ),
                    ),
                  );
                },
              ),
              ..._buildSection<Show>(
                context: context,
                title: 'Shows',
                items: results.shows,
                builder: (s) => ShowTile(
                  s,
                  onTap: () => pushShow(context, s),
                  onHold: () {
                    MenuSheet().defaultShowMenu(s, context: context);
                  },
                  trailing: IconButton(
                    icon: const Icon(Icons.more_vert),
                    onPressed: () {
                      MenuSheet().defaultShowMenu(s, context: context);
                    },
                  ),
                ),
                hasMore: results.showsHasMore,
                onShowAll: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) => ShowListScreen(
                        results.shows!,
                        initialCursor: results.showsCursor,
                        initialHasMore: results.showsHasMore,
                        loadMorePage: results.loadMoreShows,
                      ),
                    ),
                  );
                },
              ),
              ..._buildSection<ShowEpisode>(
                context: context,
                title: 'Episodes',
                items: results.episodes,
                builder: (e) => ShowEpisodeTile(
                  e,
                  trailing: IconButton(
                    icon: Icon(Icons.more_vert, semanticLabel: 'Options'.i18n),
                    onPressed: () {
                      MenuSheet m = MenuSheet();
                      m.defaultShowEpisodeMenu(e.show!, e, context: context);
                    },
                  ),
                  onTap: () async {
                    final show =
                        e.show ??
                        Show(
                          id: null,
                          name: 'Podcast',
                          platformId:
                              PlatformManager.instance.active.platformId,
                        );
                    if (show.id == null || show.id!.isEmpty) {
                      await GetIt.I<AudioPlayerHandler>().playShowEpisode(
                        show,
                        [e],
                      );
                      return;
                    }
                    final pId = show.platformId;
                    final episodes = await PlatformManager.instance
                        .getPlatform(pId)
                        .getShowEpisodes(show.id!);
                    final episodeIndex = episodes.indexWhere(
                      (episode) => episode.id == e.id,
                    );
                    if (episodeIndex < 0) {
                      await GetIt.I<AudioPlayerHandler>().playShowEpisode(
                        show,
                        [e],
                      );
                      return;
                    }
                    await GetIt.I<AudioPlayerHandler>().playShowEpisode(
                      show,
                      episodes,
                      index: episodeIndex,
                    );
                  },
                ),
                hasMore: results.episodesHasMore,
                onShowAll: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) => EpisodeListScreen(
                        results.episodes!,
                        initialCursor: results.episodesCursor,
                        initialHasMore: results.episodesHasMore,
                        loadMorePage: results.loadMoreEpisodes,
                      ),
                    ),
                  );
                },
              ),
              ..._buildSection<LiveRadio>(
                context: context,
                title: 'Live Radios',
                items: results.radios,
                builder: (r) => LiveRadioListTile(
                  r,
                  onTap: () async {
                    cache.addToSearchHistory(r);
                    await GetIt.I<AudioPlayerHandler>().playRadio(
                      id: r.id!,
                      title: r.title ?? '',
                      description: r.description,
                      artUrl: r.image?.full ?? r.image?.thumb,
                    );
                  },
                ),
                hasMore: results.radiosHasMore,
                onShowAll: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) => RadioListScreen(
                        results.radios!,
                        initialCursor: results.radiosCursor,
                        initialHasMore: results.radiosHasMore,
                        loadMorePage: results.loadMoreRadios,
                      ),
                    ),
                  );
                },
              ),
              for (final section
                  in results.platformSections ?? const <HomePageSection>[])
                ..._buildSection<HomePageItem>(
                  context: context,
                  title: section.title ?? '',
                  horizontal: true,
                  horizontalHeight:
                      section.items.whereType<HomePageItem>().any(
                        (item) => item.isPlatformItem('channel'),
                      )
                      ? 116.0
                      : _HorizontalScrollableSection.rowHeight,
                  hasMore: section.hasMore == true,
                  items: section.items.whereType<HomePageItem>().toList(),
                  builder: (item) {
                    final platform = PlatformManager.instance.getPlatform(
                      item.platformId ??
                          PlatformManager.instance.activePlatformId,
                    );
                    return platform.buildPlatformHomeItem(context, item) ??
                        const SizedBox.shrink();
                  },
                  onShowAll: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (context) => PlatformSearchSectionScreen(
                          title: section.title ?? '',
                          items: section.items
                              .whereType<HomePageItem>()
                              .toList(),
                          initialCursor: section.nextCursor,
                          initialHasMore: section.hasMore == true,
                          loadMorePage: section.loadMoreItems,
                        ),
                      ),
                    );
                  },
                ),
            ],
          );
        },
      ),
    );
  }
}

class _PaginatedSearchListView<T> extends StatefulWidget {
  final String title;
  final List<T> initialItems;
  final String? initialCursor;
  final bool initialHasMore;
  final Future<SearchPage<T>> Function(String? cursor)? loadMorePage;
  final String? Function(T item)? idOf;
  final Widget Function(BuildContext context, List<T> items, T item) itemBuilder;
  final bool wrapLayout;

  const _PaginatedSearchListView({
    required this.title,
    required this.initialItems,
    required this.itemBuilder,
    this.initialCursor,
    this.initialHasMore = false,
    this.loadMorePage,
    this.idOf,
    this.wrapLayout = false,
  });

  @override
  State<_PaginatedSearchListView<T>> createState() =>
      _PaginatedSearchListViewState<T>();
}

class _PaginatedSearchListViewState<T>
    extends State<_PaginatedSearchListView<T>> {
  final ScrollController _controller = ScrollController();
  late List<T> _items;
  String? _cursor;
  bool _hasMore = false;
  bool _loadingMore = false;

  @override
  void initState() {
    super.initState();
    _items = List<T>.from(widget.initialItems);
    _cursor = widget.initialCursor;
    _hasMore = widget.initialHasMore && widget.loadMorePage != null;
    _controller.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) => _maybeLoadMore());
  }

  @override
  void dispose() {
    _controller.removeListener(_onScroll);
    _controller.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_controller.hasClients) return;
    if (_controller.position.pixels >=
        _controller.position.maxScrollExtent - 320) {
      _loadNextPage();
    }
  }

  void _maybeLoadMore() {
    if (!mounted || !_hasMore || _loadingMore || !_controller.hasClients) {
      return;
    }
    if (_controller.position.maxScrollExtent <= 0) {
      _loadNextPage();
    }
  }

  Future<void> _loadNextPage() async {
    if (_loadingMore || !_hasMore || widget.loadMorePage == null) return;
    setState(() => _loadingMore = true);
    try {
      final page = await widget.loadMorePage!(_cursor);
      if (!mounted) return;
      final existingIds = <String>{
        if (widget.idOf != null)
          for (final item in _items)
            if (widget.idOf!(item) != null && widget.idOf!(item)!.isNotEmpty)
              widget.idOf!(item)!,
      };
      final added = <T>[];
      for (final item in page.items) {
        final id = widget.idOf?.call(item);
        if (id != null && id.isNotEmpty && !existingIds.add(id)) continue;
        added.add(item);
      }
      setState(() {
        _items.addAll(added);
        _cursor = page.nextCursor;
        _hasMore = page.hasMore && added.isNotEmpty;
        _loadingMore = false;
      });
      if (_hasMore) {
        WidgetsBinding.instance.addPostFrameCallback((_) => _maybeLoadMore());
      }
    } catch (_) {
      if (!mounted) return;
      setState(() => _loadingMore = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar(widget.title),
      body: widget.wrapLayout
          ? SilkySingleChildScrollView(
              silkyConfig: silkyScrollConfig,
              controller: _controller,
              padding: const EdgeInsets.all(12.0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    alignment: WrapAlignment.start,
                    spacing: 8.0,
                    runSpacing: 8.0,
                    children: _items
                        .map((item) => widget.itemBuilder(context, _items, item))
                        .toList(),
                  ),
                  if (_loadingMore)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 16.0),
                      child: Center(
                        child: CircularProgressIndicator(
                          color: Theme.of(context).primaryColor,
                        ),
                      ),
                    ),
                ],
              ),
            )
          : SilkyListView.builder(
              silkyConfig: silkyScrollConfig,
              controller: _controller,
              itemCount: _items.length + (_loadingMore ? 1 : 0),
              itemBuilder: (context, i) {
                if (i == _items.length) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12.0),
                    child: Center(
                      child: CircularProgressIndicator(
                        color: Theme.of(context).primaryColor,
                      ),
                    ),
                  );
                }
                return widget.itemBuilder(context, _items, _items[i]);
              },
            ),
    );
  }
}

//List all tracks
class TrackListScreen extends StatefulWidget {
  final QueueSource queueSource;
  final List<Track> tracks;
  final Future<List<Track>> Function()? loadTracks;
  final String? initialCursor;
  final bool initialHasMore;
  final Future<SearchPage<Track>> Function(String? cursor)? loadMorePage;

  const TrackListScreen(
    this.tracks,
    this.queueSource, {
    this.loadTracks,
    this.initialCursor,
    this.initialHasMore = false,
    this.loadMorePage,
    super.key,
  });

  @override
  _TrackListScreenState createState() => _TrackListScreenState();
}

class _TrackListScreenState extends State<TrackListScreen> {
  final ScrollController _controller = ScrollController();
  late List<Track> _tracks;
  String? _cursor;
  bool _hasMore = false;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    _tracks = List.from(widget.tracks);
    _cursor = widget.initialCursor;
    _hasMore = widget.initialHasMore && widget.loadMorePage != null;
    _controller.addListener(_onScroll);
    if (widget.loadTracks != null) {
      _loadInitialTracks();
    } else if (_hasMore) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted &&
            _controller.hasClients &&
            _controller.position.maxScrollExtent <= 0) {
          _loadNextPage();
        }
      });
    }
  }

  @override
  void dispose() {
    _controller.removeListener(_onScroll);
    _controller.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_controller.hasClients) return;
    if (_controller.position.pixels >=
        _controller.position.maxScrollExtent - 320) {
      _loadNextPage();
    }
  }

  void _loadInitialTracks() async {
    setState(() => _loading = true);
    try {
      final more = await widget.loadTracks!();
      if (!mounted) return;
      setState(() {
        _tracks = more;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  Future<void> _loadNextPage() async {
    if (_loading || !_hasMore || widget.loadMorePage == null) return;
    setState(() => _loading = true);
    try {
      final page = await widget.loadMorePage!(_cursor);
      if (!mounted) return;
      final existingIds = _tracks
          .map((t) => t.id)
          .whereType<String>()
          .where((id) => id.isNotEmpty)
          .toSet();
      final added = <Track>[];
      for (final track in page.items) {
        final id = track.id;
        if (id != null && id.isNotEmpty && !existingIds.add(id)) continue;
        added.add(track);
      }
      setState(() {
        _tracks.addAll(added);
        _cursor = page.nextCursor;
        _hasMore = page.hasMore && added.isNotEmpty;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar('Tracks'.i18n),
      body: _loading && _tracks.isEmpty
          ? Center(
              child: CircularProgressIndicator(
                color: Theme.of(context).primaryColor,
              ),
            )
          : SilkyListView.builder(
              silkyConfig: silkyScrollConfig,
              controller: _controller,
              itemCount: _tracks.length + (_loading ? 1 : 0),
              itemBuilder: (BuildContext context, int i) {
                if (i == _tracks.length) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8.0),
                    child: Center(
                      child: CircularProgressIndicator(
                        color: Theme.of(context).primaryColor,
                      ),
                    ),
                  );
                }
                Track t = _tracks[i];
                return TrackTile(
                  t,
                  onTap: () {
                    GetIt.I<AudioPlayerHandler>().playFromTrackList(
                      _tracks,
                      t.id ?? '',
                      widget.queueSource,
                    );
                  },
                  onHold: () {
                    MenuSheet m = MenuSheet();
                    m.defaultTrackMenu(t, context: context);
                  },
                );
              },
            ),
    );
  }
}

//List all albums
class AlbumListScreen extends StatelessWidget {
  final List<Album> albums;
  final String? initialCursor;
  final bool initialHasMore;
  final Future<SearchPage<Album>> Function(String? cursor)? loadMorePage;

  const AlbumListScreen(
    this.albums, {
    this.initialCursor,
    this.initialHasMore = false,
    this.loadMorePage,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return _PaginatedSearchListView<Album>(
      title: 'Albums'.i18n,
      initialItems: albums,
      initialCursor: initialCursor,
      initialHasMore: initialHasMore,
      loadMorePage: loadMorePage,
      idOf: (a) => a.id,
      itemBuilder: (context, _, a) => AlbumTile(
        a,
        onTap: () => pushAlbum(context, a),
        onHold: () {
          MenuSheet m = MenuSheet();
          m.defaultAlbumMenu(a, context: context);
        },
      ),
    );
  }
}

class ArtistListScreen extends StatelessWidget {
  final List<Artist> artists;
  final String? initialCursor;
  final bool initialHasMore;
  final Future<SearchPage<Artist>> Function(String? cursor)? loadMorePage;

  const ArtistListScreen(
    this.artists, {
    this.initialCursor,
    this.initialHasMore = false,
    this.loadMorePage,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return _PaginatedSearchListView<Artist>(
      title: 'Artists'.i18n,
      initialItems: artists,
      initialCursor: initialCursor,
      initialHasMore: initialHasMore,
      loadMorePage: loadMorePage,
      idOf: (a) => a.id,
      wrapLayout: true,
      itemBuilder: (context, _, a) => ArtistTile(
        a,
        onTap: () => pushArtist(context, a),
        onHold: () {
          MenuSheet m = MenuSheet();
          m.defaultArtistMenu(a, context: context);
        },
      ),
    );
  }
}

class PlatformSearchSectionScreen extends StatelessWidget {
  final String title;
  final List<HomePageItem> items;
  final String? initialCursor;
  final bool initialHasMore;
  final Future<SearchPage<HomePageItem>> Function(String? cursor)? loadMorePage;

  const PlatformSearchSectionScreen({
    required this.title,
    required this.items,
    this.initialCursor,
    this.initialHasMore = false,
    this.loadMorePage,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return _PaginatedSearchListView<HomePageItem>(
      title: title.i18n,
      initialItems: items,
      initialCursor: initialCursor,
      initialHasMore: initialHasMore,
      loadMorePage: loadMorePage,
      idOf: (item) {
        final v = item.value;
        if (v is DeezerChannel) return v.id;
        if (v is DeezerFlow) return v.id;
        return null;
      },
      wrapLayout: true,
      itemBuilder: (context, _, item) {
        final platform = PlatformManager.instance.getPlatform(
          item.platformId ?? PlatformManager.instance.activePlatformId,
        );
        return platform.buildPlatformHomeItem(context, item) ??
            const SizedBox.shrink();
      },
    );
  }
}

class SearchResultPlaylists extends StatelessWidget {
  final List<Playlist> playlists;
  final String? initialCursor;
  final bool initialHasMore;
  final Future<SearchPage<Playlist>> Function(String? cursor)? loadMorePage;

  const SearchResultPlaylists(
    this.playlists, {
    this.initialCursor,
    this.initialHasMore = false,
    this.loadMorePage,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return _PaginatedSearchListView<Playlist>(
      title: 'Playlists'.i18n,
      initialItems: playlists,
      initialCursor: initialCursor,
      initialHasMore: initialHasMore,
      loadMorePage: loadMorePage,
      idOf: (p) => p.id,
      itemBuilder: (context, _, p) => PlaylistTile(
        p,
        onTap: () => pushPlaylist(context, p),
        onHold: () {
          MenuSheet m = MenuSheet();
          m.defaultPlaylistMenu(p, context: context);
        },
      ),
    );
  }
}

class ShowListScreen extends StatelessWidget {
  final List<Show> shows;
  final String? initialCursor;
  final bool initialHasMore;
  final Future<SearchPage<Show>> Function(String? cursor)? loadMorePage;

  const ShowListScreen(
    this.shows, {
    this.initialCursor,
    this.initialHasMore = false,
    this.loadMorePage,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return _PaginatedSearchListView<Show>(
      title: 'Shows'.i18n,
      initialItems: shows,
      initialCursor: initialCursor,
      initialHasMore: initialHasMore,
      loadMorePage: loadMorePage,
      idOf: (s) => s.id,
      itemBuilder: (context, _, s) => ShowTile(
        s,
        onTap: () => pushShow(context, s),
        onHold: () {
          MenuSheet().defaultShowMenu(s, context: context);
        },
        trailing: IconButton(
          icon: const Icon(Icons.more_vert),
          onPressed: () {
            MenuSheet().defaultShowMenu(s, context: context);
          },
        ),
      ),
    );
  }
}

class EpisodeListScreen extends StatelessWidget {
  final List<ShowEpisode> episodes;
  final String? initialCursor;
  final bool initialHasMore;
  final Future<SearchPage<ShowEpisode>> Function(String? cursor)? loadMorePage;

  const EpisodeListScreen(
    this.episodes, {
    this.initialCursor,
    this.initialHasMore = false,
    this.loadMorePage,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return _PaginatedSearchListView<ShowEpisode>(
      title: 'Episodes'.i18n,
      initialItems: episodes,
      initialCursor: initialCursor,
      initialHasMore: initialHasMore,
      loadMorePage: loadMorePage,
      idOf: (e) => e.id,
      itemBuilder: (context, _, e) => ShowEpisodeTile(
        e,
        trailing: IconButton(
          icon: Icon(Icons.more_vert, semanticLabel: 'Options'.i18n),
          onPressed: () {
            MenuSheet m = MenuSheet();
            m.defaultShowEpisodeMenu(e.show!, e, context: context);
          },
        ),
        onTap: () async {
          //Load entire show, then play
          final pId = e.show!.platformId;
          List<ShowEpisode> episodes = await PlatformManager.instance
              .getPlatform(pId)
              .getShowEpisodes(e.show!.id ?? '');
          await GetIt.I<AudioPlayerHandler>().playShowEpisode(
            e.show!,
            episodes,
            index: episodes.indexWhere((ep) => e.id == ep.id),
          );
        },
      ),
    );
  }
}

class RadioListScreen extends StatelessWidget {
  final List<LiveRadio> radios;
  final String? initialCursor;
  final bool initialHasMore;
  final Future<SearchPage<LiveRadio>> Function(String? cursor)? loadMorePage;

  const RadioListScreen(
    this.radios, {
    this.initialCursor,
    this.initialHasMore = false,
    this.loadMorePage,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return _PaginatedSearchListView<LiveRadio>(
      title: 'Live Radios'.i18n,
      initialItems: radios,
      initialCursor: initialCursor,
      initialHasMore: initialHasMore,
      loadMorePage: loadMorePage,
      idOf: (r) => r.id,
      itemBuilder: (context, _, r) => LiveRadioListTile(
        r,
        onTap: () async {
          await GetIt.I<AudioPlayerHandler>().playRadio(
            id: r.id!,
            title: r.title ?? '',
            description: r.description,
            artUrl: r.image?.full ?? r.image?.thumb,
          );
        },
      ),
    );
  }
}
