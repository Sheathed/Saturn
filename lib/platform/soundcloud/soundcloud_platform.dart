import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/services.dart';
import '../../ui/toast.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fluttericon/font_awesome5_icons.dart';
import 'package:fluttericon/typicons_icons.dart';
import 'package:get_it/get_it.dart';
import 'package:saturn/platform/platform_settings.dart';
import 'package:silky_scroll/silky_scroll.dart';
import 'package:visibility_detector/visibility_detector.dart';

import '../../api/definitions.dart';
import '../../service/audio_service.dart';
import '../../settings.dart' as app_settings;
import '../../translations.i18n.dart';
import '../../router/app_router.dart';
import '../../ui/cached_image.dart';
import '../../ui/elements.dart';
import '../../ui/home_screen.dart';
import '../../ui/menu.dart';
import '../../ui/smooth_scroll_config.dart';
import '../../ui/tiles.dart';
import '../../utils/logging.dart';
import '../../utils/page_cache.dart';
import '../deezer/deezer_widgets.dart';
import '../download_metadata.dart';
import '../music_platform.dart';
import '../platform_capabilities.dart';
import '../stream_provider.dart';
import 'soundcloud_api.dart';
import 'soundcloud_auth_recovery.dart';
import 'soundcloud_capabilities.dart';
import 'soundcloud_stream_provider.dart';
import 'soundcloud_login_widget.dart';
import 'soundcloud_mobile_client.dart';
import 'soundcloud_mobile_auth.dart';
import 'soundcloud_web_cookies.dart';

class SoundCloudPlatform extends MusicPlatform {
  SoundCloudPlatform({
    SoundCloudApi? api,
    Future<String?> Function(String expiredToken)? recoverCookie,
  }) : _api = api ?? SoundCloudApi(),
       _recoverCookie =
           recoverCookie ?? SoundCloudAuthRecovery.refreshedCookie {
    _api.client.refreshAuthentication = _refreshAuthentication;
    _applyLanguage(_currentLanguage);
    _loadStoredCredentials();
  }

  void _loadStoredCredentials() {
    final cfg = app_settings.settings.platformConfigs['soundcloud'];
    if (cfg is! Map) return;
    final token = cfg['oauth_token'] as String?;
    if (token == null || token.isEmpty) return;
    if (_api.client is SoundCloudMobileClient &&
        cfg['auth_type'] != 'mobile' &&
        cfg['refresh_token'] is! String) {
      return;
    }
    _api.client.oauthToken = token;
    if (_api.client is SoundCloudMobileClient) {
      final ddCookie = cfg['datadome_cookie'] as String?;
      if (ddCookie != null && ddCookie.isNotEmpty) {
        (_api.client as SoundCloudMobileClient).datadomeCookie = ddCookie;
      }
    }
    final savedUserId = cfg['user_id']?.toString();
    if (savedUserId != null && savedUserId.isNotEmpty) {
      _userId = savedUserId;
      _api.userId = savedUserId;
      _userName = cfg['user_name']?.toString();
    }
  }

  final SoundCloudApi _api;
  final Future<String?> Function(String expiredToken) _recoverCookie;
  String? _userId;
  String? _userName;
  String? _userAvatarUrl;
  final Set<String> _loggedListenSessions = {};
  final Expando<bool> _reportedPlaylistContexts = Expando<bool>();
  Future<String?>? _refreshingAuthentication;
  String? _lastExpiredToken;
  String? _lastRecoveredToken;
  String? _flowNextCursor;
  final Set<String> _seenFlowTrackIds = <String>{};
  int _flowFallbackOffset = 0;

  Future<String?> _refreshAuthentication(String expiredToken) {
    if (_api.client.oauthToken != expiredToken) {
      return Future.value(
        _lastExpiredToken == expiredToken &&
                _api.client.oauthToken == _lastRecoveredToken
            ? _lastRecoveredToken
            : null,
      );
    }
    return _refreshingAuthentication ??= _recoverAuthentication(
      expiredToken,
    ).whenComplete(() => _refreshingAuthentication = null);
  }

  Future<String?> _recoverAuthentication(String expiredToken) async {
    final config = app_settings.settings.platformConfigs['soundcloud'];
    if (config is! Map || config['oauth_token'] != expiredToken) return null;
    final accountId = config['user_id']?.toString() ?? _userId;
    if (accountId == null) return null;
    SoundCloudMobileTokens? refreshed;
    String? candidate;
    if (_api.client case final SoundCloudMobileClient mobile) {
      final refreshToken = config['refresh_token'];
      if (refreshToken is! String || refreshToken.isEmpty) return null;
      try {
        refreshed = await mobile.refreshMobileToken(refreshToken);
        candidate = refreshed.accessToken;
      } catch (error) {
        appLogger.warning('Could not refresh SoundCloud mobile session', error);
        return null;
      }
    } else {
      candidate = await _recoverCookie(expiredToken);
    }
    if (candidate == null) return null;
    Map<String, dynamic>? user;
    try {
      user = await _api.client.accountForToken(candidate);
    } catch (error) {
      appLogger.warning('Could not verify refreshed SoundCloud session', error);
      return null;
    }
    if (user?['id']?.toString() != accountId) return null;
    if (_api.client.oauthToken != expiredToken ||
        (app_settings.settings.platformConfigs['soundcloud']
                as Map?)?['oauth_token'] !=
            expiredToken) {
      return null;
    }
    _api.client.oauthToken = candidate;
    _lastExpiredToken = expiredToken;
    _lastRecoveredToken = candidate;
    final dd = (_api.client is SoundCloudMobileClient)
        ? (_api.client as SoundCloudMobileClient).datadomeCookie
        : null;
    app_settings.settings.platformConfigs['soundcloud'] = {
      ...config,
      'oauth_token': candidate,
      if (refreshed != null) 'refresh_token': refreshed.refreshToken,
      if (refreshed != null)
        'expires_at': refreshed.expiresAt.toIso8601String(),
      if (dd != null && dd.isNotEmpty) 'datadome_cookie': dd,
    };
    try {
      await app_settings.settings.save();
    } catch (error) {
      appLogger.warning('Could not save refreshed SoundCloud session', error);
    }
    return candidate;
  }

  Never _unsupported(String operation) =>
      throw UnsupportedError('$operation is not supported by SoundCloud.');

  String get _accountId {
    final id = _userId;
    if (id == null) throw StateError('SoundCloud sign in is required');
    return id;
  }

  Future<void> _syncWebCookies(
    String token, [
    Map<String, String>? browserCookies,
  ]) async {
    try {
      // A restored API token may be older than the browser's refreshed cookie.
      // Only an explicit login should replace an existing browser session.
      if (browserCookies == null &&
          await SoundCloudWebCookies.readOauthToken() != null) {
        return;
      }
      await SoundCloudWebCookies.install({
        ...?browserCookies,
        'oauth_token': token,
      });
    } catch (error) {
      appLogger.warning('Could not sync SoundCloud WebView cookies', error);
    }
  }

  @override
  String get platformId => 'soundcloud';

  @override
  String get platformName => 'SoundCloud';

  @override
  Future<String?> getUserAvatarUrl() async {
    if (_userAvatarUrl != null && _userAvatarUrl!.isNotEmpty) {
      return _userAvatarUrl;
    }
    final cfg = app_settings.settings.platformConfigs[platformId];
    if (cfg is Map) {
      final saved = cfg['avatar_url']?.toString().trim();
      if (saved != null && saved.isNotEmpty) {
        _userAvatarUrl = saved;
        return saved;
      }
    }
    final token = _api.client.oauthToken;
    if (token == null || token.isEmpty) return null;
    try {
      final me = await _api.client.get('/me');
      if (me is Map) {
        final raw = me['avatar_url']?.toString().trim();
        if (raw != null && raw.isNotEmpty) {
          final upscaled = SoundCloudApi.upscaleArtworkUrl(raw) ?? raw;
          _userAvatarUrl = upscaled;
          final existing = app_settings.settings.platformConfigs[platformId];
          if (existing is Map) {
            app_settings.settings.platformConfigs[platformId] = {
              ...Map<String, dynamic>.from(existing),
              'avatar_url': upscaled,
            };
            await app_settings.settings.save();
          }
          return upscaled;
        }
      }
    } catch (_) {}
    return null;
  }

  @override
  ScrobbleMetadata scrobbleMetadata(MediaItem item) {
    var title = item.title.trim();
    var artist = (item.artist ?? item.displaySubtitle ?? '').trim();
    final separator = title.indexOf(' - ');
    // SoundCloud's artist field may be the uploader account. When the title
    // uses the common "Artist - Track" format, prefer its artist portion for
    // Last.fm even when the API supplied a different, non-empty artist.
    if (separator > 0) {
      artist = title.substring(0, separator).trim();
      title = title.substring(separator + 3).trim();
    }
    return ScrobbleMetadata(title: title, artist: artist, album: item.album);
  }

  @override
  IconData get platformIcon => FontAwesome5.soundcloud;

  @override
  Widget buildPlatformIcon({double size = 24, Color? color}) {
    return Icon(platformIcon, size: size, color: color);
  }

  @override
  PlatformCapabilities get capabilities => soundCloudCapabilities;

