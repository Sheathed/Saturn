import '../utils/app_config.dart';
import '../utils/soundcloud_relay.dart';
import 'dart:async';
import 'dart:convert';
import '../utils/clear_hls_download.dart';
import 'package:universal_io/io.dart';
import 'dart:isolate';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:metatagger/metatagger.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../platform/download_metadata.dart';
import '../platform/download_platform_factory.dart';
import '../platform/music_platform.dart';
import '../lyrics/lyrics_registry.dart';
import '../settings.dart';
import '../utils/app_http_proxy.dart';
import 'definitions.dart';
import 'download_log.dart';

class CoordinatorMessage {
  final String type;
  final Map<String, dynamic>? data;

  CoordinatorMessage({required this.type, this.data});

  Map<String, dynamic> toJson() => {'type': type, 'data': data};

  factory CoordinatorMessage.fromJson(Map<String, dynamic> json) =>
      CoordinatorMessage(
        type: json['type'] as String,
        data: json['data'] as Map<String, dynamic>?,
      );
}

class IsolateResponse {
  final String type;
  final Map<String, dynamic>? data;

  IsolateResponse({required this.type, this.data});

  Map<String, dynamic> toJson() => {'type': type, 'data': data};

  factory IsolateResponse.fromJson(Map<String, dynamic> json) =>
      IsolateResponse(
        type: json['type'] as String,
        data: json['data'] as Map<String, dynamic>?,
      );
}

/// Index 4 intentionally remains the platform-specific failure state so rows
/// written by releases that called it DEEZER_ERROR remain compatible.
enum DownloadStateDart {
  NONE,
  DOWNLOADING,
  POST,
  DONE,
  PLATFORM_ERROR,
  ERROR,
  UNAVAILABLE,
}

class DownloadTask {
  int id;
  String path;
  bool private;
  int quality;
  String platformId;
  String trackId;
  DownloadStateDart state;
  String title;
  String image;
  int received;
  int filesize;
  int downloaded;
  String? resolvedFormat;
  int? resolvedBitrate;
  bool unavailable;
  Map<String, dynamic>? lyrics;

  DownloadTask({
    required this.id,
    required this.path,
    required this.private,
    required this.quality,
    required this.platformId,
    required this.trackId,
    required this.state,
    required this.title,
    required this.image,
    this.received = 0,
    this.filesize = 0,
    this.downloaded = 0,
    this.resolvedFormat,
    this.resolvedBitrate,
    this.unavailable = false,
    this.lyrics,
  });

  factory DownloadTask.fromSQL(Map<String, dynamic> row) {
    final downloaded = row['downloaded'] as int? ?? 0;
    return DownloadTask(
      id: row['id'] as int,
      path: row['path'] as String,
      private: row['private'] == 1,
      quality: row['quality'] as int,
      platformId: row['platformId'] as String? ?? 'deezer',
      trackId: row['trackId'] as String,
      state: DownloadStateDart.values[row['state'] as int],
      title: row['title'] as String? ?? '',
      image: row['image'] as String? ?? '',
      received: downloaded,
      filesize: downloaded,
      downloaded: downloaded,
      resolvedFormat: row['resolvedFormat'] as String?,
      resolvedBitrate: row['resolvedBitrate'] as int?,
      unavailable: row['unavailable'] == 1,
    );
  }

  Map<String, dynamic> toMap() => {
    'id': id,
    'path': path,
    'private': private,
    'quality': quality,
    'platformId': platformId,
    'trackId': trackId,
    'state': state.index,
    'title': title,
    'image': image,
    'received': received,
    'filesize': filesize,
    'resolvedFormat': resolvedFormat,
    'resolvedBitrate': resolvedBitrate,
    'unavailable': unavailable,
    if (lyrics != null) 'lyrics': lyrics,
  };

  Map<String, dynamic> toSQL() => {
    'id': id,
    'path': path,
    'private': private ? 1 : 0,
    'quality': quality,
    'platformId': platformId,
    'trackId': trackId,
    'state': state.index,
    'title': title,
    'image': image,
    'downloaded': downloaded,
    'resolvedFormat': resolvedFormat,
    'resolvedBitrate': resolvedBitrate,
    'unavailable': unavailable ? 1 : 0,
  };
}

class DownloadIsolateManager {
  Isolate? _isolate;
  SendPort? _isolateSendPort;
  final ReceivePort _receivePort = ReceivePort();
  final Completer<void> _readyCompleter = Completer<void>();
  final List<Map<String, dynamic>> _pendingMessages = [];
  final StreamController<IsolateResponse> _responseController =
      StreamController.broadcast();

  bool get isReady => _readyCompleter.isCompleted;
  Stream<IsolateResponse> get responses => _responseController.stream;

  Future<void> start(
    String dbPath,
    Map<String, dynamic> settings,
  ) async {
    if (_isolate != null) return;
    _isolate = await Isolate.spawn(_coordinatorEntryPoint, {
      'sendPort': _receivePort.sendPort,
      'dbPath': dbPath,
      'rootIsolateToken': RootIsolateToken.instance!,
      'settings': settings,
    });
    _receivePort.listen((message) {
      if (_isolateSendPort == null && message is SendPort) {
        _isolateSendPort = message;
        if (_pendingMessages.isNotEmpty) {
          for (final queued in _pendingMessages) {
            _isolateSendPort?.send(queued);
          }
          _pendingMessages.clear();
        }
        _readyCompleter.complete();
      } else if (message is Map<String, dynamic>) {
        _responseController.add(IsolateResponse.fromJson(message));
      }
    });
    await _readyCompleter.future;
  }

  Future<void> stop() async {
    if (_isolate == null) return;
    sendMessage(CoordinatorMessage(type: 'shutdown'));
    await Future<void>.delayed(const Duration(milliseconds: 100));
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _isolateSendPort = null;
    _pendingMessages.clear();
  }

  void sendMessage(CoordinatorMessage message) {
    final payload = message.toJson();
    if (_isolateSendPort != null) {
      _isolateSendPort!.send(payload);
    } else {
      _pendingMessages.add(payload);
    }
  }

  static Future<void> _coordinatorEntryPoint(
    Map<String, dynamic> arguments,
  ) async {
    final mainSendPort = arguments['sendPort'] as SendPort;
    final receivePort = ReceivePort();
    mainSendPort.send(receivePort.sendPort);

    final coordinator = _DownloadCoordinator(
      mainSendPort: mainSendPort,
      dbPath: arguments['dbPath'] as String,
      rootIsolateToken: arguments['rootIsolateToken'] as RootIsolateToken,
      settings: arguments['settings'] as Map<String, dynamic>,
    );
    await coordinator.init();

    await for (final message in receivePort) {
      if (message is! Map<String, dynamic>) continue;
      final parsed = CoordinatorMessage.fromJson(message);
      await coordinator.handleMessage(parsed);
      if (parsed.type == 'shutdown') {
        await coordinator.dispose();
        receivePort.close();
        return;
      }
    }
  }
}

class _DownloadCoordinator {
  final SendPort mainSendPort;
  final String dbPath;
  final RootIsolateToken rootIsolateToken;
  Map<String, dynamic> settings;

  Database? _db;
  DownloadLog? _logger;
  final List<DownloadTask> _queue = [];
  final Map<int, _ActiveWorker> _activeWorkers = {};
  final Map<String, Future<MusicPlatform>> _platformCache = {};
  late final _RootIsolateJavaScriptBridge _javascriptBridge;
  bool _running = false;
  bool _queueUpdateInProgress = false;
  bool _queueUpdateRequested = false;
  Timer? _progressTimer;

  _DownloadCoordinator({
    required this.mainSendPort,
    required this.dbPath,
    required this.rootIsolateToken,
    required this.settings,
  });

