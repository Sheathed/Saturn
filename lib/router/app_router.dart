import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';
import 'package:saturn/platform/platform_manager.dart';
import 'package:material_ui/material_ui.dart';
import 'package:go_router/go_router.dart';

import '../api/definitions.dart';
import '../service/audio_service.dart';
import '../service/club_service.dart';
import '../translations.i18n.dart';
import '../utils/app_config.dart';
import 'web_nav_history.dart';
import '../ui/club_screen.dart';
import '../ui/details_screens.dart';
import '../ui/downloads_screen.dart';
import '../ui/elements.dart';
import '../ui/error.dart';
import '../ui/home_screen.dart';
import '../ui/library.dart';
import '../ui/log_screen.dart';
import '../ui/player_screen.dart';
import '../ui/search.dart';
import '../ui/settings_screen.dart';
import 'shell_route_scaffold.dart';

// Route paths
class AppRoutes {
  // Root routes
  static const String login = '/login';
  static const String main = '/';

  // Bottom navigation routes (nested under shell)
  static const String home = '/home';
  static const String browse = '/browse';
  static const String search = '/search';
  static const String library = '/library';

  // Library sub-routes
  static const String libraryTracks = '/library/tracks';
  static const String libraryAlbums = '/library/albums';
  static const String libraryArtists = '/library/artists';
  static const String libraryPlaylists = '/library/playlists';
  static const String libraryPodcasts = '/library/podcasts';
  static const String libraryHistory = '/library/history';

  // Detail routes
  static const String album = '/album/:id';
  static const String artist = '/artist/:id';
  static const String playlist = '/playlist/:id';
  static const String show = '/show/:id';

  // Other routes
  static const String settings = '/settings';
  static const String downloads = '/downloads';
  static const String player = '/player';
  static const String logs = '/logs';
  static const String error = '/error';
  static const String club = '/club';
  static const String clubJoin = '/club/:code';
  static const String searchResults = '/search/results';
  static const String noPremium = '/nopremium';
}

// Global navigator keys
final GlobalKey<NavigatorState> rootNavigatorKey = GlobalKey<NavigatorState>(
  debugLabel: 'root',
);
final GlobalKey<NavigatorState> bodyOverlayNavigatorKey =
    GlobalKey<NavigatorState>(debugLabel: 'bodyOverlay');
final ValueNotifier<bool> bodyOverlayActive = ValueNotifier(false);
final ValueNotifier<bool> rootModalRouteActive = ValueNotifier(false);
final GlobalKey<NavigatorState> _shellNavigatorKey = GlobalKey<NavigatorState>(
  debugLabel: 'shell',
);

final Map<Route<dynamic>, String> _routePageTitles = {};
String? _lastAppliedPageTitle;

void _applyBrowserPageTitle(String title, {int? primaryColor}) {
  if (_lastAppliedPageTitle == title) return;
  _lastAppliedPageTitle = title;
  SystemChrome.setApplicationSwitcherDescription(
    ApplicationSwitcherDescription(
      label: title,
      primaryColor: primaryColor ?? 0xFF000000,
    ),
  );
}

String formatAppPageTitle(String rawTitle) {
  final trimmed = rawTitle.trim();
  if (trimmed.isEmpty || trimmed == appTitle) return appTitle;
  return '$trimmed - $appTitle';
}

String? _defaultTitleForUri(Uri uri) {
  final path = uri.path;
  if (path == AppRoutes.home || path == AppRoutes.main) return 'Home'.i18n;
  if (path == AppRoutes.browse) return 'Browse'.i18n;
  if (path == AppRoutes.search) return 'Search'.i18n;
  if (path == AppRoutes.searchResults) {
    final q = uri.queryParameters['q']?.trim();
    return (q != null && q.isNotEmpty) ? '$q - ${'Search'.i18n}' : 'Search'.i18n;
  }
  if (path == AppRoutes.library) return 'Library'.i18n;
  if (path == AppRoutes.libraryTracks) return 'Tracks'.i18n;
  if (path == AppRoutes.libraryAlbums) return 'Albums'.i18n;
  if (path == AppRoutes.libraryArtists) return 'Artists'.i18n;
  if (path == AppRoutes.libraryPlaylists) return 'Playlists'.i18n;
  if (path == AppRoutes.libraryPodcasts) return 'Podcasts'.i18n;
  if (path == AppRoutes.libraryHistory) return 'History'.i18n;
  if (path == AppRoutes.settings) return 'Settings'.i18n;
  if (path == AppRoutes.downloads) return 'Downloads'.i18n;
  if (path == AppRoutes.logs) return 'Application Log'.i18n;
  return null;
}

