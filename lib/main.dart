import 'dart:async';
import 'ui/web_profiles_screen.dart';
import 'utils/startup_diagnostics.dart';
import 'package:universal_io/io.dart';
import 'dart:ui';

import 'package:app_links/app_links.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_web_plugins/url_strategy.dart';
import 'package:go_router/go_router.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    as sdk_localizations;
import 'package:flutter_displaymode/flutter_displaymode.dart';
import 'package:get_it/get_it.dart';
import 'package:dynamic_color/dynamic_color.dart';
import 'package:i18n_extension/i18n_extension.dart';
import 'package:logging/logging.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:quick_actions/quick_actions.dart';
import 'package:saturn/utils/rpc_service.dart';
import 'package:saturn/utils/single_instance.dart';
import 'package:saturn/utils/tray_service.dart';
import 'package:windows_taskbar/windows_taskbar.dart';
import 'api/cache.dart';
import 'api/download.dart';
import 'platform/deezer/deezer_platform.dart';
import 'platform/platform_manager.dart';
import 'platform/music_platform.dart';
import 'platform/platform_registry.dart';
import 'platform/neurokaraoke/neurokaraoke_platform.dart';
import 'platform/soundcloud/soundcloud_platform.dart';
import 'platform/youtube_music/youtube_music_platform.dart';

import 'router/app_router.dart';
import 'service/audio_service.dart';
import 'service/saturn_connect_service.dart';
import 'service/service_locator.dart';
import 'settings.dart';
import 'translations.i18n.dart';
import 'ui/music_link_navigation.dart';
import 'ui/toast.dart';
import 'utils/app_config.dart';
import 'utils/directory_migration.dart';
import 'utils/desktop_window_state.dart';
import 'utils/logging.dart';
import 'utils/page_cache.dart';
import 'utils/app_http_proxy.dart';
import 'utils/soundcloud_relay.dart';
import 'utils/app_webview_proxy.dart';
import 'utils/update_service.dart';
import 'utils/web_backend.dart';

bool get _supportsDesktopSpacebar =>
    kIsWeb || Platform.isLinux || Platform.isWindows || Platform.isMacOS;

bool _textEntryHasFocus() {
  final context = FocusManager.instance.primaryFocus?.context;
  if (context == null) return false;

  final editableText = context.widget is EditableText
      ? context.widget as EditableText
      : context.findAncestorWidgetOfExactType<EditableText>();
  if (editableText != null) return !editableText.readOnly;

  final textField = context.widget is TextField
      ? context.widget as TextField
      : context.findAncestorWidgetOfExactType<TextField>();
  return textField != null && !textField.readOnly;
}

late Function updateTheme;
late Future<void> Function() logOut;
bool _mobileOrientationConfigured = false;

void main(List<String> args) async {
  if (kIsWeb) {
    await http.runWithClient(
      () => _runSaturnMain(args),
      WebBackend.createHttpClient,
    );
  } else {
    await _runSaturnMain(args);
  }
}

