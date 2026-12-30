import 'dart:convert';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:universal_io/io.dart';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:logging/logging.dart';
import 'package:sqflite/sqflite.dart';

import '../service/saturn_connect_service.dart';
import '../utils/web_backend.dart';
import 'definitions.dart';

/// Platform-qualified reference stored in a local playlist. Plain IDs are
/// legacy entries from the original Deezer-only playlist format.
class LocalPlaylistTrackReference {
  const LocalPlaylistTrackReference({
    required this.platformId,
    required this.trackId,
  });

  final String platformId;
  final String trackId;

  factory LocalPlaylistTrackReference.parse(String storedId) {
    final separator = storedId.indexOf(':');
    if (separator < 0) {
      return LocalPlaylistTrackReference(
        platformId: 'deezer',
        trackId: storedId,
      );
    }
    return LocalPlaylistTrackReference(
      platformId: storedId.substring(0, separator),
      trackId: storedId.substring(separator + 1),
    );
  }

  String get storageKey => '$platformId:$trackId';
}

class LocalPlaylistManager {
  static const String _webStateKey = 'local_playlists';

  Database? db;
  bool _webMode = false;
  List<LocalPlaylist> _webPlaylists = [];
  String? Function(String key) _webReadState = WebBackend.readState;
  Future<void> Function(String key, String value) _webWriteState =
      WebBackend.writeState;
  List<LocalPlaylist>? _allPlaylistsCache;
  Future<List<LocalPlaylist>>? _allPlaylistsLoad;

  bool get isInitialized => _webMode || db != null;

  void _invalidatePlaylistsCache() {
    _allPlaylistsCache = null;
    _allPlaylistsLoad = null;
  }

  Future<void> init(Database database) async {
    Logger.root.info('Initializing LocalPlaylistManager');
    _webMode = false;
    db = database;
    _invalidatePlaylistsCache();
    await _createTable();
    Logger.root.info('LocalPlaylistManager initialized');
  }

  Future<void> initWeb({
    String? Function(String key)? readState,
    Future<void> Function(String key, String value)? writeState,
  }) async {
    Logger.root.info('Initializing LocalPlaylistManager (web storage)');
    db = null;
    _webMode = true;
    _webReadState = readState ?? WebBackend.readState;
    _webWriteState = writeState ?? WebBackend.writeState;
    _invalidatePlaylistsCache();
    _webPlaylists = _loadWebPlaylists();
    Logger.root.info(
      'LocalPlaylistManager (web) initialized with ${_webPlaylists.length} playlists',
    );
  }

  List<LocalPlaylist> _loadWebPlaylists() {
    final raw = _webReadState(_webStateKey);
    if (raw == null || raw.trim().isEmpty) return [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      final loaded = <LocalPlaylist>[];
      for (final item in decoded) {
        if (item is Map) {
          final map = Map<String, dynamic>.from(item);
          if (map['id'] == null || map['title'] == null) continue;
          loaded.add(LocalPlaylist.fromSQL(map));
        }
      }
      return loaded;
    } catch (e) {
      Logger.root.warning('Failed to decode web local playlists: $e');
      return [];
    }
  }

  Future<void> _persistWebPlaylists() async {
    final payload = jsonEncode(_webPlaylists.map((p) => p.toSQL()).toList());
    await _webWriteState(_webStateKey, payload);
  }

  void _requireInitialized(String caller) {
    if (!isInitialized) {
      Logger.root.severe('LocalPlaylistManager not initialized in $caller');
      throw Exception('Database not initialized');
    }
  }