  @override
  Future<bool> isLoggedIn() async {
    _applyLanguage(_currentLanguage);
    final cfg = app_settings.settings.platformConfigs['soundcloud'];
    if (cfg is Map && cfg['guest'] == true) {
      app_settings.settings.platformConfigs.remove('soundcloud');
      await app_settings.settings.save();
    }
    final token = cfg is Map ? cfg['oauth_token'] as String? : null;
    if (token == null || token.isEmpty) {
      _api.client.oauthToken = null;
      _userId = null;
      _userName = null;
      _api.userId = null;
      return false;
    }
    if (_api.client is SoundCloudMobileClient &&
        (cfg is! Map ||
            (cfg['auth_type'] != 'mobile' &&
                cfg['refresh_token'] is! String))) {
      // Old website cookies cannot authorize the Android API session.
      _api.client.oauthToken = null;
      _userId = null;
      _userName = null;
      _api.userId = null;
      return false;
    }
    if (_api.client.oauthToken == token && _userId != null) return true;
    _api.client.oauthToken = token;
    if (_api.client is SoundCloudMobileClient && cfg is Map) {
      final ddCookie = cfg['datadome_cookie'] as String?;
      if (ddCookie != null && ddCookie.isNotEmpty) {
        (_api.client as SoundCloudMobileClient).datadomeCookie = ddCookie;
      }
      final expiresAt = DateTime.tryParse(cfg['expires_at']?.toString() ?? '');
      if (expiresAt != null &&
          !expiresAt.isAfter(
            DateTime.now().toUtc().add(const Duration(minutes: 2)),
          )) {
        final renewed = await _refreshAuthentication(token);
        if (renewed == null) return false;
        return isLoggedIn();
      }
    }
    final savedUserId = cfg is Map ? cfg['user_id']?.toString() : null;
    if (savedUserId != null &&
        savedUserId.isNotEmpty &&
        !(_api.client is SoundCloudMobileClient &&
            cfg is Map &&
            cfg['refresh_token'] is! String)) {
      _userId = savedUserId;
      _userName = cfg is Map ? cfg['username'] as String? : null;
      _api.userId = savedUserId;
      if (_api.client is! SoundCloudMobileClient) await _syncWebCookies(token);
      return _api.client.oauthToken == token &&
          (app_settings.settings.platformConfigs['soundcloud']
                  as Map?)?['oauth_token'] ==
              token;
    }
    _userId = null;
    _userName = null;
    _api.userId = null;
    late final Map<String, dynamic> user;
    try {
      user = await _api.client.get('/me') as Map<String, dynamic>;
    } catch (_) {
      // A network or client-ID lookup failure does not invalidate the cookie.
      // Keep the token so a later check can retry.
      return false;
    }
    if (_api.client.oauthToken != token ||
        (app_settings.settings.platformConfigs['soundcloud']
                as Map?)?['oauth_token'] !=
            token) {
      return false;
    }
    final userId = user['id']?.toString();
    if (userId == null || userId.isEmpty) return false;
    _userId = userId;
    _userName = user['username'] as String?;
    _api.userId = userId;
    if (_api.client is! SoundCloudMobileClient) await _syncWebCookies(token);
    app_settings.settings.platformConfigs['soundcloud'] = {
      ...cfg as Map,
      'user_id': userId,
      if (_userName != null) 'username': _userName,
    };
    try {
      await app_settings.settings.save();
    } catch (error) {
      // The verified session is still usable in this process.
      appLogger.warning('Could not save SoundCloud account details', error);
    }
    return true;
  }

  @override
  List<PlatformAppShortcut> get appShortcuts => [
    PlatformAppShortcut(
      id: 'stream',
      title: 'Stream'.i18n,
      icon: 'shortcut_stream',
    ),
  ];

  @override
  Future<void> handleAppShortcut(String id) async {
    if (id != 'stream') return;
    final tracks = await getFlow();
    if (tracks.isEmpty) return;
    await GetIt.I<AudioPlayerHandler>().playFromTrackList(
      tracks,
      tracks.first.id ?? '',
      QueueSource(id: 'stream:soundcloud', text: 'Stream'.i18n, source: 'flow'),
    );
  }

  @override
  Future<AuthResult> login(Map<String, dynamic> credentials) async {
    _lastExpiredToken = null;
    _lastRecoveredToken = null;
    SoundCloudMobileTokens? nativeTokens;
    if (_api.client case final SoundCloudMobileClient mobile) {
      final code = credentials['authorization_code'];
      final verifier = credentials['code_verifier'];
      if (code is String && verifier is String) {
        try {
          nativeTokens = await mobile.exchangeAuthorizationCode(
            code: code,
            codeVerifier: verifier,
          );
        } catch (error) {
          appLogger.warning('SoundCloud mobile sign in failed', error);
          return AuthResult.failure(error.toString());
        }
      } else {
        final access = credentials['oauth_token'];
        final refresh = credentials['refresh_token'];
        if (access is String &&
            access.isNotEmpty &&
            refresh is String &&
            refresh.isNotEmpty) {
          nativeTokens = SoundCloudMobileTokens(
            accessToken: access,
            refreshToken: refresh,
            expiresAt: DateTime.now().toUtc().add(const Duration(days: 7)),
          );
        } else if (access is! String || access.isEmpty) {
          return const AuthResult.failure(
            'Enter a SoundCloud mobile access token.',
          );
        }
      }
    }
    final token =
        nativeTokens?.accessToken ?? credentials['oauth_token'] as String?;
    final suppliedCookies = credentials['web_cookies'];
    final browserCookies = suppliedCookies is Map<String, String>
        ? suppliedCookies
        : null;
    if (token == null || token.isEmpty) {
      return const AuthResult.failure('SoundCloud sign in has not finished.');
    }
    final previousToken = _api.client.oauthToken;
    final previousUserId = _userId;
    final previousUserName = _userName;
    _api.client.oauthToken = token;
    try {
      final user = await _api.client.get('/me') as Map<String, dynamic>;
      if (user['id'] == null) throw const FormatException('No SoundCloud user');
      _userId = user['id'].toString();
      _userName = user['username'] as String?;
      _api.userId = _userId;
      await _api.closeBrowserFollow();
      final dd = (_api.client is SoundCloudMobileClient)
          ? (_api.client as SoundCloudMobileClient).datadomeCookie
          : null;
      app_settings.settings.platformConfigs['soundcloud'] = {
        'oauth_token': token,
        if (_api.client is SoundCloudMobileClient) 'auth_type': 'mobile',
        if (nativeTokens != null) 'refresh_token': nativeTokens.refreshToken,
        if (nativeTokens != null)
          'expires_at': nativeTokens.expiresAt.toIso8601String(),
        if (dd != null && dd.isNotEmpty) 'datadome_cookie': dd,
        'user_id': _userId,
        if (_userName != null) 'username': _userName,
      };
      await app_settings.settings.save();
      if (_api.client is! SoundCloudMobileClient) {
        await _syncWebCookies(token, browserCookies ?? {'oauth_token': token});
      }
      return const AuthResult.success();
    } catch (_) {
      _api.client.oauthToken = previousToken;
      _userId = previousUserId;
      _userName = previousUserName;
      _api.userId = previousUserId;
      return const AuthResult.failure(
        'Could not validate the SoundCloud session.',
      );
    }
  }

  @override
  Future<void> logout() async {
    _lastExpiredToken = null;
    _lastRecoveredToken = null;
    _api.client.oauthToken = null;
    _userId = null;
    _userName = null;
    _api.userId = null;
    app_settings.settings.platformConfigs['soundcloud'] = <String, dynamic>{};
    await _api.closeBrowserFollow();
    try {
      await SoundCloudWebCookies.clear();
    } catch (error) {
      appLogger.warning('Could not clear SoundCloud WebView cookies', error);
    }
    await PageCache.clearPlatform(platformId);
    await app_settings.settings.save();
  }

  @override
  String? get currentUserId => _userId;

  @override
  String? get currentUserName => _userName;

  @override
  Widget buildLoginWidget({required VoidCallback onSuccess}) =>
      SoundCloudLoginWidget(platform: this, onSuccess: onSuccess);

  @override
  Future<List<Track>> getAllFavoriteTracks() async {
    if (_userId == null) await isLoggedIn();
    final uid = _userId;
    if (uid == null) return [];
    return _api.getAllLikedTracks(uid, max: 100000);
  }

  @override
  Future<TrackPageResponse> getFavoriteTracks({
    int start = 0,
    int limit = 100,
    Sorting? sort,
  }) async {
    if (_userId == null) await isLoggedIn();
    final uid = _userId;
    if (uid == null) {
      return const TrackPageResponse(tracks: [], hasMore: false);
    }
    // SoundCloud's track_likes is returned newest-first, opposite of Deezer's
    // oldest-first default. Invert `reverse` on DEFAULT sort so `reverse: true`
    // shows newest-first consistently across all platforms.
    final effectiveSort = sort != null && sort.type == SortType.DEFAULT
        ? Sorting(
            type: sort.type,
            reverse: !sort.reverse,
            id: sort.id,
            sourceType: sort.sourceType,
          )
        : sort;
    final needsSort =
        effectiveSort != null &&
        (effectiveSort.reverse || effectiveSort.type != SortType.DEFAULT);
    if (needsSort) {
      return super.getFavoriteTracks(
        start: start,
        limit: limit,
        sort: effectiveSort,
      );
    }
    final page = await _api.getLikedTracks(
      userId: uid,
      start: start,
      limit: limit,
    );
    if (page.totalCount != null) return page;
    return TrackPageResponse(
      tracks: page.tracks,
      hasMore: page.hasMore,
      totalCount: await getFavoriteTrackCount(),
    );
  }

  @override
  Future<int?> getFavoriteTrackCount() async {
    if (_userId == null) await isLoggedIn();
    final uid = _userId;
    if (uid == null) return null;
    return await _api.getLikedTrackCount(uid) ??
        (await _api.getLikedTrackIds()).length;
  }

  @override
  Future<SearchResults> search(String query) => _api.search(query);

  @override
  Future<List<String>> searchSuggestions(String query) =>
      _api.searchSuggestions(query);

  @override
  Future<Track> getTrack(String id) => _api.getTrack(id);