Future<void> _runSaturnMain(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  usePathUrlStrategy();
  GoRouter.optionURLReflectsImperativeAPIs = true;

  if (kIsWeb) {
    await WebBackend.init();
    if (WebBackend.profilesEnabled && !WebBackend.isAuthenticated) {
      runApp(
        MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: ThemeData.dark(useMaterial3: true).copyWith(
            colorScheme: ColorScheme.fromSeed(
              seedColor: const Color(0xFFD0BCFF),
              brightness: Brightness.dark,
            ),
          ),
          home: const WebProfilesScreen(
            onAuthenticated: WebBackend.reloadApp,
          ),
        ),
      );
      return;
    }
  }

  // Set up global error handling
  FlutterError.onError = (FlutterErrorDetails details) {
    FlutterError.presentError(details);
    Logger.root.severe(
      'Flutter Error: ${details.exception}',
      details.exception,
      details.stack,
    );
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    Logger.root.severe('PlatformDispatcher Error: $error', error, stack);
    return true;
  };

  // Only configure orientation before runApp when a FlutterView/Activity is
  // actually attached. During headless Android Media Resumption or Android Auto
  // boots, PlatformChannel has no PlatformMessageHandler and silently drops
  // SystemChrome calls without ever invoking MethodChannel.Result, which would
  // permanently deadlock main() before setupServiceLocator() or runApp() runs.
  if (PlatformDispatcher.instance.views.isNotEmpty) {
    await _configureMobileOrientation();
  }

  ErrorWidget.builder = (FlutterErrorDetails details) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Material(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(16.0),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.error, color: Colors.red, size: 64.0),
                const SizedBox(height: 16.0),
                Text(
                  'An unexpected error occurred.'.i18n,
                  style: const TextStyle(fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 8.0),
                Text(
                  details.exceptionAsString(),
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 12.0),
                ),
                const SizedBox(height: 16.0),
                Text(
                  'Please check the logs for more details.'.i18n,
                  style: const TextStyle(fontSize: 12.0),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  };

  // Initialize single instance service (desktop native only)
  if (!kIsWeb) {
    final singleInstanceService = await SingleInstanceService.getInstance();
    await singleInstanceService.initialize(args);

    // Only continue if this is the first instance
    // Note: For Windows, this is handled in initialize()
    if (!Platform.isWindows) {
      final isFirstInstance = await singleInstanceService.isFirstInstance();
      if (!isFirstInstance) {
        exit(0);
      }
    }
  }

  // Register the media-session callbacks before any filesystem migration,
  // settings load, or permission prompt. Android may send the resume click as
  // soon as its service process starts; the handler holds player startup until
  // prepareRun has populated the globals and started the proxy.
  if (Platform.isAndroid) await setupServiceLocator();

  await prepareRun();
  unawaited(PageCache.purgeLegacy());
  if (kIsWeb) await setupServiceLocator();
  // Bound Flutter's decoded image cache (default is 100 MB / 1000 images) so
  // browsing large playlists doesn't bloat native RAM/VRAM.
  final imageCache = PaintingBinding.instance.imageCache;
  if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
    imageCache.maximumSize = 120;
    imageCache.maximumSizeBytes = 28 << 20; // 28 MB
  } else {
    imageCache.maximumSize = 200;
    imageCache.maximumSizeBytes = 48 << 20; // 48 MB
  }

  await _configureDesktopWindow();

  runApp(const SaturnApp());

  // Permission UI belongs to an attached app window. A cold Android media
  // resumption starts this same Dart entry point without an Activity, and must
  // not wait for a permission dialog before it can prepare playback.
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!kIsWeb && PlatformDispatcher.instance.views.isNotEmpty) {
      unawaited(() async {
        if (!_mobileOrientationConfigured) {
          // Only configure orientation before runApp when a FlutterView/Activity is
  // actually attached. During headless Android Media Resumption or Android Auto
  // boots, PlatformChannel has no PlatformMessageHandler and silently drops
  // SystemChrome calls without ever invoking MethodChannel.Result, which would
  // permanently deadlock main() before setupServiceLocator() or runApp() runs.
  if (PlatformDispatcher.instance.views.isNotEmpty) {
    await _configureMobileOrientation();
  }
        }
        await _requestNotificationPermission();
        // The app is already open at this point. Give startup work (including
        // platform sign-in checks and queue restoration) first use of a slow
        // connection before fetching GitHub release metadata.
        await Future<void>.delayed(const Duration(seconds: 5));
        await UpdateService.instance.checkForUpdates(notifyIfAvailable: true);
      }());
    }
  });

  // Restoring the saved playlist creates every audio source and can perform
  // platform/filesystem work. Let Flutter paint the app before doing that when
  // a FlutterView is attached; during headless Android Media Resumption or
  // Android Auto boots (no FlutterView), addPostFrameCallback never fires, so
  // restore the queue immediately so playback can start in the background.
  if (Platform.isAndroid) {
    Future<void> restoreQueue() async {
      final handler = GetIt.I<AudioPlayerHandler>();
      await handler.waitForPlayerInitialization();
      await handler.loadQueueFromFile();
    }

    if (PlatformDispatcher.instance.views.isEmpty) {
      unawaited(restoreQueue());
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        unawaited(restoreQueue());
      });
    }
  }
}

