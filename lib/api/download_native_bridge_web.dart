import 'dart:async';

import 'package:sqflite/sqflite.dart';

void initDesktopSqfliteFfi() {}

enum DownloadStateDart {
  NONE,
  DOWNLOADING,
  POST,
  DONE,
  PLATFORM_ERROR,
  ERROR,
  UNAVAILABLE,
}

/// No-op web stub for `DownloadServiceDart` (offline downloads are native-only).
class DownloadServiceDart {
  final StreamController<Map<String, dynamic>> _events =
      StreamController<Map<String, dynamic>>.broadcast();

  Stream<Map<String, dynamic>> get serviceEvents => _events.stream;
  bool get running => false;
  bool get isInitialized => false;

  Future<void> init(Database db) async {}
  Future<void> start() async {}
  Future<void> stop() async {}
  List<Map<String, dynamic>> getDownloads() => const [];
  Future<void> addDownloads(List<Map> downloads) async {}
  Future<void> updateSettings(Map<String, dynamic> settingsMap) async {}
  Future<void> removeDownload(int id) async {}
  Future<void> retryDownloads() async {}
  Future<void> removeDownloads(DownloadStateDart state) async {}
}