void registerRoutePageTitle(BuildContext context, String rawTitle) {
  final pageTitle = formatAppPageTitle(rawTitle);
  final route = ModalRoute.of(context);
  if (route != null) {
    _routePageTitles[route] = pageTitle;
    if (!route.isCurrent) return;
  }
  final primaryColor = Theme.of(context).colorScheme.primary.toARGB32();
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (route != null && !route.isCurrent) return;
    _applyBrowserPageTitle(pageTitle, primaryColor: primaryColor);
  });
}

void _restoreTitleForRoute(Route<dynamic>? route) {
  final registered = route == null ? null : _routePageTitles[route];
  if (registered != null) {
    _applyBrowserPageTitle(registered);
    return;
  }
  final fallback = _defaultTitleForUri(
    appRouter.routeInformationProvider.value.uri,
  );
  _applyBrowserPageTitle(formatAppPageTitle(fallback ?? appTitle));
}

class _PageTitleRouteObserver extends NavigatorObserver {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (kIsWeb) {
        WebNavHistory.record(
          appRouter.routeInformationProvider.value.uri.toString(),
        );
      }
      if (route.isCurrent) _restoreTitleForRoute(route);
    });
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routePageTitles.remove(route);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (kIsWeb) {
        WebNavHistory.record(
          appRouter.routeInformationProvider.value.uri.toString(),
        );
      }
      _restoreTitleForRoute(previousRoute);
    });
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    _routePageTitles.remove(route);
    if (previousRoute != null && previousRoute.isCurrent) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _restoreTitleForRoute(previousRoute);
      });
    }
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (oldRoute != null) _routePageTitles.remove(oldRoute);
    if (newRoute != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (kIsWeb) {
          WebNavHistory.record(
            appRouter.routeInformationProvider.value.uri.toString(),
          );
        }
        if (newRoute.isCurrent) _restoreTitleForRoute(newRoute);
      });
    }
  }
}

final NavigatorObserver _rootPageTitleObserver = _PageTitleRouteObserver();
final NavigatorObserver _shellPageTitleObserver = _PageTitleRouteObserver();

bool isShellRouteContext(BuildContext context) =>
    identical(Navigator.maybeOf(context), _shellNavigatorKey.currentState);

/// Clear both imperative pages and routed pages when leaving an account.
void resetNavigationToHome() {
  for (final key in [bodyOverlayNavigatorKey, _shellNavigatorKey, rootNavigatorKey]) {
    key.currentState?.popUntil((route) => route.isFirst);
  }
  appRouter.go(AppRoutes.home);
}

const Map<String, String> _platformRoutePrefixes = {
  'deezer': 'D',
  'youtube_music': 'Y',
  'soundcloud': 'S',
  'neurokaraoke': 'N',
  'local': 'L',
};

const Map<String, String> _prefixToPlatformId = {
  'D': 'deezer',
  'Y': 'youtube_music',
  'S': 'soundcloud',
  'N': 'neurokaraoke',
  'L': 'local',
};

String encodeEntityRouteId(String id, {String? platformId}) {
  final effectivePlatform =
      (platformId == null || platformId.isEmpty) && id.startsWith('local_')
      ? 'local'
      : platformId?.trim();
  final prefix = effectivePlatform == null
      ? null
      : _platformRoutePrefixes[effectivePlatform];
  if (prefix == 'L') {
    final cleanId = id.startsWith('local_') ? id.substring(6) : id;
    return 'L-$cleanId';
  }
  if (prefix != null) {
    return '$prefix-$id';
  }
  return id;
}

({String id, String platformId}) decodeEntityRouteId(
  String rawParam, {
  String? queryPlatform,
  bool isPlaylist = false,
}) {
  final decoded = Uri.decodeComponent(rawParam);
  if (decoded.length > 2 && decoded[1] == '-') {
    final platform = _prefixToPlatformId[decoded[0]];
    if (platform != null) {
      final rawId = decoded.substring(2);
      final id = platform == 'local' && isPlaylist && !rawId.startsWith('local_')
          ? 'local_$rawId'
          : rawId;
      return (id: id, platformId: platform);
    }
  }
  final fallbackPlatform =
      queryPlatform ??
      (isPlaylist && decoded.startsWith('local_')
          ? 'local'
          : PlatformManager.instance.activePlatformId);
  return (id: decoded, platformId: fallbackPlatform);
}