  Future<void> init() async {
    BackgroundIsolateBinaryMessenger.ensureInitialized(rootIsolateToken);
    _configureHttpProxy();
    _javascriptBridge = _RootIsolateJavaScriptBridge(mainSendPort);
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    }
    _logger = DownloadLog();
    await _logger!.open();
    _db = await openDatabase(
      dbPath,
      onConfigure: (Database db) async {
        await db.rawQuery('PRAGMA busy_timeout = 10000');
        await db.rawQuery('PRAGMA journal_mode = WAL');
      },
    );
    await _loadQueue();
    _progressTimer = Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _sendProgressUpdate(),
    );
    _logger!.log('Multiplatform download coordinator initialized');
  }

  void _configureHttpProxy() {
    SoundCloudRelay.configure(enabled: settings['privateSoundCloudRelayEnabled'] == true,
      endpoint: settings['privateSoundCloudRelayUrl'] as String?,
      token: settings['privateSoundCloudRelayToken'] as String?);
    AppHttpProxy.configure(
      settings['proxyAddress'] as String?,
      username: settings['proxyUsername'] as String?,
      password: settings['proxyPassword'] as String?,
    );
  }

  Future<MusicPlatform> _getPlatform(String platformId) {
    return _platformCache.putIfAbsent(platformId, () async {
      try {
        return await createDownloadPlatform(
          platformId,
          settings,
          executeJavaScriptOnRootIsolate: _javascriptBridge.execute,
        );
      } catch (_) {
        _platformCache.remove(platformId);
        rethrow;
      }
    });
  }

  void _disposeWorker(_ActiveWorker worker) {
    worker.cancelToken.cancel();
  }

  Future<void> dispose() async {
    _progressTimer?.cancel();
    for (final worker in _activeWorkers.values) {
      _disposeWorker(worker);
    }
    _activeWorkers.clear();
    _platformCache.clear();
    _javascriptBridge.close();
    await _logger?.close();
    await _db?.close();
  }

  Future<void> handleMessage(CoordinatorMessage message) async {
    switch (message.type) {
      case 'start':
        _running = true;
        await _loadQueue();
        await _updateQueue();
        break;
      case 'stop':
        await _stopWorkers();
        break;
      case 'addDownloads':
        await _addDownloads(message.data!['downloads'] as List<dynamic>);
        break;
      case 'removeDownload':
        await _removeDownload(message.data!['id'] as int);
        break;
      case 'retryDownloads':
        await _retryDownloads();
        break;
      case 'removeByState':
        await _removeByState(
          DownloadStateDart.values[message.data!['state'] as int],
        );
        break;
      case 'getDownloads':
        _sendDownloadsList();
        break;
      case 'updateSettings':
        settings = message.data!;
        _configureHttpProxy();
        _platformCache.clear();
        if (_running) await _updateQueue();
        break;
      case 'shutdown':
        _running = false;
        break;
    }
  }

  Future<void> _loadQueue() async {
    final rows = await _db!.query('Downloads');
    _queue.clear();
    final seenIds = <int>{};
    for (final row in rows) {
      final task = DownloadTask.fromSQL(row);
      seenIds.add(task.id);
      final activeWorker = _activeWorkers[task.id];
      if (activeWorker != null) {
        // Keep the live DownloadTask instance owned by the running worker so
        // _queue and _activeWorkers never diverge and leak worker slots.
        _queue.add(activeWorker.download);
        continue;
      }
      if (task.state == DownloadStateDart.DOWNLOADING ||
          task.state == DownloadStateDart.POST) {
        task.state = DownloadStateDart.NONE;
        await _db!.update(
          'Downloads',
          {'state': task.state.index},
          where: 'id = ?',
          whereArgs: [task.id],
        );
      }
      _queue.add(task);
    }
    // Clean up any worker whose DB row no longer exists.
    final orphanedWorkerIds = _activeWorkers.keys
        .where((id) => !seenIds.contains(id))
        .toList();
    for (final id in orphanedWorkerIds) {
      final worker = _activeWorkers.remove(id);
      if (worker != null) _disposeWorker(worker);
    }
  }

  Future<void> _stopWorkers() async {
    _running = false;
    for (final worker in _activeWorkers.values) {
      _disposeWorker(worker);
      worker.download.state = DownloadStateDart.NONE;
      await _db!.update(
        'Downloads',
        {
          'state': DownloadStateDart.NONE.index,
          'downloaded': worker.download.received,
        },
        where: 'id = ?',
        whereArgs: [worker.download.id],
      );
    }
    _activeWorkers.clear();
    await _loadQueue();
    _sendStateUpdate();
    _sendDownloadsList();
  }

  Future<void> _addDownloads(List<dynamic> downloads) async {
    var added = 0;
    for (final raw in downloads) {
      final data = Map<String, dynamic>.from(raw as Map);
      final trackId = data['trackId'] as String?;
      final path = data['path'] as String?;
      final unavailable = data['unavailable'] == true;
      final platformId =
          data['platformId'] as String? ??
          (settings['activePlatformId'] as String?) ??
          'general';
      if (trackId == null || path == null) continue;

      final existing = await _db!.query(
        'Downloads',
        where: 'platformId = ? AND trackId = ? AND path = ?',
        whereArgs: [platformId, trackId, path],
      );
      if (existing.isEmpty) {
        await _db!.insert('Downloads', {
          'path': path,
          'private': data['private'] == true ? 1 : 0,
          'quality': data['quality'] as int,
          'platformId': platformId,
          'state': unavailable
              ? DownloadStateDart.UNAVAILABLE.index
              : DownloadStateDart.NONE.index,
          'trackId': trackId,
          'title': data['title'] ?? '',
          'image': data['image'] ?? '',
          'downloaded': 0,
          'unavailable': unavailable ? 1 : 0,
        });
        added++;
      } else if (unavailable) {
        await _db!.update(
          'Downloads',
          {
            'quality': data['quality'] as int,
            'state': DownloadStateDart.UNAVAILABLE.index,
            'unavailable': 1,
          },
          where: 'id = ?',
          whereArgs: [existing.first['id']],
        );
        added++;
      } else if ((existing.first['state'] as int) >=
          DownloadStateDart.DONE.index) {
        await _db!.update(
          'Downloads',
          {
            'quality': data['quality'] as int,
            'state': DownloadStateDart.NONE.index,
            'downloaded': 0,
            'resolvedFormat': null,
            'resolvedBitrate': null,
            'unavailable': 0,
          },
          where: 'id = ?',
          whereArgs: [existing.first['id']],
        );
        added++;
      } else if ((existing.first['state'] as int) ==
          DownloadStateDart.NONE.index) {
        await _db!.update(
          'Downloads',
          {'quality': data['quality'] as int},
          where: 'id = ?',
          whereArgs: [existing.first['id']],
        );
      }
    }
    await _loadQueue();
    _sendResponse(
      IsolateResponse(type: 'downloadsAdded', data: {'count': added}),
    );
    _sendStateUpdate();
    _sendDownloadsList();
    if (_running) await _updateQueue();
  }

  Future<void> _removeDownload(int id) async {
    final worker = _activeWorkers.remove(id);
    if (worker != null) _disposeWorker(worker);
    await _db!.delete('Downloads', where: 'id = ?', whereArgs: [id]);
    await _loadQueue();
    _sendStateUpdate();
    _sendDownloadsList();
    if (_running) await _updateQueue();
  }

  Future<void> _retryDownloads() async {
    await _db!.update(
      'Downloads',
      {'state': DownloadStateDart.NONE.index, 'downloaded': 0},
      where: 'state IN (?, ?)',
      whereArgs: [
        DownloadStateDart.PLATFORM_ERROR.index,
        DownloadStateDart.ERROR.index,
      ],
    );
    await _loadQueue();
    _sendDownloadsList();
    if (_running) await _updateQueue();
  }

  Future<void> _removeByState(DownloadStateDart state) async {
    if (state == DownloadStateDart.DOWNLOADING ||
        state == DownloadStateDart.POST) {
      return;
    }
    await _db!.delete(
      'Downloads',
      where: 'state = ?',
      whereArgs: [state.index],
    );
    await _loadQueue();
    _sendStateUpdate();
    _sendDownloadsList();
  }

  Future<void> _updateQueue() async {
    if (_queueUpdateInProgress) {
      _queueUpdateRequested = true;
      return;
    }
    _queueUpdateInProgress = true;
    try {
      do {
        _queueUpdateRequested = false;
        await _updateQueueOnce();
      } while (_queueUpdateRequested);
    } finally {
      _queueUpdateInProgress = false;
    }
  }

  Future<void> _updateQueueOnce() async {
    final finishedIds = _activeWorkers.entries
        .where((entry) => _isTerminal(entry.value.download.state))
        .map((entry) => entry.key)
        .toList();
    for (final id in finishedIds) {
      final worker = _activeWorkers.remove(id)!;
      _logger?.log(
        'Persisting terminal state ${worker.download.state.name} '
        'for download id $id',
      );
      _disposeWorker(worker);
      try {
        final updatedRows = await _db!.update(
          'Downloads',
          worker.download.toSQL(),
          where: 'id = ?',
          whereArgs: [id],
        );
        _logger?.log(
          'Persisted terminal state for download id $id '
          '(updated rows: $updatedRows)',
        );
      } catch (error, stackTrace) {
        _logger?.error(
          'Could not persist terminal state for download id $id: '
          '$error\n$stackTrace',
        );
      }
    }

    final maxThreads = settings['downloadThreads'] as int? ?? 2;
    while (_running && _activeWorkers.length < maxThreads) {
      DownloadTask? next;
      for (final candidate in _queue) {
        if (candidate.state == DownloadStateDart.NONE &&
            !_activeWorkers.containsKey(candidate.id)) {
          next = candidate;
          break;
        }
      }
      if (next == null) break;
      await _startWorker(next);
    }
    _sendStateUpdate();
    _sendDownloadsList();
  }

  Future<void> _startWorker(DownloadTask download) async {
    download.state = DownloadStateDart.DOWNLOADING;
    await _db!.update(
      'Downloads',
      {'state': download.state.index},
      where: 'id = ?',
      whereArgs: [download.id],
    );
    final cancelToken = _DownloadCancelToken();
    _activeWorkers[download.id] = _ActiveWorker(
      download: download,
      cancelToken: cancelToken,
    );
    _logger?.log(
      'Started ${download.platformId} worker for ${download.trackId}',
    );
    unawaited(_runWorker(download, cancelToken));
  }

  Future<void> _runWorker(
    DownloadTask download,
    _DownloadCancelToken cancelToken,
  ) async {
    try {
      final platform = await _getPlatform(download.platformId);
      if (cancelToken.isCancelled) return;
      final worker = _DownloadWorker(
        download: download,
        settings: settings,
        platform: platform,
        cancelToken: cancelToken,
        executeJavaScriptOnRootIsolate: _javascriptBridge.execute,
        onLog: (msg) => _logger?.log(msg),
        onError: (msg) => _logger?.error(msg),
        onProgress: () {},
        onStateChange: (previous, next) =>
            _onWorkerStateChange(download, cancelToken, previous, next),
      );
      await worker.execute();
    } catch (error, stackTrace) {
      if (cancelToken.isCancelled) return;
      final previous = download.state;
      download.state = DownloadStateDart.ERROR;
      _logger?.error(
        'Worker failed for ${download.platformId} ${download.trackId}: '
        '$error\n$stackTrace',
      );
      await _onWorkerStateChange(
        download,
        cancelToken,
        previous,
        DownloadStateDart.ERROR,
      );
    } finally {
      if (!cancelToken.isCancelled &&
          _activeWorkers[download.id]?.cancelToken == cancelToken &&
          !_isTerminal(download.state)) {
        final previous = download.state;
        download.state = DownloadStateDart.ERROR;
        _logger?.error(
          'Worker exited without reporting a terminal state for '
          '${download.platformId} ${download.trackId}',
        );
        await _onWorkerStateChange(
          download,
          cancelToken,
          previous,
          DownloadStateDart.ERROR,
        );
      }
    }
  }

  Future<void> _onWorkerStateChange(
    DownloadTask download,
    _DownloadCancelToken cancelToken,
    DownloadStateDart previous,
    DownloadStateDart next,
  ) async {
    if (cancelToken.isCancelled ||
        _activeWorkers[download.id]?.cancelToken != cancelToken) {
      return;
    }
    _logger?.log(
      'Worker state change for id ${download.id}: '
      '${previous.name} -> ${next.name}',
    );
    if (_isTerminal(next)) {
      // Persist the terminal state before notifying the app. The app may
      // immediately refresh offline playlists in response to this event.
      await _updateQueue();
      if (next != DownloadStateDart.DONE) {
        _sendResponse(
          IsolateResponse(
            type: 'downloadError',
            data: {
              'id': download.id,
              'platformId': download.platformId,
              'trackId': download.trackId,
              'state': next.index,
              'private': download.private,
            },
          ),
        );
      }
    }
    if (next == DownloadStateDart.DONE && previous != DownloadStateDart.DONE) {
      _logger?.log(
        'Forwarding downloadComplete for id ${download.id} after persistence',
      );
      _sendResponse(
        IsolateResponse(
          type: 'downloadComplete',
          data: {
            'id': download.id,
            'platformId': download.platformId,
            'trackId': download.trackId,
            'title': download.title,
            'download': download.toMap(),
          },
        ),
      );
    }
  }

  bool _isTerminal(DownloadStateDart state) =>
      state == DownloadStateDart.DONE ||
      state == DownloadStateDart.PLATFORM_ERROR ||
      state == DownloadStateDart.ERROR ||
      state == DownloadStateDart.UNAVAILABLE;

  void _sendProgressUpdate() {
    if (_activeWorkers.isEmpty) return;
    _sendResponse(
      IsolateResponse(
        type: 'progress',
        data: {
          'downloads': _activeWorkers.values
              .map((worker) => worker.download.toMap())
              .toList(),
        },
      ),
    );
  }

  void _sendStateUpdate() {
    _sendResponse(
      IsolateResponse(
        type: 'stateChange',
        data: {
          'running': _running,
          'queueSize': _queue
              .where((item) => item.state == DownloadStateDart.NONE)
              .length,
          'activeDownloads': _activeWorkers.length,
        },
      ),
    );
  }

  void _sendDownloadsList() {
    _sendResponse(
      IsolateResponse(
        type: 'downloadsList',
        data: {'downloads': _queue.map((item) => item.toMap()).toList()},
      ),
    );
  }

  void _sendResponse(IsolateResponse response) {
    mainSendPort.send(response.toJson());
  }
}

