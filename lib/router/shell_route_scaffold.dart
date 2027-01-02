import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:saturn/platform/platform_capabilities.dart';

import '../main.dart';
import '../settings.dart';
import '../translations.i18n.dart';
import '../ui/connect_devices_sheet.dart';
import '../ui/login_screen.dart';
import '../ui/music_link_navigation.dart';
import '../ui/player_bar.dart';
import '../ui/elements.dart';
import '../ui/song_recognition_sheet.dart';
import '../ui/web_profiles_screen.dart';
import '../service/audio_capture_service.dart';
import '../utils/web_backend.dart';
import '../platform/platform_manager.dart';
import '../platform/music_platform.dart';
import '../platform/platform_registry.dart';
import '../api/cache.dart';
import '../api/definitions.dart';
import '../service/audio_service.dart';
import '../service/club_service.dart';
import 'package:get_it/get_it.dart';
import 'package:silky_scroll/silky_scroll.dart';
import 'package:saturn/ui/smooth_scroll_config.dart';
import 'app_router.dart';
import '../utils/logging.dart';

class ShellRouteScaffold extends StatefulWidget {
  final Widget child;

  const ShellRouteScaffold({required this.child, super.key});

  @override
  State<ShellRouteScaffold> createState() => _ShellRouteScaffoldState();
}

class _ShellRouteScaffoldState extends State<ShellRouteScaffold> {
  static List<MusicPlatform>? _lastKnownLoggedInPlatforms;
  static const double _minimumExpandedSidebarWidth = 150;
  static const double _maximumExpandedSidebarWidth = 440;
  int _selectedIndex = 0;
  final FocusScopeNode _navigationBarFocusNode = FocusScopeNode();
  final FocusNode _screenFocusNode = FocusNode();
  int _keyPressed = 0;
  bool _isRailExtended = false;
  bool _isHoveringSidebarResize = false;
  bool _isPageScrolledUnder = false;
  bool _platformFallbackSwitchScheduled = false;
  GoRouter? _observedRouter;
  String? _observedLocation;

