import '../utils/app_config.dart';
import 'dart:async';
import 'dart:convert';
import 'package:universal_io/io.dart';

import 'package:file_picker/file_picker.dart';
import 'package:filesize/filesize.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;
import 'package:silky_scroll/silky_scroll.dart';
import 'package:saturn/ui/smooth_scroll_config.dart';

import '../api/download.dart';
import '../settings.dart';
import '../translations.i18n.dart';
import 'elements.dart';
import 'cached_image.dart';
import 'tiles.dart';

final _log = Logger('DownloadsScreen');

class _DownloadsEmptyState extends StatelessWidget {
  const _DownloadsEmptyState();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.download_for_offline_outlined,
              size: 44,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 18),
            Text(
              'No downloads yet'.i18n,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class DownloadsScreen extends StatefulWidget {
  const DownloadsScreen({super.key});

  @override
  _DownloadsScreenState createState() => _DownloadsScreenState();
}

class _DownloadsScreenState extends State<DownloadsScreen> {
  List<Download> downloads = [];
  StreamSubscription? _stateSubscription;
  Timer? _reloadDebouncer;
  bool _needsReload = false;
  final Map<int, Map<String, dynamic>> _latestActiveProgress = {};
  final Set<int> _terminalDownloadIds = <int>{};

  //Sublists
  List<Download> get downloading => downloads
      .where(
        (d) =>
            d.state == DownloadState.DOWNLOADING ||
            d.state == DownloadState.POST,
      )
      .toList();
  List<Download> get queued =>
      downloads.where((d) => d.state == DownloadState.NONE).toList();
  List<Download> get failed => downloads
      .where(
        (d) =>
            d.state == DownloadState.ERROR ||
            d.state == DownloadState.PLATFORM_ERROR,
      )
      .toList();
  List<Download> get unavailable =>
      downloads.where((d) => d.state == DownloadState.UNAVAILABLE).toList();
  List<Download> get finished =>
      downloads.where((d) => d.state == DownloadState.DONE).toList();

  Future _load() async {
    _log.info('[DownloadsScreen] _load() called');
    //Load downloads
    List<Download> d = await downloadManager.getDownloads();
    _log.info(
      '[DownloadsScreen] Loaded ${d.length} downloads - downloading: ${d.where((x) => x.state == DownloadState.DOWNLOADING).length}, queued: ${d.where((x) => x.state == DownloadState.NONE).length}, failed: ${d.where((x) => x.state == DownloadState.ERROR || x.state == DownloadState.PLATFORM_ERROR).length}, done: ${d.where((x) => x.state == DownloadState.DONE).length}',
    );
    if (!mounted) return;
    // A database reload can race with progress events and return an older
    // snapshot. Keep the live worker values for downloads that are still active.
    for (final download in d) {
      final id = download.id;
      if (id == null) continue;
      final live = _latestActiveProgress[id];
      if (live != null &&
          (live['state'] == DownloadState.DOWNLOADING.index ||
              live['state'] == DownloadState.POST.index)) {
        download.updateFromJson(live);
      }
    }
    setState(() => downloads = d);
  }

  @override
  void initState() {
    _log.info('[DownloadsScreen] initState() called');
    _load();

    //Subscribe to state update
    _stateSubscription = downloadManager.serviceEvents.stream.listen((e) {
      _log.fine('[DownloadsScreen] Service event received: ${e['type']}');

      //State change = update
      if (e['type'] == 'stateChange') {
        _log.info(
          '[DownloadsScreen] State change event - running: ${downloadManager.running}, queueSize: ${e['queueSize']}',
        );
        setState(() {
          // The downloadManager.running is already updated by the download manager itself
          // We just need to trigger a rebuild
        });
      }
      if (e['type'] == 'progress') {
        // Progress is already throttled at service level (500ms)
        // Just update data and UI together
        setState(() {
          for (Map su in e['data']) {
            _log.info(
              'UI received progress for id ${su['id']}: received=${su['received']}, total=${su['filesize']}, state=${su['state']}',
            );
            final id = su['id'];
            if (id is int && _terminalDownloadIds.contains(id)) continue;
            if (id is int &&
                (su['state'] == DownloadState.DOWNLOADING.index ||
                    su['state'] == DownloadState.POST.index)) {
              _latestActiveProgress[id] = Map<String, dynamic>.from(su);
            }
            int idx = downloads.indexWhere((d) => d.id == su['id']);
            if (idx != -1) {
              downloads[idx].updateFromJson(su);
            } else {
              downloads.add(Download.fromJson(su));
            }
          }
        });
      }
      if (e['type'] == 'downloadComplete') {
        final id = e['id'];
        if (id is int) {
          _terminalDownloadIds.add(id);
          _latestActiveProgress.remove(id);
          final raw = e['download'];
          final index = downloads.indexWhere((download) => download.id == id);
          if (raw is Map) {
            if (index >= 0) {
              downloads[index].updateFromJson(raw);
            } else {
              downloads.add(Download.fromJson(raw));
            }
          }
        }
        _debouncedReload();
      }
      if (e['type'] == 'downloadError') {
        final id = e['id'];
        if (id is int) {
          _terminalDownloadIds.add(id);
          _latestActiveProgress.remove(id);
          final index = downloads.indexWhere((download) => download.id == id);
          if (index >= 0) {
            downloads[index].updateFromJson({'state': e['state']});
          }
        }
        _debouncedReload();
      }

      //Downloads added - reload to show new downloads
      if (e['type'] == 'downloadsAdded') {
        _terminalDownloadIds.clear();
        _debouncedReload();
      }

      //Downloads list updated - reload to show current state
      if (e['type'] == 'downloadsList') {
        _debouncedReload();
      }
    });

    super.initState();
  }

  @override
  void dispose() {
    _stateSubscription?.cancel();
    _stateSubscription = null;
    _reloadDebouncer?.cancel();
    super.dispose();
  }

  void _debouncedReload() {
    _needsReload = true;
    _reloadDebouncer?.cancel();
    _reloadDebouncer = Timer(const Duration(milliseconds: 500), () {
      if (_needsReload && mounted) {
        _needsReload = false;
        _load();
      }
    });
  }

  Future<void> _openDownloadsFolder() async {
    final path = settings.downloadPath?.trim();
    if (path == null || path.isEmpty) return;

    try {
      final directory = Directory(path);
      await directory.create(recursive: true);
      if (Platform.isWindows) {
        await Process.start('explorer.exe', [
          directory.path,
        ], mode: ProcessStartMode.detached);
      } else if (Platform.isMacOS) {
        await Process.start('open', [
          directory.path,
        ], mode: ProcessStartMode.detached);
      } else if (Platform.isLinux) {
        await Process.start('xdg-open', [
          directory.path,
        ], mode: ProcessStartMode.detached);
      }
    } catch (error, stackTrace) {
      _log.warning('Could not open downloads folder', error, stackTrace);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          SnackBar(content: Text('Could not open downloads folder'.i18n)),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar(
        'Downloads'.i18n,
        actions: [
          if (Platform.isWindows || Platform.isMacOS || Platform.isLinux)
            IconButton(
              tooltip: 'Open downloads folder'.i18n,
              icon: const Icon(Icons.folder_open),
              onPressed: _openDownloadsFolder,
            ),
          IconButton(
            icon: Icon(Icons.delete_sweep, semanticLabel: 'Clear all'.i18n),
            onPressed: () async {
              await downloadManager.removeDownloads(DownloadState.ERROR);
              await downloadManager.removeDownloads(
                DownloadState.PLATFORM_ERROR,
              );
              await downloadManager.removeDownloads(DownloadState.DONE);
              await downloadManager.removeDownloads(DownloadState.NONE);
              await downloadManager.removeDownloads(DownloadState.UNAVAILABLE);
              await _load();
            },
          ),
          IconButton(
            icon: Icon(
              downloadManager.running ? Icons.stop : Icons.play_arrow,
              semanticLabel: downloadManager.running
                  ? 'Stop'.i18n
                  : 'Start'.i18n,
            ),
            onPressed: () async {
              _log.info(
                '[DownloadsScreen] Start/Stop button pressed - current running: ${downloadManager.running}',
              );
              if (downloadManager.running) {
                _log.info('[DownloadsScreen] Stopping downloads...');
                await downloadManager.stop();
              } else {
                _log.info('[DownloadsScreen] Starting downloads...');
                await downloadManager.start();
              }
              _log.info(
                '[DownloadsScreen] Start/Stop complete - new running: ${downloadManager.running}',
              );
              setState(() {});
            },
          ),
        ],
      ),
      body: downloads.isEmpty
          ? const _DownloadsEmptyState()
          : SilkyListView(
              silkyConfig: silkyScrollConfig,
              children: [
                //Now downloading
                Container(height: 2.0),
                Column(
                  children: List.generate(
                    downloading.length,
                    (int i) => DownloadTile(
                      downloading[i],
                      updateCallback: () => _load(),
                    ),
                  ),
                ),
                Container(height: 8.0),

                //Queued
                if (queued.isNotEmpty)
                  Text(
                    'Queued'.i18n,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 24.0,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                Column(
                  children: List.generate(
                    queued.length,
                    (int i) =>
                        DownloadTile(queued[i], updateCallback: () => _load()),
                  ),
                ),
                if (queued.isNotEmpty)
                  ListTile(
                    title: Text('Clear queue'.i18n),
                    leading: const Icon(Icons.delete),
                    onTap: () async {
                      await downloadManager.removeDownloads(DownloadState.NONE);
                      await _load();
                    },
                  ),

                // Keep skipped tracks visible so users can see why they were
                // not downloaded.
                if (unavailable.isNotEmpty)
                  Text(
                    'Track is unavailable'.i18n,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 24.0,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                Column(
                  children: List.generate(
                    unavailable.length,
                    (int i) => DownloadTile(
                      unavailable[i],
                      updateCallback: () => _load(),
                    ),
                  ),
                ),

                //Failed
                if (failed.isNotEmpty)
                  Text(
                    'Failed'.i18n,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 24.0,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                Column(
                  children: List.generate(
                    failed.length,
                    (int i) =>
                        DownloadTile(failed[i], updateCallback: () => _load()),
                  ),
                ),
                //Restart failed
                if (failed.isNotEmpty)
                  ListTile(
                    title: Text('Restart failed downloads'.i18n),
                    leading: const Icon(Icons.restore),
                    onTap: () async {
                      await downloadManager.retryDownloads();
                      await _load();
                    },
                  ),
                if (failed.isNotEmpty)
                  ListTile(
                    title: Text('Clear failed'.i18n),
                    leading: const Icon(Icons.delete),
                    onTap: () async {
                      await downloadManager.removeDownloads(
                        DownloadState.ERROR,
                      );
                      await downloadManager.removeDownloads(
                        DownloadState.PLATFORM_ERROR,
                      );
                      await _load();
                    },
                  ),

                //Finished
                if (finished.isNotEmpty)
                  Text(
                    'Done'.i18n,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 24.0,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                Column(
                  children: List.generate(
                    finished.length,
                    (int i) => DownloadTile(
                      finished[i],
                      updateCallback: () => _load(),
                    ),
                  ),
                ),
                if (finished.isNotEmpty)
                  ListTile(
                    title: Text('Clear downloads history'.i18n),
                    leading: const Icon(Icons.delete),
                    onTap: () async {
                      await downloadManager.removeDownloads(DownloadState.DONE);
                      await _load();
                    },
                  ),
              ],
            ),
    );
  }
}

class DownloadTile extends StatelessWidget {
  final Download download;
  final Function updateCallback;
  const DownloadTile(this.download, {super.key, required this.updateCallback});

  String subtitle() {
    String out = '';

    if (download.state != DownloadState.DOWNLOADING &&
        download.state != DownloadState.POST) {
      //Download type
      if (download.private ?? false) {
        out += 'Offline'.i18n;
      } else {
        out += 'External'.i18n;
      }
      out += ' | ';
    }

    if (download.state == DownloadState.POST) {
      return 'Post processing...'.i18n;
    }
    if (download.state == DownloadState.UNAVAILABLE || download.unavailable) {
      return 'Track is unavailable'.i18n;
    }

    if (download.quality == AudioQuality.MP3_128.index) {
      out += 'Low Quality'.i18n;
    } else if (download.quality == AudioQuality.MP3_320.index) {
      out += 'Medium Quality'.i18n;
    } else if (download.quality == AudioQuality.FLAC.index) {
      out += 'High Quality'.i18n;
    }

    //Downloading show progress
    if (download.state == DownloadState.DOWNLOADING) {
      if (download.received != null &&
          download.filesize != null &&
          download.filesize! > 0) {
        out +=
            ' | ${filesize(download.received, 2)} / ${filesize(download.filesize, 2)}';
        double progress =
            download.received!.toDouble() / download.filesize!.toDouble();
        out += ' ${(progress * 100.0).toStringAsFixed(2)}%';
      } else if ((download.received ?? 0) > 0) {
        out += ' | ${filesize(download.received, 2)}';
      }
    }

    return out;
  }

  Future onClick(BuildContext context) async {
    if (download.state != DownloadState.DOWNLOADING &&
        download.state != DownloadState.POST) {
      showDialog(
        context: context,
        builder: (context) {
          return AlertDialog(
            title: Text('Delete'.i18n),
            content: Text(
              'Are you sure you want to delete this download?'.i18n,
            ),
            actions: [
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 4,
                children: [
                  TextButton(
                    style: ButtonStyle(
                      overlayColor: WidgetStateProperty.resolveWith<Color?>((
                        Set<WidgetState> states,
                      ) {
                        if (states.contains(WidgetState.pressed)) {
                          return Theme.of(
                            context,
                          ).primaryColor.withValues(alpha: 0.3);
                        }
                        return null;
                      }),
                    ),
                    child: Text('Cancel'.i18n),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                  TextButton(
                    style: ButtonStyle(
                      overlayColor: WidgetStateProperty.resolveWith<Color?>((
                        Set<WidgetState> states,
                      ) {
                        if (states.contains(WidgetState.pressed)) {
                          return Theme.of(
                            context,
                          ).primaryColor.withValues(alpha: 0.3);
                        }
                        return null;
                      }),
                    ),
                    child: Text('Delete'.i18n),
                    onPressed: () async {
                      await downloadManager.removeDownload(download.id!);
                      updateCallback();
                      if (context.mounted) Navigator.of(context).pop();
                    },
                  ),
                ],
              ),
            ],
          );
        },
      );
    }
  }

  //Trailing icon with state
  Widget trailing() {
    switch (download.state) {
      case DownloadState.NONE:
        return const Icon(Icons.query_builder);
      case DownloadState.DOWNLOADING:
        return const Icon(Icons.download_rounded);
      case DownloadState.POST:
        return const Icon(Icons.miscellaneous_services);
      case DownloadState.DONE:
        return const Icon(Icons.done, color: Colors.green);
      case DownloadState.UNAVAILABLE:
        return const Icon(Icons.block);
      case DownloadState.PLATFORM_ERROR:
        return const Icon(Icons.error, color: Colors.blue);
      case DownloadState.ERROR:
        return const Icon(Icons.error, color: Colors.red);
      default:
        return Container();
    }
  }

  @override
  Widget build(BuildContext context) {
    final isUnavailable =
        download.unavailable || download.state == DownloadState.UNAVAILABLE;
    return Opacity(
      opacity: isUnavailable ? 0.5 : 1,
      child: Column(
        children: [
          ListTile(
            title: Text(download.title!),
            leading: ClipRRect(
              borderRadius: BorderRadius.circular(4),
              child: Stack(
                clipBehavior: Clip.hardEdge,
                alignment: Alignment.center,
                children: [
                  SizedBox.square(
                    dimension: 48,
                    child: CachedImage(
                      url: download.image!,
                      width: 48,
                      height: 48,
                      fit: BoxFit.cover,
                    ),
                  ),
                  if (isUnavailable)
                    Positioned.fill(
                      child: Container(
                        color: Colors.black45,
                        child: const Icon(
                          Icons.error_outline,
                          color: Colors.red,
                          size: 32,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            subtitle: platformSubtitle(
              context,
              subtitle(),
              download.platformId ?? 'deezer',
            ),
            trailing: trailing(),
            onTap: () => onClick(context),
          ),
          if (download.state == DownloadState.DOWNLOADING)
            LinearProgressIndicator(
              // The worker reports zero bytes while it resolves track metadata
              // and the stream URL. Show activity during that phase instead of a
              // determinate bar that appears frozen at zero.
              value: (download.filesize ?? 0) > 0 ? download.progress : null,
              color: Theme.of(context).primaryColor,
              backgroundColor: Theme.of(
                context,
              ).primaryColor.withValues(alpha: 0.1),
            ),
          if (download.state == DownloadState.POST)
            LinearProgressIndicator(
              color: Theme.of(context).primaryColor,
              backgroundColor: Theme.of(
                context,
              ).primaryColor.withValues(alpha: 0.1),
            ),
        ],
      ),
    );
  }
}

class DownloadLogViewer extends StatefulWidget {
  const DownloadLogViewer({super.key});

  @override
  _DownloadLogViewerState createState() => _DownloadLogViewerState();
}

class _DownloadLogViewerState extends State<DownloadLogViewer> {
  final ScrollController _scrollController = ScrollController();
  List<String> data = [];

  String get _logText => data.join('\n');

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _scrollToBottom() async {
    if (!_scrollController.hasClients) return;
    await _scrollController.animateTo(
      _scrollController.position.maxScrollExtent,
      duration: const Duration(milliseconds: 350),
      curve: Curves.easeOutCubic,
    );
    if (!mounted || !_scrollController.hasClients) return;
    final remaining =
        _scrollController.position.maxScrollExtent -
        _scrollController.position.pixels;
    if (remaining > 1.0) {
      _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
    }
  }

  Future<void> _copyLogs() async {
    await Clipboard.setData(ClipboardData(text: _logText));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Log copied to clipboard'.i18n),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _saveLogs() async {
    try {
      final fileName =
          'saturn_download_log_${DateTime.now().millisecondsSinceEpoch}.txt';
      final path = await FilePicker.saveFile(
        dialogTitle: 'Save download log'.i18n,
        fileName: fileName,
        bytes: Uint8List.fromList(utf8.encode(_logText)),
      );
      if (!mounted || path == null) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Log saved to $path'),
          duration: const Duration(seconds: 3),
        ),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Could not save log: $error')));
    }
  }

  //Load log from file
  Future _load() async {
    Directory? directory = await getFlavorSupportDirectory();
    String path = p.join(directory.path, 'download.log');
    File file = File(path);
    if (await file.exists()) {
      String d = await file.readAsString();
      if (!mounted) return;
      setState(() {
        data = d.isEmpty ? [] : d.replaceAll('\r', '').split('\n');
      });
    }
  }

  //Get color by log type
  Color? color(String line) {
    if (line.startsWith('E:')) return Colors.red;
    if (line.startsWith('W:')) return Colors.orange[600];
    return null;
  }

  @override
  void initState() {
    _load();
    super.initState();
  }

  Future<void> _clearLog() async {
    Directory? directory = await getFlavorSupportDirectory();
    String path = p.join(directory.path, 'download.log');
    File file = File(path);
    if (await file.exists()) {
      await file.writeAsString('');
      if (!mounted) return;
      setState(() {
        data = [];
      });
    }
  }

  Future<void> _confirmClearLog() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Clear Log'.i18n),
        content: Text('Are you sure you want to clear the download log?'.i18n),
        actions: [
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 4,
            children: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: Text('Cancel'.i18n),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text('Clear'.i18n),
              ),
            ],
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await _clearLog();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Log cleared'.i18n),
            duration: const Duration(seconds: 2),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar(
        'Download Log'.i18n,
        actions: [
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: 'Clear log'.i18n,
            onPressed: data.isEmpty ? null : _confirmClearLog,
          ),
          IconButton(
            icon: const Icon(Icons.save_alt),
            tooltip: 'Save logs as text file'.i18n,
            onPressed: data.isEmpty ? null : _saveLogs,
          ),
          IconButton(
            icon: const Icon(Icons.copy),
            tooltip: 'Copy to clipboard'.i18n,
            onPressed: data.isEmpty ? null : _copyLogs,
          ),
        ],
      ),
      floatingActionButton: data.isEmpty
          ? null
          : FloatingActionButton(
              heroTag: 'download_log_scroll_bottom',
              tooltip: 'Scroll to bottom'.i18n,
              onPressed: _scrollToBottom,
              child: const Icon(Icons.arrow_downward),
            ),
      body: SilkyListView.builder(
        silkyConfig: silkyScrollConfig,
        controller: _scrollController,
        itemCount: data.length,
        itemBuilder: (context, i) {
          return Padding(
            padding: const EdgeInsets.all(8.0),
            child: Text(
              data[i],
              style: TextStyle(fontSize: 14.0, color: color(data[i])),
            ),
          );
        },
      ),
    );
  }
}