class _DownloadCancelToken {
  bool _cancelled = false;
  final List<void Function()> _listeners = [];

  bool get isCancelled => _cancelled;

  void onCancel(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void removeListener(void Function() listener) {
    _listeners.remove(listener);
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final callbacks = List<void Function()>.from(_listeners);
    _listeners.clear();
    for (final callback in callbacks) {
      try {
        callback();
      } catch (_) {}
    }
  }
}

class _ActiveWorker {
  final DownloadTask download;
  final _DownloadCancelToken cancelToken;

  _ActiveWorker({required this.download, required this.cancelToken});
}

/// Proxies YouTube's JavaScript signature challenges to the root isolate,
/// where Flutter platform channels and the offscreen WebView are available.
class _RootIsolateJavaScriptBridge {
  _RootIsolateJavaScriptBridge(this._coordinatorSendPort) {
    _responses.listen((message) {
      if (message is! Map) return;
      final id = message['requestId'];
      if (id is! int) return;
      final completer = _pending.remove(id);
      if (completer == null) return;
      final error = message['error'];
      if (error is String) {
        completer.completeError(StateError(error));
      } else if (message['result'] is String) {
        completer.complete(message['result'] as String);
      } else {
        completer.completeError(
          StateError('Root isolate returned an invalid YouTube JS result'),
        );
      }
    });
  }

  final SendPort _coordinatorSendPort;
  final ReceivePort _responses = ReceivePort();
  final Map<int, Completer<String>> _pending = {};
  int _nextRequestId = 0;
  bool _closed = false;

  Future<String> execute(String jsCode) async {
    if (_closed) throw StateError('YouTube JS bridge is closed');
    final id = ++_nextRequestId;
    final completer = Completer<String>();
    _pending[id] = completer;
    _coordinatorSendPort.send(
      IsolateResponse(
        type: 'youtubeJavaScriptRequest',
        data: {
          'requestId': id,
          'jsCode': jsCode,
          'replyPort': _responses.sendPort,
        },
      ).toJson(),
    );
    try {
      return await completer.future.timeout(const Duration(seconds: 60));
    } finally {
      _pending.remove(id);
    }
  }

  void close() {
    _closed = true;
    _responses.close();
    for (final completer in _pending.values) {
      if (!completer.isCompleted) {
        completer.completeError(StateError('YouTube JS bridge closed'));
      }
    }
    _pending.clear();
  }
}

class _DownloadWorker {
  final DownloadTask download;
  final Map<String, dynamic> settings;
  final MusicPlatform platform;
  final _DownloadCancelToken cancelToken;
  final Future<String> Function(String jsCode)? executeJavaScriptOnRootIsolate;
  final void Function(String message) onLog;
  final void Function(String message) onError;
  final void Function() onProgress;
  final Future<void> Function(
    DownloadStateDart previous,
    DownloadStateDart next,
  ) onStateChange;

  _DownloadWorker({
    required this.download,
    required this.settings,
    required this.platform,
    required this.cancelToken,
    required this.onLog,
    required this.onError,
    required this.onProgress,
    required this.onStateChange,
    this.executeJavaScriptOnRootIsolate,
  });

  void _log(String message) =>
      onLog('[${download.platformId} id:${download.id}] $message');

  void _error(String message) =>
      onError('[${download.platformId} id:${download.id}] $message');

  Future<void> _updateState(
    DownloadStateDart state, {
    bool? unavailable,
    Map<String, dynamic>? lyrics,
  }) async {
    if (cancelToken.isCancelled) return;
    final previous = download.state;
    download.state = state;
    if (unavailable != null) download.unavailable = unavailable;
    if (lyrics != null) download.lyrics = lyrics;
    _log('Reporting worker state ${state.name}');
    await onStateChange(previous, state);
  }

  void _updateProgress(
    int received,
    int total, {
    String? resolvedFormat,
    int? resolvedBitrate,
  }) {
    if (cancelToken.isCancelled) return;
    download.received = received;
    download.filesize = total;
    download.downloaded = received;
    if (resolvedFormat != null) download.resolvedFormat = resolvedFormat;
    if (resolvedBitrate != null) download.resolvedBitrate = resolvedBitrate;
    onProgress();
  }

