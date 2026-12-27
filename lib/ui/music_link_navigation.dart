import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';

import '../api/cache.dart';
import '../api/definitions.dart';
import '../platform/music_platform.dart';
import '../platform/platform_manager.dart';
import '../platform/platform_registry.dart';
import '../service/audio_service.dart';
import '../service/club_service.dart';
import '../settings.dart';
import '../translations.i18n.dart';
import '../router/app_router.dart';
import '../utils/single_instance.dart';

/// Resolves a pasted or external music link through the registered platforms
/// and opens the matching item in the app.
Future<void> openScreenByURL(String url) async {
  // Handle Discord "Launch Game" protocol (`discord-882672432144592957://...`):
  // focus the desktop window and open the Club creation dialog.
  final lowerUrl = url.trim().toLowerCase();
  if (lowerUrl.startsWith('discord-882672432144592957:')) {
    SingleInstanceService.focusMainWindow();
    appRouter.go('/club?create=${DateTime.now().millisecondsSinceEpoch}');
    return;
  }

  // Handle Listen Together / Club invite links (`saturn://club/...`,
  // `https://<connect>/club/<CODE>`, or Discord join secret `<server>|<CODE>`).
  final clubInvite = ClubInviteTarget.parse(url);
  if (clubInvite != null &&
      (url.startsWith('saturn://club/') ||
          url.contains('/club/') ||
          url.contains('|'))) {
    SingleInstanceService.focusMainWindow();
    ClubService.instance.setPendingInvite(clubInvite);
    final params = <String, String>{
      't': DateTime.now().millisecondsSinceEpoch.toString(),
    };
    final srv = clubInvite.serverUrl;
    if (srv != null && srv.isNotEmpty) {
      params['server'] = srv;
    }
    final pw = clubInvite.password;
    if (pw != null && pw.isNotEmpty) {
      params['pw'] = pw;
    }
    final uri = Uri(path: '/club/${clubInvite.code}', queryParameters: params);
    appRouter.go(uri.toString());
    return;
  }

  final active = PlatformManager.instance.active;
  final response = await PlatformRegistry.instance.parseMusicLink(
    url,
    preferredPlatformId: active.platformId,
  );
  if (response == null) return;

  final context = appRouter.routerDelegate.navigatorKey.currentContext;
  if (context == null) return;

  final platform = PlatformRegistry.instance.get(response.platformId);
  if (platform == null) return;
  if (PlatformManager.instance.activePlatformId != platform.platformId) {
    PlatformManager.instance.switchPlatform(platform.platformId);
    settings.activePlatformId = platform.platformId;
    await settings.save();
  }

  switch (response.type) {
    case PlatformLinkType.track:
      final track = await platform.getTrack(response.id);
      cache.addToSearchHistory(track);
      if (platform.capabilities.supportsTrackPage && context.mounted) {
        context.push(
          trackRoutePath(
            track.id ?? response.id,
            platformId: platform.platformId,
          ),
          extra: track,
        );
      } else {
        await GetIt.I<AudioPlayerHandler>().playFromTrackList(
          [track],
          track.id ?? response.id,
          QueueSource(id: response.id, text: 'Link'.i18n, source: 'search_link'),
        );
      }
      break;
    case PlatformLinkType.album:
      final album = await platform.getAlbum(response.id);
      if (context.mounted) {
        context.push(
          albumRoutePath(
            album.id ?? response.id,
            platformId: platform.platformId,
          ),
          extra: album,
        );
      }
      break;
    case PlatformLinkType.artist:
      final artist = await platform.getArtist(response.id);
      if (context.mounted) {
        context.push(
          artistRoutePath(
            artist.id ?? response.id,
            platformId: platform.platformId,
          ),
          extra: artist,
        );
      }
      break;
    case PlatformLinkType.playlist:
      final playlist = await platform.getPlaylist(response.id);
      if (context.mounted) {
        context.push(
          playlistRoutePath(
            playlist.id ?? response.id,
            platformId: platform.platformId,
          ),
          extra: playlist,
        );
      }
      break;
  }
}