Future<void> _configureMobileOrientation() async {
  if (!Platform.isAndroid && !Platform.isIOS) return;
  if (PlatformDispatcher.instance.views.isEmpty) return;

  bool? isPhone;
  if (Platform.isAndroid) {
    try {
      isPhone = await const MethodChannel(
        's.s.saturn/form_factor',
      ).invokeMethod<bool>('isPhone').timeout(const Duration(seconds: 2));
    } on MissingPluginException {
      // AudioServiceActivity / background media resumption can start the Dart
      // entrypoint before MainActivity.configureFlutterEngine registers this
      // channel. Do not abort main(); fall back or retry once an Activity is
      // attached.
    } on TimeoutException {
      Logger.root.info('Form factor channel timed out');
    } on PlatformException catch (error) {
      Logger.root.info('Form factor channel unavailable: ${error.code}');
    }
  }

  if (isPhone == null) {
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (views.isEmpty) return;
    final view = views.first;
    final logicalSize = view.physicalSize / view.devicePixelRatio;
    if (logicalSize.shortestSide <= 0) return;
    isPhone = logicalSize.shortestSide < 600;
  }

  try {
    await SystemChrome.setPreferredOrientations(
      isPhone
          ? const [DeviceOrientation.portraitUp]
          : DeviceOrientation.values,
    ).timeout(const Duration(seconds: 2));
    _mobileOrientationConfigured = true;
  } on MissingPluginException {
    // Background media-resumption engine without an Activity.
  } on TimeoutException {
    // PlatformChannel drops SystemChrome calls without replying when no
    // Activity PlatformMessageHandler is attached yet.
    Logger.root.info('Orientation configuration timed out (no attached Activity)');
  } on PlatformException catch (error) {
    Logger.root.info('Could not set preferred orientations: ${error.code}');
  }
}

Future<void> _configureDesktopWindow() async {
  if (!Platform.isLinux && !Platform.isWindows && !Platform.isMacOS) return;

  try {
    DesktopWindowState.instance.setShutdownCallback(() async {
      if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
        try {
          await GetIt.I<AudioPlayerHandler>().dispose();
        } catch (error, stackTrace) {
          Logger.root.warning(
            'Could not dispose audio service on exit',
            error,
            stackTrace,
          );
        }
      }
      try {
        await (await TrayService.getInstance()).destroy();
      } catch (error, stackTrace) {
        Logger.root.warning(
          'Could not dispose system tray on exit',
          error,
          stackTrace,
        );
      }
      try {
        (await DiscordRPCService.getInstance()).dispose();
      } catch (error, stackTrace) {
        Logger.root.warning(
          'Could not disconnect Discord RPC on exit',
          error,
          stackTrace,
        );
      }
    });
    await DesktopWindowState.instance.initializeAndRestore();
  } catch (error, stackTrace) {
    Logger.root.warning(
      'Could not configure desktop window: $error',
      error,
      stackTrace,
    );
  }
}

Future<void> _requestNotificationPermission() async {
  if (!Platform.isAndroid && !Platform.isIOS && !Platform.isWindows) return;
  try {
    final status = await Permission.notification.status;
    if (status.isDenied || status.isPermanentlyDenied) {
      await Permission.notification.request();
    }
  } catch (e) {
    if (kDebugMode) {
      appLogger.warning('Notification permission request error', e);
    }
  }
}

Future<void> prepareRun() async {
  await initializeLogging();
  Logger.root.info('Starting Saturn App...');

  if (!kIsWeb) {
    // Run directory migration before loading settings
    Logger.root.info('Running directory migration...');
    final migrationSuccess = await DirectoryMigration.migrate();
    if (migrationSuccess) {
      Logger.root.info('Directory migration completed successfully');
    } else {
      Logger.root.warning('Directory migration completed with errors');
    }
  }

  settings = await Settings().loadSettings();
  if (!kIsWeb) {
    SoundCloudRelay.configure(enabled: settings.privateSoundCloudRelayEnabled,
      endpoint: settings.privateSoundCloudRelayUrl, token: settings.privateSoundCloudRelayToken);
    AppHttpProxy.configure(
      settings.proxyAddress,
      username: settings.proxyUsername,
      password: settings.proxyPassword,
    );
    final hasWebViewProxy =
        settings.proxyAddress?.trim().isNotEmpty == true ||
        (settings.privateSoundCloudRelayEnabled &&
            settings.privateSoundCloudRelayUrl?.trim().isNotEmpty == true);
    if (hasWebViewProxy) {
      try {
        await AppWebViewProxy.configure(
          settings.proxyAddress,
          username: settings.proxyUsername,
          password: settings.proxyPassword,
        ).timeout(const Duration(seconds: 3));
      } on MissingPluginException {
        // A background media-resumption engine has no Activity or WebView.
      } on TimeoutException {
        Logger.root.warning('WebView proxy configuration timed out');
      } on PlatformException catch (error) {
        Logger.root.warning(
          'WebView proxy configuration failed: ${error.code}',
        );
      }
    }
  }
  cache = await Cache.load();

  // Register compiled-in platform plugins
  Logger.root.info('Registering platform plugins...');
  PlatformRegistry.instance.register(DeezerPlatform());
  PlatformRegistry.instance.register(NeuroKaraokePlatform());
  PlatformRegistry.instance.register(SoundCloudPlatform());
  PlatformRegistry.instance.register(YouTubeMusicPlatform());

  // Move old global Deezer credentials into Deezer's own platform config
  // before any service or download worker reads settings.
  await DeezerPlatform.instance.migrateLegacyArlIfNeeded();

  // Initialize the active platform from saved settings
  PlatformManager.instance.initialize(
    platformId: settings.activePlatformId,
    allPlatformsSelected: settings.allPlatformsSelected,
  );
  Logger.root.info(
    'Active platform: ${PlatformManager.instance.activePlatformId}',
  );

  // StreamProxyServer is started lazily on-demand only when a platform track
  // actually requires Widevine DRM proxying. Normal playback and downloads
  // stream directly from platform CDNs with inline Rust decryption.

  if (Platform.isAndroid) AudioPlayerHandler.markAndroidRuntimeReady();
}

