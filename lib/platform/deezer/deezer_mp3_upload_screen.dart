import 'dart:async';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../../api/definitions.dart';
import '../../translations.i18n.dart';
import '../../ui/elements.dart';
import '../../ui/mobile_scrollbar.dart';
import 'deezer_platform.dart';

enum _UploadStatus { pending, uploading, uploaded, failed }

class _PendingMp3Upload {
  final String filename;
  final Uint8List bytes;
  _UploadStatus status;
  String? error;

  _PendingMp3Upload({
    required this.filename,
    required this.bytes,
    this.status = _UploadStatus.pending,
    this.error,
  });
}

/// Custom Add Tracks screen for Deezer's "My MP3s" library.
///
/// Lets the user pick one or more `.mp3` files and uploads them to
/// `https://upload.deezer.com/`, popping with `true` when at least one file
/// succeeded so the playlist reloads automatically.
class DeezerMp3UploadScreen extends StatefulWidget {
  final Playlist playlist;

  const DeezerMp3UploadScreen({super.key, required this.playlist});

  @override
  State<DeezerMp3UploadScreen> createState() => _DeezerMp3UploadScreenState();
}

class _DeezerMp3UploadScreenState extends State<DeezerMp3UploadScreen> {
  final ScrollController _scrollController = ScrollController();
  final List<_PendingMp3Upload> _items = [];
  bool _picking = false;
  bool _uploading = false;
  int _uploadedCount = 0;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  Future<void> _pickAndUploadFiles() async {
    if (_picking) return;
    setState(() => _picking = true);
    try {
      final files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['mp3'],
      );
      if (files.isEmpty) return;

      final newlyAdded = <_PendingMp3Upload>[];
      for (final file in files) {
        try {
          final bytes = await file.xFile.readAsBytes();
          if (bytes.isEmpty) continue;
          newlyAdded.add(
            _PendingMp3Upload(filename: file.name, bytes: bytes),
          );
        } catch (e) {
          newlyAdded.add(
            _PendingMp3Upload(
              filename: file.name,
              bytes: Uint8List(0),
              status: _UploadStatus.failed,
              error: e.toString(),
            ),
          );
        }
      }

      if (!mounted || newlyAdded.isEmpty) return;
      setState(() => _items.addAll(newlyAdded));
      unawaited(_processQueue());
    } finally {
      if (mounted) setState(() => _picking = false);
    }
  }

  Future<void> _processQueue() async {
    if (_uploading) return;
    setState(() => _uploading = true);
    try {
      while (mounted) {
        final nextIndex = _items.indexWhere(
          (item) => item.status == _UploadStatus.pending,
        );
        if (nextIndex == -1) break;

        final item = _items[nextIndex];
        setState(() {
          item.status = _UploadStatus.uploading;
          item.error = null;
        });

        final res = await DeezerPlatform.instance.uploadPersonalMp3(
          filename: item.filename,
          bytes: item.bytes,
        );
        if (!mounted) return;
        setState(() {
          if (res.success) {
            item.status = _UploadStatus.uploaded;
            _uploadedCount += 1;
          } else {
            item.status = _UploadStatus.failed;
            item.error = res.error ?? 'Upload failed'.i18n;
          }
        });
      }
    } finally {
      if (mounted) setState(() => _uploading = false);
    }
  }

  void _retryItem(_PendingMp3Upload item) {
    if (item.bytes.isEmpty) return;
    setState(() {
      item.status = _UploadStatus.pending;
      item.error = null;
    });
    unawaited(_processQueue());
  }

  void _closeScreen() {
    Navigator.of(context).pop(_uploadedCount > 0);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isWide = MediaQuery.of(context).size.width >= 720;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _closeScreen();
        }
      },
      child: Scaffold(
        appBar: FreezerAppBar(
          '',
          leading: IconButton(
            icon: const Icon(Icons.close),
            tooltip: 'Close'.i18n,
            onPressed: _closeScreen,
          ),
        ),
        body: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 860),
            child: MobileScrollbar(
              controller: _scrollController,
              backgroundColor: theme.primaryColor,
              childBuilder: (scrollController, scrollPhysics) =>
                  ListView.builder(
                    controller: scrollController,
                    physics: scrollPhysics,
                    padding: EdgeInsets.fromLTRB(
                      isWide ? 32 : 16,
                      8,
                      isWide ? 32 : 16,
                      24,
                    ),
                    itemCount: 1 + _items.length,
                    itemBuilder: (context, index) {
                      if (index == 0) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Text(
                              widget.playlist.title ?? 'My MP3s'.i18n,
                              textAlign: TextAlign.center,
                              style: theme.textTheme.headlineSmall?.copyWith(
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.3,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              'Upload MP3 files to your Deezer library'.i18n,
                              textAlign: TextAlign.center,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: theme.textTheme.bodyMedium?.color
                                    ?.withValues(alpha: 0.72),
                              ),
                            ),
                            const SizedBox(height: 24),
                            Center(
                              child: FilledButton.icon(
                                onPressed: _picking
                                    ? null
                                    : _pickAndUploadFiles,
                                icon: _picking
                                    ? const SizedBox(
                                        width: 18,
                                        height: 18,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : const Icon(Icons.upload_file),
                                label: Text('Select MP3 files'.i18n),
                                style: FilledButton.styleFrom(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 24,
                                    vertical: 14,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(height: 10),
                            Text(
                              'Only .mp3 files are supported by Deezer My MP3s.'
                                  .i18n,
                              textAlign: TextAlign.center,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.textTheme.bodySmall?.color
                                    ?.withValues(alpha: 0.6),
                              ),
                            ),
                            if (_items.isNotEmpty) ...[
                              const SizedBox(height: 24),
                              Divider(
                                height: 1,
                                color: theme.dividerColor.withValues(
                                  alpha: 0.35,
                                ),
                              ),
                              const SizedBox(height: 8),
                            ],
                          ],
                        );
                      }

                      final item = _items[index - 1];
                      return ListTile(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 2,
                        ),
                        leading: Container(
                          width: 44,
                          height: 44,
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surfaceContainerHighest
                                .withValues(alpha: 0.5),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: const Icon(Icons.audio_file_outlined),
                        ),
                        title: Text(
                          item.filename,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w500),
                        ),
                        subtitle: Text(
                          item.status == _UploadStatus.failed &&
                                  item.error != null
                              ? item.error!
                              : _formatSize(item.bytes.length),
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: item.status == _UploadStatus.failed
                              ? TextStyle(color: theme.colorScheme.error)
                              : null,
                        ),
                        trailing: switch (item.status) {
                          _UploadStatus.pending => Icon(
                            Icons.schedule,
                            color: theme.textTheme.bodySmall?.color?.withValues(
                              alpha: 0.6,
                            ),
                          ),
                          _UploadStatus.uploading => const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          _UploadStatus.uploaded => Icon(
                            Icons.check_circle,
                            color: theme.primaryColor,
                          ),
                          _UploadStatus.failed => IconButton(
                            tooltip: 'Retry'.i18n,
                            icon: Icon(
                              Icons.refresh,
                              color: theme.colorScheme.error,
                            ),
                            onPressed: item.bytes.isEmpty
                                ? null
                                : () => _retryItem(item),
                          ),
                        },
                      );
                    },
                  ),
            ),
          ),
        ),
      ),
    );
  }
}