String _entityRoutePath(String prefix, String id, {String? platformId}) {
  final encodedId = Uri.encodeComponent(
    encodeEntityRouteId(id, platformId: platformId),
  );
  return '/$prefix/$encodedId';
}

String albumRoutePath(String id, {String? platformId}) =>
    _entityRoutePath('album', id, platformId: platformId);

String artistRoutePath(String id, {String? platformId}) =>
    _entityRoutePath('artist', id, platformId: platformId);

String playlistRoutePath(String id, {String? platformId}) =>
    _entityRoutePath('playlist', id, platformId: platformId);

String showRoutePath(String id, {String? platformId}) =>
    _entityRoutePath('show', id, platformId: platformId);

String trackRoutePath(String id, {String? platformId}) =>
    _entityRoutePath('track', id, platformId: platformId);

Future<T?> pushAlbum<T>(BuildContext context, Album album) {
  final id = album.id;
  if (id != null && id.isNotEmpty && GoRouter.maybeOf(context) != null) {
    return context.push<T>(
      albumRoutePath(id, platformId: album.platformId),
      extra: album,
    );
  }
  return Navigator.of(
    context,
  ).push<T>(MaterialPageRoute(builder: (_) => AlbumDetails(album)));
}

Future<T?> pushArtist<T>(BuildContext context, Artist artist) {
  final id = artist.id;
  if (id != null && id.isNotEmpty && GoRouter.maybeOf(context) != null) {
    return context.push<T>(
      artistRoutePath(id, platformId: artist.platformId),
      extra: artist,
    );
  }
  return Navigator.of(
    context,
  ).push<T>(MaterialPageRoute(builder: (_) => ArtistDetails(artist)));
}

Future<T?> pushPlaylist<T>(BuildContext context, Playlist playlist) {
  final id = playlist.id;
  if (id != null && id.isNotEmpty && GoRouter.maybeOf(context) != null) {
    return context.push<T>(
      playlistRoutePath(id, platformId: playlist.platformId),
      extra: playlist,
    );
  }
  return Navigator.of(
    context,
  ).push<T>(MaterialPageRoute(builder: (_) => PlaylistDetails(playlist)));
}

Future<T?> pushShow<T>(BuildContext context, Show show) {
  final id = show.id;
  if (id != null && id.isNotEmpty && GoRouter.maybeOf(context) != null) {
    return context.push<T>(
      showRoutePath(id, platformId: show.platformId),
      extra: show,
    );
  }
  return Navigator.of(
    context,
  ).push<T>(MaterialPageRoute(builder: (_) => ShowScreen(show)));
}

Future<T?> pushTrack<T>(BuildContext context, Track track) {
  final id = track.id;
  if (id != null && id.isNotEmpty && GoRouter.maybeOf(context) != null) {
    return context.push<T>(
      trackRoutePath(id, platformId: track.platformId),
      extra: track,
    );
  }
  return Navigator.of(
    context,
  ).push<T>(MaterialPageRoute(builder: (_) => TrackDetails(track)));
}

bool _isTopLevelDestination(String path, {required bool isWideScreen}) {
  if (path == AppRoutes.home ||
      path == AppRoutes.browse ||
      path == AppRoutes.search ||
      path == AppRoutes.library ||
      path == AppRoutes.main) {
    return true;
  }
  // On wide screens, `/library/*` destinations are top-level sidebar items.
  if (isWideScreen && path.startsWith('${AppRoutes.library}/')) {
    return true;
  }
  return false;
}

/// Returns whether a web deep-link / refreshed page with an empty Flutter
/// Navigator stack should show a fallback back button. Always returns `false`
/// on native platforms (which keep standard Flutter `AppBar` behavior).
bool shouldShowWebFallbackBack(Uri uri, {required bool isWideScreen}) {
  if (!kIsWeb) return false;
  return !_isTopLevelDestination(uri.path, isWideScreen: isWideScreen);
}