  Future<void> _createTable() async {
    if (db == null) {
      Logger.root.warning('Database is null in _createTable');
      return;
    }
    try {
      Logger.root.info('Creating LocalPlaylists table');

      // Check if table exists
      final tables = await db!.rawQuery(
        "SELECT name FROM sqlite_master WHERE type='table' AND name='LocalPlaylists'",
      );

      if (tables.isEmpty) {
        // Table doesn't exist, create it
        Logger.root.info('Table does not exist, creating new table');
        await db!.execute('''CREATE TABLE LocalPlaylists (
            id TEXT PRIMARY KEY,
            title TEXT NOT NULL,
            description TEXT,
            trackIds TEXT,
            createdAt TEXT,
            updatedAt TEXT,
            offline INTEGER DEFAULT 0,
            mosaicImages TEXT
          )''');
      } else {
        // Table exists, check if trackIds column exists
        Logger.root.info('Table exists, checking schema');
        final columns = await db!.rawQuery('PRAGMA table_info(LocalPlaylists)');
        final columnNames = columns.map((c) => c['name'] as String).toList();

        if (!columnNames.contains('trackIds')) {
          Logger.root.info('trackIds column missing, adding it');
          await db!.execute(
            'ALTER TABLE LocalPlaylists ADD COLUMN trackIds TEXT',
          );
        }

        if (!columnNames.contains('createdAt')) {
          Logger.root.info('createdAt column missing, adding it');
          await db!.execute(
            'ALTER TABLE LocalPlaylists ADD COLUMN createdAt TEXT',
          );
        }

        if (!columnNames.contains('updatedAt')) {
          Logger.root.info('updatedAt column missing, adding it');
          await db!.execute(
            'ALTER TABLE LocalPlaylists ADD COLUMN updatedAt TEXT',
          );
        }

        if (!columnNames.contains('offline')) {
          Logger.root.info('offline column missing, adding it');
          await db!.execute(
            'ALTER TABLE LocalPlaylists ADD COLUMN offline INTEGER DEFAULT 0',
          );
        }

        if (!columnNames.contains('mosaicImages')) {
          Logger.root.info('mosaicImages column missing, adding it');
          await db!.execute(
            'ALTER TABLE LocalPlaylists ADD COLUMN mosaicImages TEXT',
          );
        }
      }

      Logger.root.info('LocalPlaylists table ready');
    } catch (e) {
      Logger.root.severe('Error creating table: $e');
    }
  }

  Future<LocalPlaylist> createPlaylist({
    required String title,
    String? description,
    List<String> trackIds = const [],
  }) async {
    Logger.root.info('createPlaylist called with title: $title');
    _requireInitialized('createPlaylist');

    final now = DateTime.now();
    var idNum = now.millisecondsSinceEpoch;
    if (_webMode) {
      while (_webPlaylists.any((p) => p.id == idNum.toString())) {
        idNum++;
      }
    }
    final id = idNum.toString();

    final playlist = LocalPlaylist(
      id: id,
      title: title,
      description: description,
      trackIds: List<String>.from(trackIds),
      createdAt: now,
      updatedAt: now,
    );

    Logger.root.info('Inserting playlist with id: $id');
    if (_webMode) {
      _webPlaylists.add(playlist);
      await _persistWebPlaylists();
    } else {
      final sqlData = playlist.toSQL();
      Logger.root.info('SQL data: $sqlData');
      await db!.insert('LocalPlaylists', sqlData);
    }
    _invalidatePlaylistsCache();
    SaturnConnectService.instance.notifyLocalPlaylistsChanged(playlistId: id);
    Logger.root.info('Playlist inserted successfully');
    return playlist;
  }

  Future<List<LocalPlaylist>> getAllPlaylists() async {
    _requireInitialized('getAllPlaylists');
    if (_webMode) {
      return _webPlaylists.map((p) => LocalPlaylist.fromSQL(p.toSQL())).toList();
    }
    final cached = _allPlaylistsCache;
    if (cached != null) return List<LocalPlaylist>.from(cached);

    final inFlight = _allPlaylistsLoad;
    if (inFlight != null) {
      return List<LocalPlaylist>.from(await inFlight);
    }

    Logger.root.info('getAllPlaylists called');
    final load = () async {
      final maps = await db!.query('LocalPlaylists');
      Logger.root.info('Query returned ${maps.length} playlists');
      final result = maps.map((map) => LocalPlaylist.fromSQL(map)).toList();
      Logger.root.info('Converted to ${result.length} LocalPlaylist objects');
      return result;
    }();
    _allPlaylistsLoad = load;
    try {
      final result = await load;
      if (identical(_allPlaylistsLoad, load)) _allPlaylistsCache = result;
      return List<LocalPlaylist>.from(result);
    } finally {
      if (identical(_allPlaylistsLoad, load)) _allPlaylistsLoad = null;
    }
  }

  Future<LocalPlaylist?> getPlaylist(String id) async {
    _requireInitialized('getPlaylist');

    final cleanId = id.startsWith('local_') ? id.substring(6) : id;
    if (_webMode) {
      for (final playlist in _webPlaylists) {
        if (playlist.id == cleanId) {
          return LocalPlaylist.fromSQL(playlist.toSQL());
        }
      }
      return null;
    }

    final maps = await db!.query(
      'LocalPlaylists',
      where: 'id = ?',
      whereArgs: [cleanId],
    );

    if (maps.isEmpty) return null;
    return LocalPlaylist.fromSQL(maps.first);
  }

