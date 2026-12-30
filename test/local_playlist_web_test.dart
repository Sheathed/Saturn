import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:saturn/api/definitions.dart';
import 'package:saturn/api/local_playlist_manager.dart';
import 'package:saturn/settings.dart';

void main() {
  setUpAll(() {
    settings = Settings();
  });

  group('LocalPlaylistManager web storage', () {
    test('persists create, update, track edits, and delete across reloads', () async {
      final storage = <String, String>{};
      final manager = LocalPlaylistManager();
      await manager.initWeb(
        readState: (key) => storage[key],
        writeState: (key, value) async => storage[key] = value,
      );

      final created = await manager.createPlaylist(
        title: 'Road Trip',
        description: 'Web playlist',
        trackIds: const ['deezer:101'],
      );
      expect(storage['local_playlists'], isNotNull);

      await manager.addTracksToPlaylist(created.id, [
        'deezer:101',
        'soundcloud:202',
      ]);
      final fetched = await manager.getPlaylist('local_${created.id}');
      expect(fetched, isNotNull);
      expect(fetched!.trackIds, ['deezer:101', 'soundcloud:202']);

      // Reload a fresh manager from the persisted state blob.
      final reloaded = LocalPlaylistManager();
      await reloaded.initWeb(
        readState: (key) => storage[key],
        writeState: (key, value) async => storage[key] = value,
      );
      final all = await reloaded.getAllPlaylists();
      expect(all.length, 1);
      expect(all.first.title, 'Road Trip');
      expect(all.first.trackIds, ['deezer:101', 'soundcloud:202']);

      await reloaded.removeTrackFromPlaylist(created.id, 'deezer:101');
      final afterRemove = await reloaded.getPlaylist(created.id);
      expect(afterRemove!.trackIds, ['soundcloud:202']);

      await reloaded.updatePlaylist(
        afterRemove.copyWith(title: 'Road Trip 2'),
        notifyConnect: false,
      );
      expect((await reloaded.getPlaylist(created.id))!.title, 'Road Trip 2');

      await reloaded.deletePlaylist(created.id);
      expect(await reloaded.getAllPlaylists(), isEmpty);
    });

    test('upserts synced playlists by timestamp and imports JSON bytes', () async {
      final storage = <String, String>{};
      final manager = LocalPlaylistManager();
      await manager.initWeb(
        readState: (key) => storage[key],
        writeState: (key, value) async => storage[key] = value,
      );

      final t1 = DateTime.utc(2026, 12, 16, 10, 0);
      final t2 = DateTime.utc(2026, 12, 16, 11, 0);

      final inserted = await manager.upsertSyncedPlaylist(
        LocalPlaylist(
          id: 'sync_1',
          title: 'Synced v1',
          trackIds: ['deezer:1'],
          createdAt: t1,
          updatedAt: t1,
        ),
      );
      expect(inserted, isTrue);

      // Older or equal timestamp should be ignored.
      final stale = await manager.upsertSyncedPlaylist(
        LocalPlaylist(
          id: 'sync_1',
          title: 'Stale',
          trackIds: [],
          createdAt: t1,
          updatedAt: t1,
        ),
      );
      expect(stale, isFalse);

      // Newer timestamp updates existing playlist.
      final updated = await manager.upsertSyncedPlaylist(
        LocalPlaylist(
          id: 'sync_1',
          title: 'Synced v2',
          trackIds: ['deezer:1', 'ytm:2'],
          createdAt: t1,
          updatedAt: t2,
        ),
      );
      expect(updated, isTrue);
      expect((await manager.getPlaylist('sync_1'))!.title, 'Synced v2');

      final rawBytes = Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'title': 'Imported Web List',
            'description': 'From file picker bytes',
            'trackIds': ['deezer:42', 'soundcloud:99'],
          }),
        ),
      );
      final imported = manager.importPlaylistFromBytes(rawBytes);
      expect(imported.title, 'Imported Web List');
      expect(imported.trackIds, ['deezer:42', 'soundcloud:99']);
    });

    test('preserves cached mosaicImages across synced upserts when leading tracks match', () async {
      final storage = <String, String>{};
      final manager = LocalPlaylistManager();
      await manager.initWeb(
        readState: (key) => storage[key],
        writeState: (key, value) async => storage[key] = value,
      );

      final t1 = DateTime.utc(2026, 12, 16, 10, 0);
      final t2 = DateTime.utc(2026, 12, 16, 11, 0);
      final t3 = DateTime.utc(2026, 12, 16, 12, 0);

      await manager.upsertSyncedPlaylist(
        LocalPlaylist(
          id: 'art_1',
          title: 'Art Test',
          trackIds: ['deezer:1', 'deezer:2', 'deezer:3', 'deezer:4'],
          createdAt: t1,
          updatedAt: t1,
          mosaicImages: ['https://img/1.jpg', 'https://img/2.jpg'],
        ),
      );

      // Sync update with same first 4 tracks (5th added) and null mosaicImages
      // should keep the cached artwork.
      await manager.upsertSyncedPlaylist(
        LocalPlaylist(
          id: 'art_1',
          title: 'Art Test Renamed',
          trackIds: ['1', '2', '3', '4', 'deezer:5'],
          createdAt: t2,
          updatedAt: t2,
          mosaicImages: null,
        ),
      );
      final afterKeep = await manager.getPlaylist('art_1');
      expect(afterKeep!.title, 'Art Test Renamed');
      expect(afterKeep.mosaicImages, ['https://img/1.jpg', 'https://img/2.jpg']);

      // Sync update with incoming mosaicImages replaces it.
      await manager.upsertSyncedPlaylist(
        LocalPlaylist(
          id: 'art_1',
          title: 'Art Test Renamed',
          trackIds: ['deezer:9', 'deezer:2', 'deezer:3', 'deezer:4'],
          createdAt: t3,
          updatedAt: t3,
          mosaicImages: ['https://img/9.jpg'],
        ),
      );
      final afterReplace = await manager.getPlaylist('art_1');
      expect(afterReplace!.mosaicImages, ['https://img/9.jpg']);
    });
  });
}