class SaturnApp extends StatefulWidget {
  const SaturnApp({super.key});

  @override
  _SaturnAppState createState() => _SaturnAppState();
}

class _SaturnAppState extends State<SaturnApp> {
  @override
  void initState() {
    super.initState();
    HardwareKeyboard.instance.addHandler(_handleGlobalPlaybackKey);
    //Make update theme global
    updateTheme = _updateTheme;
    _updateTheme();
  }

  bool _handleGlobalPlaybackKey(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.space ||
        !_supportsDesktopSpacebar ||
        !settings.spacebarPlaybackToggle ||
        _textEntryHasFocus()) {
      return false;
    }
    if (event is KeyDownEvent && GetIt.I.isRegistered<AudioPlayerHandler>()) {
      final player = GetIt.I<AudioPlayerHandler>();
      unawaited(player.isPlaybackActive ? player.pause() : player.play());
    }
    // Handle before focused widgets, including SelectableText, can consume it.
    return true;
  }

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_handleGlobalPlaybackKey);
    super.dispose();
  }

  void _updateTheme() {
    setState(() {
      settings.themeData;
    });
    if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
      SystemChrome.setSystemUIOverlayStyle(
        SystemUiOverlayStyle(
          systemNavigationBarColor: settings.themeData.bottomAppBarTheme.color,
          systemNavigationBarIconBrightness: settings.isDark
              ? Brightness.light
              : Brightness.dark,
        ),
      );
    }
  }

  Locale? _locale() {
    if (settings.language == null) return null;

    // Support both old format (underscore) and new format (hyphen)
    String language = settings.language!;
    List<String> parts = language.contains('-')
        ? language.split('-')
        : language.split('_');

    if (parts.length < 2) return null;
    return Locale(parts[0], parts[1]);
  }

  TextDirection _effectiveTextDirection(Locale? locale) {
    if (settings.flipUi) return TextDirection.rtl;
    if (settings.autoFlipRtl && locale != null) {
      const rtlLanguages = {'ar', 'fa', 'he', 'ur'};
      if (rtlLanguages.contains(locale.languageCode.toLowerCase())) {
        return TextDirection.rtl;
      }
    }
    return TextDirection.ltr;
  }

  @override
  Widget build(BuildContext context) {
    final activeLocale = _locale();
    final activeDirection = _effectiveTextDirection(activeLocale);
    return DynamicColorBuilder(
      builder: (ColorScheme? lightDynamic, ColorScheme? darkDynamic) {
        settings.dynamicLightScheme = lightDynamic;
        settings.dynamicDarkScheme = darkDynamic;
        return MaterialApp.router(
          title: appTitle,
          // Use the localization delegates bundled with material_ui so its
          // widgets receive the MaterialLocalizations type they look up. The
          // app's translations remain managed by I18n below.
          locale: activeLocale,
          localeResolutionCallback: (requestedLocale, appLocales) {
            final materialLocales = appLocales
                .where(GlobalMaterialLocalizations.delegate.isSupported)
                .toList();
            if (requestedLocale != null) {
              for (final candidate in materialLocales) {
                if (candidate.languageCode == requestedLocale.languageCode &&
                    candidate.countryCode == requestedLocale.countryCode) {
                  return candidate;
                }
              }
              for (final candidate in materialLocales) {
                if (candidate.languageCode == requestedLocale.languageCode) {
                  return candidate;
                }
              }
            }
            for (final candidate in materialLocales) {
              if (candidate.languageCode == 'en') return candidate;
            }
            return const Locale('en', 'US');
          },
          shortcuts: <ShortcutActivator, Intent>{
            ...WidgetsApp.defaultShortcuts,
            LogicalKeySet(LogicalKeyboardKey.select):
                const ActivateIntent(), // DPAD center key, for remote controls
          },
          theme: settings.themeData,
          // AnimatedTheme defaults to 200ms, which runs ThemeData.lerp and
          // rebuilds every Theme.of(context) widget in the app 12+ frames in a
          // row (~25-30ms/frame UI hitch whenever album-art primary color
          // updates). Switch in a single frame instead.
          themeAnimationDuration: Duration.zero,
          localizationsDelegates: <LocalizationsDelegate<dynamic>>[
            ...GlobalMaterialLocalizations.delegates,
            // Third-party dialogs like CountryPickerDialog use Flutter SDK
            // Material widgets, which need the SDK's distinct localization
            // type in addition to material_ui's delegates above.
            // ignore: deprecated_member_use
            sdk_localizations.GlobalMaterialLocalizations.delegate,
          ],
          supportedLocales: supportedLocales,
          routerConfig: appRouter,
          debugShowCheckedModeBanner: false,
          builder: (context, child) {
            return ValueListenableBuilder<bool>(
              // Keep Tickers active whenever the window is visible on screen
              // (even unfocused on a second monitor) so synced lyrics, snow/
              // seasonal effects, marquee titles, spinners, and transitions
              // stay smooth. Minimized/occluded/tray still disables all Tickers
              // for 0.000 ms/s idle GPU.
              valueListenable: DesktopWindowState.instance.renderingActive,
              builder: (context, visible, innerChild) =>
                  TickerMode(enabled: visible, child: innerChild!),
              child: Directionality(
                textDirection: activeDirection,
                child: I18n(
                  initialLocale: activeLocale,
                  child: child ?? const SizedBox.shrink(),
                ),
              ),
            );
          },
        );
      },
    );
  }
}