/// Navigates back on Web when `Navigator.canPop` is false (e.g. after a page
/// refresh or direct URL open): prefers the tab's recorded `sessionStorage`
/// history before falling back to a sensible parent route.
void navigateWebBack(
  GoRouter router,
  Uri currentUri, {
  required bool isWideScreen,
}) {
  final previous = WebNavHistory.popPrevious(currentUri.toString());
  if (previous != null && previous.isNotEmpty) {
    router.go(previous);
    return;
  }
  final path = currentUri.path;
  if (!isWideScreen && path.startsWith('${AppRoutes.library}/')) {
    router.go(AppRoutes.library);
    return;
  }
  if (path.startsWith('${AppRoutes.search}/')) {
    router.go(AppRoutes.search);
    return;
  }
  router.go(AppRoutes.home);
}

class _PlatformScopedPage extends StatelessWidget {
  final WidgetBuilder builder;

  const _PlatformScopedPage({required this.builder});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: PlatformManager.instance,
      builder: (context, _) => KeyedSubtree(
        key: ValueKey(PlatformManager.instance.activePlatformId),
        child: builder(context),
      ),
    );
  }
}

/// Tracks per-route vertical scroll-under state for the desktop shell header.
///
/// Handles both GoRouter transitions and imperative `Navigator.push`/`pop`
/// routes inside the shell navigator, restoring each route's own scrolled-under
/// state when navigating back.
class ShellScrollUnderObserver extends NavigatorObserver {
  final Map<Route<dynamic>, bool> _scrolledByRoute = {};
  Route<dynamic>? _currentPageRoute;

  /// Current active page's scrolled-under state.
  final ValueNotifier<bool> isScrolledUnder = ValueNotifier<bool>(false);

  /// Incremented whenever the active page route changes so the shell can clear
  /// stale scroll-forwarding references.
  final ValueNotifier<int> routeRevision = ValueNotifier<int>(0);

  void _setNotifierSafe<T>(ValueNotifier<T> notifier, T value) {
    if (notifier.value == value) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (notifier.value != value) {
          notifier.value = value;
        }
      });
    } else {
      notifier.value = value;
    }
  }

  void _activatePageRoute(Route<dynamic>? route) {
    if (route != null && route is! PageRoute) return;
    _currentPageRoute = route;
    final nextScrolled = route != null ? (_scrolledByRoute[route] ?? false) : false;
    _setNotifierSafe(isScrolledUnder, nextScrolled);
    _setNotifierSafe(routeRevision, routeRevision.value + 1);
  }

  void updateRouteScroll(Route<dynamic>? route, bool scrolledUnder) {
    if (route == null || route is! PageRoute) return;
    _scrolledByRoute[route] = scrolledUnder;
    if (route == _currentPageRoute || route.isCurrent) {
      _currentPageRoute = route;
      _setNotifierSafe(isScrolledUnder, scrolledUnder);
    }
  }

  void resetCurrent() {
    if (_currentPageRoute != null) {
      _scrolledByRoute[_currentPageRoute!] = false;
    }
    _setNotifierSafe(isScrolledUnder, false);
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) {
      _scrolledByRoute[route] = false;
      _activatePageRoute(route);
    }
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) {
      _scrolledByRoute.remove(route);
      _activatePageRoute(previousRoute);
    }
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute) {
      _scrolledByRoute.remove(route);
      if (_currentPageRoute == route) {
        _activatePageRoute(previousRoute);
      }
    }
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (oldRoute is PageRoute) {
      _scrolledByRoute.remove(oldRoute);
    }
    if (newRoute is PageRoute) {
      _scrolledByRoute[newRoute] = false;
      _activatePageRoute(newRoute);
    }
  }
}

final ShellScrollUnderObserver shellScrollUnderObserver =
    ShellScrollUnderObserver();

class _RootModalRouteObserver extends NavigatorObserver {
  void _sync() {
    final active = rootNavigatorKey.currentState?.canPop() ?? false;
    if (rootModalRouteActive.value == active) return;
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final next = rootNavigatorKey.currentState?.canPop() ?? false;
        if (rootModalRouteActive.value != next) {
          rootModalRouteActive.value = next;
        }
      });
    } else {
      rootModalRouteActive.value = active;
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => _sync();

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _sync();

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _sync();

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      _sync();
}

final _rootModalRouteObserver = _RootModalRouteObserver();

