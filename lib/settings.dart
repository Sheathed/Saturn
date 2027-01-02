import 'utils/app_config.dart';
import 'dart:async';
import 'dart:convert';
import 'package:universal_io/io.dart';
import 'dart:ui';

import 'package:external_path/external_path.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:get_it/get_it.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:json_annotation/json_annotation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart' show getDownloadsDirectory;

import 'api/download.dart';
import 'main.dart';
import 'service/audio_service.dart';
import 'service/saturn_connect_service.dart';
import 'ui/app_theme.dart';
import 'ui/cached_image.dart';
import 'utils/web_backend.dart';

part 'settings.g.dart';

late Settings settings;

@JsonSerializable()
class Settings {
  //Language
  @JsonKey(defaultValue: null)
  String? language;
  @JsonKey(defaultValue: true)
  bool autoFlipRtl = true;
  @JsonKey(defaultValue: false)
  bool flipUi = false;

  //Main
  @JsonKey(defaultValue: false)
  late bool ignoreInterruptions;
  @JsonKey(defaultValue: false)
  late bool pauseOnTaskRemoved;
  @JsonKey(defaultValue: false)
  late bool enableEqualizer;
  @JsonKey(defaultValue: [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0])
  late List<double> equalizerBands;
  @JsonKey(defaultValue: 0.0)
  late double crossfadeSeconds;
  @JsonKey(defaultValue: true)
  late bool enableNormalization;
  @JsonKey(defaultValue: -14.0)
  late double normalizationTargetLufs;
  @JsonKey(defaultValue: false)
  late bool enableExclusiveMode;
  @JsonKey(defaultValue: null)
  String? audioOutputDevice;
  @JsonKey(defaultValue: null)
  String? songRecognitionDeviceId;
  @JsonKey(defaultValue: null)
  bool? songRecognitionDeviceIsOutput;
  @JsonKey(defaultValue: null)
  String? clubDisplayName;
  @JsonKey(defaultValue: null)
  String? clubAvatarUrl;
  @JsonKey(defaultValue: null)
  String? clubServerUrl;
  @JsonKey(defaultValue: false)
  late bool enableBitPerfectMode;
  @JsonKey(defaultValue: true)
  late bool enableVisualizer;
  @JsonKey(defaultValue: 'bars')
  String visualizerStyle = 'bars';
  @JsonKey(defaultValue: false)
  late bool eastereggsDisabled;
  @JsonKey(defaultValue: 0)
  int newYearBannerSyncedYear = 0;
  @JsonKey(defaultValue: true)
  late bool spacebarPlaybackToggle;
  @JsonKey(defaultValue: 1.0)
  late double playerVolume;
  @JsonKey(defaultValue: 0.0)
  double mobileVolumeBoost = 0.0;

  @JsonKey(defaultValue: false)
  bool privateSoundCloudRelayEnabled = false;
  String? privateSoundCloudRelayUrl;
  String? privateSoundCloudRelayToken;

  // Legacy Deezer ARL. Read only so startup can migrate old settings into
  // platformConfigs['deezer']; never write credentials back to the root.
  @JsonKey(includeToJson: false)
  String? arl;
  @JsonKey(includeFromJson: false)
  @JsonKey(includeToJson: false)
  bool offlineMode = false;

  @JsonKey(includeFromJson: false)
  @JsonKey(includeToJson: false)
  bool preventSave = false;

  //Quality
  @JsonKey(defaultValue: AudioQuality.MP3_320)
  late AudioQuality wifiQuality;
  @JsonKey(defaultValue: AudioQuality.MP3_128)
  late AudioQuality mobileQuality;
  @JsonKey(defaultValue: AudioQuality.FLAC)
  late AudioQuality offlineQuality;
  @JsonKey(defaultValue: AudioQuality.FLAC)
  late AudioQuality downloadQuality;

  //Download options
  String? downloadPath;