  Future<void> updatePlaylist(
    LocalPlaylist playlist, {
    bool notifyConnect = true,
  }) async {
    _requireInitialized('updatePlaylist');

    final cleanId = playlist.id.startsWith('local_')
        ? playlist.id.substring(6)
        : playlist.id;
    final updated = playlist.copyWith(updatedAt: DateTime.now());
    final sqlData = updated.toSQL();
    sqlData['id'] = cleanId;
    if (_webMode) {
      final normalized = LocalPlaylist.fromSQL(sqlData);
      final index = _webPlaylists.indexWhere((p) => p.id == cleanId);
      if (index >= 0) {
        _webPlaylists[index] = normalized;
        await _persistWebPlaylists();
      }
    } else {
      await db!.update(
        'LocalPlaylists',
        sqlData,
        where: 'id = ?',
        whereArgs: [cleanId],
      );
    }
    _invalidatePlaylistsCache();
    if (notifyConnect) {
      SaturnConnectService.instance.notifyLocalPlaylistsChanged(
        playlistId: cleanId,
      );
    }
  }

  Future<void> deletePlaylist(String id) async {
    _requireInitialized('deletePlaylist');

    final cleanId = id.startsWith('local_') ? id.substring(6) : id;
    if (_webMode) {
      _webPlaylists.removeWhere((p) => p.id == cleanId);
      await _persistWebPlaylists();
    } else {
      await db!.delete('LocalPlaylists', where: 'id = ?', whereArgs: [cleanId]);
    }
    _invalidatePlaylistsCache();
    SaturnConnectService.instance.notifyLocalPlaylistsChanged(
      playlistId: cleanId,
      deleted: true,
    );
  }

  static bool _sameLeadingTracks(List<String> a, List<String> b) {
    final aHead = a
        .take(4)
        .map((id) => LocalPlaylistTrackReference.parse(id).storageKey)
        .toList();
    final bHead = b
        .take(4)
        .map((id) => LocalPlaylistTrackReference.parse(id).storageKey)
        .toList();
    if (aHead.length != bHead.length) return false;
    for (var i = 0; i < aHead.length; i++) {
      if (aHead[i] != bHead[i]) return false;
    }
    return true;
  }

