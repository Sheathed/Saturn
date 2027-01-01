import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:universal_io/io.dart';

import 'app_config.dart';

final Logger _pageCacheLog = Logger('PageCache');

Map<String, dynamic>? _readAndDecodePageCacheFile(String path) {
  final file = File(path);
  if (!file.existsSync()) return null;
  final raw = file.readAsStringSync();
  if (raw.isEmpty) return null;
  final decoded = jsonDecode(raw);
  if (decoded is Map<String, dynamic>) return decoded;
  if (decoded is Map) return Map<String, dynamic>.from(decoded);
  return null;
}

void _encodeAndWritePageCacheFile(Map<String, dynamic> args) {
  final path = args['path'] as String;
  final data = args['data'];
  final encoded = jsonEncode(data);
  final file = File(path);
  final parent = file.parent;
  if (!parent.existsSync()) {
    parent.createSync(recursive: true);
  }
  final tmp = File('$path.${DateTime.now().microsecondsSinceEpoch}.tmp');
  tmp.writeAsStringSync(encoded, flush: true);
  tmp.renameSync(path);
}

/// Lightweight persistent JSON response cache for Home, Explore, and Library pages.
///
/// Only stores serialized API/page response payloads under
/// `<flavorSupportDir>/page_cache/<key>.json` — never touches image caching.
class PageCache {
  PageCache._();

  static String _sanitizeKey(String key) =>
      key.replaceAll(RegExp(r'[^a-zA-Z0-9._-]'), '_');

  static Future<String> _pathFor(String key) async {
    final dir = await getFlavorSupportDirectory();
    return p.join(dir.path, 'page_cache', '${_sanitizeKey(key)}.json');
  }

  static Future<Map<String, dynamic>?> readJson(String key) async {
    if (kIsWeb) return null;
    try {
      final path = await _pathFor(key);
      return await compute(_readAndDecodePageCacheFile, path);
    } catch (error, stackTrace) {
      _pageCacheLog.warning(
        'PageCache.readJson($key) failed: $error',
        error,
        stackTrace,
      );
    }
    return null;
  }

  static Future<void> writeJson(String key, Map<String, dynamic> data) async {
    if (kIsWeb) return;
    try {
      final path = await _pathFor(key);
      await compute(_encodeAndWritePageCacheFile, <String, dynamic>{
        'path': path,
        'data': data,
      });
    } catch (error, stackTrace) {
      _pageCacheLog.warning(
        'PageCache.writeJson($key) failed: $error',
        error,
        stackTrace,
      );
    }
  }

  static Future<List<T>?> readList<T>(
    String key,
    T Function(Map<String, dynamic>) fromJson,
  ) async {
    final json = await readJson(key);
    final rawItems = json?['items'];
    if (rawItems is! List) return null;
    final result = <T>[];
    var failedCount = 0;
    for (int i = 0; i < rawItems.length; i++) {
      final entry = rawItems[i];
      if (entry is Map) {
        try {
          result.add(fromJson(Map<String, dynamic>.from(entry)));
        } catch (error, stackTrace) {
          failedCount++;
          if (failedCount == 1) {
            _pageCacheLog.warning(
              'PageCache.readList($key) item decode failed: $error',
              error,
              stackTrace,
            );
          }
        }
      }
      // Yield periodically on large lists so UI frames stay smooth.
      if (i > 0 && i % 60 == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    if (failedCount > 1) {
      _pageCacheLog.warning(
        'PageCache.readList($key) skipped $failedCount malformed items',
      );
    }
    return result;
  }

  static Future<void> writeList<T>(
    String key,
    List<T> items,
    Map<String, dynamic> Function(T) toJson, {
    int? maxItems,
  }) async {
    if (kIsWeb) return;
    final capped = (maxItems != null && items.length > maxItems)
        ? items.sublist(0, maxItems)
        : items;
    final serialized = <Map<String, dynamic>>[];
    for (int i = 0; i < capped.length; i++) {
      serialized.add(toJson(capped[i]));
      if (i > 0 && i % 60 == 0) {
        await Future<void>.delayed(Duration.zero);
      }
    }
    await writeJson(key, {
      'updatedAt': DateTime.now().millisecondsSinceEpoch,
      'items': serialized,
    });
  }

  /// Deletes every cached page response belonging to [platformId]
  /// (home, explore, YTM browse and all library lists). Call on logout or
  /// when the account/profile changes so stale content is never shown.
  static Future<void> clearPlatform(String platformId) async {
    if (kIsWeb) return;
    try {
      final dir = Directory(p.dirname(await _pathFor('_')));
      if (!await dir.exists()) return;
      final id = _sanitizeKey(platformId);
      // YouTube Music browse keys don't carry the platform id as a suffix.
      final ytmPrefix = platformId == 'youtube_music' ? 'ytm_browse_' : null;
      await for (final entity in dir.list()) {
        if (entity is! File) continue;
        final name = p.basenameWithoutExtension(entity.path);
        final matches =
            name.endsWith('_$id') ||
            name.contains('_${id}_') ||
            (ytmPrefix != null && name.startsWith(ytmPrefix));
        if (matches) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// One-time removal of superseded cache files (the old single shared
  /// `homescreen.json`, which mixed up platforms, and the NeuroKaraoke home
  /// page's private `nk_explore_cache.json`) and stray `.tmp` leftovers.
  static Future<void> purgeLegacy() async {
    if (kIsWeb) return;
    try {
      final support = await getFlavorSupportDirectory();
      for (final name in const ['homescreen.json', 'nk_explore_cache.json']) {
        final legacy = File(p.join(support.path, name));
        if (await legacy.exists()) await legacy.delete();
      }
      final dir = Directory(p.join(support.path, 'page_cache'));
      if (await dir.exists()) {
        await for (final entity in dir.list()) {
          if (entity is File && entity.path.endsWith('.tmp')) {
            try {
              await entity.delete();
            } catch (_) {}
          }
        }
      }
    } catch (_) {}
  }
}