  @JsonKey(defaultValue: '%artist% - %title%')
  late String downloadFilename;
  @JsonKey(defaultValue: true)
  late bool albumFolder;
  @JsonKey(defaultValue: true)
  late bool artistFolder;
  @JsonKey(defaultValue: false)
  late bool albumDiscFolder;
  @JsonKey(defaultValue: false)
  late bool overwriteDownload;
  @JsonKey(defaultValue: 2)
  late int downloadThreads;
  @JsonKey(defaultValue: false)
  late bool playlistFolder;
  @JsonKey(defaultValue: true)
  late bool downloadLyrics;
  @JsonKey(defaultValue: false)
  late bool downloadEnhancedLrc;
  @JsonKey(defaultValue: DownloadLyricsTranslationMode.none)
  late String downloadLyricsTranslationMode;
  @JsonKey(defaultValue: false)
  late bool saveOfflineTrackLyrics;
  @JsonKey(
    defaultValue: [
      'platform:origin',
      'lrclib',
      'musixmatch',
      'netease',
      'kugou',
      'qq',
      'genius',
    ],
  )
  late List<String> downloadLyricsProviders;
  @JsonKey(defaultValue: false)
  late bool trackCover;
  @JsonKey(defaultValue: true)
  late bool albumCover;
  @JsonKey(defaultValue: false)
  late bool nomediaFiles;
  @JsonKey(defaultValue: ', ')
  late String artistSeparator;
  @JsonKey(defaultValue: '%artist% - %title%')
  late String singletonFilename;
  @JsonKey(defaultValue: 1400)
  late int albumArtResolution;
  @JsonKey(
    defaultValue: [
      'title',
      'album',
      'artist',
      'track',
      'disc',
      'albumArtist',
      'date',
      'label',
      'isrc',
      'upc',
      'trackTotal',
      'bpm',
      'lyrics',
      'genre',
      'contributors',
      'art',
    ],
  )
  late List<String> tags;

  //Appearance
  @JsonKey(defaultValue: Themes.MaterialYouPrimary)
  late Themes theme;
  @JsonKey(defaultValue: true)
  late bool darkMode;
  @JsonKey(defaultValue: false)
  late bool useSystemTheme;

  /// Device (Material You) schemes, filled by the app root at runtime.
  @JsonKey(includeFromJson: false, includeToJson: false)
  ColorScheme? dynamicLightScheme;
  @JsonKey(includeFromJson: false, includeToJson: false)
  ColorScheme? dynamicDarkScheme;
  @JsonKey(defaultValue: false)
  late bool colorGradientBackground;
  @JsonKey(defaultValue: true)
  late bool blurPlayerBackground;
  @JsonKey(defaultValue: false)
  late bool selectablePlayerText;
  @JsonKey(defaultValue: true)
  late bool themeAdditonalItems;
  @JsonKey(defaultValue: 'Deezer')
  late String font;
  @JsonKey(defaultValue: false)
  late bool keepSidebarOpen;
  @JsonKey(defaultValue: false)
  late bool keepSidebarClosed;
  @JsonKey(defaultValue: 256.0)
  late double sidebarExpandedWidth;
  @JsonKey(defaultValue: null)
  int? displayMode;

  //Colors
  @JsonKey(toJson: _colorToJson, fromJson: _colorFromJson)
  Color primaryColor = Colors.blue;

  static int _colorToJson(Color c) => c.toARGB32();
  static Color _colorFromJson(int? v) => v == null ? Colors.blue : Color(v);

  @JsonKey(defaultValue: true)
  bool useArtColor = false;
  @JsonKey(defaultValue: true)
  bool cropMediaArtwork = true;
  @JsonKey(defaultValue: false)
  bool cropDownloadArtwork = false;
  StreamSubscription? _useArtColorSub;
  StreamSubscription? _playbackStateSub;
  Color? _activeArtColor;
  String? _lastProcessedArtUri;

  /// Effective primary color: uses current album art color only when active,
  /// preserving [primaryColor] for when player is stopped/idle or art color is off.
  Color get effectivePrimaryColor => (useArtColor && _activeArtColor != null)
      ? _activeArtColor!
      : primaryColor;