  Future<void> execute() async {
    PlatformDownloadMetadata metadata;
    try {
      _log('Resolving track metadata');
      if (!platform.capabilities.supportsDownload) {
        throw UnsupportedError(
          '${platform.platformName} does not support downloads',
        );
      }
      metadata = await platform
          .getDownloadMetadata(download.trackId)
          .timeout(
            const Duration(seconds: 45),
            onTimeout: () => throw TimeoutException(
              'Timed out resolving ${platform.platformName} track metadata',
            ),
          );
      _log('Track metadata resolved');
    } catch (error, stackTrace) {
      if (cancelToken.isCancelled) return;
      _error('Platform setup or metadata failed: $error\n$stackTrace');
      await _updateState(DownloadStateDart.PLATFORM_ERROR);
      return;
    }

    if (cancelToken.isCancelled) return;

    try {
      final quality = _qualityFromIndex(download.quality);
      if (cancelToken.isCancelled) return;
      _log('Resolving direct download stream');
      final stream = await platform
          .getStreamProvider()
          .getDownloadStream(metadata.track, quality)
          .timeout(
            const Duration(seconds: 45),
            onTimeout: () => throw TimeoutException(
              'Timed out resolving ${platform.platformName} download stream',
            ),
          );
      if (cancelToken.isCancelled) return;
      // The generic downloader writes a standalone audio file. A Widevine
      // stream needs a persistent DRM license and DRM-aware offline storage,
      // neither of which this worker currently provides. Keep this failure
      // scoped to the download task so normal online playback remains allowed.
      if (stream.meta['drmLicenseUrl'] is String &&
          (stream.meta['drmLicenseUrl'] as String).isNotEmpty) {
        _log('Stream requires Widevine; offline DRM licenses are unsupported');
        await _updateState(DownloadStateDart.UNAVAILABLE, unavailable: true);
        return;
      }
      if (stream.meta['downloadable'] == false) {
        throw UnsupportedError(
          'This track only exposes an adaptive stream and cannot be downloaded as a direct audio file.',
        );
      }
      final resolvedFormat = stream.format ?? 'MP3';
      var resolvedBitrate = stream.bitrate;
      final extension = _extensionFor(metadata, resolvedFormat);
      metadata = metadata.withStreamFormat(
        format: resolvedFormat,
        fileExtension: extension,
      );
      _updateProgress(
        download.received,
        download.filesize,
        resolvedFormat: resolvedFormat,
        resolvedBitrate: resolvedBitrate,
      );

      final outputPath = download.private
          ? download.path
          : _processPathTemplate(download.path, metadata, extension);
      final outputFile = File(outputPath);
      final overwrite =
          settings['overwriteDownload'] as bool? ??
          settings['overwriteFile'] as bool? ??
          false;
      if (await outputFile.exists() && !overwrite) {
        _log('File already exists; refreshing metadata in ${outputFile.path}');
        if (!download.private) {
          await _postProcess(outputFile, platform, metadata);
        }
        final outputSize = await outputFile.length();
        resolvedBitrate ??= _estimateBitrateKbps(
          outputSize,
          metadata.track.duration,
        );
        _updateProgress(
          outputSize,
          outputSize,
          resolvedFormat: resolvedFormat,
          resolvedBitrate: resolvedBitrate,
        );
        final lyrics = download.private
            ? await _resolveOfflineLyrics(platform, metadata)
            : null;
        await _updateState(
          DownloadStateDart.DONE,
          lyrics: lyrics == null ? null : _lyricsToJson(lyrics),
        );
        return;
      }

      if (cancelToken.isCancelled) return;

      final tempRoot = await _temporaryRoot();
      final tempFile = File(
        p.join(
          tempRoot.path,
          'cache',
          '${download.platformId}_${download.id}.$extension.part',
        ),
      );
      await tempFile.parent.create(recursive: true);
      _log('Requesting audio bytes');
      final segmentUrls = (stream.meta['segmentUrls'] as List?)?.cast<String>();
      final downloaded = segmentUrls == null
          ? await _download(stream.url, tempFile, requestHeaders: stream.requestHeaders)
          : await downloadClearHlsSegments(
              segmentUrls, tempFile,
              requestHeaders: stream.requestHeaders,
              isCancelled: () => cancelToken.isCancelled,
              onProgress: (bytes) => _updateProgress(bytes, 0),
              addCancelListener: cancelToken.onCancel,
              removeCancelListener: cancelToken.removeListener,
            );
      if (cancelToken.isCancelled) return;
      if (downloaded == null) {
        await _updateState(DownloadStateDart.ERROR);
        return;
      }
      resolvedBitrate ??= _estimateBitrateKbps(
        downloaded,
        metadata.track.duration,
      );
      _updateProgress(
        downloaded,
        downloaded,
        resolvedFormat: resolvedFormat,
        resolvedBitrate: resolvedBitrate,
      );

      await _updateState(DownloadStateDart.POST);
      if (cancelToken.isCancelled) return;
      await outputFile.parent.create(recursive: true);
      if (await outputFile.exists()) await outputFile.delete();
      if (stream.requiresDecryption) {
        _log('Decrypting downloaded audio file');
        await platform.getStreamProvider().decryptFile(
          metadata.track.id!,
          tempFile.path,
          outputFile.path,
          stream.meta,
        );
        if (await tempFile.exists()) await tempFile.delete();
      } else {
        await tempFile.copy(outputFile.path);
        await tempFile.delete();
      }

      if (!download.private) {
        _log('Audio file saved; applying optional tags and artwork');
        await _postProcess(outputFile, platform, metadata);
      }
      if (cancelToken.isCancelled) return;
      final offlineLyrics = download.private
          ? await _resolveOfflineLyrics(platform, metadata)
          : null;
      if (cancelToken.isCancelled) return;
      final outputSize = await outputFile.length();
      _updateProgress(outputSize, outputSize);
      await _updateState(
        DownloadStateDart.DONE,
        lyrics: offlineLyrics == null ? null : _lyricsToJson(offlineLyrics),
      );
      _log('Download completed: ${outputFile.path}');
    } catch (error, stackTrace) {
      if (cancelToken.isCancelled) return;
      _error('Download failed: $error\n$stackTrace');
      await _updateState(DownloadStateDart.ERROR);
    }
  }

  Map<String, dynamic> _lyricsToJson(LyricsFull lyrics) => {
    'id': lyrics.id,
    'writers': lyrics.writers,
    'syncedLyrics': lyrics.syncedLyrics?.map((line) => line.toJson()).toList(),
    'errorMessage': lyrics.errorMessage,
    'unsyncedLyrics': lyrics.unsyncedLyrics,
    'unsyncedTranslatedLyrics': lyrics.unsyncedTranslatedLyrics,
    'unsyncedRomanizedLyrics': lyrics.unsyncedRomanizedLyrics,
    'isExplicit': lyrics.isExplicit,
    'copyright': lyrics.copyright,
  };

  Future<LyricsFull?> _resolveOfflineLyrics(
    MusicPlatform nativePlatform,
    PlatformDownloadMetadata metadata, {
    bool allowWhenDisabled = false,
  }) async {
    final resolved = await _resolveOfflineLyricsWithSource(
      nativePlatform,
      metadata,
      allowWhenDisabled: allowWhenDisabled,
    );
    return resolved?.lyrics;
  }