  @override
  Future<TrackPageData?> getTrackPageData(String trackId) async {
    try {
      final bundle = await _api.getTrackPageBundle(trackId);
      final raw = bundle.rawTrack;
      final track = bundle.track;

      final description = (raw['description'] as String?)?.trim();
      final bio =
          (description != null && description.isNotEmpty) ? description : null;

      final chipGroups = <TrackPageChipGroup>[];
      final genre = (raw['genre'] as String?)?.trim();
      if (genre != null && genre.isNotEmpty) {
        chipGroups.add(TrackPageChipGroup(title: 'GENRE'.i18n, chips: [genre]));
      }

      final tags = _extractSoundCloudTags(raw);
      if (tags.isNotEmpty) {
        chipGroups.add(TrackPageChipGroup(title: 'TAGS'.i18n, chips: tags));
      }

      final numberFmt = NumberFormat.decimalPattern();
      final details = <String, dynamic>{};
      final likesCount = _readSoundCloudStat(raw, 'likes_count');
      final repostsCount = _readSoundCloudStat(raw, 'reposts_count');
      final commentsCount = _readSoundCloudStat(raw, 'comments_count');
      final playCount = _readSoundCloudStat(raw, 'playback_count');

      if (likesCount != null && likesCount > 0) {
        details['Likes'] = numberFmt.format(likesCount);
      }
      if (repostsCount != null && repostsCount > 0) {
        details['Reposts'] = numberFmt.format(repostsCount);
      }
      if (commentsCount != null && commentsCount > 0) {
        details['Comments'] = numberFmt.format(commentsCount);
      }

      final uploadedDate = _formatSoundCloudDate(
        raw['published_at'] ?? raw['release_date'] ?? raw['created_at'],
      );
      if (uploadedDate != null) {
        details['Uploaded'] = uploadedDate;
      }

      final license = _formatSoundCloudLicense(raw['license']?.toString());
      if (license != null) {
        details['License'] = license;
      }

      final pub = raw['publisher_metadata'];
      if (pub is Map) {
        void addPublisherDetail(String label, dynamic value) {
          final text = value?.toString().trim();
          if (text != null && text.isNotEmpty) {
            details[label] = text;
          }
        }

        final pubArtist = pub['artist']?.toString().trim() ?? '';
        final primaryArtist = (track.artistString ?? '').trim();
        if (pubArtist.isNotEmpty &&
            pubArtist.toLowerCase() != primaryArtist.toLowerCase()) {
          addPublisherDetail('Artist', pubArtist);
        }
        addPublisherDetail('Writer / Composer', pub['writer_composer']);
        addPublisherDetail('Publisher', pub['publisher']);
        addPublisherDetail(
          'Release',
          pub['release_title'] ?? pub['album_title'],
        );
        addPublisherDetail('ISRC', pub['isrc']);
        addPublisherDetail('P-Line', pub['p_line']);
        addPublisherDetail('C-Line', pub['c_line']);
      }

      return TrackPageData(
        track: track,
        album: bundle.featuredAlbums.isNotEmpty
            ? bundle.featuredAlbums.first
            : null,
        bio: bio,
        chipGroups: chipGroups.isNotEmpty ? chipGroups : null,
        details: details.isNotEmpty ? details : null,
        similarTracks: bundle.relatedTracks.isNotEmpty
            ? bundle.relatedTracks
            : null,
        custom: {
          if (playCount != null && playCount > 0) 'playCount': playCount,
          if (bundle.topFans.isNotEmpty) 'topFans': bundle.topFans,
          if (bundle.featuredPlaylists.isNotEmpty)
            'featuredPlaylists': bundle.featuredPlaylists,
          if (bundle.comments.isNotEmpty) 'comments': bundle.comments,
          if (commentsCount != null && commentsCount > 0)
            'commentsTotalCount': commentsCount,
          if (bundle.commentsNextCursor != null)
            'commentsNextCursor': bundle.commentsNextCursor,
        },
      );
    } catch (e, st) {
      appLogger.warning(
        '[SoundCloud] getTrackPageData failed for $trackId',
        e,
        st,
      );
      return null;
    }
  }

  @override
  List<TrackPageSection> buildTrackPageSections(
    BuildContext context,
    Track track,
    TrackPageData? data,
  ) {
    final custom = data?.custom ?? const <String, dynamic>{};

    final topFans = custom['topFans'];
    final fans =
        topFans is List
            ? topFans.whereType<Map<String, dynamic>>().toList()
            : const <Map<String, dynamic>>[];

    final featuredPlaylists = custom['featuredPlaylists'];
    final playlists =
        featuredPlaylists is List
            ? featuredPlaylists.whereType<Playlist>().toList()
            : const <Playlist>[];

    final comments = custom['comments'];
    final commentList =
        comments is List
            ? comments.whereType<Map<String, dynamic>>().toList()
            : const <Map<String, dynamic>>[];
    final totalCount = (custom['commentsTotalCount'] as num?)?.toInt();
    final nextCursor = custom['commentsNextCursor']?.toString();

    return [
      const TrackPageSection.standard(TrackPageSectionType.featuredAlbum),
      const TrackPageSection.standard(TrackPageSectionType.bio),
      const TrackPageSection.standard(TrackPageSectionType.tags),
      const TrackPageSection.standard(TrackPageSectionType.details),
      if (fans.isNotEmpty)
        TrackPageSection(
          title: 'Top Fans'.i18n,
          builder: (ctx) => _buildTopFansSection(ctx, fans),
        ),
      if (playlists.isNotEmpty)
        TrackPageSection(
          title: 'In Playlists'.i18n,
          builder: (ctx) => _buildFeaturedPlaylistsSection(ctx, playlists),
        ),
      const TrackPageSection.standard(TrackPageSectionType.similarTracks),
      if (commentList.isNotEmpty)
        TrackPageSection(
          title: 'Comments'.i18n,
          builder: (ctx) => _SoundCloudCommentsSection(
            trackId: track.id ?? '',
            initialComments: commentList,
            totalCount: totalCount,
            initialNextCursor: nextCursor,
            onLoadMore: (cursor) => _api.getTrackCommentsPage(
              track.id ?? '',
              cursor: cursor,
              limit: 50,
            ),
          ),
        ),
    ];
  }

  static int? _readSoundCloudStat(Map<String, dynamic> raw, String key) {
    final direct = raw[key];
    if (direct is num) return direct.toInt();
    final embedded = raw['_embedded'];
    if (embedded is Map && embedded['stats'] is Map) {
      final nested = (embedded['stats'] as Map)[key];
      if (nested is num) return nested.toInt();
    }
    return null;
  }

  static List<String> _extractSoundCloudTags(Map<String, dynamic> raw) {
    final seen = <String>{};
    final tags = <String>[];
    void addTag(String value) {
      final cleaned = value.trim();
      if (cleaned.isEmpty) return;
      final lower = cleaned.toLowerCase();
      if (seen.add(lower)) tags.add(cleaned);
    }

    final userTags = raw['user_tags'];
    if (userTags is List) {
      for (final item in userTags) {
        if (item != null) addTag(item.toString());
      }
    }
    final tagList = raw['tag_list']?.toString();
    if (tagList != null && tagList.trim().isNotEmpty) {
      for (final match in RegExp(r'"([^"]+)"|(\S+)').allMatches(tagList)) {
        final token = match.group(1) ?? match.group(2);
        if (token != null) addTag(token);
      }
    }
    return tags;
  }

  static String? _formatSoundCloudDate(dynamic rawValue) {
    final str = rawValue?.toString().trim();
    if (str == null || str.isEmpty) return null;
    // SoundCloud mobile returns "2026/01/28 23:26:30 +0000" or ISO-8601.
    final normalized = str.replaceFirstMapped(
      RegExp(r'^(\d{4})/(\d{2})/(\d{2}) (\d{2}:\d{2}:\d{2}) ([+-]\d{4})$'),
      (m) => '${m[1]}-${m[2]}-${m[3]}T${m[4]}${m[5]}',
    );
    final dt = DateTime.tryParse(normalized);
    if (dt == null) return null;
    return DateFormat.yMMMd().format(dt.toLocal());
  }

  static String? _formatSoundCloudLicense(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    switch (raw.trim().toLowerCase()) {
      case 'all-rights-reserved':
        return 'All Rights Reserved';
      case 'cc-by':
        return 'CC BY';
      case 'cc-by-sa':
        return 'CC BY-SA';
      case 'cc-by-nd':
        return 'CC BY-ND';
      case 'cc-by-nc':
        return 'CC BY-NC';
      case 'cc-by-nc-sa':
        return 'CC BY-NC-SA';
      case 'cc-by-nc-nd':
        return 'CC BY-NC-ND';
      default:
        return raw.trim();
    }
  }