  // Search bar state
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  List<String> _searchSuggestions = [];
  OverlayEntry? _suggestionsOverlay;
  final LayerLink _layerLink = LayerLink();
  final GlobalKey _searchBarKey = GlobalKey();
  final GlobalKey _searchHeaderKey = GlobalKey();
  bool _isClickingSuggestion = false;
  static const Key _playerBarKey = ValueKey('player_bar');
  final GlobalKey _pageViewportKey = GlobalKey();
  ScrollPosition? _pageScrollPosition;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final router = GoRouter.of(context);
    if (identical(router, _observedRouter)) return;
    _observedRouter?.routeInformationProvider.removeListener(
      _handleRouteChanged,
    );
    _observedRouter = router;
    _observedLocation = router.routeInformationProvider.value.uri.toString();
    router.routeInformationProvider.addListener(_handleRouteChanged);
  }

  void _handleRouteChanged() {
    final location = _observedRouter?.routeInformationProvider.value.uri
        .toString();
    if (location == null || location == _observedLocation) return;
    _observedLocation = location;
    _pageScrollPosition = null;
  }

  @override
  void didUpdateWidget(covariant ShellRouteScaffold oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.child.key != widget.child.key) {
      _pageScrollPosition = null;
    }
  }

  void _onShellScrolledUnderChanged() {
    final next = shellScrollUnderObserver.isScrolledUnder.value;
    if (next != _isPageScrolledUnder && mounted) {
      setState(() => _isPageScrolledUnder = next);
    }
  }

  void _onShellRouteRevisionChanged() {
    _pageScrollPosition = null;
  }

  void _resetPageScrollUnder() {
    shellScrollUnderObserver.resetCurrent();
    if (_isPageScrolledUnder && mounted) {
      setState(() => _isPageScrolledUnder = false);
    }
  }

  bool _handlePageMetricsNotification(ScrollMetricsNotification notification) {
    final route = ModalRoute.of(notification.context);
    if (route != null && !route.isCurrent) return false;
    if (notification.depth == 0) {
      _pageScrollPosition = Scrollable.maybeOf(notification.context)?.position;
      final direction = notification.metrics.axisDirection;
      if (direction == AxisDirection.down || direction == AxisDirection.up) {
        shellScrollUnderObserver.updateRouteScroll(
          route,
          notification.metrics.extentBefore > 0,
        );
      }
    }
    return false;
  }

  void _forwardPointerEventToPage(PointerEvent sourceEvent) {
    final viewport = _pageViewportKey.currentContext?.findRenderObject();
    if (viewport is! RenderBox || !viewport.hasSize) return;

    final bounds = viewport.localToGlobal(Offset.zero) & viewport.size;
    if (bounds.contains(sourceEvent.position)) return;

    final position = _pageScrollPosition;
    if (position == null || !position.hasContentDimensions) return;

    // Route gutter input through the outer page scrollable. Centering the
    // synthetic event can land on a nested list (as on Neuro Karaoke's home
    // page), making both the nested list and page respond to one gutter scroll.
    // The left inset is inside the page viewport but outside its content padding.
    final forwardedPosition = Offset(
      bounds.left + math.min(13.0, bounds.width / 2),
      sourceEvent.position.dy
          .clamp(bounds.top + 1, bounds.bottom - 1)
          .toDouble(),
    );
    final forwardedEvent = switch (sourceEvent) {
      PointerScrollEvent event => PointerScrollEvent(
        viewId: sourceEvent.viewId,
        timeStamp: sourceEvent.timeStamp,
        kind: sourceEvent.kind,
        device: sourceEvent.device,
        position: forwardedPosition,
        scrollDelta: event.scrollDelta,
        embedderId: sourceEvent.embedderId,
      ),
      PointerPanZoomStartEvent event => PointerPanZoomStartEvent(
        viewId: event.viewId,
        timeStamp: event.timeStamp,
        device: event.device,
        pointer: event.pointer,
        position: forwardedPosition,
        embedderId: event.embedderId,
      ),
      PointerPanZoomUpdateEvent event => PointerPanZoomUpdateEvent(
        viewId: event.viewId,
        timeStamp: event.timeStamp,
        device: event.device,
        pointer: event.pointer,
        position: forwardedPosition,
        embedderId: event.embedderId,
        pan: event.pan,
        panDelta: event.panDelta,
        scale: event.scale,
        rotation: event.rotation,
      ),
      PointerPanZoomEndEvent event => PointerPanZoomEndEvent(
        viewId: event.viewId,
        timeStamp: event.timeStamp,
        device: event.device,
        pointer: event.pointer,
        position: forwardedPosition,
        embedderId: event.embedderId,
      ),
      _ => null,
    };
    if (forwardedEvent != null) {
      GestureBinding.instance.handlePointerEvent(forwardedEvent);
    }
  }

  bool _handlePageScrollNotification(ScrollNotification notification) {
    final route = notification.context != null
        ? ModalRoute.of(notification.context!)
        : null;
    if (route != null && !route.isCurrent) return false;
    if (notification.depth == 0 && notification.context != null) {
      _pageScrollPosition = Scrollable.maybeOf(notification.context!)?.position;
    }
    if (notification is! ScrollUpdateNotification &&
        notification is! ScrollEndNotification) {
      return false;
    }
    final direction = notification.metrics.axisDirection;
    if (direction != AxisDirection.down && direction != AxisDirection.up) {
      return false;
    }
    final isScrolled = notification.metrics.extentBefore > 0;
    shellScrollUnderObserver.updateRouteScroll(route, isScrolled);
    if (isScrolled != _isPageScrolledUnder && mounted) {
      setState(() => _isPageScrolledUnder = isScrolled);
    }
    return false;
  }

  List<_SidebarItem> get _sidebarItems => [
    _SidebarItem(
      icon: const Icon(Icons.home_outlined),
      selectedIcon: const Icon(Icons.home),
      label: 'Home'.i18n,
      route: AppRoutes.home,
      isVisible: (_) => true,
    ),
    _SidebarItem(
      icon: const Icon(Icons.explore_outlined),
      selectedIcon: const Icon(Icons.explore),
      label: 'Browse'.i18n,
      route: AppRoutes.browse,
      isVisible: (c) => c.supportsExplorePage,
    ),
    _SidebarItem(
      icon: const Icon(Icons.audiotrack_outlined),
      selectedIcon: const Icon(Icons.audiotrack),
      label: 'Tracks'.i18n,
      route: AppRoutes.libraryTracks,
      isVisible: (c) => c.supportsLibrarySync,
    ),
    _SidebarItem(
      icon: const Icon(Icons.album_outlined),
      selectedIcon: const Icon(Icons.album),
      label: 'Albums'.i18n,
      route: AppRoutes.libraryAlbums,
      isVisible: (c) => c.supportsAlbums,
    ),
    _SidebarItem(
      icon: const Icon(Icons.recent_actors_outlined),
      selectedIcon: const Icon(Icons.recent_actors),
      label: 'Artists'.i18n,
      route: AppRoutes.libraryArtists,
      isVisible: (c) => c.supportsArtists,
    ),
    _SidebarItem(
      icon: const Icon(Icons.playlist_play_outlined),
      selectedIcon: const Icon(Icons.playlist_play),
      label: 'Playlists'.i18n,
      route: AppRoutes.libraryPlaylists,
      isVisible: (_) => true,
    ),
    _SidebarItem(
      icon: const Icon(Icons.podcasts_outlined),
      selectedIcon: const Icon(Icons.podcasts),
      label: 'Podcasts'.i18n,
      route: AppRoutes.libraryPodcasts,
      isVisible: (c) => c.supportsShows,
    ),
    _SidebarItem(
      icon: const Icon(Icons.history_outlined),
      selectedIcon: const Icon(Icons.history),
      label: 'History'.i18n,
      route: AppRoutes.libraryHistory,
      isVisible: (_) => true,
    ),
    _SidebarItem(
      icon: const Icon(Icons.groups_outlined),
      selectedIcon: const Icon(Icons.groups_rounded),
      label: 'Clubs'.i18n,
      route: AppRoutes.club,
      isVisible: (_) => ClubService.instance.showClubsNav,
    ),
    _SidebarItem(
      icon: const Icon(Icons.download_outlined),
      selectedIcon: const Icon(Icons.download),
      label: 'Downloads'.i18n,
      route: AppRoutes.downloads,
      isVisible: (_) => !kIsWeb,
    ),
    _SidebarItem(
      icon: const UpdateAwareSettingsIcon(),
      selectedIcon: const UpdateAwareSettingsIcon(),
      label: 'Settings'.i18n,
      route: AppRoutes.settings,
      isVisible: (_) => true,
    ),
  ];

  List<_SidebarItem> get _visibleItems {
    if (!PlatformManager.instance.isInitialized) return [];
    final capabilities = PlatformManager.instance.active.capabilities;
    final useAllPlatforms =
        PlatformManager.instance.isAllPlatformsSelected &&
        _knownLoggedInPlatforms.length > 1;
    return _sidebarItems.where((item) {
      if (useAllPlatforms && _routeSupportsAllPlatforms(item.route)) {
        return _knownLoggedInPlatforms.any(
          (p) => item.isVisible(p.capabilities),
        );
      }
      return item.isVisible(capabilities);
    }).toList();
  }

  Future<List<MusicPlatform>>? _loggedInPlatformsFuture;
  List<MusicPlatform> _knownLoggedInPlatforms = const [];
  int _knownAuthenticationRevision = 0;

  @override
  void initState() {
    super.initState();
    _isPageScrolledUnder = shellScrollUnderObserver.isScrolledUnder.value;
    shellScrollUnderObserver.isScrolledUnder.addListener(
      _onShellScrolledUnderChanged,
    );
    shellScrollUnderObserver.routeRevision.addListener(
      _onShellRouteRevisionChanged,
    );
    _screenFocusNode.requestFocus();
    _loggedInPlatformsFuture = PlatformRegistry.instance.loggedInPlatforms;
    _knownAuthenticationRevision =
        PlatformManager.instance.authenticationRevision;
    PlatformManager.instance.addListener(_onPlatformChanged);
    ClubService.instance.addListener(_onClubServiceChanged);
    ClubService.instance.ensureConnectServerProbed();

    // Listen to search focus changes
    _searchFocusNode.addListener(() {
      if (!_searchFocusNode.hasFocus && !_isClickingSuggestion) {
        _hideSuggestions();
      } else if (_searchFocusNode.hasFocus && _searchController.text.isEmpty) {
        _showSuggestionsOverlay();
      }
    });
  }

  @override
  void dispose() {
    _hideSuggestions();
    shellScrollUnderObserver.isScrolledUnder.removeListener(
      _onShellScrolledUnderChanged,
    );
    shellScrollUnderObserver.routeRevision.removeListener(
      _onShellRouteRevisionChanged,
    );
    _observedRouter?.routeInformationProvider.removeListener(
      _handleRouteChanged,
    );
    _navigationBarFocusNode.dispose();
    _screenFocusNode.dispose();
    _searchController.dispose();
    _searchFocusNode.dispose();
    PlatformManager.instance.removeListener(_onPlatformChanged);
    ClubService.instance.removeListener(_onClubServiceChanged);
    super.dispose();
  }

  void _onClubServiceChanged() {
    if (mounted) setState(() {});
  }

  void _onPlatformChanged() async {
    // A normal active-platform switch does not change the logged-in list.
    // Refresh only when authentication state changed, so the switcher keeps
    // its stable items through the platform-scoped page rebuild.
    final authenticationChanged =
        _knownAuthenticationRevision !=
        PlatformManager.instance.authenticationRevision;
    _knownAuthenticationRevision =
        PlatformManager.instance.authenticationRevision;
    if (authenticationChanged) {
      _lastKnownLoggedInPlatforms = null;
      _knownLoggedInPlatforms = const [];
    }
    if (authenticationChanged ||
        PlatformManager.instance.loggedInCount !=
            _knownLoggedInPlatforms.length) {
      final refreshedPlatforms = PlatformRegistry.instance.loggedInPlatforms;
      _loggedInPlatformsFuture = refreshedPlatforms;
      refreshedPlatforms
          .then((platforms) {
            if (!mounted ||
                !identical(_loggedInPlatformsFuture, refreshedPlatforms)) {
              return;
            }
            _knownLoggedInPlatforms = platforms;
            setState(() {});
          })
          .catchError((Object error) {
            appLogger.warning('Could not refresh logged-in platforms', error);
          });
    } else {
      final activePlatform = PlatformManager.instance.active;
      if (!_knownLoggedInPlatforms.any(
        (platform) => platform.platformId == activePlatform.platformId,
      )) {
        activePlatform
            .isLoggedIn()
            .then((isLoggedIn) {
              if (!mounted || !isLoggedIn) return;
              if (_knownLoggedInPlatforms.any(
                (platform) => platform.platformId == activePlatform.platformId,
              )) {
                return;
              }
              setState(() {
                _knownLoggedInPlatforms = [
                  ..._knownLoggedInPlatforms,
                  activePlatform,
                ];
              });
            })
            .catchError((Object error) {
              appLogger.warning('Could not check active platform login', error);
            });
      }
    }
    if (mounted) setState(() {});
    if (PlatformManager.instance.loggedInCount > 0 &&
        PlatformManager.instance.active.capabilities.supportsLibrarySync) {
      final platform = PlatformManager.instance.active;
      final revision = _knownAuthenticationRevision;
      final tracks = (await platform.getFavoriteTrackIds()) ?? <String>[];
      final playlists = (await platform.getFavoritePlaylistIds()) ?? <String>[];
      if (!mounted ||
          revision != PlatformManager.instance.authenticationRevision ||
          platform.platformId != PlatformManager.instance.activePlatformId) {
        return;
      }
      cache.activeLibraryTracks = tracks;
      cache.activeLibraryPlaylists = playlists;
      await cache.save();
    }
  }

  void _onDestinationSelected(int index, {bool navbar = false}) {
    if (navbar) {
      int targetRouteIndex = switch (index) {
        0 => 0, // Home
        1 => 9, // Search
        2 => 10, // Library
        _ => index,
      };

      switch (targetRouteIndex) {
        case 0:
          context.go(AppRoutes.home);
          break;
        case 9:
          context.go(AppRoutes.search);
          break;
        case 10:
          context.go(AppRoutes.library);
          break;
      }
    } else {
      final items = _visibleItems;
      if (index >= 0 && index < items.length) {
        setState(() => _selectedIndex = index);
        context.go(items[index].route);
      }
    }

    // Fix statusbar
    SystemChrome.setSystemUIOverlayStyle(
      const SystemUiOverlayStyle(statusBarColor: Colors.transparent),
    );
  }

  // Update selected index based on current location
  void _updateSelectedIndex(BuildContext context) {
    final location = GoRouterState.of(context).uri.path;
    final items = _visibleItems;

    final newIndex = items.indexWhere((item) => location.startsWith(item.route));

    if (newIndex != -1 && _selectedIndex != newIndex) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() => _selectedIndex = newIndex);
      });
    }
  }

  void _handleKey(KeyEvent event) {
    FocusNode? primaryFocus = FocusManager.instance.primaryFocus;

    // Movement to navigation bar and back
    if (event is KeyDownEvent) {
      final logicalKey = event.logicalKey;
      final keyCode = logicalKey.keyId;

      if (logicalKey == LogicalKeyboardKey.tvContentsMenu) {
        // Menu key on Android TV
        _focusToNavbar();
      } else if (keyCode == 0x100070000127) {
        // EPG key on Hisense TV
        _focusToNavbar();
      } else if (logicalKey == LogicalKeyboardKey.arrowLeft ||
          logicalKey == LogicalKeyboardKey.arrowRight) {
        if ((_keyPressed == LogicalKeyboardKey.arrowLeft.keyId &&
                logicalKey == LogicalKeyboardKey.arrowRight) ||
            (_keyPressed == LogicalKeyboardKey.arrowRight.keyId &&
                logicalKey == LogicalKeyboardKey.arrowLeft)) {
          // LEFT + RIGHT
          _focusToNavbar();
        }
        _keyPressed = logicalKey.keyId;
        Future.delayed(const Duration(milliseconds: 100), () {
          _keyPressed = 0;
        });
      } else if (logicalKey == LogicalKeyboardKey.arrowDown) {
        // If it's bottom row, go to navigation bar
        var row = primaryFocus?.parent;
        if (row != null) {
          var column = row.parent;
          if (column?.children.last == row) {
            _focusToNavbar();
          }
        }
      } else if (logicalKey == LogicalKeyboardKey.arrowUp) {
        if (_navigationBarFocusNode.hasFocus) {
          _screenFocusNode.parent?.parent?.children.last.nextFocus();
        }
      }
    }
  }

  void _focusToNavbar() {
    _navigationBarFocusNode.requestFocus();
    _navigationBarFocusNode.focusInDirection(TraversalDirection.down);
  }

  @override
  Widget build(BuildContext context) {
    _updateSelectedIndex(context);

    // Check if user is logged in via any connected platform
    return FutureBuilder<List<MusicPlatform>>(
      future: _loggedInPlatformsFuture ??=
          PlatformRegistry.instance.loggedInPlatforms,
      initialData: _lastKnownLoggedInPlatforms,
      builder: (context, snapshot) {
        if (!snapshot.hasData) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }

        final loggedInList = snapshot.data!;
        _lastKnownLoggedInPlatforms = loggedInList;
        _knownLoggedInPlatforms = loggedInList;
        if (loggedInList.isEmpty) {
          return PlatformLoginScreen(
            callback: () {
              // Navigation to the same route does not invalidate FutureBuilder's
              // cached unauthenticated result. Refresh it explicitly on Continue.
              if (!mounted) return;
              setState(() {
                _lastKnownLoggedInPlatforms = null;
                _loggedInPlatformsFuture =
                    PlatformRegistry.instance.loggedInPlatforms;
              });
              context.go(AppRoutes.home);
            },
          );
        }

        // Ensure active platform is one of the logged in platforms
        if (!loggedInList.any(
          (p) => p.platformId == PlatformManager.instance.activePlatformId,
        )) {
          _schedulePlatformFallbackSwitch(loggedInList.first.platformId);
        }

        return AnimatedTheme(
          data: Theme.of(context),
          duration: kThemeAnimationDuration,
          child: AppInitializer(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final useNavigationRail = constraints.maxWidth >= 600;

                return PopScope(
                  canPop: false,
                  onPopInvokedWithResult: (bool didPop, Object? result) {
                    // GoRouterDelegate.popRoute() already pops active child
                    // routes and full-screen routes (such as PlayerScreen)
                    // before reaching the root ShellRoute. Keeping canPop: false
                    // here only prevents accidental app exit from top-level tabs
                    // without double-popping underlying pages.
                    if (didPop) return;
                  },
                  child: KeyboardListener(
                    focusNode: FocusNode(),
                    onKeyEvent: _handleKey,
                    child: useNavigationRail
                        ? _buildNavigationRailLayout(context)
                        : _buildNavigationBarLayout(context),
                  ),
                );
              },
            ),
          ),
        );
      },
    );
  }

  void _schedulePlatformFallbackSwitch(String platformId) {
    if (_platformFallbackSwitchScheduled) return;
    _platformFallbackSwitchScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _platformFallbackSwitchScheduled = false;
      if (!mounted || PlatformManager.instance.activePlatformId == platformId) {
        return;
      }
      PlatformManager.instance.switchPlatform(platformId);
    });
  }

  void _submitSearch(String query) {
    final value = query.trim();
    if (value.isEmpty) return;

    _hideSuggestions();

    if (RegExp(r'^https?://', caseSensitive: false).hasMatch(value)) {
      _searchFocusNode.unfocus();
      openScreenByURL(value).catchError((Object error, StackTrace stackTrace) {
        appLogger.warning(
          'Could not open pasted music link',
          error,
          stackTrace,
        );
      });
      return;
    }

    // Navigate to search results
    context.push('/search/results?q=${Uri.encodeComponent(value)}');

    // Unfocus
    _searchFocusNode.unfocus();
  }

  Future<void> _loadSearchSuggestions(String query) async {
    if (query.isEmpty) {
      if (_searchFocusNode.hasFocus) {
        _showSuggestionsOverlay();
      } else {
        _hideSuggestions();
      }
      return;
    }

    if (query.length < 2 || query.startsWith('http')) {
      setState(() {
        _searchSuggestions = [];
      });
      _hideSuggestions();
      return;
    }

    String currentQuery = query;
    await Future.delayed(const Duration(milliseconds: 300));

    // Check if query changed during delay
    if (currentQuery != _searchController.text) return;

    try {
      List<String> suggestions = await PlatformManager.instance.active
          .searchSuggestions(query);
      if (currentQuery == _searchController.text && mounted) {
        setState(() {
          _searchSuggestions = suggestions;
        });
        if (suggestions.isNotEmpty) {
          _showSuggestionsOverlay();
        } else {
          _hideSuggestions();
        }
      }
    } catch (e) {
      if (kDebugMode) {
        appLogger.warning('Error loading suggestions', e);
      }
    }
  }

  void _showSuggestionsOverlay() {
    _hideSuggestions();

    _suggestionsOverlay = OverlayEntry(
      builder: (overlayContext) => LayoutBuilder(
        builder: (layoutContext, constraints) {
          final RenderBox? searchBox =
              _searchBarKey.currentContext?.findRenderObject() as RenderBox?;
          final RenderBox? headerBox =
              _searchHeaderKey.currentContext?.findRenderObject() as RenderBox?;
          final searchWidth = searchBox?.size.width ?? 400.0;
          final expandToBody =
              searchWidth < 520.0 && headerBox != null && searchBox != null;
          final double width = expandToBody
              ? headerBox.size.width
              : searchWidth;
          final double offsetX = expandToBody
              ? headerBox.localToGlobal(Offset.zero).dx -
                    searchBox.localToGlobal(Offset.zero).dx
              : 0.0;

          return CompositedTransformFollower(
            link: _layerLink,
            showWhenUnlinked: false,
            offset: Offset(offsetX, 56),
            child: Align(
              alignment: Alignment.topLeft,
              child: TapRegion(
                onTapInside: (_) {
                  // Keep the flag set while interacting with suggestions
                  _isClickingSuggestion = true;
                },
                onTapOutside: (_) {
                  // Reset flag when clicking outside
                  _isClickingSuggestion = false;
                  _hideSuggestions();
                },
                child: Material(
                  elevation: 8.0,
                  color: Theme.of(context).scaffoldBackgroundColor,
                  shape: RoundedRectangleBorder(
                    borderRadius: const BorderRadius.only(
                      bottomRight: Radius.circular(8.0),
                      bottomLeft: Radius.circular(8.0),
                    ),
                    side: BorderSide(
                      color: Theme.of(context).dividerColor,
                      width: 1.0,
                    ),
                  ),
                  child: Container(
                    width: width,
                    constraints: const BoxConstraints(maxHeight: 380),
                    child: Builder(
                      builder: (context) {
                        if (_searchController.text.isEmpty) {
                          final active = PlatformManager.instance.active;
                          final quickItems = active.searchQuickAccessItems;
                          final history = cache.searchHistory ?? const [];
                          final count = history.length > 10
                              ? 10
                              : history.length;

                          final chips = <Widget>[
                            ...quickItems.map(
                              (item) => _buildQuickAccessChip(
                                accentColor: item.color,
                                icon: item.icon,
                                label: item.title,
                                onTap: () {
                                  _hideSuggestions();
                                  _searchFocusNode.unfocus();
                                  _isClickingSuggestion = false;
                                  item.onTap(this.context);
                                },
                              ),
                            ),
                            _buildQuickAccessChip(
                              accentColor: const Color(0xff2c4ea7),
                              icon: Image.asset(
                                'assets/browse_icon.png',
                                width: 15.0,
                              ),
                              label: 'Browse'.i18n,
                              onTap: () {
                                _hideSuggestions();
                                _searchFocusNode.unfocus();
                                _isClickingSuggestion = false;
                                Navigator.of(this.context).push(
                                  MaterialPageRoute(
                                    builder: (ctx) => Scaffold(
                                      appBar: FreezerAppBar('Browse'.i18n),
                                      body: PlatformManager.instance.active
                                          .getExploreWidget(ctx),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ];

                          final clearButton = count > 0
                              ? TextButton(
                                  style: TextButton.styleFrom(
                                    visualDensity: VisualDensity.compact,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 8.0,
                                      vertical: 6.0,
                                    ),
                                    minimumSize: Size.zero,
                                    tapTargetSize:
                                        MaterialTapTargetSize.shrinkWrap,
                                  ),
                                  onPressed: () {
                                    cache.searchHistory = [];
                                    cache.save();
                                    _showSuggestionsOverlay();
                                  },
                                  child: Text(
                                    'Clear search history'.i18n,
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                )
                              : null;

                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  12.0,
                                  10.0,
                                  12.0,
                                  8.0,
                                ),
                                child: width >= 520
                                    ? Row(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.center,
                                        children: [
                                          Expanded(
                                            child: Wrap(
                                              spacing: 8.0,
                                              runSpacing: 8.0,
                                              children: chips,
                                            ),
                                          ),
                                          if (clearButton != null) ...[
                                            const SizedBox(width: 8.0),
                                            clearButton,
                                          ],
                                        ],
                                      )
                                    : Wrap(
                                        spacing: 8.0,
                                        runSpacing: 8.0,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        children: [
                                          ...chips,
                                          ?clearButton,
                                        ],
                                      ),
                              ),
                              if (count > 0)
                                Flexible(
                                  child: SilkyListView.builder(
                                    silkyConfig: silkyScrollConfig,
                                    padding: EdgeInsets.zero,
                                    shrinkWrap: true,
                                    itemCount: count,
                                    itemBuilder: (listContext, index) {
                                      final actualIndex =
                                          history.length - 1 - index;
                                      dynamic data = history[actualIndex].data;

                                      IconData icon;
                                      String title;
                                      String? subtitle;
                                      String? itemPlatformId;

                                      switch (history[actualIndex].type) {
                                        case SearchHistoryItemType.TRACK:
                                          icon = Icons.audiotrack;
                                          title = data.title ?? 'Unknown';
                                          subtitle = data.artistString;
                                          if (data is Track) {
                                            itemPlatformId = data.platformId;
                                          }
                                          break;
                                        case SearchHistoryItemType.ALBUM:
                                          icon = Icons.album;
                                          title = data.title ?? 'Unknown';
                                          subtitle = data.artistString;
                                          if (data is Album) {
                                            itemPlatformId = data.platformId;
                                          }
                                          break;
                                        case SearchHistoryItemType.ARTIST:
                                          icon = Icons.person;
                                          title = data.name ?? 'Unknown';
                                          subtitle = 'Artist';
                                          if (data is Artist) {
                                            itemPlatformId = data.platformId;
                                          }
                                          break;
                                        case SearchHistoryItemType.PLAYLIST:
                                          icon = Icons.playlist_play;
                                          title = data.title ?? 'Unknown';
                                          subtitle = 'Playlist';
                                          if (data is Playlist) {
                                            itemPlatformId = data.platformId;
                                          }
                                          break;
                                        case SearchHistoryItemType.RADIO:
                                          icon = Icons.radio;
                                          title = data.title ?? 'Unknown';
                                          subtitle = 'Live Radio';
                                          if (data is LiveRadio) {
                                            itemPlatformId = data.platformId;
                                          }
                                          break;
                                      }

                                      final platformObj = itemPlatformId != null
                                          ? PlatformRegistry.instance.get(
                                              itemPlatformId,
                                            )
                                          : null;

                                      return ListTile(
                                        dense: true,
                                        leading: Icon(
                                          icon,
                                          size: 20,
                                          color: Theme.of(context).hintColor,
                                        ),
                                        title: Text(
                                          title,
                                          style: const TextStyle(fontSize: 14),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                        subtitle: subtitle != null
                                            ? Text(
                                                subtitle,
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  color: Theme.of(
                                                    context,
                                                  ).hintColor,
                                                ),
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                              )
                                            : null,
                                        trailing: Row(
                                          mainAxisSize: MainAxisSize.min,
                                          children: [
                                            if (platformObj != null) ...[
                                              Opacity(
                                                opacity: 0.75,
                                                child: platformObj
                                                    .buildPlatformIcon(
                                                      size: 15,
                                                    ),
                                              ),
                                              const SizedBox(width: 4),
                                            ],
                                            IconButton(
                                              icon: Icon(
                                                Icons.close,
                                                size: 16,
                                                color: Theme.of(
                                                  context,
                                                ).hintColor,
                                              ),
                                              onPressed: () {
                                                cache.searchHistory?.removeAt(
                                                  actualIndex,
                                                );
                                                cache.save();
                                                // Trigger a rebuild of the overlay by recreating it
                                                _showSuggestionsOverlay();
                                              },
                                            ),
                                          ],
                                        ),
                                        onTap: () {
                                          switch (history[actualIndex].type) {
                                            case SearchHistoryItemType.TRACK:
                                              List<Track> queue = history
                                                  .where(
                                                    (h) =>
                                                        h.type ==
                                                        SearchHistoryItemType
                                                            .TRACK,
                                                  )
                                                  .map<Track>((t) => t.data)
                                                  .toList();
                                              GetIt.I<AudioPlayerHandler>()
                                                  .playFromTrackList(
                                                    queue,
                                                    data.id,
                                                    QueueSource(
                                                      text: 'Search history'
                                                          .i18n,
                                                      source: 'searchhistory',
                                                      id: 'searchhistory',
                                                    ),
                                                  );
                                              break;
                                            case SearchHistoryItemType.ALBUM:
                                              pushAlbum(this.context, data);
                                              break;
                                            case SearchHistoryItemType.ARTIST:
                                              pushArtist(this.context, data);
                                              break;
                                            case SearchHistoryItemType.PLAYLIST:
                                              pushPlaylist(this.context, data);
                                              break;
                                            case SearchHistoryItemType.RADIO:
                                              GetIt.I<AudioPlayerHandler>()
                                                  .playRadio(
                                                    id: data.id!,
                                                    title: data.title ?? '',
                                                    description:
                                                        data.description,
                                                    artUrl:
                                                        data.image?.full ??
                                                        data.image?.thumb,
                                                  );
                                              break;
                                          }
                                          _hideSuggestions();
                                          _searchFocusNode.unfocus();
                                          _isClickingSuggestion = false;
                                        },
                                      );
                                    },
                                  ),
                                ),
                            ],
                          );
                        } else {
                          return SilkyListView.builder(
                            silkyConfig: silkyScrollConfig,
                            padding: EdgeInsets.zero,
                            shrinkWrap: true,
                            itemCount: _searchSuggestions.length,
                            itemBuilder: (listContext, index) {
                              final suggestion = _searchSuggestions[index];
                              return ListTile(
                                dense: true,
                                leading: const Icon(Icons.search, size: 20),
                                title: Text(
                                  suggestion,
                                  style: const TextStyle(fontSize: 14),
                                ),
                                onTap: () {
                                  // Use the main context, not overlay context
                                  _searchController.text = suggestion;
                                  context.push(
                                    '/search/results?q=${Uri.encodeComponent(suggestion)}',
                                  );
                                  _hideSuggestions();
                                  _searchFocusNode.unfocus();
                                  _isClickingSuggestion = false;
                                },
                              );
                            },
                          );
                        }
                      },
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );

    Overlay.of(context).insert(_suggestionsOverlay!);
  }

  void _hideSuggestions() {
    _suggestionsOverlay?.remove();
    _suggestionsOverlay = null;
  }

  Widget _buildQuickAccessChip({
    required Color accentColor,
    required Widget icon,
    required String label,
    required VoidCallback onTap,
  }) {
    final colorScheme = Theme.of(context).colorScheme;
    return Material(
      color: colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(8.0),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 11.0, vertical: 6.5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconTheme(
                data: IconThemeData(
                  color: colorScheme.onSurfaceVariant,
                  size: 15.0,
                ),
                child: icon,
              ),
              const SizedBox(width: 7.0),
              Text(
                label,
                style: TextStyle(
                  color: colorScheme.onSurface,
                  fontSize: 13.0,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  bool _canRecognizeSongs() {
    if (!AudioCaptureService.isSupported ||
        !PlatformManager.instance.isInitialized) {
      return false;
    }
    if (PlatformManager.instance.isAllPlatformsSelected) {
      return PlatformRegistry.instance.allPlatforms.any(
        (p) => p.capabilities.supportsSongRecognition,
      );
    }
    return PlatformManager.instance.active.capabilities.supportsSongRecognition;
  }

  Widget _buildSearchBar(BuildContext context) {
    return Container(
      key: _searchHeaderKey,
      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
      decoration: BoxDecoration(
        color: Theme.of(context).scaffoldBackgroundColor,
        border: Border(
          bottom: BorderSide(color: Theme.of(context).dividerColor, width: 1.0),
        ),
      ),
      child: Row(
        children: [
          _buildPlatformSwitcher(),
          const SizedBox(width: 16.0),
          Expanded(
            child: CompositedTransformTarget(
              link: _layerLink,
              child: SizedBox(
                key: _searchBarKey,
                height: 48.0,
                child: TextField(
                  controller: _searchController,
                  focusNode: _searchFocusNode,
                  cursorColor: Theme.of(context).primaryColor,
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText: 'Search or paste URL'.i18n,
                    prefixIcon: const Icon(Icons.search),
                    suffixIcon: _searchController.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear),
                            onPressed: () {
                              setState(() {
                                _searchController.clear();
                                _searchSuggestions = [];
                              });
                              _hideSuggestions();
                            },
                          )
                        : null,
                    filled: false,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16.0,
                      vertical: 12.0,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(24.0),
                      borderSide: BorderSide.none,
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(24.0),
                      borderSide: BorderSide.none,
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(24.0),
                      borderSide: BorderSide(
                        color: Colors.transparent,
                        width: 2.0,
                      ),
                    ),
                  ),
                  onChanged: (value) {
                    setState(() {}); // Update to show/hide clear button
                    _loadSearchSuggestions(value);
                  },
                  onSubmitted: _submitSearch,
                ),
              ),
            ),
          ),
          if (_canRecognizeSongs()) ...[
            const SizedBox(width: 8.0),
            IconButton(
              icon: const Icon(Icons.graphic_eq_rounded),
              onPressed: () {
                _hideSuggestions();
                _searchFocusNode.unfocus();
                final preferred =
                    PlatformManager.instance.isAllPlatformsSelected
                    ? null
                    : PlatformManager.instance.active;
                showSongRecognitionSheet(context, platform: preferred);
              },
            ),
          ],
          if (kIsWeb &&
              WebBackend.profilesEnabled &&
              WebBackend.activeProfile != null) ...[
            const SizedBox(width: 8.0),
            _buildWebProfileButton(context, WebBackend.activeProfile!),
          ],
        ],
      ),
    );
  }

  Widget _buildWebProfileButton(BuildContext context, WebProfile profile) {
    final bg = parseProfileColor(profile.avatarColor);
    final fg = bg.computeLuminance() > 0.5
        ? const Color(0xFF1C1B1F)
        : Colors.white;
    final initial = profile.name.trim().isNotEmpty
        ? profile.name.trim().substring(0, 1).toUpperCase()
        : '?';
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () async {
        _hideSuggestions();
        _searchFocusNode.unfocus();
        await showWebProfilesManagerDialog(context);
        if (mounted) setState(() {});
      },
      child: Container(
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(10),
        ),
        alignment: Alignment.center,
        child: profile.avatarUrl != null && profile.avatarUrl!.isNotEmpty
            ? ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: Image.network(
                  profile.avatarUrl!,
                  width: 34,
                  height: 34,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => Text(
                    initial,
                    style: TextStyle(
                      color: fg,
                      fontWeight: FontWeight.bold,
                      fontSize: 15,
                    ),
                  ),
                ),
              )
            : Text(
                initial,
                style: TextStyle(
                  color: fg,
                  fontWeight: FontWeight.bold,
                  fontSize: 15,
                ),
              ),
      ),
    );
  }

  bool _routeSupportsAllPlatforms(String path) =>
      path == '/library' ||
      (path.startsWith('/library/') && path != '/library/history');

  Widget _buildPlatformSwitcher() {
    final platforms = List<MusicPlatform>.from(_knownLoggedInPlatforms);
    if (platforms.length <= 1) return const SizedBox.shrink();

    // Ensure current active is in the list, otherwise add it so Dropdown doesn't crash.
    final activeId = PlatformManager.instance.activePlatformId;
    final hasActive = platforms.any((p) => p.platformId == activeId);
    if (!hasActive && PlatformManager.instance.isInitialized) {
      platforms.add(PlatformManager.instance.active);
    }

    final currentPath = GoRouterState.of(context).uri.path;
    final supportsAll = _routeSupportsAllPlatforms(currentPath);
    final selectedValue =
        supportsAll && PlatformManager.instance.isAllPlatformsSelected
            ? PlatformManager.allPlatformsId
            : activeId;

    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(24.0),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 4.0),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String>(
          value: selectedValue,
          icon: const Icon(Icons.arrow_drop_down, size: 20),
          isDense: true,
          items: [
            if (supportsAll)
              DropdownMenuItem<String>(
                value: PlatformManager.allPlatformsId,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.layers_rounded, size: 16),
                    const SizedBox(width: 8),
                    Text(
                      'All Platforms'.i18n,
                      style: const TextStyle(fontSize: 14),
                    ),
                  ],
                ),
              ),
            ...platforms.map((platform) {
              return DropdownMenuItem<String>(
                value: platform.platformId,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    platform.buildPlatformIcon(size: 16),
                    const SizedBox(width: 8),
                    Text(
                      platform.platformName,
                      style: const TextStyle(fontSize: 14),
                    ),
                  ],
                ),
              );
            }),
            DropdownMenuItem<String>(
              value: 'manage_accounts',
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.add_circle_outline, size: 16),
                  const SizedBox(width: 8),
                  Text('Add Account...'.i18n, style: const TextStyle(fontSize: 14)),
                ],
              ),
            ),
          ],
          onChanged: (String? newId) async {
            if (newId == 'manage_accounts') {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (context) =>
                      const PlatformLoginScreen(callback: null),
                ),
              );
              return;
            }
            if (newId == PlatformManager.allPlatformsId) {
              await selectAllPlatforms();
              return;
            }
            if (newId != null && newId != selectedValue) {
              await selectPlatform(newId, clearAllPlatforms: supportsAll);
            }
          },
        ),
      ),
    );
  }

  Widget _buildNavigationRailLayout(BuildContext context) {
    final isDesktop =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.macOS ||
            defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux);
    final isExtended = settings.keepSidebarOpen == true
        ? true
        : settings.keepSidebarClosed == true
        ? false
        : _isRailExtended;

    return Scaffold(
      body: Column(
        children: [
          Expanded(
            child: Row(
              children: [
                MouseRegion(
                  onEnter: (_) => setState(() => _isRailExtended = true),
                  onExit: (_) => setState(() => _isRailExtended = false),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      FocusScope(
                        node: _navigationBarFocusNode,
                        child: NavigationRail(
                          scrollable: true,
                          extended: isExtended,
                          minExtendedWidth: isDesktop
                              ? settings.sidebarExpandedWidth
                                    .clamp(
                                      _minimumExpandedSidebarWidth,
                                      _maximumExpandedSidebarWidth,
                                    )
                                    .toDouble()
                              : null,
                          selectedIndex:
                              (_selectedIndex >= 0 &&
                                  _selectedIndex < _visibleItems.length)
                              ? _selectedIndex
                              : null,
                          onDestinationSelected: _onDestinationSelected,
                          destinations: _visibleItems
                              .map(
                                (item) => NavigationRailDestination(
                                  icon: item.icon,
                                  selectedIcon: item.selectedIcon,
                                  label: Text(item.label),
                                ),
                              )
                              .toList(),
                        ),
                      ),
                      if (isDesktop && isExtended)
                        MouseRegion(
                          cursor: SystemMouseCursors.resizeLeftRight,
                          onEnter: (_) =>
                              setState(() => _isHoveringSidebarResize = true),
                          onExit: (_) =>
                              setState(() => _isHoveringSidebarResize = false),
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onHorizontalDragUpdate: (details) {
                              final isRtl =
                                  Directionality.of(context) ==
                                  TextDirection.rtl;
                              final dx =
                                  isRtl ? -details.delta.dx : details.delta.dx;
                              setState(() {
                                settings.sidebarExpandedWidth =
                                    (settings.sidebarExpandedWidth + dx)
                                        .clamp(
                                          _minimumExpandedSidebarWidth,
                                          _maximumExpandedSidebarWidth,
                                        )
                                        .toDouble();
                              });
                            },
                            onHorizontalDragEnd: (_) async {
                              await settings.save();
                            },
                            child: SizedBox(
                              width: 8,
                              height: double.infinity,
                              child: Center(
                                child: Container(
                                  width: 2,
                                  color: _isHoveringSidebarResize
                                      ? Theme.of(context).colorScheme.primary
                                      : Colors.transparent,
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const VerticalDivider(thickness: 1, width: 1),
                Expanded(
                  child: Column(
                    children: [
                      // Search bar at the top of content area
                      _buildSearchBar(context),
                      const ConnectReplacedBanner(),
                      Expanded(
                        child: Focus(
                          focusNode: _screenFocusNode,
                          skipTraversal: true,
                          canRequestFocus: false,
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              Positioned(
                                top: 0,
                                left: 0,
                                right: 0,
                                height: kToolbarHeight,
                                child: AnimatedContainer(
                                  duration: const Duration(milliseconds: 180),
                                  curve: Curves.linear,
                                  color: _isPageScrolledUnder
                                      ? Theme.of(
                                          context,
                                        ).colorScheme.surfaceContainerLow
                                      : Theme.of(
                                          context,
                                        ).scaffoldBackgroundColor,
                                ),
                              ),
                              Listener(
                                behavior: HitTestBehavior.opaque,
                                onPointerSignal: (event) {
                                  if (event is PointerScrollEvent) {
                                    _forwardPointerEventToPage(event);
                                  }
                                },
                                onPointerPanZoomStart: (event) {
                                  _forwardPointerEventToPage(event);
                                },
                                onPointerPanZoomUpdate: (event) {
                                  _forwardPointerEventToPage(event);
                                },
                                onPointerPanZoomEnd: (event) {
                                  _forwardPointerEventToPage(event);
                                },
                                child: LayoutBuilder(
                                  builder: (context, constraints) {
                                    final screenWidth = MediaQuery.sizeOf(
                                      context,
                                    ).width;
                                    double? maxWidth;
                                    if (screenWidth >= 1904) {
                                      maxWidth = 1785;
                                    } else if (screenWidth >= 1264) {
                                      maxWidth = 1185;
                                    } else if (screenWidth >= 960) {
                                      maxWidth = 900;
                                    }

                                    if (maxWidth != null) {
                                      final constrainedWidth = math.min(
                                        maxWidth,
                                        constraints.maxWidth,
                                      );
                                      return Align(
                                        alignment: Alignment.topCenter,
                                        child: SizedBox(
                                          key: _pageViewportKey,
                                          width: constrainedWidth,
                                          height: constraints.maxHeight,
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 12.0,
                                            ),
                                            child: ScrollUnderScope(
                                              scrolledUnder:
                                                  _isPageScrolledUnder,
                                              onReset: _resetPageScrollUnder,
                                              child:
                                                  NotificationListener<
                                                    ScrollMetricsNotification
                                                  >(
                                                    onNotification:
                                                        _handlePageMetricsNotification,
                                                    child:
                                                        NotificationListener<
                                                          ScrollNotification
                                                        >(
                                                          onNotification:
                                                              _handlePageScrollNotification,
                                                          child: widget.child,
                                                        ),
                                                  ),
                                            ),
                                          ),
                                        ),
                                      );
                                    }
                                    return Padding(
                                      key: _pageViewportKey,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 12.0,
                                      ),
                                      child: ScrollUnderScope(
                                        scrolledUnder: _isPageScrolledUnder,
                                        onReset: _resetPageScrollUnder,
                                        child:
                                            NotificationListener<
                                              ScrollMetricsNotification
                                            >(
                                              onNotification:
                                                  _handlePageMetricsNotification,
                                              child:
                                                  NotificationListener<
                                                    ScrollNotification
                                                  >(
                                                    onNotification:
                                                        _handlePageScrollNotification,
                                                    child: RepaintBoundary(
                                                      child: widget.child,
                                                    ),
                                                  ),
                                            ),
                                      ),
                                    );
                                  },
                                ),
                              ),
                              Positioned.fill(
                                child: ValueListenableBuilder<bool>(
                                  valueListenable: bodyOverlayActive,
                                  builder: (context, isActive, _) =>
                                      IgnorePointer(
                                        ignoring: !isActive,
                                        child: Navigator(
                                          key: bodyOverlayNavigatorKey,
                                          onGenerateRoute: (_) =>
                                              PageRouteBuilder<void>(
                                                opaque: false,
                                                barrierColor:
                                                    Colors.transparent,
                                                pageBuilder: (_, _, _) =>
                                                    const SizedBox.shrink(),
                                              ),
                                        ),
                                      ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const RepaintBoundary(child: PlayerBar(key: _playerBarKey)),
        ],
      ),
    );
  }

  Widget _buildNavigationBarLayout(BuildContext context) {
    // Map current route / selected index to mobile navigation bar index.
    // NavigationBar only has 3 items: Home (0), Browse/Search (1), Library (2+)
    final location = GoRouterState.of(context).uri.path;
    final int navBarIndex;
    if (location.startsWith(AppRoutes.search)) {
      navBarIndex = 1;
    } else if (location.startsWith(AppRoutes.library)) {
      navBarIndex = 2;
    } else if (location.startsWith(AppRoutes.home) || _selectedIndex == 0) {
      navBarIndex = 0;
    } else if (_selectedIndex == 1) {
      navBarIndex = 1; // Map browse to search/explore tab
    } else {
      navBarIndex = 2; // All library and other routes map to index 2
    }

    return Scaffold(
      bottomNavigationBar: FocusScope(
        node: _navigationBarFocusNode,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const RepaintBoundary(child: PlayerBar(key: _playerBarKey)),
            NavigationBar(
              height: 65,
              backgroundColor: Theme.of(context).bottomAppBarTheme.color,
              selectedIndex: navBarIndex,
              onDestinationSelected: (int index) {
                _onDestinationSelected(index, navbar: true);
              },
              indicatorColor: Theme.of(context).primaryColor,
              destinations: <Widget>[
                NavigationDestination(
                  icon: const Icon(Icons.home),
                  label: 'Home'.i18n,
                ),
                NavigationDestination(
                  icon: const Icon(Icons.search),
                  label: 'Search'.i18n,
                ),
                NavigationDestination(
                  icon: const Icon(Icons.library_music),
                  label: 'Library'.i18n,
                ),
              ],
            ),
          ],
        ),
      ),
      body: Focus(
        focusNode: _screenFocusNode,
        skipTraversal: true,
        canRequestFocus: false,
        child: Column(
          children: [
            const ConnectReplacedBanner(includeTopSafeArea: true),
            Expanded(child: RepaintBoundary(child: widget.child)),
          ],
        ),
      ),
    );
  }
}

class _SidebarItem {
  final Widget icon;
  final Widget selectedIcon;
  final String label;
  final String route;
  final bool Function(PlatformCapabilities) isVisible;

  _SidebarItem({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.route,
    required this.isVisible,
  });
}
