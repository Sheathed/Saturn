import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart' as flutter_material;
import 'package:logging/logging.dart';
import 'package:saturn/platform/deezer/deezer_widgets.dart';
import 'package:saturn/platform/platform_registry.dart';
import '../../ui/toast.dart';

import 'deezer_family_profile_ui.dart';
import 'deezer_login_widget.dart';
import 'deezer_mp3_upload_screen.dart';
import 'package:material_ui/material_ui.dart';

import '../../platform/deezer/deezer_api.dart';
import '../../api/definitions.dart';
import '../../api/cache.dart';
import '../../platform/music_platform.dart';
import '../../platform/platform_manager.dart';
import '../../platform/download_metadata.dart';
import '../../platform/platform_capabilities.dart';
import '../../platform/stream_provider.dart';
import '../../platform/stream_proxy_server.dart';
import '../../settings.dart' as g;
import '../../translations.i18n.dart';

import 'deezer_capabilities.dart';
import 'deezer_image_urls.dart';
import 'deezer_browse_categories_section.dart';
import '../../ui/home_screen.dart';
import '../../ui/menu.dart';
import '../../router/app_router.dart';
import '../../utils/logging.dart';
import '../../utils/page_cache.dart';
import '../../ui/elements.dart';
import '../../ui/tiles.dart';
import 'deezer_stream_provider.dart';
import 'deezer_quick_access_screen.dart';
import 'package:simple_icons/simple_icons.dart';
import 'package:fluttericon/font_awesome5_icons.dart';
import 'package:fluttericon/typicons_icons.dart';
import 'package:get_it/get_it.dart';
import '../../service/audio_service.dart';
import '../platform_settings.dart';
import 'package:country_currency_pickers/country.dart';
import 'package:country_currency_pickers/country_picker_dialog.dart';
import 'package:country_currency_pickers/utils/utils.dart';

/// Deezer platform plugin.
///
/// This adapter wraps the existing [DeezerAPI] singleton so that the rest of the
/// app can talk to Deezer through the abstract [MusicPlatform] interface without
/// any direct DeezerAPI references outside this directory.
class DeezerPlatform extends MusicPlatform {
  static const String myMp3sPlaylistId = 'my_mp3s';
  static const String topTracksPlaylistId = 'top_tracks';

  static DeezerPlatform get instance =>
      PlatformRegistry.instance.get('deezer') as DeezerPlatform? ??
      DeezerPlatform();

  // Keep a reference to the existing global singleton so we don't break the
  // old code paths that still reference it during the migration.
  DeezerAPI get _api => deezerAPI;

  DeezerStreamProvider? _streamProvider;
  DeezerAPI? _streamProviderApi;
  bool _filterAIContentSynced = false;

  void _syncFilterAIContentInBackground() {
    if (_filterAIContentSynced || arl == null || arl!.isEmpty) return;
    _filterAIContentSynced = true;
    _api.getFilterAIContentEnabled().then((enabled) async {
      if (enabled == null) {
        _filterAIContentSynced = false;
        return;
      }
      if (_config['filterAIContent'] != enabled) {
        _config['filterAIContent'] = enabled;
        await g.settings.save();
      }
    });
  }

  List<DeezerFamilyProfile>? _cachedFamilyProfiles;

  List<DeezerFamilyProfile>? get cachedFamilyProfiles => _cachedFamilyProfiles;

  /// Returns switchable Deezer Family profiles for the signed-in account.
  Future<List<DeezerFamilyProfile>> getFamilyProfiles({
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh && _cachedFamilyProfiles != null) {
      return _cachedFamilyProfiles!;
    }
    final profiles = await _api.getFamilyProfiles(onlySwitchable: true);
    _cachedFamilyProfiles = profiles;
    return profiles;
  }

  /// Switches to another Deezer Family profile, persists the new ARL, clears
  /// cached Deezer account state, and notifies listeners.
  Future<bool> switchFamilyProfile(String accountId) async {
    final updatedArl = await _api.switchFamilyProfile(accountId);
    if (updatedArl == null || updatedArl.isEmpty) {
      return false;
    }

    arl = updatedArl;
    await g.settings.save();

    cache.platformLibraryTracks.remove(platformId);
    cache.platformLibraryPlaylists.remove(platformId);
    cache.trackFavoriteRevision.value++;
    try {
      await cache.save();
    } catch (e, st) {
      appLogger.warning('Could not save cache after Deezer profile switch', e, st);
    }
    try {
      await PageCache.clearPlatform(platformId);
    } catch (e, st) {
      appLogger.warning('Could not clear Deezer page cache after profile switch', e, st);
    }
    try {
      final hp = HomePage();
      if (await hp.exists()) {
        await hp.wipe();
      }
    } catch (e, st) {
      appLogger.warning('Could not wipe HomePage cache after Deezer profile switch', e, st);
    }

    _cachedFamilyProfiles = await _api.getFamilyProfiles(onlySwitchable: true);
    await PlatformManager.instance.refreshLoggedInStatus(forceNotify: true);
    return true;
  }

  Map<String, dynamic> get _config {
    final c = g.settings.platformConfigs['deezer'];
    if (c is Map<String, dynamic>) return c;
    if (c is Map) {
      final converted = Map<String, dynamic>.from(c);
      g.settings.platformConfigs['deezer'] = converted;
      return converted;
    }
    final newMap = <String, dynamic>{};
    g.settings.platformConfigs['deezer'] = newMap;
    return newMap;
  }

  /// Migrates legacy root settings.arl into platformConfigs['deezer']['arl'].
  Future<void> migrateLegacyArlIfNeeded() async {
    final legacy = g.settings.arl;
    if (legacy != null && legacy.isNotEmpty) {
      final cfg = _config;
      final storedArl = cfg['arl'];
      if (storedArl is! String || storedArl.isEmpty) {
        cfg['arl'] = legacy;
        g.settings.platformConfigs['deezer'] = cfg;
      }
      g.settings.arl = null;
      await g.settings.save();
    }
  }

  String? get arl {
    final cfg = g.settings.platformConfigs['deezer'];
    if (cfg is Map &&
        cfg['arl'] is String &&
        (cfg['arl'] as String).isNotEmpty) {
      return cfg['arl'] as String;
    }
    return null;
  }

  set arl(String? value) {
    final normalized = (value != null && value.isNotEmpty) ? value : null;
    final previousArl = deezerAPI.arl;
    final cfg = _config;
    if (normalized != null) {
      cfg['arl'] = normalized;
    } else {
      cfg.remove('arl');
    }
    g.settings.platformConfigs['deezer'] = cfg;
    g.settings.arl = null;
    if (previousArl != normalized) {
      deezerAPI.sid = null;
      deezerAPI.token = null;
      deezerAPI.licenseToken = null;
      deezerAPI.canStreamHq = null;
      deezerAPI.canStreamLossless = null;
      _streamProvider = null;
      _streamProviderApi = null;
      _filterAIContentSynced = false;
      StreamProxyServer.instance.invalidatePlatform(platformId);
    }
    _api.arl = normalized;
    deezerAPI.arl = normalized;
  }