//Wrapper for login and main screen - now handled by router
class AppInitializer extends StatefulWidget {
  final Widget child;

  const AppInitializer({required this.child, super.key});

  @override
  _AppInitializerState createState() => _AppInitializerState();
}

class _AppInitializerState extends State<AppInitializer> {
  final _startupDiagnostics = StartupDiagnostics();
  late final AppLifecycleListener _lifeCycleListener;
  static const QuickActions _quickActions = QuickActions();
  Future<void>? _initialization;
  StreamSubscription? _urlLinkStream;
  bool _quickActionsInitialized = false;

  @override
  void initState() {
    super.initState();
    _startupDiagnostics.start();
    _lifeCycleListener = AppLifecycleListener(
      onStateChange: _onLifeCycleChanged,
    );
    if (Platform.isAndroid || Platform.isIOS) {
      PlatformManager.instance.addListener(_onActivePlatformChanged);
    }

    // Load token on background via the connected platforms
    settings.offlineMode = true;
    PlatformRegistry.instance.loggedInPlatforms.then((loggedIn) async {
      await PlatformManager.instance.refreshLoggedInStatus();
      if (loggedIn.isNotEmpty) {
        if (!loggedIn.any(
          (p) => p.platformId == PlatformManager.instance.activePlatformId,
        )) {
          PlatformManager.instance.switchPlatform(loggedIn.first.platformId);
        }
        if (mounted) setState(() => settings.offlineMode = false);
        if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
          unawaited(GetIt.I<AudioPlayerHandler>().retryPendingListenLogs());
        }
      }
    });

    //Global logOut function
    logOut = _logOut;