  //Deezer
  @JsonKey(defaultValue: 'en')
  late String deezerLanguage;
  @JsonKey(defaultValue: 'US')
  late String deezerCountry;
  @JsonKey(defaultValue: true)
  late bool logListen;
  @JsonKey(defaultValue: <String, bool>{})
  Map<String, bool> platformLogListen = {};

  bool getPlatformLogListen(String platformId) =>
      platformLogListen[platformId] ?? true;

  bool isListenLoggingEnabled(String platformId) =>
      logListen && getPlatformLogListen(platformId);

  void setPlatformLogListen(String platformId, bool enabled) {
    platformLogListen = Map<String, bool>.from(platformLogListen)
      ..[platformId] = enabled;
  }
  @JsonKey(defaultValue: null)
  String? proxyAddress;
  @JsonKey(defaultValue: null)
  String? proxyUsername;
  @JsonKey(defaultValue: null)
  String? proxyPassword;

  //LastFM
  @JsonKey(defaultValue: null)
  String? lastFMUsername;
  @JsonKey(defaultValue: null)
  String? lastFMPassword;
  @JsonKey(defaultValue: null)
  String? lastFMAPIKey;
  @JsonKey(defaultValue: null)
  String? lastFMAPISecret;
  @JsonKey(defaultValue: 50)
  int lastFMScrobbleThresholdPercent = 50;

  //Discord RPC
  @JsonKey(defaultValue: false)
  bool enableDiscordRPC = false;

  /// What Discord displays after "Listening to ...": 'details' (song title),
  /// 'state' (artist), 'name' (Saturn), or 'custom' (custom `name` template).
  @JsonKey(defaultValue: 'details')
  String discordRpcDisplayMode = 'details';

  /// Custom `activity.name` template when `discordRpcDisplayMode == 'custom'`.
  /// Supports percent tokens such as `%title%` and `%artist%`.
  @JsonKey(defaultValue: '%title% — %artist%')
  String discordRpcCustomTemplate = '%title% — %artist%';

  /// Show the track's artist picture as the Discord RPC small icon when available.
  @JsonKey(defaultValue: false)
  bool discordRpcShowArtistPic = false;

  /// Optional Discord Social SDK OAuth tokens (Android & iOS) for authenticated
  /// Rich Presence, Activity Join, and Ask-to-Join request callbacks.
  @JsonKey(defaultValue: null)
  String? discordOAuthAccessToken;

  @JsonKey(defaultValue: null)
  String? discordOAuthRefreshToken;

  @JsonKey(defaultValue: null)
  int? discordOAuthExpiresAtMs;

  @JsonKey(defaultValue: null)
  String? discordOAuthUsername;

  //premium
  @JsonKey(defaultValue: false)
  bool noPremium = false;
  @JsonKey(defaultValue: null)
  String? tier;

  //Platform management
  /// The platform ID the user last selected, e.g. 'deezer', 'soundcloud'.
  @JsonKey(defaultValue: 'deezer')
  String activePlatformId = 'deezer';

  /// Whether "All Platforms" mixed view is enabled on pages that support it.
  @JsonKey(defaultValue: false)
  bool allPlatformsSelected = false;

  /// The last selected History tab: 'local' or a platform ID.
  @JsonKey(defaultValue: '')
  String historyTabPlatformId = '';

  /// Per-platform opaque config maps, keyed by platformId.
  @JsonKey(defaultValue: {})
  Map<String, dynamic> platformConfigs = {};

  /// Preferred provider and lyric record for previously selected tracks.
  @JsonKey(defaultValue: {})
  Map<String, String> lyricsChoices = {};

  /// Optional per-track query overrides for external lyrics providers.
  /// Keys are `<platformId>|<trackId>` so edits sync across devices.
  @JsonKey(defaultValue: {})
  Map<String, String> lyricsSearchTerms = {};