  // ---------------------------------------------------------------------------
  // Identity
  // ---------------------------------------------------------------------------

  @override
  String get platformId => 'deezer';

  @override
  String get platformName => 'Deezer';

  @override
  Future<String?> getUserAvatarUrl() async {
    try {
      final profiles = await getFamilyProfiles();
      final uid = _api.userId?.toString();
      if (uid != null && uid.isNotEmpty) {
        for (final p in profiles) {
          if (p.id == uid && p.avatarUrl != null) {
            return p.avatarUrl;
          }
        }
      }
      for (final p in profiles) {
        if (p.avatarUrl != null) return p.avatarUrl;
      }
    } catch (_) {}
    return null;
  }

  @override
  IconData get platformIcon => SimpleIcons.deezer;

  @override
  Widget buildPlatformIcon({double size = 24, Color? color}) {
    return Icon(platformIcon, size: size, color: color);
  }

  @override
  PlatformCapabilities get capabilities => deezerCapabilities;

  @override
  List<PlatformAppShortcut> get appShortcuts => [
    PlatformAppShortcut(id: 'flow', title: 'Flow'.i18n, icon: 'shortcut_flow'),
  ];

  @override
  Future<void> handleAppShortcut(String id) async {
    if (id == 'flow') {
      final tracks = await getFlow();
      if (tracks.isEmpty) return;
      await GetIt.I<AudioPlayerHandler>().playFromTrackList(
        tracks,
        tracks.first.id ?? '',
        QueueSource(id: 'flow:deezer', text: 'Flow'.i18n, source: 'flow'),
      );
    }
  }

  @override
  List<Widget> getExtraMenuOptions(BuildContext context, Object item) {
    final option = buildDeezerPinMenuOption(context, item);
    return option == null ? const [] : [option];
  }