  Future<({LyricsFull lyrics, String source})?> _resolveOfflineLyricsWithSource(
    MusicPlatform nativePlatform,
    PlatformDownloadMetadata metadata, {
    bool allowWhenDisabled = false,
  }) async {
    final track = metadata.track;
    if (!allowWhenDisabled &&
        !(settings['saveOfflineTrackLyrics'] as bool? ?? false)) {
      _log('Skipping offline lyrics: saveOfflineTrackLyrics is disabled');
      return null;
    }
    final savedChoice = _savedLyricsChoice(track);
    final configuredPriority = settings['downloadLyricsProviders'];
    final hasConfiguredPriority =
        configuredPriority is List && configuredPriority.isNotEmpty;
    var resolvedSource = savedChoice ?? 'default';
    try {
      Lyrics? lyrics;
      if (!hasConfiguredPriority &&
          savedChoice != null &&
          savedChoice != 'default' &&
          savedChoice != 'native' &&
          savedChoice.startsWith('platform:')) {
        final platformId = savedChoice.substring('platform:'.length);
        final provider = platformId == nativePlatform.platformId
            ? nativePlatform
            : await createDownloadPlatform(
                platformId,
                settings,
                executeJavaScriptOnRootIsolate: executeJavaScriptOnRootIsolate,
              );
        resolvedSource = 'platform:${provider.platformId}';
        if (provider.platformId == nativePlatform.platformId) {
          lyrics = await _getNativeLyrics(provider, metadata);
        } else {
          final query = nativePlatform.getLyricsSearchQuery(track).trim();
          final queries = query.isEmpty ? const <String>[] : <String>[query];
          for (final query in queries) {
            final results = await provider.search(query);
            final result = results.tracks?.firstOrNull;
            if (result?.id == null) continue;
            lyrics = await provider
                .getLyrics(result!.id!)
                .timeout(const Duration(seconds: 15));
            if (lyrics.isLoaded()) break;
          }
        }
      } else if (!hasConfiguredPriority &&
          savedChoice != null &&
          savedChoice != 'default' &&
          savedChoice != 'native') {
        final separator = savedChoice.indexOf('|');
        final providerId = separator > 0
            ? savedChoice.substring(0, separator)
            : savedChoice;
        final candidateId = separator > 0
            ? savedChoice.substring(separator + 1)
            : null;
        final lyricProvider = LyricsRegistry.instance.get(providerId);
        if (lyricProvider != null) {
          resolvedSource = providerId;
          final lookupTrack = _lyricsLookupTrack(nativePlatform, track);
          final candidates = await lyricProvider.getLyricsCandidates(
            lookupTrack,
          );
          final selected = candidateId == null
              ? null
              : candidates
                    .where((candidate) => candidate.id == candidateId)
                    .firstOrNull;
          lyrics =
              selected?.lyrics ??
              await lyricProvider
                  .getLyrics(lookupTrack)
                  .timeout(const Duration(seconds: 15));
        }
      }

      if (lyrics?.isLoaded() != true) {
        final configuredProviders =
            (settings['downloadLyricsProviders'] as List<dynamic>? ?? const [])
                .whereType<String>()
                .toList();
        final providerIds = configuredProviders.isNotEmpty
            ? [
                if (!configuredProviders.contains('platform:origin'))
                  'platform:origin',
                ...configuredProviders,
              ]
            : [
                'platform:origin',
                ...LyricsRegistry.instance.getAll().map(
                  (provider) => provider.id,
                ),
              ];
        for (final providerId in providerIds) {
          try {
            if (providerId == 'platform:origin') {
              resolvedSource = 'platform:${nativePlatform.platformId}';
              lyrics = await _getNativeLyrics(nativePlatform, metadata);
            } else if (providerId.startsWith('platform:')) {
              final platformId = providerId.substring('platform:'.length);
              // The origin placeholder is the only entry that represents the
              // source platform; never try that platform a second time.
              if (platformId == nativePlatform.platformId) continue;
              final provider = await createDownloadPlatform(
                platformId,
                settings,
                executeJavaScriptOnRootIsolate: executeJavaScriptOnRootIsolate,
              );
              resolvedSource = 'platform:${provider.platformId}';
              lyrics = await _getPlatformDownloadLyrics(
                provider,
                metadata,
                searchPlatform: nativePlatform,
              );
            } else {
              final provider = LyricsRegistry.instance.get(providerId);
              if (provider == null) continue;
              final lookupTrack = _lyricsLookupTrack(nativePlatform, track);
              final candidate = await provider
                  .getLyrics(lookupTrack)
                  .timeout(const Duration(seconds: 15));
              if (candidate.isLoaded()) {
                resolvedSource = provider.id;
                lyrics = candidate;
              }
            }
            if (lyrics?.isLoaded() == true) {
              break;
            }
          } catch (error) {
            _log('Lyrics provider $providerId failed: $error');
          }
        }
      }

      // A configured download priority is authoritative. A previously chosen
      // interactive lyrics record is only a fallback when that priority did
      // not produce usable lyrics, so downloads do not appear to ignore the
      // order selected in Download Settings.
      if (lyrics?.isLoaded() != true &&
          hasConfiguredPriority &&
          savedChoice != null &&
          savedChoice != 'default' &&
          savedChoice != 'native') {
        if (savedChoice.startsWith('platform:')) {
          final platformId = savedChoice.substring('platform:'.length);
          final provider = platformId == nativePlatform.platformId
              ? nativePlatform
              : await createDownloadPlatform(
                  platformId,
                  settings,
                  executeJavaScriptOnRootIsolate:
                      executeJavaScriptOnRootIsolate,
                );
          resolvedSource = 'platform:${provider.platformId}';
          lyrics = provider.platformId == nativePlatform.platformId
              ? await _getNativeLyrics(provider, metadata)
              : await _getPlatformDownloadLyrics(provider, metadata);
        } else {
          final separator = savedChoice.indexOf('|');
          final providerId = separator > 0
              ? savedChoice.substring(0, separator)
              : savedChoice;
          final lyricProvider = LyricsRegistry.instance.get(providerId);
          if (lyricProvider != null) {
            resolvedSource = providerId;
            final lookupTrack = _lyricsLookupTrack(nativePlatform, track);
            final candidates = await lyricProvider.getLyricsCandidates(
              lookupTrack,
            );
            final candidateId = separator > 0
                ? savedChoice.substring(separator + 1)
                : null;
            final selected = candidateId == null
                ? null
                : candidates
                      .where((candidate) => candidate.id == candidateId)
                      .firstOrNull;
            lyrics =
                selected?.lyrics ??
                await lyricProvider
                    .getLyrics(lookupTrack)
                    .timeout(const Duration(seconds: 15));
          }
        }
      }

      if (lyrics?.isLoaded() != true) {
        if (nativePlatform.capabilities.supportsLyrics) {
          resolvedSource = 'platform:${nativePlatform.platformId}';
          lyrics = await _getNativeLyrics(nativePlatform, metadata);
        } else {
          final lrclib = LyricsRegistry.instance.get('lrclib');
          resolvedSource = 'lrclib';
          lyrics = lrclib == null
              ? null
              : await lrclib
                    .getLyrics(_lyricsLookupTrack(nativePlatform, track))
                    .timeout(const Duration(seconds: 15));
        }
      }
      if (lyrics?.isLoaded() != true) {
        _log(
          'No offline lyrics found for ${track.id} (${track.title}) '
          'using $resolvedSource',
        );
        return null;
      }
      final loadedLyrics = lyrics!;
      _log(
        'Resolved offline lyrics for ${track.id} (${track.title}) '
        'using $resolvedSource: '
        '${loadedLyrics.syncedLyrics?.length ?? 0} synced lines, '
        '${loadedLyrics.syncedLyrics?.fold<int>(0, (total, line) => total + (line.words?.length ?? 0)) ?? 0} synced words, '
        'unsynced=${loadedLyrics.unsyncedLyrics?.isNotEmpty == true}',
      );
      return (
        lyrics: LyricsFull(
          id: loadedLyrics.id,
          writers: loadedLyrics.writers,
          syncedLyrics: loadedLyrics.syncedLyrics,
          unsyncedLyrics: loadedLyrics.unsyncedLyrics,
          unsyncedTranslatedLyrics: loadedLyrics.unsyncedTranslatedLyrics,
          unsyncedRomanizedLyrics: loadedLyrics.unsyncedRomanizedLyrics,
          isExplicit: loadedLyrics.isExplicit,
          copyright: loadedLyrics.copyright,
        ),
        source: resolvedSource,
      );
    } catch (error, stackTrace) {
      _error('Could not save selected offline lyrics: $error\n$stackTrace');
      return null;
    }
  }

  Future<Lyrics?> _getNativeLyrics(
    MusicPlatform platform,
    PlatformDownloadMetadata metadata,
  ) async {
    if (metadata.track.lyrics?.isLoaded() == true) {
      return metadata.track.lyrics;
    }
    final trackId = metadata.lyricsTrackId ?? metadata.track.id;
    if (trackId == null) return null;
    var lyrics = await platform
        .getLyrics(trackId)
        .timeout(const Duration(seconds: 15));
    if (!lyrics.isLoaded() && metadata.track.fallback?.id != null) {
      lyrics = await platform
          .getLyrics(metadata.track.fallback!.id!)
          .timeout(const Duration(seconds: 15));
    }
    return lyrics;
  }

  Track _lyricsLookupTrack(MusicPlatform originPlatform, Track track) {
    final query = originPlatform.getLyricsSearchQuery(track).trim();
    if (query.isEmpty || originPlatform.platformId != 'neurokaraoke') {
      return track;
    }
    final separator = query.indexOf(' - ');
    final artist = separator > 0
        ? query.substring(0, separator).trim()
        : track.artistString?.trim() ?? '';
    final title = separator > 0 ? query.substring(separator + 3).trim() : query;
    if (title.isEmpty) return track;
    return Track(
      id: track.id,
      title: title,
      album: track.album,
      duration: track.duration,
      albumArt: track.albumArt,
      artists: artist.isEmpty
          ? track.artists
          : [Artist(name: artist, platformId: track.platformId)],
      displayArtistName: artist.isEmpty ? track.displayArtistName : artist,
      platformId: track.platformId,
    );
  }

  Future<Lyrics?> _getPlatformDownloadLyrics(
    MusicPlatform platform,
    PlatformDownloadMetadata metadata, {
    MusicPlatform? searchPlatform,
  }) async {
    final track = metadata.track;
    if (platform.platformId == metadata.track.platformId) {
      return _getNativeLyrics(platform, metadata);
    }
    final query = (searchPlatform ?? platform)
        .getLyricsSearchQuery(track)
        .trim();
    final queries = query.isEmpty ? const <String>[] : <String>[query];
    for (final query in queries) {
      final results = await platform
          .search(query)
          .timeout(const Duration(seconds: 15));
      final result = results.tracks?.firstOrNull;
      if (result?.id == null) continue;
      final lyrics = await platform
          .getLyrics(result!.id!)
          .timeout(const Duration(seconds: 15));
      if (lyrics.isLoaded()) return lyrics;
    }
    return null;
  }

  String? _savedLyricsChoice(Track track) {
    final title = (track.title ?? '').trim().toLowerCase();
    if (title.isEmpty) return null;
    final artist = (track.artistString ?? '').trim().toLowerCase();
    final choices = settings['lyricsChoices'];
    if (choices is! Map) return null;
    final primaryKey = '$title|$artist';
    final exact = choices[primaryKey];
    if (exact is String) return exact;
    for (final entry in choices.entries) {
      if (entry.key is String &&
          (entry.key as String).startsWith('$primaryKey|') &&
          entry.value is String) {
        return entry.value as String;
      }
    }
    for (final entry in choices.entries) {
      if (entry.key is String &&
          (entry.key as String).startsWith('$title|') &&
          entry.value is String) {
        return entry.value as String;
      }
    }
    return null;
  }

  int? _estimateBitrateKbps(int bytes, Duration? duration) {
    if (bytes <= 0 || duration == null || duration <= Duration.zero) {
      return null;
    }
    final kbps = (bytes * 8 / 1000 / duration.inMilliseconds * 1000).round();
    return kbps > 0 ? kbps : null;
  }

  AudioQuality _qualityFromIndex(int index) {
    if (index < 0 || index >= AudioQuality.values.length) {
      return AudioQuality.MP3_320;
    }
    final quality = AudioQuality.values[index];
    return quality == AudioQuality.ASK ? AudioQuality.MP3_320 : quality;
  }

  Future<Directory> _temporaryRoot() async {
    if (Platform.isAndroid || Platform.isIOS) {
      return await getExternalStorageDirectory() ??
          await getFlavorSupportDirectory();
    }
    return getFlavorSupportDirectory();
  }