  /// Translation and romanization display preferences keyed by lyrics provider.
  @JsonKey(defaultValue: {})
  Map<String, bool> lyricsTranslationVisibility = {};
  @JsonKey(defaultValue: {})
  Map<String, bool> lyricsRomanizationVisibility = {};

  // Saturn Connect (optional self-hosted sync & remote playback — local only, never synced)
  @JsonKey(defaultValue: null)
  String? connectServerUrl;
  @JsonKey(defaultValue: null)
  String? connectDeviceToken;
  @JsonKey(defaultValue: null)
  String? connectDeviceId;
  @JsonKey(defaultValue: null)
  String? connectDeviceName;
  @JsonKey(defaultValue: null)
  String? connectUsername;
  @JsonKey(defaultValue: true)
  bool connectSyncSettings = true;
  @JsonKey(defaultValue: ['language'])
  List<String> connectSettingsNotSynced = ['language'];
  @JsonKey(defaultValue: true)
  bool connectSyncHistory = true;
  @JsonKey(defaultValue: true)
  bool connectSyncPlaylists = true;

  /// Strictly opt-in per-device sync for music platform & Last.fm accounts.
  @JsonKey(defaultValue: false)
  bool connectSyncAccounts = false;

  /// Preferred content language for SoundCloud requests.
  @JsonKey(includeFromJson: false, includeToJson: false)
  String get soundcloudLanguage =>
      (platformConfigs['soundcloud'] as Map?)?['language'] as String? ?? 'en';
  set soundcloudLanguage(String val) {
    final cfg = platformConfigs['soundcloud'];
    final map = cfg is Map
        ? Map<String, dynamic>.from(cfg)
        : <String, dynamic>{};
    map['language'] = val;
    platformConfigs['soundcloud'] = map;
  }

  Settings({this.downloadPath, this.arl});

  @JsonKey(includeFromJson: false, includeToJson: false)
  ThemeData? _cachedThemeData;
  @JsonKey(includeFromJson: false, includeToJson: false)
  Object? _cachedThemeKey;

  /// The single app-wide theme, built by [AppTheme] and cached across reads.
  ThemeData get themeData {
    final key = Object.hash(
      theme,
      effectivePrimaryColor,
      isDark,
      font,
      dynamicLightScheme,
      dynamicDarkScheme,
    );
    if (_cachedThemeData != null && _cachedThemeKey == key) {
      return _cachedThemeData!;
    }
    final built = AppTheme.build(
      theme: theme,
      primary: effectivePrimaryColor,
      isDark: isDark,
      textTheme: textTheme,
      fontFamily: _fontFamily,
      outlinedButtonTheme: outlinedButtonTheme,
      textButtonTheme: textButtonTheme,
      dynamicLight: dynamicLightScheme,
      dynamicDark: dynamicDarkScheme,
    );
    _cachedThemeKey = key;
    _cachedThemeData = built;
    return built;
  }

  //Get all available fonts
  List<String> get fonts {
    return ['Deezer', 'First Coffee', ...GoogleFonts.asMap().keys];
  }

  Timer? _useArtColorDebounce;
  int _useArtColorRequestId = 0;