  /// Inserts or updates a synced local playlist if the incoming timestamp is
  /// newer than any existing local copy.
  Future<bool> upsertSyncedPlaylist(LocalPlaylist incoming) async {
    if (!isInitialized) return false;
    final cleanId = incoming.id.startsWith('local_')
        ? incoming.id.substring(6)
        : incoming.id;
    final existing = await getPlaylist(cleanId);
    if (existing != null && !incoming.updatedAt.isAfter(existing.updatedAt)) {
      return false;
    }
    var merged = incoming;
    if (existing != null) {
      final keepExistingMosaic =
          (incoming.mosaicImages == null || incoming.mosaicImages!.isEmpty) &&
          existing.mosaicImages != null &&
          existing.mosaicImages!.isNotEmpty &&
          _sameLeadingTracks(existing.trackIds, incoming.trackIds);
      merged = LocalPlaylist(
        id: cleanId,
        title: incoming.title,
        description: incoming.description,
        trackIds: incoming.trackIds,
        createdAt: existing.createdAt,
        updatedAt: incoming.updatedAt,
        offline: incoming.offline,
        mosaicImages: keepExistingMosaic
            ? existing.mosaicImages
            : incoming.mosaicImages,
      );
    }
    final sqlData = merged.toSQL();
    sqlData['id'] = cleanId;
    if (_webMode) {
      final normalized = LocalPlaylist.fromSQL(sqlData);
      final index = _webPlaylists.indexWhere((p) => p.id == cleanId);
      if (index >= 0) {
        _webPlaylists[index] = normalized;
      } else {
        _webPlaylists.add(normalized);
      }
      await _persistWebPlaylists();
    } else {
      await db!.insert(
        'LocalPlaylists',
        sqlData,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
    _invalidatePlaylistsCache();
    return true;
  }

  Future<void> addTracksToPlaylist(
    String playlistId,
    List<String> trackIds,
  ) async {
    _requireInitialized('addTracksToPlaylist');

    final playlist = await getPlaylist(playlistId);
    if (playlist == null) throw Exception('Playlist not found');

    final newTrackIds = trackIds
        .where((id) => !playlist.trackIds.contains(id))
        .toList();
    if (newTrackIds.isEmpty) return;

    final updated = playlist.copyWith(
      trackIds: [...playlist.trackIds, ...newTrackIds],
      // While the playlist has fewer than four tracks, appending changes its
      // first-four cover mosaic and the cached image list must be rebuilt.
      mosaicImages: playlist.trackIds.length < 4 ? [] : null,
      updatedAt: DateTime.now(),
    );
    await updatePlaylist(updated, notifyConnect: false);
    SaturnConnectService.instance.notifyLocalPlaylistTracksAdded(
      playlist.id,
      newTrackIds,
    );
  }

  Future<void> removeTrackFromPlaylist(
    String playlistId,
    String trackId,
  ) async {
    _requireInitialized('removeTrackFromPlaylist');

    final playlist = await getPlaylist(playlistId);
    if (playlist == null) throw Exception('Playlist not found');

    final updated = playlist.copyWith(
      trackIds: playlist.trackIds.where((id) => id != trackId).toList(),
      // Clear the cached mosaic if the first 4 tracks change; it is rebuilt
      // on the next load.
      mosaicImages: playlist.trackIds.take(4).contains(trackId) ? [] : null,
      updatedAt: DateTime.now(),
    );
    await updatePlaylist(updated, notifyConnect: false);
    SaturnConnectService.instance.notifyLocalPlaylistTrackRemoved(
      playlist.id,
      trackId,
    );
  }

  Future<void> exportPlaylist(LocalPlaylist playlist, String filePath) async {
    final file = File(filePath);
    final json = jsonEncode(playlist.toExportJson());
    await file.writeAsString(json);
  }

  /// Opens the platform save dialog and exports a local playlist as JSON.
  /// Returns the chosen path (or file name on web), or null when cancelled.
  Future<String?> exportPlaylistWithPicker(
    LocalPlaylist playlist, {
    String dialogTitle = 'Export Playlist',
  }) async {
    final safeTitle = playlist.title
        .replaceAll(RegExp(r'[^a-zA-Z0-9_-]'), '_')
        .replaceAll(RegExp(r'_+'), '_');
    final fileName =
        '${safeTitle.isEmpty ? 'playlist' : safeTitle}_${DateTime.now().millisecondsSinceEpoch}.json';
    final bytes = Uint8List.fromList(
      utf8.encode(jsonEncode(playlist.toExportJson())),
    );

    final result = await FilePicker.saveFile(
      dialogTitle: dialogTitle,
      fileName: fileName,
      bytes: bytes,
      mimeType: 'application/json',
    );
    // On web, FilePicker.saveFile triggers a browser download and returns null.
    if (kIsWeb) return result?.toString() ?? fileName;
    return result?.toString();
  }

  LocalPlaylist importPlaylistFromJsonString(String rawJson) {
    final decoded = jsonDecode(rawJson);
    if (decoded is! Map) {
      throw const FormatException('Invalid playlist JSON');
    }
    return LocalPlaylist.fromExportJson(Map<String, dynamic>.from(decoded));
  }

  LocalPlaylist importPlaylistFromBytes(Uint8List bytes) =>
      importPlaylistFromJsonString(utf8.decode(bytes));

  Future<LocalPlaylist> importPlaylist(String filePath) async {
    final file = File(filePath);
    return importPlaylistFromJsonString(await file.readAsString());
  }

  Future<void> exportAllPlaylists(String filePath) async {
    final playlists = await getAllPlaylists();
    final json = jsonEncode(playlists.map((p) => p.toExportJson()).toList());
    final file = File(filePath);
    await file.writeAsString(json);
  }

  Future<void> importAllPlaylists(String filePath) async {
    _requireInitialized('importAllPlaylists');
    final file = File(filePath);
    final json = jsonDecode(await file.readAsString()) as List;

    for (final item in json) {
      final playlist = LocalPlaylist.fromExportJson(item);
      if (_webMode) {
        _webPlaylists.add(playlist);
      } else {
        await db!.insert('LocalPlaylists', playlist.toSQL());
      }
    }
    if (_webMode) {
      await _persistWebPlaylists();
    }
    _invalidatePlaylistsCache();
  }
}

extension LocalPlaylistCopy on LocalPlaylist {
  LocalPlaylist copyWith({
    String? id,
    String? title,
    String? description,
    List<String>? trackIds,
    DateTime? createdAt,
    DateTime? updatedAt,
    List<String>? mosaicImages,
  }) {
    return LocalPlaylist(
      id: id ?? this.id,
      title: title ?? this.title,
      description: description ?? this.description,
      trackIds: trackIds ?? this.trackIds,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
      mosaicImages: mosaicImages ?? this.mosaicImages,
    );
  }
}