  Future<int?> _download(
    String url,
    File outputFile, {
    Map<String, String> requestHeaders = const {},
  }) async {
    HttpClient? client;
    IOSink? sink;
    void abortClient() => client?.close(force: true);
    cancelToken.onCancel(abortClient);
    try {
      if (cancelToken.isCancelled) return null;
      var startByte = await outputFile.exists() ? await outputFile.length() : 0;
      client = HttpClient();
      final expectedLength = await _contentLength(
        client,
        url,
        requestHeaders: requestHeaders,
      );
      if (cancelToken.isCancelled) return null;
      final request = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 20));
      requestHeaders.forEach(request.headers.set);
      if (startByte > 0) {
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=$startByte-');
      }
      final response = await request.close().timeout(
        const Duration(seconds: 20),
      );
      if (cancelToken.isCancelled) return null;
      if (response.statusCode != HttpStatus.ok &&
          response.statusCode != HttpStatus.partialContent) {
        _error('HTTP ${response.statusCode} from stream URL');
        return null;
      }

      if (startByte > 0 && response.statusCode == HttpStatus.ok) {
        startByte = 0;
      }
      final total = response.contentLength > 0
          ? startByte + response.contentLength
          : expectedLength > 0
          ? expectedLength
          : 0;
      var received = startByte;
      sink = outputFile.openWrite(
        mode: startByte > 0 ? FileMode.append : FileMode.write,
      );
      await for (final chunk in response.timeout(const Duration(seconds: 30))) {
        if (cancelToken.isCancelled) return null;
        sink.add(chunk);
        received += chunk.length;
        _updateProgress(received, total);
        // Some progressive audio endpoints keep the response open after
        // sending the number of bytes they advertised. Once the declared
        // payload is complete, finish the file instead of waiting forever
        // for the server to close the connection.
        if (total > 0 && received >= total) {
          _log('Received the declared stream length ($received bytes)');
          break;
        }
      }
      if (cancelToken.isCancelled) return null;
      await sink.flush();
      await sink.close();
      sink = null;
      final resolvedTotal = total > 0 ? total : received;
      _updateProgress(received, resolvedTotal);
      return received;
    } catch (error) {
      if (cancelToken.isCancelled) return null;
      _error('HTTP download failed: $error');
      return null;
    } finally {
      cancelToken.removeListener(abortClient);
      await sink?.close();
      client?.close(force: true);
    }
  }

  Future<int> _contentLength(
    HttpClient client,
    String url, {
    Map<String, String> requestHeaders = const {},
  }) async {
    try {
      final request = await client
          .headUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 8));
      requestHeaders.forEach(request.headers.set);
      final response = await request.close().timeout(
        const Duration(seconds: 8),
      );
      final length = response.contentLength;
      await response.drain<void>().timeout(const Duration(seconds: 8));
      return length > 0 ? length : 0;
    } catch (_) {
      return 0;
    }
  }

  Future<void> _postProcess(
    File outputFile,
    MusicPlatform platform,
    PlatformDownloadMetadata metadata,
  ) async {
    Uint8List? coverBytes;
    if (metadata.coverUrl?.isNotEmpty == true) {
      try {
        final response = await http
            .get(Uri.parse(metadata.coverUrl!))
            .timeout(const Duration(seconds: 20));
        if (response.statusCode == HttpStatus.ok) {
          coverBytes = response.bodyBytes;
        }
      } catch (error) {
        _error('Cover download failed: $error');
      }
    }

    if ((settings['cropDownloadArtwork'] as bool? ?? false) &&
        coverBytes != null) {
      coverBytes = await _cropArtwork(coverBytes);
    }

    Lyrics? lyrics;
    String resolvedLyricsSource = 'default';
    final enabledTags = (settings['tags'] as List<dynamic>? ?? const []);
    final needsLyrics =
        (settings['downloadLyrics'] as bool? ?? false) ||
        enabledTags.contains('lyrics');
    if (needsLyrics && metadata.lyricsTrackId != null) {
      try {
        final resolved = await _resolveOfflineLyricsWithSource(
          platform,
          metadata,
          allowWhenDisabled: true,
        ).timeout(const Duration(seconds: 60));
        lyrics = resolved?.lyrics;
        if (resolved != null) {
          resolvedLyricsSource = resolved.source;
        }
      } catch (error) {
        _error('Lyrics download failed: $error');
      }
    }

    final effectiveTranslationMode = resolveDownloadLyricsTranslationMode(
      settings,
      resolvedLyricsSource,
    );

    if ((settings['trackCover'] as bool? ?? false) && coverBytes != null) {
      await File(_sidecarPath(outputFile, 'jpg')).writeAsBytes(coverBytes);
    }
    if ((settings['albumCover'] as bool? ?? false) && coverBytes != null) {
      final albumCover = File(p.join(outputFile.parent.path, 'cover.jpg'));
      if (!await albumCover.exists()) await albumCover.writeAsBytes(coverBytes);
    }
    if (settings['nomediaFiles'] as bool? ?? false) {
      final nomedia = File(p.join(outputFile.parent.path, '.nomedia'));
      if (!await nomedia.exists()) await nomedia.create();
    }

    await _tagFile(
      outputFile,
      metadata,
      lyrics,
      coverBytes,
      translationMode: effectiveTranslationMode,
    );
    // Enhanced LRC uses per-word timestamps where available. If the provider
    // only supplies ordinary synchronized lines (or translations are enabled,
    // which strips word sync to preserve clean line-level timing), _generateLrc
    // writes standard line-timed LRC instead.
    if ((settings['downloadLyrics'] as bool? ?? false) &&
        lyrics?.syncedLyrics?.isNotEmpty == true) {
      final useEnhancedLrc = settings['downloadEnhancedLrc'] as bool? ?? false;
      await File(_sidecarPath(outputFile, 'lrc')).writeAsString(
        _generateLrc(
          metadata,
          lyrics!,
          enhanced: useEnhancedLrc,
          translationMode: effectiveTranslationMode,
        ),
      );
    }
  }

  Future<Uint8List> _cropArtwork(Uint8List bytes) async {
    try {
      return await Isolate.run(() => _cropArtworkToSquare(bytes));
    } catch (error) {
      _log('Artwork crop failed; keeping original artwork: $error');
      return bytes;
    }
  }

  Future<void> _tagFile(
    File audioFile,
    PlatformDownloadMetadata metadata,
    Lyrics? lyrics,
    Uint8List? coverBytes, {
    String translationMode = 'none',
  }) async {
    try {
      final enabled = settings['tags'] as List<dynamic>? ?? const [];
      final separator = settings['artistSeparator'] as String? ?? ', ';
      final tags = <MetadataTag>[];
      final isWebmContainer = await _isWebmContainer(audioFile);

      void textTag(String setting, String tag, Object? value) {
        final stringValue = value?.toString();
        if (enabled.contains(setting) && stringValue?.isNotEmpty == true) {
          tags.add(MetadataTag.text(tag, stringValue!));
        }
      }

      textTag('title', CommonTags.title, metadata.title);
      textTag('album', CommonTags.album, metadata.album);
      textTag('artist', CommonTags.artist, metadata.artists?.join(separator));
      textTag('albumArtist', CommonTags.albumArtist, metadata.albumArtist);
      textTag('track', CommonTags.track, metadata.trackNumber);
      textTag('disc', CommonTags.disc, metadata.discNumber);
      textTag('trackTotal', CommonTags.trackTotal, metadata.trackTotal);
      textTag('date', CommonTags.date, metadata.releaseDate);
      textTag('genre', CommonTags.genre, metadata.genre);
      textTag('bpm', CommonTags.bpm, metadata.bpm);
      textTag('label', CommonTags.label, metadata.label);
      textTag('isrc', CommonTags.isrc, metadata.isrc);
      textTag('upc', CommonTags.barcode, metadata.upc);
      final unsyncedLyrics = formatDownloadUnsyncedLyrics(
        lyrics,
        translationMode: translationMode,
      );
      final lowerPath = audioFile.path.toLowerCase();
      final isMp3File = lowerPath.endsWith('.mp3');
      final isVorbisCommentFile =
          lowerPath.endsWith('.flac') ||
          lowerPath.endsWith('.ogg') ||
          lowerPath.endsWith('.opus');
      final shouldEmbedUnsyncedLyrics =
          enabled.contains('lyrics') && unsyncedLyrics?.isNotEmpty == true;
      if (shouldEmbedUnsyncedLyrics && !isMp3File) {
        tags.add(MetadataTag.text(CommonTags.lyrics, unsyncedLyrics!));
        if (isVorbisCommentFile) {
          tags.add(MetadataTag.text('UNSYNCEDLYRICS', unsyncedLyrics));
        }
      }
      if (enabled.contains('replayGain')) {
        final reportedLoudness = metadata.track.loudnessDb;
        if (reportedLoudness != null && reportedLoudness.isFinite) {
          // Saturn stores absolute LUFS when available. YouTube Music's value
          // is an offset from -14 LUFS, matching the normalizer's convention.
          final trackLufs = reportedLoudness <= -5.0
              ? reportedLoudness
              : -14.0 + reportedLoudness;
          final gainDb = -18.0 - trackLufs;
          final signedGain = gainDb >= 0
              ? '+${gainDb.toStringAsFixed(2)}'
              : gainDb.toStringAsFixed(2);
          tags.add(MetadataTag.text('REPLAYGAIN_TRACK_GAIN', '$signedGain dB'));
          tags.add(
            MetadataTag.text('REPLAYGAIN_REFERENCE_LOUDNESS', '89.0 dB'),
          );
        }
      }

      if (enabled.contains('contributors')) {
        final contributors = metadata.contributors;
        textTag(
          'contributors',
          CommonTags.composer,
          contributors?.composers?.join(separator),
        );
        textTag(
          'contributors',
          CommonTags.comment,
          contributors?.engineers?.join(separator),
        );
        textTag('contributors', 'MIXER', contributors?.mixers?.join(separator));
        textTag(
          'contributors',
          'PRODUCER',
          contributors?.producers?.join(separator),
        );
        textTag(
          'contributors',
          'AUTHOR',
          contributors?.authors?.join(separator),
        );
        textTag(
          'contributors',
          'WRITER',
          contributors?.writers?.join(separator),
        );
        final lyricist = contributors?.authors?.isNotEmpty == true
            ? contributors!.authors!.join(separator)
            : contributors?.writers?.isNotEmpty == true
            ? contributors!.writers!.join(separator)
            : lyrics?.writers?.trim();
        textTag('contributors', CommonTags.lyricist, lyricist);
      }
      for (final entry in metadata.extraTags.entries) {
        tags.add(MetadataTag.text(entry.key, entry.value));
      }
      if (enabled.contains('art') && coverBytes != null && !isWebmContainer) {
        tags.add(MetadataTag.binary(CommonTags.albumArt, coverBytes));
      } else if (enabled.contains('art') &&
          coverBytes != null &&
          isWebmContainer) {
        _log(
          'Skipping embedded artwork for WebM container ${audioFile.path}; '
          'MetaTagger does not support WebM artwork',
        );
      }
      if (tags.isNotEmpty) {
        await MetaTagger().writeTags(audioFile.path, tags);
      }
      if (shouldEmbedUnsyncedLyrics && isMp3File) {
        final mp3Bytes = await audioFile.readAsBytes();
        final updatedBytes = embedMp3UnsyncedLyricsBytes(
          mp3Bytes,
          unsyncedLyrics!,
        );
        await audioFile.writeAsBytes(updatedBytes);
      }
    } catch (error, stackTrace) {
      _error('Tagging failed: $error\n$stackTrace');
    }
  }

  Future<bool> _isWebmContainer(File file) async {
    try {
      final handle = await file.open();
      try {
        final header = await handle.read(4);
        // WebM and Matroska files use the EBML document signature.
        return header.length == 4 &&
            header[0] == 0x1a &&
            header[1] == 0x45 &&
            header[2] == 0xdf &&
            header[3] == 0xa3;
      } finally {
        await handle.close();
      }
    } catch (error) {
      _log('Could not inspect audio container before tagging: $error');
      return false;
    }
  }

  String _generateLrc(
    PlatformDownloadMetadata metadata,
    Lyrics lyrics, {
    bool enhanced = false,
    String translationMode = 'none',
  }) => generateDownloadLrc(
    metadata,
    lyrics,
    enhanced: enhanced,
    translationMode: translationMode,
  );

  String _processPathTemplate(
    String template,
    PlatformDownloadMetadata metadata,
    String extension,
  ) {
    var result = template;
    final artists = metadata.artists ?? const <String>[];
    final separator = settings['artistSeparator'] as String? ?? ', ';
    final replacements = <String, String>{
      '%title%': _sanitize(metadata.title ?? ''),
      '%album%': _sanitize(metadata.album ?? ''),
      '%albumArtist%': _sanitize(metadata.albumArtist ?? ''),
      '%artists%': _sanitize(artists.join(separator)),
      '%artist%': _sanitize(artists.isEmpty ? '' : artists.first),
      '%trackNumber%': (metadata.trackNumber ?? 1).toString(),
      '%0trackNumber%': (metadata.trackNumber ?? 1).toString().padLeft(2, '0'),
      '%date%': metadata.releaseDate ?? '',
      '%year%': metadata.releaseDate?.split('-').first ?? '',
    };
    for (final entry in replacements.entries) {
      result = result.replaceAll(entry.key, entry.value);
    }
    result = result
        .replaceAll(RegExp(r'/\.+'), '/')
        .replaceAll(RegExp(r'\\\.+'), '\\');
    final currentExtension = p.extension(result).toLowerCase();
    const audioExtensions = {'.mp3', '.flac', '.ogg', '.opus', '.m4a', '.aac'};
    if (!audioExtensions.contains(currentExtension)) {
      result = '$result.$extension';
    }
    return result;
  }

  String _extensionFor(PlatformDownloadMetadata metadata, String streamFormat) {
    final provided = metadata.fileExtension
        ?.replaceFirst('.', '')
        .toLowerCase();
    if (provided?.isNotEmpty == true) return provided!;
    final normalized = streamFormat.toLowerCase();
    if (normalized == 'mpeg') return 'mp3';
    return normalized.isEmpty ? 'mp3' : normalized;
  }

  String _sidecarPath(File audioFile, String extension) =>
      p.setExtension(audioFile.path, '.$extension');

  String _sanitize(String input) => input
      .replaceAll(RegExp(r'[<>:"/\\|?*]'), '_')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