  void initArtColorListener() {
    _useArtColorSub?.cancel();
    _playbackStateSub?.cancel();
    _useArtColorDebounce?.cancel();
    if (!useArtColor) return;
    if (!GetIt.I.isRegistered<AudioPlayerHandler>()) return;

    final handler = GetIt.I<AudioPlayerHandler>();

    // Check once per song change (debounced past the 300ms skip animation so
    // GPU palette readback + full-app MaterialApp theme rebuild never hitch
    // mid-skip).
    _useArtColorSub = handler.mediaItem.listen((item) {
      if (!useArtColor) return;
      final originalArt = item?.extras?['saturnOriginalArtUri'];
      final uri = (originalArt is String && originalArt.isNotEmpty)
          ? originalArt
          : item?.artUri?.toString();
      if (uri == null || uri.isEmpty) {
        _useArtColorDebounce?.cancel();
        _useArtColorRequestId++;
        if (_activeArtColor != null || _lastProcessedArtUri != null) {
          _activeArtColor = null;
          _lastProcessedArtUri = null;
          updateTheme();
        }
        return;
      }
      if (uri == _lastProcessedArtUri) return;
      _lastProcessedArtUri = uri;
      final reqId = ++_useArtColorRequestId;
      _useArtColorDebounce?.cancel();
      _useArtColorDebounce = Timer(const Duration(milliseconds: 350), () async {
        if (!useArtColor || reqId != _useArtColorRequestId) return;
        try {
          final color = await imagesDatabase.getPrimaryColor(uri);
          if (useArtColor &&
              reqId == _useArtColorRequestId &&
              _lastProcessedArtUri == uri &&
              _activeArtColor != color) {
            _activeArtColor = color;
            updateTheme();
          }
        } catch (_) {
          if (reqId == _useArtColorRequestId && _activeArtColor != null) {
            _activeArtColor = null;
            updateTheme();
          }
        }
      });
    });

    // When player is inactive/stopped, revert to user's primary color
    _playbackStateSub = handler.playbackState.listen((state) {
      if (!useArtColor) return;
      final isInactive =
          state.processingState == AudioProcessingState.idle ||
          state.processingState == AudioProcessingState.completed;
      if (isInactive) {
        if (_activeArtColor != null || _lastProcessedArtUri != null) {
          _activeArtColor = null;
          _lastProcessedArtUri = null;
          updateTheme();
        }
      }
    });
  }

  void disposeArtColorListener() {
    _useArtColorSub?.cancel();
    _useArtColorSub = null;
    _playbackStateSub?.cancel();
    _playbackStateSub = null;
  }

  void updateUseArtColor(bool v) {
    useArtColor = v;
    save();
    if (v) {
      initArtColorListener();
    } else {
      _useArtColorSub?.cancel();
      _useArtColorSub = null;
      _playbackStateSub?.cancel();
      _playbackStateSub = null;
      _activeArtColor = null;
      _lastProcessedArtUri = null;
      updateTheme();
    }
  }

  void updateKeepSidebar(bool v, bool open) {
    if (open) {
      keepSidebarOpen = v;
      if (v) {
        keepSidebarClosed = false;
      }
    } else {
      keepSidebarClosed = v;
      if (v) {
        keepSidebarOpen = false;
      }
    }
    updateTheme();
  }

  //Load settings/init
  Future<Settings> loadSettings() async {
    if (kIsWeb) {
      final raw = WebBackend.readState('settings');
      if (raw != null && raw.isNotEmpty) {
        try {
          return Settings.fromJson(jsonDecode(raw));
        } catch (_) {}
      }
      final s = Settings.fromJson({});
      await s.save();
      return s;
    }
    String path = await getPath();
    File f = File(path);
    late Settings loaded;
    if (await f.exists()) {
      String data = await f.readAsString();
      loaded = Settings.fromJson(jsonDecode(data));
    } else {
      loaded = Settings.fromJson({});
      //Set default path, because async
      if (Platform.isAndroid) {
        loaded.downloadPath =
            await ExternalPath.getExternalStoragePublicDirectory(
              ExternalPath.DIRECTORY_MUSIC,
            );
      } else {
        loaded.downloadPath = (await getDownloadsDirectory())!.path;
      }
      loaded.save();
    }
    if (Platform.isAndroid) {
      try {
        await const MethodChannel('s.s.saturn/audio_bridge').invokeMethod(
          'setPauseOnTaskRemoved',
          {'enabled': loaded.pauseOnTaskRemoved},
        );
      } on MissingPluginException {
        // The Android activity channel may not be registered in headless mode.
      } on PlatformException {
        // Playback still works if the preference bridge is unavailable.
      }
    }
    return loaded;
  }