    // Initialize app
    _initialization = _init();
  }

  Future<void> _init() async {
    //Set display mode
    if (!kIsWeb && (settings.displayMode ?? -1) >= 0) {
      FlutterDisplayMode.supported.then((modes) async {
        if (modes.length - 1 >= settings.displayMode!.toInt()) {
          FlutterDisplayMode.setPreferredMode(
            modes[settings.displayMode!.toInt()],
          );
        }
      });
    }

    unawaited(StartupDiagnostics.measure('favorites', _preloadFavoriteTracksToCache));
    unawaited(StartupDiagnostics.measure('downloads', _initDownloadManager));
    await StartupDiagnostics.measure('audioServices', _setupServiceLocator);
    if (settings.useArtColor) {
      settings.initArtColorListener();
    }

    //Do on BG
    GetIt.I<AudioPlayerHandler>().authorizeLastFM();

    //Start with parameters
    if (!kIsWeb) {
      _setupDeepLinks();
    }
    if (Platform.isAndroid) {
      unawaited(_loadPreloadInfo());
    }
    if (Platform.isAndroid || Platform.isIOS) {
      unawaited(_prepareQuickActions());
    }

    if (!kIsWeb && !Platform.isAndroid && !Platform.isIOS) {
      // Initialize tray service
      final trayService = await TrayService.getInstance();
      await trayService.initialize();
    }

    if (!kIsWeb) {
      final rpc = await DiscordRPCService.getInstance();
      rpc.discordRPCController();
    }
  }

  Future<void> _preloadFavoriteTracksToCache() async {
    try {
      if (PlatformManager.instance.active.capabilities.supportsLibrarySync) {
        cache.activeLibraryTracks =
            (await PlatformManager.instance.active.getFavoriteTrackIds()) ?? [];
        cache.activeLibraryPlaylists =
            (await PlatformManager.instance.active.getFavoritePlaylistIds()) ??
            [];
        await cache.save();
        Logger.root.info(
          'Cached favorite trackIds: ${cache.activeLibraryTracks.length}',
        );
      }
    } catch (e, st) {
      Logger.root.severe('Error loading favorite trackIds!', e, st);
    }
  }

  Future<void> _initDownloadManager() async {
    await downloadManager.init();
    try {
      if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
        final handler = GetIt.I<AudioPlayerHandler>();
        handler.notifyChildrenChanged('playlists');
        handler.notifyChildrenChanged('offline');
        handler.notifyChildrenChanged('offline_playlists');
        for (final p in PlatformRegistry.instance.allPlatforms) {
          handler.notifyChildrenChanged('playlists_${p.platformId}');
        }
      }
    } catch (_) {}
  }

  Future<void> _setupServiceLocator() async {
    await setupServiceLocator();
    // Wait for the player to be initialized
    final handler = GetIt.I<AudioPlayerHandler>();
    await handler.waitForPlayerInitialization();
    if (handler.isQueueReady) {
      SaturnConnectService.instance.initialize();
    } else {
      // Restore local playback before Connect can receive a remote snapshot.
      // Once connected, Connect's queue intentionally takes precedence over
      // the local one; without a Connect session the local queue must remain
      // the startup queue as it was before Connect was added.
      unawaited(
        Future<void>.delayed(const Duration(milliseconds: 600), () async {
          if (!handler.isQueueReady) {
            await handler.loadQueueFromFile();
          }
          SaturnConnectService.instance.initialize();
        }),
      );
    }
    if (Platform.isWindows) {
      GetIt.I<AudioPlayerHandler>().player.playingStream.listen((
        playing,
      ) async {
        WindowsTaskbar.setThumbnailToolbar([
          ThumbnailToolbarButton(
            ThumbnailToolbarAssetIcon('assets/skip-previous.ico'),
            'Skip Previous',
            () {
              GetIt.I<AudioPlayerHandler>().skipToPrevious();
            },
          ),
          if (playing) ...[
            ThumbnailToolbarButton(
              ThumbnailToolbarAssetIcon('assets/pause.ico'),
              'Pause',
              () {
                GetIt.I<AudioPlayerHandler>().pause();
              },
            ),
          ] else ...[
            ThumbnailToolbarButton(
              ThumbnailToolbarAssetIcon('assets/play.ico'),
              'Play',
              () {
                GetIt.I<AudioPlayerHandler>().play();
              },
            ),
          ],
          ThumbnailToolbarButton(
            ThumbnailToolbarAssetIcon('assets/skip-next.ico'),
            'Skip Next',
            () {
              GetIt.I<AudioPlayerHandler>().skipToNext();
            },
          ),
        ]);
      });
    }
  }

  Future<void> _prepareQuickActions() async {
    try {
      if (!_quickActionsInitialized) {
        await _quickActions.initialize(_startPreload);
        _quickActionsInitialized = true;
      }
      await _refreshQuickActions();
    } on MissingPluginException {
      // The media-resumption engine has no Activity for this UI plugin.
    } on PlatformException catch (error) {
      Logger.root.info('Quick actions unavailable during startup: $error');
    }
  }

  void _onActivePlatformChanged() {
    if (_quickActionsInitialized) unawaited(_refreshQuickActions());
  }

  Future<void> _refreshQuickActions() async {
    try {
      final authenticatedPlatforms = <MusicPlatform>[];
      for (final platform in PlatformRegistry.instance.allPlatforms) {
        if (await platform.isLoggedIn()) {
          authenticatedPlatforms.add(platform);
        }
      }
      if (authenticatedPlatforms.isEmpty) {
        await _quickActions.setShortcutItems(const []);
        return;
      }

      final activePlatformId = PlatformManager.instance.activePlatformId;
      final activePlatform = authenticatedPlatforms
          .where((platform) => platform.platformId == activePlatformId)
          .firstOrNull;
      final favoritePlatform =
          activePlatform != null &&
              activePlatform.capabilities.supportsLibrarySync
          ? activePlatform
          : authenticatedPlatforms
                .where((platform) => platform.capabilities.supportsLibrarySync)
                .firstOrNull;
      final shortcuts = <ShortcutItem>[
        if (favoritePlatform != null)
          ShortcutItem(
            type: 'favorites:${favoritePlatform.platformId}',
            localizedTitle: 'Favorites'.i18n,
            icon: 'shortcut_favorites',
          ),
      ];

      // Register one shortcut per authenticated platform. Android launchers
      // choose how many to show; order Favorites first, then the active
      // platform, followed by the remaining platforms.
      final orderedPlatforms = <MusicPlatform>[];
      if (activePlatform case final platform?) {
        orderedPlatforms.add(platform);
      }
      orderedPlatforms.addAll(
        authenticatedPlatforms.where(
          (platform) => platform.platformId != activePlatformId,
        ),
      );
      for (final platform in orderedPlatforms) {
        final action = platform.appShortcuts.firstOrNull;
        if (action == null) continue;
        shortcuts.add(
          ShortcutItem(
            type: 'platform:${platform.platformId}:${action.id}',
            localizedTitle: action.title,
            icon: action.icon,
          ),
        );
      }
      if (shortcuts.isEmpty) {
        // A signed-in platform without shortcut capabilities still gets no
        // unrelated Deezer actions.
        await _quickActions.setShortcutItems(const []);
        return;
      }
      await _quickActions.setShortcutItems(shortcuts);
    } on MissingPluginException {
      // The media-resumption engine has no Activity for this UI plugin.
    } on PlatformException catch (error) {
      Logger.root.info('Could not update app shortcuts: $error');
    } catch (error, stackTrace) {
      Logger.root.warning('Could not update app shortcuts', error, stackTrace);
    }
  }

  void _startPreload(String type) async {
    try {
      final parts = type.split(':');
      if (parts.first == 'favorites' &&
          (parts.length == 1 || parts.length == 2)) {
        // The generic shortcut targets the active platform. Continue to accept
        // older per-platform shortcut IDs saved by Android.
        final platformId = parts.length == 2
            ? parts[1]
            : PlatformManager.instance.activePlatformId;
        final platform = PlatformManager.instance.getPlatform(platformId);
        if (!await platform.isLoggedIn()) return;
        final tracks = await platform.getAllFavoriteTracks();
        if (tracks.isEmpty) return;
        await GetIt.I<AudioPlayerHandler>().playFromTrackList(
          tracks,
          tracks.first.id ?? '',
          platform.favoritesQueueSource,
        );
        return;
      }
      if (parts.first == 'platform' && parts.length == 3) {
        final platform = PlatformManager.instance.getPlatform(parts[1]);
        if (await platform.isLoggedIn()) {
          await platform.handleAppShortcut(parts[2]);
        }
        return;
      }

      // Support shortcuts saved by older app versions.
      final platform = PlatformManager.instance.active;
      if (!await platform.isLoggedIn()) return;
      if (type == 'flow') {
        await platform.handleAppShortcut('flow');
      }
    } catch (error, stackTrace) {
      Logger.root.severe(
        'Could not handle app shortcut "$type"',
        error,
        stackTrace,
      );
    }
  }

  Future<void> _loadPreloadInfo() async {
    try {
      final info =
          await DownloadManager.platform.invokeMethod<String>(
            'getPreloadInfo',
          ) ??
          '';
      if (info.isNotEmpty) _startPreload(info);
    } on MissingPluginException {
      // A background media engine can start before the Activity channel exists.
    }
  }

  void _setupDeepLinks() async {
    SingleInstanceService.onExternalUrl = (url) {
      Logger.root.info('Opening forwarded URL from second instance: $url');
      openScreenByURL(url);
    };
    final pendingLaunchUrl = SingleInstanceService.pendingInitialUrl;
    if (pendingLaunchUrl != null && pendingLaunchUrl.isNotEmpty) {
      SingleInstanceService.pendingInitialUrl = null;
      Logger.root.info('Opening app from launch URL: $pendingLaunchUrl');
      openScreenByURL(pendingLaunchUrl);
    }

    AppLinks deepLinks = AppLinks();

    // Check initial link if app was in cold state (terminated)
    final deepLink = await deepLinks.getInitialLinkString();
    if (deepLink != null && deepLink.length > 4) {
      Logger.root.info('Opening app from deeplink: $deepLink');
      openScreenByURL(deepLink);
    }

    //Listen to URLs when app is in warm state (front or background)
    _urlLinkStream = deepLinks.stringLinkStream.listen(
      (deeplink) {
        Logger.root.info('Opening deeplink: $deeplink');
        openScreenByURL(deeplink);
      },
      onError: (e) {
        Logger.root.severe('Error handling app link: $e');
      },
    );
  }

  void _onLifeCycleChanged(AppLifecycleState state) {
    DesktopWindowState.instance.setAppLifecycleState(state);
    switch (state) {
      case AppLifecycleState.detached:
        Logger.root.info('App detached.');
        downloadManager.stop();
        if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
          unawaited(
            GetIt.I<AudioPlayerHandler>().saveQueueToFile(flush: true),
          );
        }
      case AppLifecycleState.resumed:
        if (!_mobileOrientationConfigured) {
          unawaited(_configureMobileOrientation());
        }
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        break;
      case AppLifecycleState.paused:
        if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
          unawaited(GetIt.I<AudioPlayerHandler>().saveQueueToFile());
        }
        // Release decoded album-art bitmaps from RAM/VRAM while backgrounded.
        PaintingBinding.instance.imageCache.clear();
        if (!kIsWeb && (Platform.isAndroid || Platform.isIOS)) {
          PaintingBinding.instance.imageCache.clearLiveImages();
        }
    }
  }

  Future<void> _logOut() async {
    try {
      final audioHandler = GetIt.I<AudioPlayerHandler>();
      await audioHandler.stop();
      await audioHandler.updateQueue([]);
      await audioHandler.removeSavedQueueFile();
    } catch (e, st) {
      Logger.root.severe(
        'Error stopping and clearing audio service before logout',
        e,
        st,
      );
    }
    try {
      await downloadManager.stop();
    } catch (error, stackTrace) {
      Logger.root.warning('Could not stop downloads during logout', error, stackTrace);
    }
    // Avoid calling setState if this State has been disposed. If we're no
    // longer mounted apply the assignments directly.
    if (mounted) {
      setState(() {
        settings.offlineMode = false;
      });
    } else {
      settings.offlineMode = false;
    }
    Object? logoutError;
    for (final platform in PlatformRegistry.instance.allPlatforms) {
      try {
        await platform.logout();
      } catch (error, stackTrace) {
        logoutError ??= error;
        Logger.root.severe(
          'Failed to log out of ${platform.platformName}',
          error,
          stackTrace,
        );
      }
    }
    await settings.save();
    await Cache.wipe();
    await PlatformManager.instance.refreshLoggedInStatus(forceNotify: true);
    resetNavigationToHome();
    if (logoutError != null) {
      throw StateError('One or more platforms could not be logged out.');
    }
  }

  @override
  void dispose() {
    _startupDiagnostics.stop();
    _urlLinkStream?.cancel();
    if (Platform.isAndroid || Platform.isIOS) {
      PlatformManager.instance.removeListener(_onActivePlatformChanged);
    }
    _lifeCycleListener.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Initialize toast for desktop platforms
    Fluttertoast.init(context);

    return FutureBuilder(
      future: _initialization,
      builder: (context, snapshot) {
        // Check _initialization status
        if (snapshot.connectionState == ConnectionState.done) {
          // When _initialization is done, render app
          return widget.child;
        } else {
          // While initializing
          return Scaffold(
            body: Center(
              child: CircularProgressIndicator(
                color: Theme.of(context).primaryColor,
              ),
            ),
          );
        }
      },
    );
  }
}