/// Normalizes a resolved lyrics source identifier to the visibility key format
/// used by the lyrics screen (`platform:<id>` or `provider:<id>`).
String _lyricsTranslationVisibilityKey(String resolvedSource) {
  if (resolvedSource.startsWith('platform:') ||
      resolvedSource.startsWith('provider:') ||
      resolvedSource == 'offline' ||
      resolvedSource == 'default') {
    return resolvedSource;
  }
  return 'provider:$resolvedSource';
}

/// Returns the effective lyrics translation download mode for [resolvedSource],
/// respecting both the download setting (`downloadLyricsTranslationMode`) and
/// the user's per-provider translation toggle (`lyricsTranslationVisibility`)
/// from the lyrics page (which defaults to `true` when unset).
String resolveDownloadLyricsTranslationMode(
  Map<String, dynamic> settings,
  String resolvedSource,
) {
  final configuredMode =
      settings['downloadLyricsTranslationMode'] as String? ?? 'none';
  if (configuredMode != 'newline' && configuredMode != 'translation_only') {
    return 'none';
  }
  final visibility = settings['lyricsTranslationVisibility'];
  if (visibility is Map) {
    final key = _lyricsTranslationVisibilityKey(resolvedSource);
    final enabled = visibility[key] ?? visibility[resolvedSource];
    if (enabled is bool && !enabled) {
      return 'none';
    }
  }
  return configuredMode;
}

/// Formats synchronized lyrics into `.lrc` content.
///
/// When [translationMode] is `'newline'` or `'translation_only'` and the lyrics
/// include synced translations, word-level Enhanced LRC timestamps are stripped
/// in favor of clean line-level timestamps (`[mm:ss.hh]`).
String generateDownloadLrc(
  PlatformDownloadMetadata metadata,
  Lyrics lyrics, {
  bool enhanced = false,
  String translationMode = 'none',
}) {
  final output = StringBuffer();
  if (metadata.artists?.isNotEmpty == true) {
    output.writeln('[ar:${metadata.artists!.join(', ')}]');
  }
  if (metadata.album?.isNotEmpty == true) {
    output.writeln('[al:${metadata.album}]');
  }
  if (metadata.title?.isNotEmpty == true) {
    output.writeln('[ti:${metadata.title}]');
  }

  final lines = lyrics.syncedLyrics ?? const <SynchronizedLyric>[];
  final hasSyncedTranslations = lines.any(
    (line) => line.translatedText?.trim().isNotEmpty == true,
  );
  final useTranslations =
      hasSyncedTranslations &&
      (translationMode == 'newline' || translationMode == 'translation_only');
  // Strip word sync when writing translated LRC lines; word timestamps only
  // match the original language words and do not align with translations.
  final useEnhanced = enhanced && !useTranslations;

  for (final line in lines) {
    // Provider timestamps are not consistently LRC-formatted. NeuroKaraoke,
    // for example, supplies hh:mm:ss.fffffff; write a canonical mm:ss.hh
    // timestamp from the already-parsed offset instead of copying it raw.
    final timestamp = _formatLrcTimestamp(line.offset) ?? line.lrcTimestamp;
    if (timestamp == null) continue;
    final wrapped = timestamp.startsWith('[') ? timestamp : '[$timestamp]';

    if (useTranslations) {
      final original = line.text;
      final translation = line.translatedText?.trim();
      final hasTranslation = translation != null && translation.isNotEmpty;
      if (translationMode == 'translation_only') {
        if (hasTranslation) {
          output.writeln('$wrapped$translation');
        } else if (original != null) {
          output.writeln('$wrapped$original');
        }
      } else {
        // 'newline': write original line then translated line at the same
        // line-level timestamp.
        if (original != null) {
          output.writeln('$wrapped$original');
        }
        if (hasTranslation && translation != original?.trim()) {
          output.writeln('$wrapped$translation');
        }
      }
    } else if (useEnhanced && line.words?.isNotEmpty == true) {
      final body = StringBuffer(wrapped);
      for (final word in line.words!) {
        final wordTimestamp = _formatLrcTimestamp(word.offset);
        if (wordTimestamp == null) continue;
        body
          ..write('<$wordTimestamp>')
          ..write(word.text);
      }
      final lastWord = line.words!.last;
      final endTimestamp = _formatLrcTimestamp(
        lastWord.offset + lastWord.duration,
      );
      if (endTimestamp != null) body.write('<$endTimestamp>');
      output.writeln(body);
    } else if (line.text != null) {
      output.writeln('$wrapped${line.text}');
    }
  }
  return output.toString();
}