  Future save() async {
    if (preventSave) return;
    if (kIsWeb) {
      await WebBackend.writeState('settings', jsonEncode(toJson()));
      SaturnConnectService.instance.notifyLocalSettingsChanged();
      return;
    }
    File f = File(await getPath());
    await f.writeAsString(jsonEncode(toJson()));
    await downloadManager.updateServiceSettings();
    SaturnConnectService.instance.notifyLocalSettingsChanged();
  }

  //AudioQuality to deezer int
  int getQualityInt(AudioQuality q) {
    switch (q) {
      case AudioQuality.MP3_128:
        return 1;
      case AudioQuality.MP3_320:
        return 3;
      case AudioQuality.FLAC:
        return 9;
      //Deezer default
      default:
        return 8;
    }
  }

  //Check if is dark, can't use theme directly, because of system themes, and Theme.of(context).brightness broke
  bool get isDark {
    if (theme == Themes.Light) return false;
    if (!themeHasLightVersion(theme)) return true;
    if (useSystemTheme) {
      return PlatformDispatcher.instance.platformBrightness != Brightness.light;
    }
    return darkMode;
  }

  static const deezerBg = Color(0xFF1F1A16);
  static const deezerBottom = Color(0xFF1b1714);
  TextTheme? get textTheme => (font == 'Deezer') || (font == 'First Coffee')
      ? null
      : GoogleFonts.getTextTheme(
          font,
          isDark ? ThemeData.dark().textTheme : ThemeData.light().textTheme,
        );
  String? get _fontFamily => (font == 'Deezer')
      ? 'MabryPro'
      : (font == 'First Coffee')
      ? 'First Coffee'
      : null;

  //Overrides for the non-deprecated buttons to look like the old ones
  OutlinedButtonThemeData get outlinedButtonTheme => OutlinedButtonThemeData(
    style: ButtonStyle(
      foregroundColor: WidgetStateProperty.all(
        isDark ? Colors.white : Colors.black,
      ),
      side: WidgetStateProperty.all(
        BorderSide(color: isDark ? Colors.grey.shade800 : Colors.grey.shade300),
      ),
    ),
  );
  TextButtonThemeData get textButtonTheme => TextButtonThemeData(
    style: ButtonStyle(
      foregroundColor: WidgetStateProperty.all(
        isDark ? Colors.white : Colors.black,
      ),
    ),
  );

  Future<String> getPath() async =>
      p.join((await getFlavorSupportDirectory()).path, 'settings.json');

  //JSON
  factory Settings.fromJson(Map<String, dynamic> json) {
    if (json['theme'] == 'Light') {
      json['theme'] = 'Dark';
      json['darkMode'] ??= false;
    }
    if (json['themeSource'] == 'materialYou') {
      json['theme'] ??= 'MaterialYou';
    } else if (json['themeSource'] == 'seed') {
      json['theme'] ??= 'MaterialYouPrimary';
    }
    final loaded = _$SettingsFromJson(json);
    // Spacebar playback is a desktop-only control. Clear any value written by
    // an older build when settings are loaded on a mobile device.
    if (!Platform.isLinux && !Platform.isWindows && !Platform.isMacOS) {
      loaded.spacebarPlaybackToggle = false;
    } else if (!json.containsKey('spacebarPlaybackToggle')) {
      loaded.spacebarPlaybackToggle = true;
    }
    return loaded;
  }
  Map<String, dynamic> toJson() => _$SettingsToJson(this);
}

bool themeHasLightVersion(Themes theme) {
  switch (theme) {
    case Themes.Dark:
    case Themes.MaterialYou:
    case Themes.MaterialYouPrimary:
      return true;
    case Themes.Black:
    case Themes.Deezer:
      return false;
    case Themes.Light:
      return true;
  }
}

enum AudioQuality { MP3_128, MP3_320, FLAC, ASK }

enum Themes { Light, Dark, Deezer, Black, MaterialYou, MaterialYouPrimary }

class DownloadLyricsTranslationMode {
  static const String none = 'none';
  static const String newline = 'newline';
  static const String translationOnly = 'translation_only';
}