  Widget _buildTopFansSection(
    BuildContext context,
    List<Map<String, dynamic>> fans,
  ) {
    final numberFmt = NumberFormat.decimalPattern();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const FreezerDivider(),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
          child: Text(
            'Top Fans'.i18n,
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 20.0),
          ),
        ),
        _SoundCloudHorizontalStrip(
          height: 140.0,
          padding: const EdgeInsets.fromLTRB(16.0, 0.0, 16.0, 8.0),
          separatorWidth: 14.0,
          itemCount: fans.length,
          itemBuilder: (context, index) {
              final fan = fans[index];
              final id = fan['id']?.toString() ?? '';
              final username = fan['username']?.toString() ?? '';
              final avatarUrl = fan['avatarUrl']?.toString();
              final verified = fan['verified'] == true;
              final plays = (fan['totalPlays'] as num?)?.toInt() ?? 0;

              return InkWell(
                borderRadius: BorderRadius.circular(12.0),
                onTap: id.isEmpty
                    ? null
                    : () => pushArtist(
                        context,
                        Artist(
                          id: id,
                          name: username,
                          picture:
                              avatarUrl != null && avatarUrl.isNotEmpty
                                  ? ImageDetails(
                                      fullUrl: avatarUrl,
                                      thumbUrl: avatarUrl,
                                    )
                                  : null,
                          platformId: 'soundcloud',
                        ),
                      ),
                child: SizedBox(
                  width: 92.0,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ClipOval(
                        child:
                            avatarUrl != null && avatarUrl.isNotEmpty
                                ? CachedImage(
                                    url: avatarUrl,
                                    width: 68.0,
                                    height: 68.0,
                                  )
                                : Container(
                                    width: 68.0,
                                    height: 68.0,
                                    color: Theme.of(
                                      context,
                                    ).colorScheme.surfaceContainerHighest,
                                    child: const Icon(Icons.person, size: 32.0),
                                  ),
                      ),
                      const SizedBox(height: 6.0),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              username,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                fontSize: 13.0,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                          if (verified) ...[
                            const SizedBox(width: 3.0),
                            Icon(
                              Icons.verified,
                              size: 13.0,
                              color: Theme.of(context).primaryColor,
                            ),
                          ],
                        ],
                      ),
                      if (plays > 0)
                        Text(
                          '${numberFmt.format(plays)} ' + 'plays'.i18n,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11.5,
                            color: Theme.of(context).disabledColor,
                          ),
                        ),
                    ],
                  ),
                ),
              );
            },
          ),
      ],
    );
  }

  Widget _buildFeaturedPlaylistsSection(
    BuildContext context,
    List<Playlist> playlists,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const FreezerDivider(),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
          child: Text(
            'In Playlists'.i18n,
            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 20.0),
          ),
        ),
        _SoundCloudHorizontalStrip(
          height: 222.0,
          padding: const EdgeInsets.fromLTRB(12.0, 0.0, 12.0, 8.0),
          separatorWidth: 4.0,
          itemCount: playlists.length,
          itemBuilder: (context, index) {
            final playlist = playlists[index];
            return PlaylistCardTile(
              playlist,
              onTap: () => pushPlaylist(context, playlist),
              onHold: () => MenuSheet().defaultPlaylistMenu(
                playlist,
                context: context,
              ),
            );
          },
        ),
      ],
    );
  }

  @override
  Future<List<Track>> getTracks(List<String> ids) => _api.getTracks(ids);

  @override
  Future<Album> getAlbum(String id) async {
    final album = await _api.getAlbum(id);
    try {
      final liked = await _api.getLikedPlaylistIds();
      if (liked.contains(id) ||
          (album.id != null && liked.contains(album.id))) {
        album.library = true;
      }
    } catch (_) {}
    return album;
  }

  @override
  Future<Artist> getArtist(String id) => _api.getArtist(id);

  static String _cleanPlaylistId(String id) {
    if (id.startsWith('soundcloud_')) {
      return id.substring('soundcloud_'.length);
    }
    if (id.startsWith('soundcloud:') &&
        !id.startsWith('soundcloud:system-playlists:')) {
      return id.substring('soundcloud:'.length);
    }
    return id;
  }

  @override
  Future<Playlist> getPlaylist(String id, {int limit = 100}) async {
    final cleanId = _cleanPlaylistId(id);
    final playlist = await _api.getPlaylist(
      cleanId,
      limit: limit == 100 ? null : limit,
    );
    try {
      final liked = await getFavoritePlaylistIds();
      if (liked != null &&
          (liked.contains(id) ||
              liked.contains(cleanId) ||
              (playlist.id != null && liked.contains(playlist.id)))) {
        playlist.library = true;
      }
    } catch (_) {}
    return playlist;
  }

  @override
  Future<Playlist> getFullPlaylist(String id) =>
      _api.getPlaylist(_cleanPlaylistId(id));

  @override
  Future<Lyrics> getLyrics(String trackId) async => Lyrics(
    id: trackId,
    errorMessage:
        'SoundCloud does not expose lyrics through its public web player.',
  );

  @override
  String getLyricsSearchQuery(Track track) {
    String title = track.title ?? '';
    final artistStr = track.artistString ?? '';
    return '$title $artistStr'.trim();
  }

  @override
  String getShareUrl(String type, String id) =>
      _api.permalinkFor(type, id) ?? 'https://soundcloud.com';

  @override
  Future<List<Playlist>> getUserPlaylists() =>
      _api.getLibraryPlaylists(_accountId);

  @override
  Future<List<Album>> getUserAlbums() => _api.getLibraryAlbums(_accountId);

  @override
  Future<List<Artist>> getUserArtists() => _api.getFollowedArtists(_accountId);

  @override
  Future<List<Show>> getUserShows() async => [];

  @override
  Future<List<String>?> getFavoriteTrackIds() => _api.getLikedTrackIds();

  @override
  Future<HistoryTrackPage> getHistoryTracks({String? cursor, int limit = 50}) {
    if (_api.client.oauthToken == null) {
      throw StateError('SoundCloud sign in is required');
    }
    return _api.getHistoryTracks(cursor: cursor, limit: limit);
  }

  @override
  Future<List<String>?> getFavoritePlaylistIds() async {
    final liked = await _api.getLikedPlaylistIds();
    List<String> stations;
    try {
      stations = await _api.getLikedSystemPlaylistUrns();
    } catch (_) {
      stations = [];
    }
    final owned = await _api.getLibraryPlaylists(_accountId);
    return {
      ...liked,
      ...stations,
      ...owned
          .where((playlist) => playlist.editable == true)
          .map((playlist) => playlist.id)
          .whereType<String>(),
    }.toList();
  }

  @override
  Future<void> addFavoriteTrack(String id) async {
    appLogger.info(
      '[SoundCloudPlatform] addFavoriteTrack: id=$id, accountId=$_userId, client=${_api.client.runtimeType}',
    );
    try {
      await _api.likeTrack(_accountId, id, like: true);
      invalidateFavoriteTracksCache();
      appLogger.info(
        '[SoundCloudPlatform] addFavoriteTrack completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[SoundCloudPlatform] addFavoriteTrack error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> removeFavoriteTrack(String id) async {
    appLogger.info(
      '[SoundCloudPlatform] removeFavoriteTrack: id=$id, accountId=$_userId, client=${_api.client.runtimeType}',
    );
    try {
      await _api.likeTrack(_accountId, id, like: false);
      invalidateFavoriteTracksCache();
      appLogger.info(
        '[SoundCloudPlatform] removeFavoriteTrack completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[SoundCloudPlatform] removeFavoriteTrack error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> addFavoriteAlbum(String id) async {
    appLogger.info(
      '[SoundCloudPlatform] addFavoriteAlbum: id=$id, accountId=$_userId',
    );
    try {
      await _api.likePlaylist(_accountId, id, like: true);
      appLogger.info(
        '[SoundCloudPlatform] addFavoriteAlbum completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[SoundCloudPlatform] addFavoriteAlbum error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> removeFavoriteAlbum(String id) async {
    appLogger.info(
      '[SoundCloudPlatform] removeFavoriteAlbum: id=$id, accountId=$_userId',
    );
    try {
      await _api.likePlaylist(_accountId, id, like: false);
      appLogger.info(
        '[SoundCloudPlatform] removeFavoriteAlbum completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[SoundCloudPlatform] removeFavoriteAlbum error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> addFavoriteArtist(String id) async {
    appLogger.info(
      '[SoundCloudPlatform] addFavoriteArtist: id=$id, accountId=$_userId',
    );
    try {
      await _api.followArtist(_accountId, id, follow: true);
      appLogger.info(
        '[SoundCloudPlatform] addFavoriteArtist completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[SoundCloudPlatform] addFavoriteArtist error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> removeFavoriteArtist(String id) async {
    appLogger.info(
      '[SoundCloudPlatform] removeFavoriteArtist: id=$id, accountId=$_userId',
    );
    try {
      await _api.followArtist(_accountId, id, follow: false);
      appLogger.info(
        '[SoundCloudPlatform] removeFavoriteArtist completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[SoundCloudPlatform] removeFavoriteArtist error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> dislikeTrack(String id) async =>
      _unsupported('Disliking tracks');

  @override
  Future<void> addFavoritePlaylist(String id) async {
    appLogger.info(
      '[SoundCloudPlatform] addFavoritePlaylist: id=$id, accountId=$_userId',
    );
    try {
      await _api.likePlaylist(_accountId, id, like: true);
      appLogger.info(
        '[SoundCloudPlatform] addFavoritePlaylist completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[SoundCloudPlatform] addFavoritePlaylist error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

  @override
  Future<void> removeFavoritePlaylist(String id) async {
    appLogger.info(
      '[SoundCloudPlatform] removeFavoritePlaylist: id=$id, accountId=$_userId',
    );
    try {
      await _api.likePlaylist(_accountId, id, like: false);
      appLogger.info(
        '[SoundCloudPlatform] removeFavoritePlaylist completed for id=$id',
      );
    } catch (e, st) {
      appLogger.warning(
        '[SoundCloudPlatform] removeFavoritePlaylist error for id=$id: $e',
        e,
        st,
      );
      rethrow;
    }
  }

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
  }) =>
      _api.updatePlaylist(id, title, description: description, status: status);

  @override
  Future<void> deletePlaylist(String id) => _api.deletePlaylist(id);

  @override
  Future<void> addToPlaylist(String trackId, String playlistId) async {
    await _api.editPlaylistTracks(playlistId, trackId, add: true);
    invalidatePlaylistTracksCache(playlistId);
  }

  @override
  Future<void> removeFromPlaylist(String trackId, String playlistId) async {
    await _api.editPlaylistTracks(playlistId, trackId, add: false);
    invalidatePlaylistTracksCache(playlistId);
  }

  List<HomePageItem?> _items(SearchResults results) => [
    ...?results.albums?.map(
      (album) => HomePageItem(type: HomePageItemType.ALBUM, value: album),
    ),
    ...?results.playlists?.map(
      (playlist) =>
          HomePageItem(type: HomePageItemType.PLAYLIST, value: playlist),
    ),
    ...?results.artists?.map(
      (artist) => HomePageItem(type: HomePageItemType.ARTIST, value: artist),
    ),
  ];

  HomePageSection _section(String title, List<HomePageItem?> items) =>
      HomePageSection(
        title: title,
        layout: HomePageSectionLayout.ROW,
        items: items,
      );

  @override
  Future<HomePage> getHomePage() async {
    final signedIn = _api.client.oauthToken != null;
    final sections = <HomePageSection>[];
    try {
      sections.addAll(await _api.getMixedSelectionSections());
    } catch (error) {
      appLogger.warning('SoundCloud mobile home failed', error);
    }
    if (signedIn) {
      try {
        final feed = await _api.getFeedItems(limit: 30);
        if (feed.isNotEmpty) sections.add(_section('Your stream', feed));
      } catch (error) {
        appLogger.warning('SoundCloud following feed failed', error);
      }
    }
    if (_api.client is SoundCloudMobileClient && sections.length < 3) {
      try {
        sections.addAll(await _api.getDiscoverSections());
      } catch (error) {
        appLogger.warning('SoundCloud discover feed failed', error);
      }
    }
    final recentIndex = sections.indexWhere(
      (s) => s.title?.toLowerCase() == 'recently played',
    );
    if (signedIn &&
        (recentIndex == -1 || sections[recentIndex].items.length <= 4)) {
      try {
        final recentItems = await _api.getRecentlyPlayedItems(limit: 20);
        if (recentItems.isNotEmpty) {
          final recentSection = _section('Recently played', recentItems);
          if (recentIndex != -1) {
            sections[recentIndex] = recentSection;
          } else {
            sections.insert(0, recentSection);
          }
        }
      } catch (error) {
        appLogger.warning('SoundCloud recent items failed', error);
      }
    }
    if (sections.isEmpty) {
      final results = await _api.search('new music', limit: 12);
      sections.add(_section('New on SoundCloud', _items(results)));
    }

    final genreCategories = [
      'Trending Hip-Hop & Rap',
      'Trending Electronic',
      'Trending Pop',
      'Trending Dance & EDM',
      'Trending Rock',
      'Trending R&B & Soul',
      'Trending Indie',
      'Chill & Ambient',
    ];
    int genreIndex = 0;

    Future<List<HomePageSection>> loadMoreHomeSections() async {
      final moreSections = <HomePageSection>[];
      final seen = sections.map((s) => s.title?.toLowerCase() ?? '').toSet();
      while (genreIndex < genreCategories.length && moreSections.length < 2) {
        final category = genreCategories[genreIndex++];
        if (seen.contains(category.toLowerCase())) continue;
        try {
          final results = await _api.search(category, limit: 12);
          final items = _items(results);
          if (items.isNotEmpty) {
            seen.add(category.toLowerCase());
            moreSections.add(_section(category, items));
          }
        } catch (_) {}
      }
      return moreSections;
    }

    return HomePage(
      sections: sections,
      hasMore: true,
      loadMore: loadMoreHomeSections,
    );
  }

  @override
  Widget getHomeWidget(BuildContext context) => HomePageScreen(
    key: const ValueKey('home_soundcloud'),
    loadPage: getHomePage,
    cacheKey: 'home_soundcloud',
  );

  @override
  Widget? buildPlatformHomeItem(BuildContext context, HomePageItem item) {
    if (item.isPlatformItem('smarttracklist') && item.value is SmartTrackList) {
      final stl = item.value as SmartTrackList;
      final playlist = Playlist(
        id: stl.id,
        title: stl.description ?? stl.title ?? 'Mix',
        description: stl.subtitle ?? stl.description,
        image: stl.cover,
        trackCount: stl.trackCount,
        tracks: stl.tracks,
        platformId: 'soundcloud',
      );
      return SmartTrackListTile(
        stl,
        onTap: () => pushPlaylist(context, playlist),
        onHold: () {
          final options = getExtraMenuOptions(context, playlist);
          if (options.isNotEmpty) {
            MenuSheet().show(context, options);
          } else {
            MenuSheet().defaultPlaylistMenu(playlist, context: context);
          }
        },
      );
    }
    return null;
  }

  @override
  Future<HomePage> getExplorePage() async {
    final sections = <HomePageSection>[];
    if (_api.client is SoundCloudMobileClient) {
      try {
        final discovery = await _api.getDiscoverSections();
        sections.addAll(discovery);
      } catch (error) {
        appLogger.warning('SoundCloud browse feed failed', error);
      }
    }
    if (sections.isEmpty) {
      try {
        final mixed = await _api.getMixedSelectionSections(web: true);
        sections.addAll(mixed);
      } catch (error) {
        appLogger.warning('SoundCloud web mixed selections failed', error);
      }
    }
    if (sections.length < 5) {
      try {
        final trending = await _api.search('trending', limit: 12);
        final items = _items(trending);
        if (items.isNotEmpty) {
          sections.add(_section('Trending on SoundCloud', items));
        }
      } catch (error) {
        appLogger.warning('SoundCloud explore trending failed', error);
      }
    }
    if (sections.isEmpty) {
      final results = await _api.search('trending', limit: 12);
      sections.add(_section('Trending on SoundCloud', _items(results)));
    }

    final exploreGenres = [
      'Electronic',
      'Hip-Hop & Rap',
      'Pop',
      'Dance & EDM',
      'Rock',
      'R&B & Soul',
      'Indie',
      'Chill',
    ];
    int exploreGenreIndex = 0;

    Future<List<HomePageSection>> loadMoreExploreSections() async {
      final moreSections = <HomePageSection>[];
      final seen = sections.map((s) => s.title?.toLowerCase() ?? '').toSet();
      while (exploreGenreIndex < exploreGenres.length &&
          moreSections.length < 2) {
        final genre = exploreGenres[exploreGenreIndex++];
        final title = 'Explore $genre';
        if (seen.contains(title.toLowerCase())) continue;
        try {
          final results = await _api.search('$genre music', limit: 12);
          final items = _items(results);
          if (items.isNotEmpty) {
            seen.add(title.toLowerCase());
            moreSections.add(_section(title, items));
          }
        } catch (_) {}
      }
      return moreSections;
    }

    return HomePage(
      sections: sections,
      hasMore: true,
      loadMore: loadMoreExploreSections,
    );
  }

  @override
  Widget getExploreWidget(BuildContext context) => HomePageScreen(
    key: const ValueKey('explore_soundcloud'),
    loadPage: getExplorePage,
    cacheKey: 'explore_soundcloud',
  );

  @override
  Future<HomePage> getChannel(String target) async {
    final uri = Uri.parse(target);
    final query = uri.queryParameters['q'] ?? target;
    final results = await _api.search(query, limit: 25);
    return HomePage(sections: [_section(query, _items(results))]);
  }

  @override
  Future<List<Track>> getFlow({String? type}) async {
    if (type != null && type.isNotEmpty) {
      _flowNextCursor = null;
      _seenFlowTrackIds.clear();
      _flowFallbackOffset = 0;
    }

    // 1. Try following feed with cursor pagination
    if (_flowNextCursor != null || _seenFlowTrackIds.isEmpty) {
      try {
        final page = await _api.getFeedTracksPage(
          cursor: _flowNextCursor,
          limit: 50,
        );
        _flowNextCursor = page.nextCursor;
        final newTracks = page.tracks
            .where((t) => t.id != null && _seenFlowTrackIds.add(t.id!))
            .toList();
        if (newTracks.isNotEmpty) {
          return newTracks;
        }
      } catch (error) {
        appLogger.warning('SoundCloud feed tracks flow page failed', error);
      }
    }

    // 2. Continuous fallback: related tracks based on recently played stream tracks
    final recentId = _seenFlowTrackIds.isNotEmpty
        ? _seenFlowTrackIds.last
        : null;
    if (recentId != null) {
      try {
        final related = await _api.getRelatedTracks(recentId);
        final newTracks = related
            .where((t) => t.id != null && _seenFlowTrackIds.add(t.id!))
            .toList();
        if (newTracks.isNotEmpty) {
          return newTracks;
        }
      } catch (error) {
        appLogger.warning('SoundCloud related tracks flow failed', error);
      }
    }

    // 3. Continuous fallback: trending search tracks with offset
    try {
      final results = await _api.search(
        'trending',
        limit: 25,
        offset: _flowFallbackOffset,
      );
      _flowFallbackOffset += 25;
      final tracks = (results.tracks ?? [])
          .where((t) => t.id != null && _seenFlowTrackIds.add(t.id!))
          .toList();
      if (tracks.isNotEmpty) {
        return tracks;
      }
    } catch (error) {
      appLogger.warning('SoundCloud trending fallback flow failed', error);
    }

    final fallback = await _api.search('trending', limit: 25);
    return fallback.tracks ?? [];
  }

  Future<HomePage> getChartsPage() async {
    final sections = <HomePageSection>[];
    final seenTitles = <String>{};

    void addSection(HomePageSection section) {
      final title = section.title?.trim() ?? '';
      if (title.isEmpty || section.items.isEmpty) return;
      if (seenTitles.add(title.toLowerCase())) {
        sections.add(section);
      }
    }

    // 1. Trending Tracks (try /charts first, fallback to search)
    try {
      final tracks = await _api.getCharts(
        kind: 'trending',
        genre: 'soundcloud:genres:all-music',
        limit: 50,
      );
      if (tracks.isNotEmpty) {
        addSection(
          HomePageSection(
            title: 'Top Trending Tracks',
            layout: HomePageSectionLayout.GRID_ROW,
            items: tracks
                .map(
                  (t) => HomePageItem(type: HomePageItemType.TRACK, value: t),
                )
                .toList(),
          ),
        );
      }
    } catch (error) {
      appLogger.warning('SoundCloud charts trending API failed', error);
    }

    if (!seenTitles.contains('top trending tracks')) {
      try {
        final trendingResults = await _api.search('trending', limit: 30);
        final trendingTracks = (trendingResults.tracks ?? [])
            .map((t) => HomePageItem(type: HomePageItemType.TRACK, value: t))
            .toList();
        if (trendingTracks.isNotEmpty) {
          addSection(
            HomePageSection(
              title: 'Top Trending Tracks',
              layout: HomePageSectionLayout.GRID_ROW,
              items: trendingTracks,
            ),
          );
        }
      } catch (error) {
        appLogger.warning('SoundCloud trending tracks search failed', error);
      }
    }

    // 2. Official Top 50 Playlists
    try {
      final topPlaylists = await _api.search('Top 50', limit: 20);
      final playlistItems = (topPlaylists.playlists ?? [])
          .map((p) => HomePageItem(type: HomePageItemType.PLAYLIST, value: p))
          .toList();
      if (playlistItems.isNotEmpty) {
        addSection(
          HomePageSection(title: 'Top 50 Playlists', items: playlistItems),
        );
      }
    } catch (error) {
      appLogger.warning('SoundCloud Top 50 playlists chart failed', error);
    }

    // 3. Curated genre charts and playlists from mixed-selections
    try {
      final mixed = await _api.getMixedSelectionSections(web: true);
      for (final sec in mixed) {
        addSection(sec);
      }
    } catch (error) {
      appLogger.warning('SoundCloud mixed selections chart failed', error);
    }

    // 4. Hot & New Playlists
    try {
      final hotPlaylists = await _api.search('SoundCloud Hot', limit: 15);
      final hotItems = (hotPlaylists.playlists ?? [])
          .map((p) => HomePageItem(type: HomePageItemType.PLAYLIST, value: p))
          .toList();
      if (hotItems.isNotEmpty) {
        addSection(HomePageSection(title: 'Hot & New', items: hotItems));
      }
    } catch (error) {
      appLogger.warning('SoundCloud hot playlists chart failed', error);
    }

    // 5. Top Albums
    try {
      final albumResults = await _api.search('top', limit: 20);
      final albumItems = (albumResults.albums ?? [])
          .map((a) => HomePageItem(type: HomePageItemType.ALBUM, value: a))
          .toList();
      if (albumItems.isNotEmpty) {
        addSection(HomePageSection(title: 'Top Albums', items: albumItems));
      }
    } catch (error) {
      appLogger.warning('SoundCloud top albums chart failed', error);
    }

    // 6. Top Artists
    try {
      final artistResults = await _api.search('top', limit: 20);
      final artistItems = (artistResults.artists ?? [])
          .map((a) => HomePageItem(type: HomePageItemType.ARTIST, value: a))
          .toList();
      if (artistItems.isNotEmpty) {
        addSection(HomePageSection(title: 'Top Artists', items: artistItems));
      }
    } catch (error) {
      appLogger.warning('SoundCloud top artists chart failed', error);
    }

    // Fallback if everything was empty
    if (sections.isEmpty) {
      final results = await _api.search('trending', limit: 25);
      final items = _items(results);
      if (items.isNotEmpty) {
        addSection(
          HomePageSection(title: 'Trending on SoundCloud', items: items),
        );
      }
    }

    return HomePage(sections: sections);
  }

  @override
  Future<SmartTrackList> getSmartTrackList(String id) async {
    final playlist = await getPlaylist(id);
    return SmartTrackList(
      id: id,
      title: '',
      subtitle: playlist.description ?? playlist.title,
      description: playlist.description,
      cover: playlist.image,
      trackCount: playlist.trackCount,
      tracks: playlist.tracks,
      platformId: 'soundcloud',
    );
  }

  @override
  Future<List<Track>> getSmartRadio(String artistId) async {
    try {
      final cleanId = artistId.startsWith('soundcloud:')
          ? artistId.split(':').last
          : artistId;
      final stationUrn = 'soundcloud:system-playlists:artist-stations:$cleanId';
      final tracks = await getPlaylistTracks(stationUrn, 0, nb: 50);
      if (tracks.isNotEmpty) return tracks;
    } catch (e) {
      appLogger.warning('Failed to load artist station for $artistId: $e');
    }
    try {
      final top = await getArtistTopTracks(artistId);
      if (top.isNotEmpty) {
        final related = await _api.getRelatedTracks(top.first.id ?? '');
        return [top.first, ...related.where((t) => t.id != top.first.id)];
      }
    } catch (_) {}
    return [];
  }

  @override
  List<ArtistPageSection> buildArtistPageSections(
    BuildContext? context,
    Artist artist,
  ) {
    if (artist.platformId != platformId || artist.id == null) {
      return const [];
    }
    final sections = <ArtistPageSection>[];

    // Playlists section
    sections.add(
      ArtistPageSection(
        position: ArtistPageSectionPosition.afterAlbums,
        title: 'Playlists'.i18n,
        getCachedItems: () => artist.playlists,
        loadItems: (limit) async {
          if (artist.playlists.isNotEmpty &&
              (limit == null || artist.playlists.length >= limit)) {
            return limit != null
                ? artist.playlists.take(limit).toList()
                : artist.playlists;
          }
          final loaded = await _api.getArtistPlaylists(
            artist.id!,
            limit: limit ?? 50,
          );
          artist.playlists = loaded;
          return loaded;
        },
        itemBuilder: (context, item, items) {
          final playlist = item as Playlist;
          return PlaylistTile(
            playlist,
            onTap: () => pushPlaylist(context, playlist),
          );
        },
      ),
    );

    // Similar artists / Fans also like section
    sections.add(
      ArtistPageSection(
        position: ArtistPageSectionPosition.end,
        title: 'Similar artists'.i18n,
        getCachedItems: () => artist.similarArtists,
        loadItems: (limit) async {
          if (artist.similarArtists.isNotEmpty &&
              (limit == null || artist.similarArtists.length >= limit)) {
            return limit != null
                ? artist.similarArtists.take(limit).toList()
                : artist.similarArtists;
          }
          final loaded = await _api.getSimilarArtists(
            artist.id!,
            limit: limit ?? 30,
          );
          artist.similarArtists = loaded;
          return loaded;
        },
        itemBuilder: (context, item, items) {
          final similar = item as Artist;
          return ArtistHorizontalTile(
            similar,
            onTap: () => pushArtist(context, similar),
          );
        },
      ),
    );

    return sections;
  }

  @override
  Future<List<Track>> getLibraryShuffle({int start = 0}) async {
    final tracks = await _api.getAllLikedTracks(_accountId);
    tracks.shuffle();
    return tracks.skip(start).toList();
  }

  @override
  Future<List<Track>> getMix(String trackId) => _api.getRelatedTracks(trackId);

  @override
  Future<List<ShowEpisode>> getShowEpisodes(String showId) async => [];

  @override
  Future<PaginatedShowEpisodeList> getShowEpisodesPage(
    String showId, {
    int start = 0,
    int limit = 50,
  }) async => PaginatedShowEpisodeList(episodes: [], hasMore: false);

  @override
  Future<bool> isFavoriteShow(String id) async => false;

  @override
  Future<void> addFavoriteShow(String id) async =>
      _unsupported('Following shows');

  @override
  Future<void> removeFavoriteShow(String id) async =>
      _unsupported('Unfollowing shows');

  @override
  StreamProvider getStreamProvider() => SoundCloudStreamProvider(
    _api,
    ensureAuthenticated: () async {
      await isLoggedIn();
    },
  );

  @override
  List<DownloadQualityOption> get availableDownloadQualities => const [
    DownloadQualityOption(
      app_settings.AudioQuality.MP3_128,
      'SoundCloud standard quality',
    ),
  ];

  @override
  Future<PlatformDownloadMetadata> getDownloadMetadata(String trackId) async {
    final track = await getTrack(trackId);
    final details = track.playbackDetails;
    return PlatformDownloadMetadata.fromTrack(
      track,
      genre:
          details != null &&
              details.length > 1 &&
              details[1].toString().isNotEmpty
          ? details[1].toString()
          : null,
      label:
          details != null &&
              details.length > 2 &&
              details[2].toString().isNotEmpty
          ? details[2].toString()
          : null,
      mimeType: 'audio/mpeg',
      format: 'MP3',
      fileExtension: 'mp3',
    );
  }

  @override
  Future<PlatformLinkResponse?> parseLink(String url) async {
    final result = await _api.parseLink(url);
    if (result == null) return null;
    final type = switch (result.type) {
      PlatformLinkDataType.track => PlatformLinkType.track,
      PlatformLinkDataType.album => PlatformLinkType.album,
      PlatformLinkDataType.artist => PlatformLinkType.artist,
      PlatformLinkDataType.playlist => PlatformLinkType.playlist,
    };
    return PlatformLinkResponse(
      type: type,
      id: result.id,
      platformId: platformId,
    );
  }

  @override
  Future<void> logListen(
    String trackId,
    QueueSource? queue, {
    ListenLogDetails? details,
  }) async {
    if ((details?.listenDuration ?? Duration.zero) <
        const Duration(seconds: 10)) {
      return;
    }
    if (_api.client.oauthToken?.isNotEmpty != true) return;
    final session =
        details?.streamId ??
        (details?.timestamp == null
            ? null
            : '$trackId:${details!.timestamp!.microsecondsSinceEpoch}');
    if (session != null && !_loggedListenSessions.add(session)) return;
    String? contextUrn;
    String? playbackContextUrn;
    var claimedPlaylistContext = false;
    if (queue?.id != null && queue!.id!.isNotEmpty) {
      if (queue.source == 'playlist_page' || queue.source == 'album_page') {
        var id = queue.id!;
        while (id.startsWith('soundcloud:soundcloud:')) {
          id = id.substring('soundcloud:'.length);
        }
        playbackContextUrn =
            id.startsWith('soundcloud:playlists:') ||
                id.startsWith('soundcloud:system-playlists:')
            ? id
            : id.startsWith('system-playlists:')
            ? 'soundcloud:$id'
            : 'soundcloud:playlists:${id.startsWith('soundcloud:') ? id.substring('soundcloud:'.length) : id}';
        if (_reportedPlaylistContexts[queue] != true) {
          contextUrn = playbackContextUrn;
        }
      }
      if (contextUrn != null) {
        _reportedPlaylistContexts[queue] = true;
        claimedPlaylistContext = true;
      }
    }
    try {
      await _api.logListen(
        trackId,
        contextUrn: contextUrn,
        playbackContextUrn: playbackContextUrn,
        details: details,
      );
      while (_loggedListenSessions.length > 200) {
        _loggedListenSessions.remove(_loggedListenSessions.first);
      }
    } catch (_) {
      if (session != null) _loggedListenSessions.remove(session);
      if (claimedPlaylistContext) _reportedPlaylistContexts[queue!] = false;
      rethrow;
    }
  }

  @override
  Future<List<Track>> getArtistTopTracks(String artistId) async {
    final cleanId = artistId.startsWith('soundcloud:')
        ? artistId.split(':').last
        : artistId;
    return _api.getArtistTopTracks(cleanId, limit: 50);
  }

  @override
  Future<List<Album>> getDiscographyPage(
    String artistId, {
    int start = 0,
    int nb = 50,
  }) => _api.getDiscography(artistId, offset: start, limit: nb);

  @override
  Future<List<Track>> getPlaylistTracks(String id, int start, {int nb = 100}) =>
      _api.getPlaylistTracks(_cleanPlaylistId(id), offset: start, limit: nb);

  static const List<ChoicePlatformOption> soundCloudLanguages = [
    ChoicePlatformOption(value: 'en', label: 'English'),
    ChoicePlatformOption(value: 'de', label: 'Deutsch'),
    ChoicePlatformOption(value: 'es', label: 'Español'),
    ChoicePlatformOption(value: 'fr', label: 'Français'),
    ChoicePlatformOption(value: 'it', label: 'Italiano'),
    ChoicePlatformOption(value: 'nl', label: 'Nederlands'),
    ChoicePlatformOption(value: 'pl', label: 'Polski'),
    ChoicePlatformOption(value: 'pt', label: 'Português'),
    ChoicePlatformOption(value: 'sv', label: 'Svenska'),
  ];

  String get _currentLanguage {
    try {
      final cfg = app_settings.settings.platformConfigs['soundcloud'];
      return (cfg is Map ? cfg['language'] as String? : null) ?? 'en';
    } catch (_) {
      return 'en';
    }
  }

  void _applyLanguage(String lang) {
    _api.client.language = lang;
  }

  static String _languageLabel(String code) {
    for (final opt in soundCloudLanguages) {
      if (opt.value == code) return opt.label;
    }
    return code;
  }

  @override
  List<PlatformSetting> get settings => [
    ChoicePlatformSetting(
      id: 'soundcloud_language',
      title: 'Content language'.i18n,
      description:
          'Not app language, used in headers. Now'.i18n +
          ': ${_languageLabel(_currentLanguage)}',
      icon: Icons.language,
      currentValue: _currentLanguage,
      options: soundCloudLanguages,
      onChanged: (value) async {
        final cfg = app_settings.settings.platformConfigs['soundcloud'];
        final map = cfg is Map
            ? Map<String, dynamic>.from(cfg)
            : <String, dynamic>{};
        map['language'] = value;
        app_settings.settings.platformConfigs['soundcloud'] = map;
        _applyLanguage(value);
        await app_settings.settings.save();
      },
    ),
    ActionPlatformSetting(
      id: 'soundcloud_copy_access_token',
      title: 'Copy access token'.i18n,
      description:
          'Copy the SoundCloud access token for use on another device.'.i18n,
      icon: Icons.copy,
      currentValueDisplay: '',
      onAction: (context) async {
        final config = app_settings.settings.platformConfigs['soundcloud'];
        String? token = config is Map ? config['oauth_token'] as String? : null;
        if (token == null ||
            token.isEmpty ||
            config is! Map ||
            (config['auth_type'] != 'mobile' &&
                config['refresh_token'] is! String)) {
          await Fluttertoast.showToast(
            msg: 'No SoundCloud access token saved'.i18n,
          );
          return;
        }
        final expiresAt = DateTime.tryParse(
          config['expires_at']?.toString() ?? '',
        );
        if (expiresAt != null &&
            !expiresAt.isAfter(
              DateTime.now().toUtc().add(const Duration(minutes: 2)),
            )) {
          _api.client.oauthToken = token;
          token = await _refreshAuthentication(token);
        }
        if (token == null || token.isEmpty) {
          await Fluttertoast.showToast(
            msg: 'Could not refresh SoundCloud access token'.i18n,
          );
          return;
        }
        await Clipboard.setData(ClipboardData(text: token));
        await Fluttertoast.showToast(
          msg: 'SoundCloud access token copied'.i18n,
        );
      },
    ),
    ActionPlatformSetting(
      id: 'soundcloud_copy_refresh_token',
      title: 'Copy refresh token'.i18n,
      description:
          'Copy the SoundCloud mobile refresh token for use on another device.'
              .i18n,
      icon: Icons.copy,
      currentValueDisplay: '',
      onAction: (context) async {
        final config = app_settings.settings.platformConfigs['soundcloud'];
        final token = config is Map ? config['refresh_token'] as String? : null;
        if (token == null || token.isEmpty) {
          await Fluttertoast.showToast(
            msg: 'No SoundCloud refresh token saved'.i18n,
          );
          return;
        }
        await Clipboard.setData(ClipboardData(text: token));
        await Fluttertoast.showToast(
          msg: 'SoundCloud refresh token copied'.i18n,
        );
      },
    ),
  ];

  @override
  List<QuickAccessItem> get searchQuickAccessItems => [
    QuickAccessItem(
      title: 'Stream'.i18n,
      icon: const Icon(Typicons.waves, color: Colors.white),
      color: const Color(0xffff5500),
      onTap: (context) async {
        await GetIt.I<AudioPlayerHandler>().playFromSmartTrackList(
          SmartTrackList(
            id: 'flow',
            title: 'Stream'.i18n,
            platformId: 'soundcloud',
          ),
        );
      },
    ),
    QuickAccessItem(
      title: 'Mixes'.i18n,
      icon: const Icon(Icons.queue_music, color: Colors.white),
      color: const Color(0xff7c42bb),
      onTap: (context) {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (context) => Scaffold(
              appBar: FreezerAppBar('Mixes'.i18n),
              body: HomePageScreen(
                loadPage: () async {
                  final sections = <HomePageSection>[];
                  if (_api.client is SoundCloudMobileClient) {
                    try {
                      final discovery = await _api.getDiscoverSections();
                      final mixSections = discovery.where((s) {
                        final t = s.title?.toLowerCase() ?? '';
                        return t.contains('mix') ||
                            t.contains('upload') ||
                            t.contains('weekly') ||
                            t.contains('for you');
                      }).toList();
                      sections.addAll(mixSections);
                    } catch (error) {
                      appLogger.warning(
                        'SoundCloud mixes discovery failed',
                        error,
                      );
                    }
                  }
                  try {
                    final webSections = await _api.getMixedSelectionSections();
                    final mixSections = webSections.where((s) {
                      final t = s.title?.toLowerCase() ?? '';
                      return t.contains('mix') ||
                          t.contains('upload') ||
                          t.contains('weekly') ||
                          t.contains('for you');
                    }).toList();
                    sections.addAll(mixSections);
                  } catch (error) {
                    appLogger.warning(
                      'SoundCloud mixes web selections failed',
                      error,
                    );
                  }
                  if (sections.isEmpty) {
                    final results = await _api.search('mix', limit: 25);
                    final items = _items(results);
                    if (items.isNotEmpty) {
                      sections.add(_section('SoundCloud Mixes', items));
                    }
                  }
                  return HomePage(sections: sections);
                },
              ),
            ),
          ),
        );
      },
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
              body: HomePageScreen(loadPage: getChartsPage),
            ),
          ),
        );
      },
    ),
  ];
}

class _SoundCloudHorizontalStrip extends StatefulWidget {
  final double height;
  final EdgeInsetsGeometry padding;
  final double separatorWidth;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  const _SoundCloudHorizontalStrip({
    required this.height,
    required this.padding,
    required this.separatorWidth,
    required this.itemCount,
    required this.itemBuilder,
  });

  @override
  State<_SoundCloudHorizontalStrip> createState() =>
      _SoundCloudHorizontalStripState();
}

class _SoundCloudHorizontalStripState
    extends State<_SoundCloudHorizontalStrip> {
  final ScrollController _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: widget.height,
      child: ScrollConfiguration(
        behavior: ScrollConfiguration.of(context).copyWith(
          dragDevices: const {
            PointerDeviceKind.touch,
            PointerDeviceKind.mouse,
            PointerDeviceKind.trackpad,
            PointerDeviceKind.stylus,
          },
        ),
        child: Scrollbar(
          controller: _controller,
          interactive: true,
          child: SilkyListView.separated(
            silkyConfig: silkyHorizontalScrollConfig,
            controller: _controller,
            scrollDirection: Axis.horizontal,
            padding: widget.padding,
            itemCount: widget.itemCount,
            separatorBuilder: (_, _) => SizedBox(width: widget.separatorWidth),
            itemBuilder: widget.itemBuilder,
          ),
        ),
      ),
    );
  }
}

class _SoundCloudCommentsSection extends StatefulWidget {
  final String trackId;
  final List<Map<String, dynamic>> initialComments;
  final int? totalCount;
  final String? initialNextCursor;
  final Future<SoundCloudCommentsPage> Function(String cursor) onLoadMore;

  const _SoundCloudCommentsSection({
    required this.trackId,
    required this.initialComments,
    this.totalCount,
    this.initialNextCursor,
    required this.onLoadMore,
  });

  @override
  State<_SoundCloudCommentsSection> createState() =>
      _SoundCloudCommentsSectionState();
}

class _CommentThread {
  final Map<String, dynamic> comment;
  final List<Map<String, dynamic>> replies;

  _CommentThread(this.comment, this.replies);
}

class _SoundCloudCommentsSectionState
    extends State<_SoundCloudCommentsSection> {
  static const int _initialVisibleThreads = 15;
  static const int _pageVisibleStep = 25;

  late final List<Map<String, dynamic>> _comments;
  final Set<String> _seenKeys = <String>{};
  final Set<String> _expandedReplyIds = <String>{};
  String? _nextCursor;
  bool _loadingMore = false;
  int _visibleThreadLimit = _initialVisibleThreads;

  @override
  void initState() {
    super.initState();
    _comments = <Map<String, dynamic>>[];
    _appendUnique(widget.initialComments);
    _nextCursor = widget.initialNextCursor;
  }

  void _appendUnique(List<Map<String, dynamic>> incoming) {
    for (final c in incoming) {
      final key =
          (c['id']?.toString().isNotEmpty == true
                  ? c['id'].toString()
                  : c['urn']?.toString()) ??
              '${c['userId']}:${c['trackTimeMs']}:${c['body']}';
      if (_seenKeys.add(key)) {
        _comments.add(c);
      }
    }
  }

  static DateTime? _parseCommentDate(dynamic raw, {int? epochMs}) {
    if (epochMs != null && epochMs > 0) {
      return DateTime.fromMillisecondsSinceEpoch(epochMs, isUtc: true);
    }
    final str = raw?.toString().trim();
    if (str == null || str.isEmpty) return null;
    final normalized = str.replaceFirstMapped(
      RegExp(r'^(\d{4})/(\d{2})/(\d{2}) (\d{2}:\d{2}:\d{2}) ([+-]\d{4})$'),
      (m) => '${m[1]}-${m[2]}-${m[3]}T${m[4]}${m[5]}',
    );
    return DateTime.tryParse(normalized);
  }

  List<_CommentThread> _buildThreads() {
    final byId = <String, _CommentThread>{};
    final topLevel = <_CommentThread>[];
    final pendingReplies = <Map<String, dynamic>>[];

    for (final c in _comments) {
      final parentId = c['parentId']?.toString();
      if (parentId != null && parentId.isNotEmpty) {
        pendingReplies.add(c);
        continue;
      }

      // SoundCloud's /comments?threaded=1 endpoint does not emit a parent_id;
      // instead it orders top-level comments newest-first and immediately
      // follows each parent with its replies sharing the exact same millisecond
      // `timestamp` (`trackTimeMs`) in ascending `created_at` order.
      if (topLevel.isNotEmpty) {
        final prev = topLevel.last;
        final prevTime = (prev.comment['trackTimeMs'] as num?)?.toInt();
        final currTime = (c['trackTimeMs'] as num?)?.toInt();
        if (prevTime != null &&
            currTime != null &&
            prevTime > 0 &&
            prevTime == currTime) {
          final prevDate = _parseCommentDate(
            prev.comment['createdAt'],
            epochMs: (prev.comment['createdAtMs'] as num?)?.toInt(),
          );
          final currDate = _parseCommentDate(
            c['createdAt'],
            epochMs: (c['createdAtMs'] as num?)?.toInt(),
          );
          if (prevDate == null ||
              currDate == null ||
              !currDate.isBefore(prevDate)) {
            prev.replies.add(c);
            continue;
          }
        }
      }

      final nested = <Map<String, dynamic>>[];
      final rawReplies = c['replies'];
      if (rawReplies is List) {
        nested.addAll(rawReplies.whereType<Map<String, dynamic>>());
      }
      final thread = _CommentThread(c, nested);
      topLevel.add(thread);
      final id = c['id']?.toString() ?? '';
      if (id.isNotEmpty) byId[id] = thread;
    }

    for (final reply in pendingReplies) {
      final parentId = reply['parentId']?.toString() ?? '';
      final parent = byId[parentId];
      if (parent != null) {
        parent.replies.add(reply);
      } else {
        // Parent wasn't on an earlier page; render as its own entry so it isn't lost.
        topLevel.add(_CommentThread(reply, <Map<String, dynamic>>[]));
      }
    }

    return topLevel;
  }

  Future<void> _loadMoreIfNeeded() async {
    final threads = _buildThreads();
    if (_visibleThreadLimit < threads.length) {
      setState(() {
        _visibleThreadLimit = (_visibleThreadLimit + _pageVisibleStep).clamp(
          0,
          threads.length,
        );
      });
      return;
    }
    if (_loadingMore || _nextCursor == null || _nextCursor!.isEmpty) return;
    setState(() => _loadingMore = true);
    try {
      final page = await widget.onLoadMore(_nextCursor!);
      if (!mounted) return;
      setState(() {
        _appendUnique(page.comments);
        _nextCursor =
            page.nextCursor != null &&
                    page.nextCursor!.isNotEmpty &&
                    page.nextCursor != _nextCursor
                ? page.nextCursor
                : null;
        _visibleThreadLimit += _pageVisibleStep;
        _loadingMore = false;
      });
    } catch (_) {
      if (mounted) {
        setState(() => _loadingMore = false);
      }
    }
  }

  static String _formatTimestamp(int ms) {
    final totalSeconds = (ms / 1000).floor().clamp(0, 86400);
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;
    return '$minutes:${seconds.toString().padLeft(2, '0')}';
  }

  static String? _formatCommentDate(dynamic raw, {int? epochMs}) {
    final dt = _parseCommentDate(raw, epochMs: epochMs)?.toLocal();
    if (dt == null) return null;
    final diff = DateTime.now().difference(dt);
    if (diff.inMinutes < 1) return 'Just now'.i18n;
    if (diff.inHours < 1) return '${diff.inMinutes}m ago';
    if (diff.inDays < 1) return '${diff.inHours}h ago';
    if (diff.inDays < 30) return '${diff.inDays}d ago';
    return DateFormat.yMMMd().format(dt);
  }

  Widget _buildCommentRow(
    BuildContext context,
    Map<String, dynamic> comment, {
    bool isReply = false,
  }) {
    final primary = Theme.of(context).primaryColor;
    final mutedColor = Theme.of(
      context,
    ).colorScheme.onSurface.withValues(alpha: 0.65);
    final body = comment['body']?.toString() ?? '';
    final trackTimeMs = (comment['trackTimeMs'] as num?)?.toInt();
    final avatarUrl = comment['avatarUrl']?.toString();
    final userId = comment['userId']?.toString();
    final username = comment['username']?.toString();
    final verified = comment['verified'] == true;
    final dateLabel = _formatCommentDate(
      comment['createdAt'],
      epochMs: (comment['createdAtMs'] as num?)?.toInt(),
    );
    final likeCount = (comment['likeCount'] as num?)?.toInt() ?? 0;
    final creatorLiked = comment['creatorLiked'] == true;
    final avatarSize = isReply ? 26.0 : 34.0;

    void openProfile() {
      if (userId == null || userId.isEmpty) return;
      pushArtist(
        context,
        Artist(
          id: userId,
          name: username ?? '',
          picture: avatarUrl != null && avatarUrl.isNotEmpty
              ? ImageDetails(fullUrl: avatarUrl, thumbUrl: avatarUrl)
              : null,
          platformId: 'soundcloud',
        ),
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        GestureDetector(
          onTap: userId != null && userId.isNotEmpty ? openProfile : null,
          child: ClipOval(
            child:
                avatarUrl != null && avatarUrl.isNotEmpty
                    ? CachedImage(
                        url: avatarUrl,
                        width: avatarSize,
                        height: avatarSize,
                      )
                    : Container(
                        width: avatarSize,
                        height: avatarSize,
                        color: Theme.of(
                          context,
                        ).colorScheme.surfaceContainerHighest,
                        child: Icon(
                          Icons.person,
                          size: isReply ? 14.0 : 18.0,
                        ),
                      ),
          ),
        ),
        const SizedBox(width: 10.0),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: 6.0,
                runSpacing: 2.0,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (username != null && username.isNotEmpty)
                    GestureDetector(
                      onTap: userId != null && userId.isNotEmpty
                          ? openProfile
                          : null,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            username,
                            style: TextStyle(
                              fontSize: isReply ? 12.5 : 13.0,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          if (verified) ...[
                            const SizedBox(width: 3.0),
                            Icon(Icons.verified, size: 13.0, color: primary),
                          ],
                        ],
                      ),
                    ),
                  if (!isReply && trackTimeMs != null && trackTimeMs >= 0)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6.0,
                        vertical: 1.5,
                      ),
                      decoration: BoxDecoration(
                        color: primary.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(4.0),
                      ),
                      child: Text(
                        _formatTimestamp(trackTimeMs),
                        style: TextStyle(
                          fontSize: 11.0,
                          fontWeight: FontWeight.w600,
                          color: primary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  if (dateLabel != null)
                    Text(
                      dateLabel,
                      style: TextStyle(fontSize: 11.5, color: mutedColor),
                    ),
                ],
              ),
              const SizedBox(height: 3.0),
              Text(
                body,
                style: TextStyle(
                  fontSize: isReply ? 13.5 : 14.0,
                  height: 1.35,
                  color: Theme.of(context).textTheme.bodyMedium?.color,
                ),
              ),
              if (likeCount > 0 || creatorLiked)
                Padding(
                  padding: const EdgeInsets.only(top: 4.0),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (likeCount > 0) ...[
                        Icon(
                          Icons.favorite,
                          size: 13.0,
                          color: creatorLiked ? primary : mutedColor,
                        ),
                        const SizedBox(width: 4.0),
                        Text(
                          NumberFormat.compact().format(likeCount),
                          style: TextStyle(
                            fontSize: 11.5,
                            color: mutedColor,
                          ),
                        ),
                      ],
                      if (creatorLiked) ...[
                        if (likeCount > 0) const SizedBox(width: 8.0),
                        Text(
                          'Liked by artist'.i18n,
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            color: primary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final threads = _buildThreads();
    final visibleThreads = threads.take(_visibleThreadLimit).toList();
    final hasMoreLocal = _visibleThreadLimit < threads.length;
    final hasMoreRemote = _nextCursor != null && _nextCursor!.isNotEmpty;
    final hasMore = hasMoreLocal || hasMoreRemote;

    final displayTotal = (widget.totalCount != null &&
            widget.totalCount! > _comments.length)
        ? widget.totalCount!
        : _comments.length;
    final formattedTotal = NumberFormat.decimalPattern().format(displayTotal);
    final mutedColor = Theme.of(
      context,
    ).colorScheme.onSurface.withValues(alpha: 0.65);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const FreezerDivider(),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
          child: Row(
            children: [
              Text(
                'Comments'.i18n,
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: 20.0,
                ),
              ),
              const SizedBox(width: 8.0),
              Text(
                '($formattedTotal)',
                style: TextStyle(fontSize: 15.0, color: mutedColor),
              ),
            ],
          ),
        ),
        ...visibleThreads.map((thread) {
          final threadId =
              thread.comment['id']?.toString() ??
              thread.comment['urn']?.toString() ??
              '';
          final replies = thread.replies;
          final repliesExpanded =
              replies.length <= 2 || _expandedReplyIds.contains(threadId);
          final shownReplies =
              repliesExpanded ? replies : replies.take(2).toList();

          return Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: 16.0,
              vertical: 6.0,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildCommentRow(context, thread.comment),
                if (replies.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(left: 24.0, top: 6.0),
                    child: Container(
                      decoration: BoxDecoration(
                        border: Border(
                          left: BorderSide(
                            color: Theme.of(
                              context,
                            ).colorScheme.onSurface.withValues(alpha: 0.16),
                            width: 2.0,
                          ),
                        ),
                      ),
                      padding: const EdgeInsets.only(left: 12.0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          for (final reply in shownReplies)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                vertical: 4.0,
                              ),
                              child: _buildCommentRow(
                                context,
                                reply,
                                isReply: true,
                              ),
                            ),
                          if (replies.length > 2)
                            TextButton(
                              style: TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4.0,
                                  vertical: 2.0,
                                ),
                                minimumSize: Size.zero,
                                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              ),
                              onPressed: () {
                                setState(() {
                                  if (_expandedReplyIds.contains(threadId)) {
                                    _expandedReplyIds.remove(threadId);
                                  } else {
                                    _expandedReplyIds.add(threadId);
                                  }
                                });
                              },
                              child: Text(
                                repliesExpanded
                                    ? 'Hide replies'.i18n
                                    : 'View ${replies.length - 2} more replies',
                                style: const TextStyle(fontSize: 12.5),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          );
        }),
        if (hasMore)
          VisibilityDetector(
            key: ValueKey(
              'sc-comments-loader-${widget.trackId}-${_comments.length}-$_visibleThreadLimit',
            ),
            onVisibilityChanged: (info) {
              if (info.visibleFraction > 0 && !_loadingMore) {
                _loadMoreIfNeeded();
              }
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: 16.0,
                vertical: 12.0,
              ),
              child: Center(
                child: _loadingMore
                    ? SizedBox(
                        width: 22.0,
                        height: 22.0,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.2,
                          color: Theme.of(context).primaryColor,
                        ),
                      )
                    : TextButton(
                        onPressed: _loadMoreIfNeeded,
                        child: Text('Load more comments'.i18n),
                      ),
              ),
            ),
          ),
      ],
    );
  }
}