String? _plainUnsyncedLyrics(Lyrics lyrics) {
  final unsynced = lyrics.unsyncedLyrics?.trim();
  if (unsynced != null && unsynced.isNotEmpty) {
    return lyrics.unsyncedLyrics;
  }
  final syncedLines = lyrics.syncedLyrics;
  if (syncedLines == null || syncedLines.isEmpty) return null;
  final lines = syncedLines
      .map((line) => line.text?.trimRight())
      .whereType<String>()
      .where((line) => line.isNotEmpty)
      .toList();
  if (lines.isEmpty) return null;
  return lines.join('\n');
}

/// Formats unsynchronized lyrics for embedded audio tags according to
/// [translationMode].
String? formatDownloadUnsyncedLyrics(
  Lyrics? lyrics, {
  String translationMode = 'none',
}) {
  if (lyrics == null) return null;
  if (translationMode != 'newline' && translationMode != 'translation_only') {
    return _plainUnsyncedLyrics(lyrics);
  }

  final syncedLines = lyrics.syncedLyrics ?? const <SynchronizedLyric>[];
  final hasSyncedTranslations = syncedLines.any(
    (line) => line.translatedText?.trim().isNotEmpty == true,
  );
  final unsyncedTranslation = lyrics.unsyncedTranslatedLyrics?.trim();
  final hasUnsyncedTranslation =
      unsyncedTranslation != null && unsyncedTranslation.isNotEmpty;

  if (translationMode == 'translation_only') {
    if (hasUnsyncedTranslation) return unsyncedTranslation;
    if (hasSyncedTranslations) {
      return syncedLines
          .map((line) {
            final translated = line.translatedText?.trim();
            if (translated != null && translated.isNotEmpty) return translated;
            return line.text ?? '';
          })
          .join('\n');
    }
    return _plainUnsyncedLyrics(lyrics);
  }

  // 'newline' mode
  if (hasSyncedTranslations) {
    final buffer = StringBuffer();
    for (final line in syncedLines) {
      final original = line.text;
      final translated = line.translatedText?.trim();
      if (original != null) {
        if (buffer.isNotEmpty) buffer.writeln();
        buffer.write(original);
      }
      if (translated != null &&
          translated.isNotEmpty &&
          translated != original?.trim()) {
        if (buffer.isNotEmpty) buffer.writeln();
        buffer.write(translated);
      }
    }
    return buffer.isEmpty ? _plainUnsyncedLyrics(lyrics) : buffer.toString();
  }

  if (hasUnsyncedTranslation) {
    final original = _plainUnsyncedLyrics(lyrics)?.trim();
    if (original == null || original.isEmpty) return unsyncedTranslation;
    final originalLines = original.split('\n');
    final translatedLines = unsyncedTranslation.split('\n');
    if (originalLines.length == translatedLines.length) {
      final buffer = StringBuffer();
      for (var i = 0; i < originalLines.length; i++) {
        if (i > 0) buffer.writeln();
        buffer.write(originalLines[i]);
        final translated = translatedLines[i].trim();
        if (translated.isNotEmpty && translated != originalLines[i].trim()) {
          buffer
            ..writeln()
            ..write(translated);
        }
      }
      return buffer.toString();
    }
    return '$original\n\n$unsyncedTranslation';
  }

  return _plainUnsyncedLyrics(lyrics);
}

List<int> _encodeId3SynchsafeInt(int value) => <int>[
  (value >> 21) & 0x7F,
  (value >> 14) & 0x7F,
  (value >> 7) & 0x7F,
  value & 0x7F,
];

int _decodeId3SynchsafeInt(Uint8List bytes, int offset) =>
    ((bytes[offset] & 0x7F) << 21) |
    ((bytes[offset + 1] & 0x7F) << 14) |
    ((bytes[offset + 2] & 0x7F) << 7) |
    (bytes[offset + 3] & 0x7F);

/// Embeds a standard ID3v2.4 `USLT` (unsynchronized lyrics) frame into [bytes].
///
/// `metatagger`'s `Mp3Writer` maps `CommonTags.lyrics` to a custom `TXXX`
/// frame, which most music players ignore. This helper inserts (or replaces) a
/// standard `USLT` frame inside the ID3v2.4 header while preserving all other
/// frames and audio data.
Uint8List embedMp3UnsyncedLyricsBytes(Uint8List bytes, String lyrics) {
  final textBytes = utf8.encode(lyrics);
  final usltPayload = <int>[
    0x03, // UTF-8 text encoding
    0x78, 0x78, 0x78, // ISO-639-2 language: "xxx" (undetermined)
    0x00, // Empty content descriptor (null-terminated)
    ...textBytes,
  ];
  final usltFrame = <int>[
    0x55, 0x53, 0x4C, 0x54, // "USLT"
    ..._encodeId3SynchsafeInt(usltPayload.length),
    0x00, 0x00, // Frame flags
    ...usltPayload,
  ];

  const paddingSize = 10;
  final hasId3Header =
      bytes.length >= 10 &&
      bytes[0] == 0x49 &&
      bytes[1] == 0x44 &&
      bytes[2] == 0x33;

  if (!hasId3Header) {
    final header = <int>[
      0x49, 0x44, 0x33, // "ID3"
      0x04, 0x00, // ID3v2.4.0
      0x00, // Flags
      ..._encodeId3SynchsafeInt(usltFrame.length + paddingSize),
    ];
    return Uint8List.fromList(<int>[
      ...header,
      ...usltFrame,
      ...List<int>.filled(paddingSize, 0),
      ...bytes,
    ]);
  }

  final majorVersion = bytes[3];
  if (majorVersion != 0x04) {
    // Only rewrite ID3v2.4 headers (the format MetaTagger writes).
    return bytes;
  }

  final flags = bytes[5];
  final hasExtendedHeader = (flags & 0x40) != 0;
  final hasFooter = (flags & 0x10) != 0;
  final oldBodySize = _decodeId3SynchsafeInt(bytes, 6);
  final tagBodyEnd = 10 + oldBodySize;
  final audioStart = tagBodyEnd + (hasFooter ? 10 : 0);
  if (audioStart > bytes.length) return bytes;

  var cursor = 10;
  final preservedFrames = <int>[];
  if (hasExtendedHeader) {
    if (cursor + 4 > tagBodyEnd) return bytes;
    final extSize = _decodeId3SynchsafeInt(bytes, cursor);
    if (extSize < 6 || cursor + extSize > tagBodyEnd) return bytes;
    preservedFrames.addAll(bytes.sublist(cursor, cursor + extSize));
    cursor += extSize;
  }

  while (cursor + 10 <= tagBodyEnd) {
    if (bytes[cursor] == 0x00) break; // Reached ID3 padding.
    final frameSize = _decodeId3SynchsafeInt(bytes, cursor + 4);
    final frameEnd = cursor + 10 + frameSize;
    if (frameEnd > tagBodyEnd) break;
    final isExistingUslt =
        bytes[cursor] == 0x55 &&
        bytes[cursor + 1] == 0x53 &&
        bytes[cursor + 2] == 0x4C &&
        bytes[cursor + 3] == 0x54;
    if (!isExistingUslt) {
      preservedFrames.addAll(bytes.sublist(cursor, frameEnd));
    }
    cursor = frameEnd;
  }

  final newBodySize = preservedFrames.length + usltFrame.length + paddingSize;
  final newHeader = <int>[
    0x49, 0x44, 0x33, // "ID3"
    0x04, 0x00, // ID3v2.4.0
    flags & ~0x10, // Clear footer flag since we do not emit a footer
    ..._encodeId3SynchsafeInt(newBodySize),
  ];

  return Uint8List.fromList(<int>[
    ...newHeader,
    ...preservedFrames,
    ...usltFrame,
    ...List<int>.filled(paddingSize, 0),
    ...bytes.sublist(audioStart),
  ]);
}

String? _formatLrcTimestamp(Duration? offset) {
  if (offset == null) return null;
  final minutes = offset.inMinutes.toString().padLeft(2, '0');
  final seconds = offset.inSeconds.remainder(60).toString().padLeft(2, '0');
  final hundredths = (offset.inMilliseconds.remainder(1000) ~/ 10)
      .toString()
      .padLeft(2, '0');
  return '$minutes:$seconds.$hundredths';
}

Uint8List _cropArtworkToSquare(Uint8List bytes) {
  final decoded = img.decodeImage(bytes);
  if (decoded == null || decoded.width == decoded.height) return bytes;
  final side = decoded.width < decoded.height ? decoded.width : decoded.height;
  final cropped = img.copyCrop(
    decoded,
    x: (decoded.width - side) ~/ 2,
    y: (decoded.height - side) ~/ 2,
    width: side,
    height: side,
  );
  return Uint8List.fromList(img.encodeJpg(cropped, quality: 95));
}