// GoRouter configuration
final GoRouter appRouter = GoRouter(
  navigatorKey: rootNavigatorKey,
  observers: [_rootPageTitleObserver, _rootModalRouteObserver],
  initialLocation: AppRoutes.home,
  debugLogDiagnostics: true,
  routes: [
    GoRoute(
      path: AppRoutes.main,
      redirect: (_, _) => AppRoutes.home,
    ),
    // Shell route with bottom navigation
    ShellRoute(
      navigatorKey: _shellNavigatorKey,
      observers: [_shellPageTitleObserver, shellScrollUnderObserver],
      builder: (context, state, child) {
        return ShellRouteScaffold(child: child);
      },
      routes: [
        // Home tab
        GoRoute(
          path: AppRoutes.home,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: _PlatformScopedPage(builder: (_) => const HomeScreen()),
          ),
        ),

        // Browse tab
        GoRoute(
          path: AppRoutes.browse,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: Scaffold(
              appBar: FreezerAppBar('Browse'.i18n),
              body: _PlatformScopedPage(
                builder: (context) =>
                    PlatformManager.instance.active.getExploreWidget(context),
              ),
            ),
          ),
        ),

        // Search tab
        GoRoute(
          path: AppRoutes.search,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: _PlatformScopedPage(builder: (_) => const SearchScreen()),
          ),
          routes: [
            // Search results
            GoRoute(
              path: 'results',
              builder: (context, state) {
                final query = state.uri.queryParameters['q'] ?? '';
                final offline = state.uri.queryParameters['offline'] == 'true';
                return _PlatformScopedPage(
                  builder: (_) => SearchResultsScreen(query, offline: offline),
                );
              },
            ),
          ],
        ),

        // Library tab
        GoRoute(
          path: AppRoutes.library,
          pageBuilder: (context, state) => NoTransitionPage(
            key: state.pageKey,
            child: _PlatformScopedPage(builder: (_) => const LibraryScreen()),
          ),
        ),

        // Library sub-routes (use MaterialPage so Android predictive back works)
        GoRoute(
          path: AppRoutes.libraryTracks,
          builder: (context, state) =>
              _PlatformScopedPage(builder: (_) => const LibraryTracks()),
        ),
        GoRoute(
          path: AppRoutes.libraryAlbums,
          builder: (context, state) =>
              _PlatformScopedPage(builder: (_) => const LibraryAlbums()),
        ),
        GoRoute(
          path: AppRoutes.libraryArtists,
          builder: (context, state) =>
              _PlatformScopedPage(builder: (_) => const LibraryArtists()),
        ),
        GoRoute(
          path: AppRoutes.libraryPlaylists,
          builder: (context, state) =>
              _PlatformScopedPage(builder: (_) => const LibraryPlaylists()),
        ),
        GoRoute(
          path: AppRoutes.libraryPodcasts,
          builder: (context, state) =>
              _PlatformScopedPage(builder: (_) => const LibraryShows()),
        ),
        GoRoute(
          path: AppRoutes.libraryHistory,
          builder: (context, state) =>
              _PlatformScopedPage(builder: (_) => const HistoryScreen()),
        ),

        GoRoute(
          path: AppRoutes.settings,
          builder: (context, state) => const SettingsScreen(),
        ),

        GoRoute(
          path: AppRoutes.downloads,
          builder: (context, state) => const DownloadsScreen(),
        ),

        GoRoute(
          path: '/album/:id',
          builder: (context, state) {
            final album = state.extra as Album?;
            if (album != null) {
              return AlbumDetails(album);
            }
            final id = state.pathParameters['id'];
            if (id != null && id.isNotEmpty) {
              final resolved = decodeEntityRouteId(
                id,
                queryPlatform: state.uri.queryParameters['platform'],
              );
              return AlbumDetails(
                Album(id: resolved.id, platformId: resolved.platformId),
              );
            }
            return const ErrorScreen();
          },
        ),

        GoRoute(
          path: '/artist/:id',
          builder: (context, state) {
            final artist = state.extra as Artist?;
            if (artist != null) {
              return ArtistDetails(artist);
            }
            final id = state.pathParameters['id'];
            if (id != null && id.isNotEmpty) {
              final resolved = decodeEntityRouteId(
                id,
                queryPlatform: state.uri.queryParameters['platform'],
              );
              return ArtistDetails(
                Artist(id: resolved.id, platformId: resolved.platformId),
              );
            }
            return const ErrorScreen();
          },
        ),

        GoRoute(
          path: '/playlist/:id',
          builder: (context, state) {
            final playlist = state.extra as Playlist?;
            if (playlist != null) {
              return PlaylistDetails(playlist);
            }
            final id = state.pathParameters['id'];
            if (id != null && id.isNotEmpty) {
              final resolved = decodeEntityRouteId(
                id,
                queryPlatform: state.uri.queryParameters['platform'],
                isPlaylist: true,
              );
              return PlaylistDetails(
                Playlist(id: resolved.id, platformId: resolved.platformId),
              );
            }
            return const ErrorScreen();
          },
        ),

        GoRoute(
          path: '/show/:id',
          builder: (context, state) {
            final show = state.extra as Show?;
            if (show != null) {
              return ShowScreen(show);
            }
            final id = state.pathParameters['id'];
            if (id != null && id.isNotEmpty) {
              final resolved = decodeEntityRouteId(
                id,
                queryPlatform: state.uri.queryParameters['platform'],
              );
              return ShowScreen(
                Show(id: resolved.id, platformId: resolved.platformId),
              );
            }
            return const ErrorScreen();
          },
        ),

        GoRoute(
          path: '/track/:id',
          builder: (context, state) {
            final track = state.extra as Track?;
            if (track != null) {
              return TrackDetails(track);
            }
            final id = state.pathParameters['id'];
            if (id != null && id.isNotEmpty) {
              final resolved = decodeEntityRouteId(
                id,
                queryPlatform: state.uri.queryParameters['platform'],
              );
              return TrackDetails(
                Track(id: resolved.id, platformId: resolved.platformId),
              );
            }
            return const ErrorScreen();
          },
        ),

        GoRoute(
          path: AppRoutes.club,
          builder: (context, state) {
            final createParam = state.uri.queryParameters['create'];
            return ClubScreen(
              focusCreate: createParam != null && createParam.isNotEmpty,
              createNonce: createParam,
            );
          },
        ),

        GoRoute(
          path: AppRoutes.clubJoin,
          builder: (context, state) {
            final code =
                state.pathParameters['code']?.trim().toUpperCase() ?? '';
            final srv = state.uri.queryParameters['server']?.trim();
            final pw = state.uri.queryParameters['pw']?.trim();
            final joinNonce = state.uri.queryParameters['t'];
            return ClubScreen(
              initialInvite: code.isNotEmpty
                  ? ClubInviteTarget(
                      code: code,
                      serverUrl: (srv != null && srv.isNotEmpty) ? srv : null,
                      password: (pw != null && pw.isNotEmpty) ? pw : null,
                    )
                  : null,
              joinNonce: joinNonce,
            );
          },
        ),
      ],
    ),

    // Full-screen routes (outside shell)
    GoRoute(
      path: AppRoutes.player,
      parentNavigatorKey: rootNavigatorKey,
      redirect: (_, _) {
        if (!GetIt.I.isRegistered<AudioPlayerHandler>() ||
            GetIt.I<AudioPlayerHandler>().mediaItem.value == null) {
          return AppRoutes.home;
        }
        return null;
      },
      pageBuilder: (context, state) => CustomTransitionPage<void>(
        key: state.pageKey,
        transitionDuration: const Duration(milliseconds: 220),
        reverseTransitionDuration: const Duration(milliseconds: 180),
        child: const PlayerScreen(),
        transitionsBuilder: (context, animation, secondaryAnimation, child) =>
            SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(0, 1),
                end: Offset.zero,
              ).animate(
                CurvedAnimation(
                  parent: animation,
                  curve: Curves.easeOutCubic,
                  reverseCurve: Curves.easeInCubic,
                ),
              ),
              child: RepaintBoundary(child: child),
            ),
      ),
    ),

    GoRoute(
      path: AppRoutes.logs,
      parentNavigatorKey: rootNavigatorKey,
      builder: (context, state) => const ApplicationLogViewer(),
    ),

    GoRoute(
      path: AppRoutes.error,
      parentNavigatorKey: rootNavigatorKey,
      builder: (context, state) => const ErrorScreen(),
    ),
  ],
  errorBuilder: (context, state) => const ErrorScreen(),
);

void openPlayerScreen() {
  final current = appRouter.routerDelegate.currentConfiguration;
  if (current.isNotEmpty && current.last.route.path == AppRoutes.player) return;
  appRouter.push<void>(AppRoutes.player);
}