  @override
  List<QuickAccessItem> get searchQuickAccessItems => [
    QuickAccessItem(
      title: 'Flow'.i18n,
      icon: const Icon(Typicons.waves, color: Colors.white),
      color: const Color(0xff11b192),
      onTap: (context) async {
        await GetIt.I<AudioPlayerHandler>().playFromSmartTrackList(
          SmartTrackList(id: 'flow', platformId: 'deezer'),
        );
      },
    ),
    QuickAccessItem(
      title: 'Shows'.i18n,
      icon: const Icon(FontAwesome5.podcast, color: Colors.white),
      color: const Color(0xff7c42bb),
      onTap: (context) => pushShow(
        context,
        Show(id: 'shows', name: 'Shows'.i18n, platformId: 'deezer'),
      ),
    ),
    QuickAccessItem(
      title: 'Charts'.i18n,
      icon: const Icon(FontAwesome5.chart_line, color: Colors.white),
      color: const Color(0xffff555d),
      onTap: (context) {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (context) => Scaffold(
              appBar: FreezerAppBar('Charts'.i18n),
              body: HomePageScreen(
                loadPage: () => PlatformManager.instance
                    .getPlatform('deezer')
                    .getChannel('channels/charts'),
              ),
            ),
          ),
        );
      },
    ),
  ];

  @override
  List<PlatformSetting> get settings => [
    WidgetPlatformSetting(
      id: 'deezer_family_profile',
      builder: (_) => const DeezerFamilyProfileSettingsTile(),
    ),
    ChoicePlatformSetting(
      id: 'deezer_language',
      title: 'Content language'.i18n,
      description:
          'Not app language, used in headers. Now'.i18n +
          ': ${g.settings.deezerLanguage}',
      icon: Icons.language,
      currentValue: g.settings.deezerLanguage,
      options: const [
        ChoicePlatformOption(value: 'en', label: 'English'),
        ChoicePlatformOption(value: 'ar', label: 'العربية'),
        ChoicePlatformOption(value: 'bg', label: 'Български'),
        ChoicePlatformOption(value: 'hr', label: 'Hrvatski'),
        ChoicePlatformOption(value: 'cs', label: 'Čeština'),
        ChoicePlatformOption(value: 'da', label: 'Dansk'),
        ChoicePlatformOption(value: 'nl', label: 'Nederlands'),
        ChoicePlatformOption(value: 'fi', label: 'Suomi'),
        ChoicePlatformOption(value: 'fr', label: 'Français'),
        ChoicePlatformOption(value: 'de', label: 'Deutsch'),
        ChoicePlatformOption(value: 'hu', label: 'Magyar'),
        ChoicePlatformOption(value: 'it', label: 'Italiano'),
        ChoicePlatformOption(value: 'ja', label: '日本語'),
        ChoicePlatformOption(value: 'pl', label: 'Polski'),
        ChoicePlatformOption(value: 'pt', label: 'Português'),
        ChoicePlatformOption(value: 'ro', label: 'Română'),
        ChoicePlatformOption(value: 'ru', label: 'Русский'),
        ChoicePlatformOption(value: 'sk', label: 'Slovenčina'),
        ChoicePlatformOption(value: 'es', label: 'Español'),
        ChoicePlatformOption(value: 'sv', label: 'Svenska'),
        ChoicePlatformOption(value: 'tr', label: 'Türkçe'),
        ChoicePlatformOption(value: 'uk', label: 'Українська'),
      ],
      onChanged: (value) async {
        g.settings.deezerLanguage = value;
        await g.settings.save();
      },
    ),
    ActionPlatformSetting(
      id: 'deezer_country',
      title: 'Content country'.i18n,
      description:
          'Country used in headers. Now'.i18n + ': ${g.settings.deezerCountry}',
      icon: Icons.vpn_lock,
      currentValueDisplay: g.settings.deezerCountry,
      onAction: (context) async {
        showDialog(
          context: context,
          builder: (context) {
            final brightness = g.settings.isDark
                ? flutter_material.Brightness.dark
                : flutter_material.Brightness.light;
            final pickerTheme = flutter_material.ThemeData(
              brightness: brightness,
              colorScheme: flutter_material.ColorScheme.fromSeed(
                seedColor: g.settings.themeData.colorScheme.primary,
                brightness: brightness,
              ),
              useMaterial3: true,
            );
            return flutter_material.Theme(
              data: pickerTheme,
              child: CountryPickerDialog(
                title: Text('Select country'.i18n),
                titlePadding: const EdgeInsets.all(8.0),
                isSearchable: true,
                itemBuilder: (country) => Row(
                  children: <Widget>[
                    CountryPickerUtils.getDefaultFlagImage(country),
                    const SizedBox(width: 8.0),
                    Expanded(
                      child: Text('${country.name} (${country.isoCode})'),
                    ),
                  ],
                ),
                onValuePicked: (Country country) {
                  g.settings.deezerCountry = country.isoCode ?? 'US';
                  g.settings.save();
                },
              ),
            );
          },
        );
      },
    ),
    BooleanPlatformSetting(
      id: 'deezer_disable_flac_24',
      title: 'Disable 24-bit FLAC'.i18n,
      description:
          'Only request 16-bit CD-quality FLAC when FLAC quality is selected.'
              .i18n,
      icon: Icons.high_quality,
      currentValue: _config['disableFlac24'] == true,
      onChanged: (value) async {
        _config['disableFlac24'] = value;
        await g.settings.save();
      },
    ),
    BooleanPlatformSetting(
      id: 'deezer_filter_ai_content',
      title: 'Hide AI-generated content'.i18n,
      description:
          'Filter AI-generated tracks and albums from Deezer search results.'
              .i18n,
      icon: Icons.auto_awesome_outlined,
      currentValue: () {
        _syncFilterAIContentInBackground();
        return _config['filterAIContent'] == true;
      }(),
      onChanged: (value) async {
        final previous = _config['filterAIContent'] == true;
        _config['filterAIContent'] = value;
        await g.settings.save();
        final ok = await _api.setFilterAIContentEnabled(value);
        if (!ok) {
          _config['filterAIContent'] = previous;
          await g.settings.save();
          await Fluttertoast.showToast(
            msg: 'Failed to update Deezer AI content filter'.i18n,
          );
        }
      },
    ),
    ActionPlatformSetting(
      id: 'deezer_copy_arl',
      title: 'Copy ARL'.i18n,
      description: 'Copy userToken/ARL Cookie for use in other apps.'.i18n,
      icon: Icons.copy,
      currentValueDisplay: '',
      onAction: (context) async {
        final currentArl = arl ?? '';
        if (currentArl.isNotEmpty) {
          await Clipboard.setData(ClipboardData(text: currentArl));
          await Fluttertoast.showToast(msg: 'Copied'.i18n);
        } else {
          await Fluttertoast.showToast(msg: 'No ARL saved'.i18n);
        }
      },
    ),
  ];

  // ---------------------------------------------------------------------------
  // Auth
  // ---------------------------------------------------------------------------

  @override
  Future<bool> isLoggedIn() async {
    await migrateLegacyArlIfNeeded();
    final currentArl = arl;
    if (currentArl == null || currentArl.isEmpty) return false;
    if (_api.token != null && _api.arl == currentArl) {
      return true;
    }

    // Try to re-authorize using saved ARL
    _api.arl = currentArl;
    deezerAPI.arl = currentArl;
    final success = await _api.authorize();
    return success;
  }

  @override
  Future<AuthResult> login(Map<String, dynamic> credentials) async {
    final newArl = credentials['arl'] as String?;
    if (newArl == null || newArl.isEmpty) {
      return const AuthResult.failure('ARL is required');
    }
    arl = newArl;
    await g.settings.save();
    final success = await _api.rawAuthorize();
    if (success) {
      final access = await _api.checkAccountAccess();
      if (!access.allowed) {
        await logout();
        g.settings.noPremium = true;
        g.settings.tier = access.tier ?? '';
        await g.settings.save();
        return const AuthResult.failure('Non-Premium Account');
      }
      return const AuthResult.success();
    }
    return const AuthResult.failure('Invalid ARL');
  }

  @override
  Future<void> logout() async {
    arl = null;
    _cachedFamilyProfiles = null;
    _streamProvider = null;
    _streamProviderApi = null;
    deezerAPI = DeezerAPI();
    StreamProxyServer.instance.invalidatePlatform(platformId);
    await g.settings.save();
    await PageCache.clearPlatform(platformId);
  }

  @override
  String? get currentUserId => _api.userId;

  @override
  String? get currentUserName => _api.userName;

  @override
  String? get favoritesPlaylistId => _api.favoritesPlaylistId?.toString();

  @override
  Future<List<Track>> getAllFavoriteTracks() async {
    final favId = favoritesPlaylistId;
    if (favId != null) {
      final playlist = await getFullPlaylist(favId);
      return playlist.tracks ?? [];
    }
    return [];
  }

  @override
  Widget buildLoginWidget({required VoidCallback onSuccess}) {
    return DeezerLoginWidget(callback: onSuccess);
  }

  // ---------------------------------------------------------------------------
  // Search
  // ---------------------------------------------------------------------------

  @override
  Future<SearchResults> search(String query) => _api.search(query);

  @override
  Future<List<String>> searchSuggestions(String query) =>
      _api.searchSuggestions(query).then((r) => r.cast<String>());

  // ---------------------------------------------------------------------------
  // Content fetching
  // ---------------------------------------------------------------------------

  @override
  Future<Track> getTrack(String id) => _api.track(id);

  @override
  Future<List<Track>> getTracks(List<String> ids) => _api.tracks(ids);

  @override
  Future<Album> getAlbum(String id) => _api.album(id);

  @override
  Future<Artist> getArtist(String id) => _api.artist(id);

  @override
  Future<TrackPageData?> getTrackPageData(String trackId) async {
    try {
      final raw = await _api.trackFull(trackId);
      if (raw != null) {
        return _parseDeezerTrackPageData(raw);
      }
    } catch (e) {
      Logger.root.warning('Deezer getTrackPageData GraphQL failed: $e');
    }

    try {
      final track = await getTrack(trackId);
      Album? album = track.album;
      if (album?.id != null && (album?.tracks ?? []).isEmpty) {
        try {
          final fullAlbum = await getAlbum(album!.id!);
          album = fullAlbum;
        } catch (_) {}
      }
      if (album != null && (album.artists == null || album.artists!.isEmpty)) {
        album.artists = track.artists;
      }
      Lyrics? lyrics;
      try {
        lyrics = await getLyrics(trackId);
      } catch (_) {}

      return TrackPageData(track: track, album: album, lyrics: lyrics);
    } catch (e) {
      Logger.root.warning('Deezer getTrackPageData fallback failed: $e');
      return null;
    }
  }

  @visibleForTesting
  TrackPageData parseDeezerTrackPageDataForTesting(Map<String, dynamic> raw) =>
      _parseDeezerTrackPageData(raw);

  TrackPageData _parseDeezerTrackPageData(Map<String, dynamic> raw) {
    final trackId = raw['id']?.toString() ?? '';
    final title = raw['title'] as String? ?? '';
    final duration = raw['duration'] is num
        ? Duration(seconds: (raw['duration'] as num).toInt())
        : null;
    final isExplicit = raw['isExplicit'] == true;

    final artists = <Artist>[];
    final rawContribs = raw['contributors']?['edges'] as List?;
    if (rawContribs != null) {
      for (final edge in rawContribs) {
        final node = edge?['node'] as Map?;
        if (node != null && node['name'] != null) {
          artists.add(
            Artist(
              id: node['id']?.toString() ?? '',
              name: node['name']?.toString() ?? '',
              platformId: platformId,
            ),
          );
        }
      }
    }

    Album? album;
    final rawAlbum = raw['album'] as Map?;
    if (rawAlbum != null) {
      final albumId = rawAlbum['id']?.toString();
      final albumTitle = rawAlbum['displayTitle'] as String?;
      final releaseDate = rawAlbum['releaseDate'] as String?;
      final rawCover = rawAlbum['cover'] as Map?;
      String? coverThumb;
      String? coverFull;
      if (rawCover != null) {
        final smallList = rawCover['small'] as List?;
        final mediumList = rawCover['medium'] as List?;
        final largeList = rawCover['large'] as List?;
        coverThumb =
            (mediumList?.isNotEmpty == true
                    ? mediumList!.first
                    : smallList?.first)
                ?.toString();
        coverFull =
            (largeList?.isNotEmpty == true ? largeList!.first : coverThumb)
                ?.toString();
      }

      final albumArtists = <Artist>[];
      final rawAlbumContribs = rawAlbum['contributors']?['edges'] as List?;
      if (rawAlbumContribs != null) {
        for (final edge in rawAlbumContribs) {
          final node = edge?['node'] as Map?;
          if (node != null && node['name'] != null) {
            albumArtists.add(
              Artist(
                id: node['id']?.toString() ?? '',
                name: node['name']?.toString() ?? '',
                platformId: platformId,
              ),
            );
          }
        }
      }
      final resolvedAlbumArtists = albumArtists.isNotEmpty
          ? albumArtists
          : artists;

      album = Album(
        id: albumId,
        title: albumTitle,
        releaseDate: releaseDate,
        art: ImageDetails(thumbUrl: coverThumb, fullUrl: coverFull),
        artists: resolvedAlbumArtists.isNotEmpty ? resolvedAlbumArtists : null,
        platformId: platformId,
      );
    }

    final track = Track(
      id: trackId,
      title: title,
      duration: duration,
      explicit: isExplicit,
      album: album,
      artists: artists,
      albumArt: album?.art,
      platformId: platformId,
    );

    Lyrics? lyrics;
    String? writers;
    String? copyright;
    final rawLyrics = raw['lyrics'] as Map?;
    if (rawLyrics != null) {
      writers = rawLyrics['writers'] as String?;
      copyright = rawLyrics['copyright'] as String?;
      final text = rawLyrics['text'] as String?;
      final syncLines = rawLyrics['synchronizedLines'] as List?;
      final synced = <SynchronizedLyric>[];
      if (syncLines != null) {
        for (final l in syncLines) {
          final lineText = l?['line'] as String?;
          if (lineText != null) {
            synced.add(SynchronizedLyric(text: lineText));
          }
        }
      }
      lyrics = Lyrics(
        id: rawLyrics['id']?.toString() ?? trackId,
        writers: writers,
        copyright: copyright,
        unsyncedLyrics: text,
        syncedLyrics: synced,
      );
    }

    final similarTracks = <Track>[];
    final rawRelated = raw['relatedTracks']?['edges'] as List?;
    if (rawRelated != null) {
      for (final edge in rawRelated) {
        final node = edge?['node'] as Map?;
        if (node != null) {
          final relId = node['id']?.toString() ?? '';
          final relTitle = node['title'] as String? ?? '';
          final relDur = node['duration'] is num
              ? Duration(seconds: (node['duration'] as num).toInt())
              : null;
          final relAlbMap = node['album'] as Map?;
          Album? relAlb;
          if (relAlbMap != null) {
            final relCover = relAlbMap['cover'] as Map?;
            final thumb =
                (relCover?['medium'] as List?)?.firstOrNull?.toString() ??
                (relCover?['small'] as List?)?.firstOrNull?.toString();
            relAlb = Album(
              id: relAlbMap['id']?.toString(),
              title: relAlbMap['displayTitle'] as String?,
              art: ImageDetails(thumbUrl: thumb, fullUrl: thumb),
              platformId: platformId,
            );
          }
          final relArtists = <Artist>[];
          final relContrEdges = node['contributors']?['edges'] as List?;
          if (relContrEdges != null) {
            for (final cEdge in relContrEdges) {
              final cNode = cEdge?['node'] as Map?;
              if (cNode?['name'] != null) {
                relArtists.add(
                  Artist(
                    id: cNode!['id']?.toString() ?? '',
                    name: cNode['name']?.toString() ?? '',
                    platformId: platformId,
                  ),
                );
              }
            }
          }
          similarTracks.add(
            Track(
              id: relId,
              title: relTitle,
              duration: relDur,
              album: relAlb,
              artists: relArtists,
              albumArt: relAlb?.art,
              platformId: platformId,
            ),
          );
        }
      }
    }

    return TrackPageData(
      track: track,
      album: album,
      lyrics: lyrics,
      lyricsWriters: writers,
      lyricsCopyright: copyright,
      similarTracks: similarTracks.isNotEmpty ? similarTracks : null,
    );
  }

  @override
  List<ArtistPageSection> buildArtistPageSections(
    BuildContext? context,
    Artist artist,
  ) {
    final sections = <ArtistPageSection>[];
    final message = artist.customData['artistMessage'] as String?;
    if (message?.isNotEmpty == true) {
      sections.add(
        ArtistPageSection(
          position: ArtistPageSectionPosition.top,
          title: 'Artist message'.i18n,
          previewLimit: 1,
          showMore: false,
          loadItems: (limit) => artistPageSectionItems([message!], limit),
          itemBuilder: (context, item, items) => ArtistMessageCard(
            message: item as String,
            artistImage: artist.picture,
          ),
        ),
      );
    }
    if (artist.id != null) {
      sections.add(
        ArtistPageSection(
          position: ArtistPageSectionPosition.afterAlbums,
          title: 'Playlists'.i18n,
          loadItems: (limit) => _api.getArtistPlaylists(artist, limit: limit),
          itemBuilder: (context, item, items) {
            final playlist = item as Playlist;
            return PlaylistTile(
              playlist,
              onTap: () => pushPlaylist(context, playlist),
            );
          },
        ),
      );
    }
    if (artist.similarArtists.isNotEmpty) {
      sections.add(
        ArtistPageSection(
          position: ArtistPageSectionPosition.end,
          title: 'Similar artists'.i18n,
          loadItems: (limit) =>
              artistPageSectionItems(artist.similarArtists, limit),
          itemBuilder: (context, item, items) {
            final similar = item as Artist;
            return ArtistHorizontalTile(
              similar,
              onTap: () => pushArtist(context, similar),
            );
          },
        ),
      );
    }
    return sections;
  }

  Future<({bool success, String? uploadId, String? error})> uploadPersonalMp3({
    required String filename,
    required Uint8List bytes,
  }) async {
    final result = await _api.uploadPersonalMp3(
      filename: filename,
      bytes: bytes,
    );
    if (result.success) {
      invalidatePlaylistTracksCache(myMp3sPlaylistId);
    }
    return result;
  }

  Playlist _buildMyMp3sPlaylist({
    List<Track>? tracks,
    int? trackCount,
  }) {
    Duration? totalDuration;
    if (tracks != null && tracks.isNotEmpty) {
      var sum = Duration.zero;
      for (final t in tracks) {
        sum += t.duration ?? Duration.zero;
      }
      totalDuration = sum;
    }
    return Playlist(
      id: myMp3sPlaylistId,
      title: 'My MP3s'.i18n,
      user: User(
        id: _api.userId,
        name: _api.userName ?? 'Unavailable',
      ),
      tracks: tracks,
      trackCount: trackCount,
      duration: totalDuration,
      coverIcon: Icons.audio_file_rounded,
      editable: true,
      library: true,
      platformId: 'deezer',
    );
  }

  Playlist _buildTopTracksPlaylist({
    List<Track>? tracks,
    int? trackCount,
  }) {
    Duration? totalDuration;
    if (tracks != null && tracks.isNotEmpty) {
      var sum = Duration.zero;
      for (final t in tracks) {
        sum += t.duration ?? Duration.zero;
      }
      totalDuration = sum;
    }
    return Playlist(
      id: topTracksPlaylistId,
      title: 'Top tracks'.i18n,
      user: User(
        id: _api.userId,
        name: _api.userName ?? 'Unavailable',
      ),
      tracks: tracks,
      trackCount: trackCount,
      duration: totalDuration,
      coverIcon: Icons.leaderboard_rounded,
      editable: false,
      library: true,
      platformId: 'deezer',
    );
  }

  @override
  Future<Playlist> getPlaylist(String id, {int limit = 100}) async {
    if (id == myMp3sPlaylistId) {
      final res = await _api.getPersonalSongs(start: 0, nb: limit);
      return _buildMyMp3sPlaylist(tracks: res.tracks, trackCount: res.total);
    }
    if (id == topTracksPlaylistId) {
      final res = await _api.getUserTopSongs(start: 0, nb: limit);
      return _buildTopTracksPlaylist(tracks: res.tracks, trackCount: res.total);
    }
    final p = await _api.playlist(id, nb: limit);
    if (id == _api.favoritesPlaylistId?.toString()) {
      p.coverIcon = Icons.favorite_rounded;
    }
    return p;
  }

  @override
  Future<Playlist> getFullPlaylist(String id) async {
    if (id == myMp3sPlaylistId) {
      final res = await _api.getPersonalSongs(start: 0, nb: 2000);
      return _buildMyMp3sPlaylist(tracks: res.tracks, trackCount: res.total);
    }
    if (id == topTracksPlaylistId) {
      final res = await _api.getUserTopSongs(start: 0, nb: 500);
      return _buildTopTracksPlaylist(tracks: res.tracks, trackCount: res.total);
    }
    final p = await _api.fullPlaylist(id);
    if (id == _api.favoritesPlaylistId?.toString()) {
      p.coverIcon = Icons.favorite_rounded;
    }
    return p;
  }

  @override
  Future<Lyrics> getLyrics(String trackId) => _api.lyrics(trackId);

  @override
  String getLyricsSearchQuery(Track track) {
    String title = track.title ?? '';
    // Strip common tags that mess up lyric searches
    title = title.replaceAll(
      RegExp(r'\(.*?Remaster.*?\)', caseSensitive: false),
      '',
    );
    title = title.replaceAll(
      RegExp(r'\(.*?Radio Edit.*?\)', caseSensitive: false),
      '',
    );
    final artistStr = track.artistString ?? '';
    return '$title $artistStr'.trim();
  }

  @override
  String getShareUrl(String type, String id) {
    return 'https://deezer.com/$type/$id';
  }

  // ---------------------------------------------------------------------------
  // Library (read)
  // ---------------------------------------------------------------------------

  @override
  Future<List<Playlist>> getUserPlaylists() async {
    final playlists = await _api.getPlaylists();
    final favId = _api.favoritesPlaylistId?.toString();
    if (favId != null) {
      int? favCount;
      if (cache.activeLibraryTracks.isNotEmpty) {
        favCount = cache.activeLibraryTracks.length;
      }
      playlists.insert(
        0,
        Playlist(
          id: favId,
          title: 'Loved tracks'.i18n,
          user: User(name: _api.userName ?? 'Unavailable'),
          coverIcon: Icons.favorite_rounded,
          trackCount: favCount,
          library: true,
        ),
      );
    }
    playlists.add(_buildMyMp3sPlaylist());
    playlists.add(_buildTopTracksPlaylist());
    return playlists;
  }

  @override
  Future<List<Album>> getUserAlbums() => _api.getAlbums();

  @override
  Future<List<Artist>> getUserArtists() => _api.getArtists();

  @override
  Future<List<Show>> getUserShows() => _api.getShows();

  @override
  Future<List<String>?> getFavoriteTrackIds() => _api.getFavoriteTrackIds();

  @override
  Future<List<String>?> getFavoritePlaylistIds() async {
    final playlists = await _api.getPlaylists();
    return playlists.map((p) => p.id!).toList();
  }

  @override
  Future<HistoryTrackPage> getHistoryTracks({String? cursor, int limit = 50}) =>
      _api.getHistoryTracks(cursor: cursor, limit: limit);

  // ---------------------------------------------------------------------------
  // Library mutations
  // ---------------------------------------------------------------------------

  @override
  Future<void> addFavoriteTrack(String id) async {
    appLogger.info('[DeezerPlatform] addFavoriteTrack: id=$id');
    try {
      await _api.addFavoriteTrack(id);
      invalidateFavoriteTracksCache();
      appLogger.info('[DeezerPlatform] addFavoriteTrack completed for id=$id');
    } catch (e, st) {
      appLogger.warning(
        '[DeezerPlatform] addFavoriteTrack error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> removeFavoriteTrack(String id) async {
    appLogger.info('[DeezerPlatform] removeFavoriteTrack: id=$id');
    try {
      await _api.removeFavorite(id);
      invalidateFavoriteTracksCache();
      appLogger.info(
        '[DeezerPlatform] removeFavoriteTrack completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[DeezerPlatform] removeFavoriteTrack error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> addFavoriteAlbum(String id) async {
    appLogger.info('[DeezerPlatform] addFavoriteAlbum: id=$id');
    try {
      await _api.addFavoriteAlbum(id);
      appLogger.info('[DeezerPlatform] addFavoriteAlbum completed for id=$id');
    } catch (e, st) {
      appLogger.warning(
        '[DeezerPlatform] addFavoriteAlbum error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> removeFavoriteAlbum(String id) async {
    appLogger.info('[DeezerPlatform] removeFavoriteAlbum: id=$id');
    try {
      await _api.removeAlbum(id);
      appLogger.info(
        '[DeezerPlatform] removeFavoriteAlbum completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[DeezerPlatform] removeFavoriteAlbum error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> addFavoriteArtist(String id) async {
    appLogger.info('[DeezerPlatform] addFavoriteArtist: id=$id');
    try {
      await _api.addFavoriteArtist(id);
      appLogger.info('[DeezerPlatform] addFavoriteArtist completed for id=$id');
    } catch (e, st) {
      appLogger.warning(
        '[DeezerPlatform] addFavoriteArtist error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> removeFavoriteArtist(String id) async {
    appLogger.info('[DeezerPlatform] removeFavoriteArtist: id=$id');
    try {
      await _api.removeArtist(id);
      appLogger.info(
        '[DeezerPlatform] removeFavoriteArtist completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[DeezerPlatform] removeFavoriteArtist error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> dislikeTrack(String id) async {
    appLogger.info('[DeezerPlatform] dislikeTrack: id=$id');
    try {
      await _api.dislikeTrack(id);
      appLogger.info('[DeezerPlatform] dislikeTrack completed for id=$id');
    } catch (e, st) {
      appLogger.warning(
        '[DeezerPlatform] dislikeTrack error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> addFavoritePlaylist(String id) async {
    appLogger.info('[DeezerPlatform] addFavoritePlaylist: id=$id');
    try {
      await _api.addPlaylist(id);
      appLogger.info(
        '[DeezerPlatform] addFavoritePlaylist completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[DeezerPlatform] addFavoritePlaylist error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> removeFavoritePlaylist(String id) async {
    appLogger.info('[DeezerPlatform] removeFavoritePlaylist: id=$id');
    try {
      await _api.removePlaylist(id);
      appLogger.info(
        '[DeezerPlatform] removeFavoritePlaylist completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[DeezerPlatform] removeFavoritePlaylist error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  // ---------------------------------------------------------------------------
  // Playlist mutations
  // ---------------------------------------------------------------------------

  @override
  Future<String> createPlaylist(
    String title, {
    String description = '',
    int status = 0,
    List<String> trackIds = const [],
  }) => _api.createPlaylist(
    title,
    description: description,
    status: status,
    trackIds: trackIds,
  );

  @override
  Future<void> updatePlaylist(
    String id,
    String title, {
    String description = '',
    int status = 0,
  }) => _api.updatePlaylist(id, title, description, status: status);

  @override
  Future<void> deletePlaylist(String id) => _api.deletePlaylist(id);

  @override
  Future<void> addToPlaylist(String trackId, String playlistId) async {
    if (playlistId == myMp3sPlaylistId || playlistId == topTracksPlaylistId) {
      throw UnsupportedError('Cannot add streaming tracks to this playlist.');
    }
    await _api.addToPlaylist(trackId, playlistId);
    invalidatePlaylistTracksCache(playlistId);
  }

  @override
  Future<List<PlaylistSuggestionSource>> getPlaylistSuggestions(
    String playlistId,
  ) => (playlistId == myMp3sPlaylistId || playlistId == topTracksPlaylistId)
      ? Future.value(const [])
      : _api.getPlaylistAssistantSources(playlistId);

  @override
  Widget? buildPlaylistAddTracksScreen(
    BuildContext context,
    Playlist playlist, {
    ValueChanged<Track>? onTrackAdded,
    ValueChanged<Track>? onTrackRemoved,
  }) {
    if (playlist.id == myMp3sPlaylistId) {
      return DeezerMp3UploadScreen(playlist: playlist);
    }
    return null;
  }

  @override
  String? playlistAddTracksLabel(Playlist playlist) =>
      playlist.id == myMp3sPlaylistId ? 'Upload MP3s'.i18n : null;

  @override
  IconData? playlistAddTracksIcon(Playlist playlist) =>
      playlist.id == myMp3sPlaylistId ? Icons.upload_file : null;

  @override
  bool supportsAddingCatalogTracks(Playlist playlist) =>
      playlist.id != myMp3sPlaylistId && playlist.id != topTracksPlaylistId;

  @override
  Future<void> removeFromPlaylist(String trackId, String playlistId) async {
    if (playlistId == topTracksPlaylistId) return;
    if (playlistId == myMp3sPlaylistId) {
      await _api.deletePersonalSong(trackId);
      invalidatePlaylistTracksCache(playlistId);
      return;
    }
    await _api.removeFromPlaylist(trackId, playlistId);
    invalidatePlaylistTracksCache(playlistId);
  }

  // ---------------------------------------------------------------------------
  // Discovery
  // ---------------------------------------------------------------------------

  @override
  Future<HomePage> getHomePage() => _api.homePage();
  @override
  Widget getHomeWidget(BuildContext context) => HomePageScreen(
    key: const ValueKey('home_deezer'),
    loadPage: getHomePage,
    cacheKey: 'home_deezer',
  );

  @override
  Listenable get homeQuickAccessListenable => deezerPinRevision;

  @override
  Future<List<HomePageItem>> getPinnedHomePageItems() => _api.getPinnedItems();

  @override
  bool get supportsHomeQuickAccessEditor => true;

  @override
  void openHomeQuickAccessEditor(BuildContext context) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => DeezerQuickAccessCustomizationScreen(api: _api),
      ),
    );
  }

  @override
  Widget buildHomeFlowItem(BuildContext context, HomePageItem item) =>
      FlowTrackListTile(
        item.value,
        onTap: () => handleHomeItemTap(context, item),
        onHold: () {
          final options = getExtraMenuOptions(context, item.value);
          if (options.isNotEmpty) MenuSheet().show(context, options);
        },
      );

  @override
  Widget? buildPlatformHomeItem(BuildContext context, HomePageItem item) {
    if (item.platformId != platformId ||
        item.type != HomePageItemType.PLATFORM) {
      return null;
    }
    _decodeSerializedPlatformItem(item);
    switch (item.platformType?.toLowerCase()) {
      case 'flow':
        return buildHomeFlowItem(context, item);
      case 'smarttracklist':
        return SmartTrackListTile(
          item.value,
          onTap: () =>
              GetIt.I<AudioPlayerHandler>().playFromSmartTrackList(item.value),
          onHold: () {
            final options = getExtraMenuOptions(context, item.value);
            if (options.isNotEmpty) MenuSheet().show(context, options);
          },
        );
      case 'channel':
        return ChannelTile(
          item.value,
          onTap: () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (context) => Scaffold(
                appBar: FreezerAppBar(item.value.title.toString()),
                body: HomePageScreen(
                  loadPage: () => getChannel(item.value.target),
                ),
              ),
            ),
          ),
        );
      default:
        return null;
    }
  }

  @override
  Widget? buildPlatformHomeSection(
    BuildContext context,
    HomePageSection section,
  ) {
    if (section.layout == HomePageSectionLayout.BROWSE_CATEGORIES) {
      return DeezerBrowseCategoriesSection(section);
    }
    return null;
  }

  @override
  bool handleHomeItemTap(BuildContext context, HomePageItem item) {
    _decodeSerializedPlatformItem(item);
    if (item.isPlatformItem('flow') && item.value is DeezerFlow) {
      final flow = item.value as DeezerFlow;
      GetIt.I<AudioPlayerHandler>().playFromSmartTrackList(
        SmartTrackList(id: 'flow', title: flow.title, flowType: flow.id),
      );
      return true;
    }
    if (item.type != HomePageItemType.TRACK || !item.playMix) return false;
    final track = item.value as Track;
    if (track.id == null) return true;
    GetIt.I<AudioPlayerHandler>().playMix(
      track.id!,
      track.title ?? '',
      platformId: platformId,
      seedTrack: track,
    );
    return true;
  }

  void _decodeSerializedPlatformItem(HomePageItem item) {
    if (item.value is! Map) return;
    final data = Map<String, dynamic>.from(item.value as Map);
    switch (item.platformType?.toLowerCase()) {
      case 'flow':
        item.value = DeezerFlow.fromJson(data);
        break;
      case 'smarttracklist':
        item.value = SmartTrackList.fromJson(data);
        break;
      case 'channel':
        item.value = DeezerChannel.fromJson(data);
        break;
    }
  }

  @override
  Future<HomePage> getExplorePage() async {
    final page = await _api.getChannel(
      'channels/explore/explore-tab',
      useGet: true,
      useWebHeaders: true,
    );

    // The explore response only includes one featured playlist for some
    // large-card modules. Fetch that module's page so the browse row gets its
    // complete set of playlists at initial load.
    for (final section in page.sections) {
      final modulePath = section.pagePath;
      if (section.layout != HomePageSectionLayout.ROW ||
          section.items.length > 1 ||
          modulePath == null ||
          !modulePath.contains('/channels/module/')) {
        continue;
      }
      try {
        final modulePage = await _api.getChannel(
          modulePath,
          useGet: true,
          useWebHeaders: true,
        );
        final moduleItems = modulePage.sections
            .expand((moduleSection) => moduleSection.items)
            .whereType<HomePageItem>()
            .where((item) => item.type == HomePageItemType.PLAYLIST);
        final seenIds = section.items
            .whereType<HomePageItem>()
            .map((item) => (item.value as Playlist).id)
            .whereType<String>()
            .toSet();
        for (final item in moduleItems) {
          final playlist = item.value as Playlist;
          if (playlist.id == null || seenIds.add(playlist.id!)) {
            section.items.add(item);
          }
        }
      } catch (e, st) {
        Logger.root.warning(
          'Failed to load Deezer explore module $modulePath: $e',
          e,
          st,
        );
      }
    }

    // Keep the untitled category strip recognizable even if Deezer adds
    // metadata to the section title in a future response.
    for (final section in page.sections) {
      final items = section.items.whereType<HomePageItem>().toList();
      if (section.layout == HomePageSectionLayout.ROW &&
          (section.title == null || section.title!.trim().isEmpty) &&
          items.isNotEmpty &&
          items.every((item) => item.isPlatformItem('channel')) &&
          items.any((item) => item.value is DeezerChannel)) {
        section.layout = HomePageSectionLayout.BROWSE_CATEGORIES;
      }
    }
    return page;
  }

  @override
  Widget getExploreWidget(BuildContext context) => HomePageScreen(
    key: const ValueKey('explore_deezer'),
    loadPage: getExplorePage,
    cacheKey: 'explore_deezer',
  );

  @override
  Future<HomePage> getChannel(String target) => _api.getChannel(
    target,
    // Deezer's web client loads channel pages (including /channels/radios)
    // with page.get over GET. The POST response can omit modules such as the
    // user's live radio stations even though the request advertises support.
    useGet: true,
    useWebHeaders: true,
  );

  @override
  Future<List<Track>> getFlow({String? type}) => _api.flow(type: type);

  @override
  Future<SmartTrackList> getSmartTrackList(String id) =>
      _api.smartTrackList(id);

  @override
  Future<List<Track>> getSmartRadio(String artistId) =>
      _api.smartRadio(artistId);

  @override
  Future<List<Track>> getLibraryShuffle({int start = 0}) =>
      _api.libraryShuffle(start: start);

  @override
  Future<List<Track>> getMix(String trackId) => _api.playMix(trackId);

  // ---------------------------------------------------------------------------
  // Radio
  // ---------------------------------------------------------------------------

  @override
  Future<String?> getRadioStreamUrl(String id) => _api.getLivestreamUrl(id);

  @override
  Future<Track?> getRadioNowPlaying(String id) =>
      _api.getLivestreamNowPlaying(id);

  @override
  Stream<Track?> getRadioNowPlayingStream(String id) =>
      _api.getLivestreamNowPlayingStream(id);

  // ---------------------------------------------------------------------------
  // Shows
  // ---------------------------------------------------------------------------

  @override
  Future<List<ShowEpisode>> getShowEpisodes(String showId) =>
      _api.allShowEpisodes(showId);

  @override
  Future<PaginatedShowEpisodeList> getShowEpisodesPage(
    String showId, {
    int start = 0,
    int limit = 50,
  }) => _api.showEpisodesPage(showId, start: start, limit: limit);

  @override
  Future<bool> isFavoriteShow(String id) async {
    // Requires full Show object or ID parsing in DeezerAPI if it expects a Show
    // For now we assume the ID is enough if we adjust checkShowFavorite.
    // Deezer checkShowFavorite takes a Show. Let's just create a dummy one.
    return _api.checkShowFavorite(Show(id: id));
  }

  @override
  Future<void> addFavoriteShow(String id) => _api.addFavoriteShow(id);

  @override
  Future<void> removeFavoriteShow(String id) => _api.removeShow(id);

  // ---------------------------------------------------------------------------
  // Streaming
  // ---------------------------------------------------------------------------

  @override
  StreamProvider getStreamProvider() {
    final currentApi = _api;
    if (_streamProvider == null || !identical(_streamProviderApi, currentApi)) {
      _streamProvider = DeezerStreamProvider(currentApi);
      _streamProviderApi = currentApi;
    }
    return _streamProvider!;
  }

  @override
  List<DownloadQualityOption> get availableDownloadQualities => const [
    DownloadQualityOption(g.AudioQuality.MP3_128, 'MP3 128 kbps'),
    DownloadQualityOption(g.AudioQuality.MP3_320, 'MP3 320 kbps'),
    DownloadQualityOption(g.AudioQuality.FLAC, 'FLAC'),
  ];

  @override
  Future<PlatformDownloadMetadata> getDownloadMetadata(String trackId) async {
    final track = await _api.track(trackId);
    final albumId = track.album?.id;
    if (albumId != null && albumId.isNotEmpty) {
      try {
        final albumCreditJson = await _api.downloadAlbumContributors(
          albumId,
          trackId,
        );
        if (albumCreditJson != null) {
          final albumTrackCredits = albumCreditJson['trackContributors'];
          final albumCredits = albumCreditJson['albumContributors'];
          final parsedAlbumTrack = albumTrackCredits is Map
              ? Contributors.fromPrivateJson(albumTrackCredits)
              : null;
          final parsedAlbum = albumCredits is Map
              ? Contributors.fromPrivateJson(albumCredits)
              : null;
          final current = track.contributors;
          List<String>? pick(
            List<String>? existing,
            List<String>? song,
            List<String>? album,
          ) => existing?.isNotEmpty == true
              ? existing
              : song?.isNotEmpty == true
              ? song
              : album;
          track.contributors = Contributors(
            composers: pick(
              current?.composers,
              parsedAlbumTrack?.composers,
              parsedAlbum?.composers,
            ),
            engineers: pick(
              current?.engineers,
              parsedAlbumTrack?.engineers,
              parsedAlbum?.engineers,
            ),
            mixers: pick(
              current?.mixers,
              parsedAlbumTrack?.mixers,
              parsedAlbum?.mixers,
            ),
            producers: pick(
              current?.producers,
              parsedAlbumTrack?.producers,
              parsedAlbum?.producers,
            ),
            authors: pick(
              current?.authors,
              parsedAlbumTrack?.authors,
              parsedAlbum?.authors,
            ),
            writers: pick(
              current?.writers,
              parsedAlbumTrack?.writers,
              parsedAlbum?.writers,
            ),
          );
        }
      } catch (_) {
        // Public track metadata remains available if the optional credit lookup fails.
      }
    }
    Map<dynamic, dynamic> publicTrack = const {};
    Map<dynamic, dynamic> publicAlbum = const {};

    try {
      publicTrack = await _api.callPublicApi('track/$trackId');
    } catch (_) {}
    if (albumId != null) {
      try {
        publicAlbum = await _api.callPublicApi('album/$albumId');
      } catch (_) {}
    }

    String? genre;
    final genres = publicAlbum['genres']?['data'];
    if (genres is List && genres.isNotEmpty) {
      genre = genres.first['name']?.toString();
    }
    final art = track.albumArt ?? track.album?.art;
    final resolution = g.settings.albumArtResolution.toString();
    final coverUrl = art?.imageHash?.isNotEmpty == true && art?.type != null
        ? deezerImageUrl(art!.type, art.imageHash, resolution, resolution)
        : art?.full;

    String? validReleaseDate(Object? raw) {
      final value = raw?.toString().trim();
      if (value == null || value.isEmpty || value.startsWith('0000')) {
        return null;
      }
      return value;
    }

    final releaseDate =
        validReleaseDate(publicTrack['release_date']) ??
        validReleaseDate(publicAlbum['release_date']) ??
        validReleaseDate(track.album?.releaseDate);

    final metadata = PlatformDownloadMetadata.fromTrack(
      track,
      coverUrl: coverUrl,
      trackTotal: publicAlbum['nb_tracks'] as int?,
      releaseDate: releaseDate,
      genre: genre,
      label: publicAlbum['label']?.toString(),
      isrc: publicTrack['isrc']?.toString(),
      upc: publicAlbum['upc']?.toString(),
      bpm: publicTrack['bpm']?.toString(),
    );
    return metadata;
  }

  // ---------------------------------------------------------------------------
  // Deep-link parsing
  // ---------------------------------------------------------------------------

  @override
  Future<PlatformLinkResponse?> parseLink(String url) async {
    final response = await _api.parseLink(url);
    if (response == null || response.type == null) return null;
    PlatformLinkType type;
    switch (response.type!) {
      case DeezerLinkType.TRACK:
        type = PlatformLinkType.track;
        break;
      case DeezerLinkType.ALBUM:
        type = PlatformLinkType.album;
        break;
      case DeezerLinkType.ARTIST:
        type = PlatformLinkType.artist;
        break;
      case DeezerLinkType.PLAYLIST:
        type = PlatformLinkType.playlist;
        break;
    }
    return PlatformLinkResponse(
      type: type,
      id: response.id!,
      platformId: platformId,
    );
  }

  // ---------------------------------------------------------------------------
  // Logging
  // ---------------------------------------------------------------------------

  @override
  QueueSource get favoritesQueueSource => QueueSource(
    id: _api.favoritesPlaylistId?.toString() ?? 'favorites_$platformId',
    text: 'Favorites'.i18n,
    source: 'playlist_page',
  );

  @override
  Future<int?> getFavoriteTrackCount() async {
    final id = _api.favoritesPlaylistId;
    if (id == null) return null;
    final playlist = await getPlaylist(id.toString(), limit: 1);
    return playlist.trackCount;
  }

  @override
  Future<void> logListen(
    String trackId,
    QueueSource? queue, {
    ListenLogDetails? details,
  }) => _api.logListen(trackId, queue, details: details);

  // ---------------------------------------------------------------------------
  // Discography
  // ---------------------------------------------------------------------------

  @override
  Future<List<Track>> getArtistTopTracks(String artistId) async {
    final artist = await getArtist(artistId);
    return artist.topTracks;
  }

  @override
  Future<List<Album>> getDiscographyPage(
    String artistId, {
    int start = 0,
    int nb = 50,
  }) => _api.discographyPage(artistId, start: start, nb: nb);

  @override
  Future<List<Track>> getPlaylistTracks(
    String id,
    int start, {
    int nb = 100,
  }) async {
    if (id == myMp3sPlaylistId) {
      final res = await _api.getPersonalSongs(start: start, nb: nb);
      return res.tracks;
    }
    if (id == topTracksPlaylistId) {
      final res = await _api.getUserTopSongs(start: start, nb: nb);
      return res.tracks;
    }
    return _api.playlistTracksPage(id, start, nb: nb);
  }

  @override
  Future<List<MediaItem>?> getAndroidAutoItems(String parentId) async {
    final cleanId = parentId.contains('_')
        ? parentId.split('_').first
        : parentId;
    if (cleanId == 'radio') {
      try {
        final radiosPage = await getChannel('channels/radios');
        final items = <MediaItem>[];
        for (final section in radiosPage.sections) {
          for (final item in section.items) {
            if (item?.type == HomePageItemType.RADIO &&
                item?.value is LiveRadio) {
              final r = item!.value as LiveRadio;
              items.add(
                MediaItem(
                  id: '_aa_radio_deezer_${r.id}',
                  title: r.title ?? 'Radio'.i18n,
                  album: 'Deezer',
                  displayTitle: r.title,
                  displaySubtitle:
                      (section.title != null &&
                          section.title!.isNotEmpty &&
                          section.title!.toLowerCase() != 'radio')
                      ? section.title!
                      : 'Live Radio'.i18n,
                  playable: true,
                  artUri: r.imageUrl != null && r.imageUrl!.isNotEmpty
                      ? Uri.tryParse(r.imageUrl!)
                      : null,
                ),
              );
            }
          }
        }
        if (items.isNotEmpty) return items;
      } catch (e, stack) {
        Logger.root.warning(
          'Deezer radio Android Auto loading failed: $e',
          e,
          stack,
        );
      }
    }
    return null;
  }
}
