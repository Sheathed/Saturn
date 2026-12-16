import '../utils/app_config.dart';
import 'dart:convert';
import 'package:universal_io/io.dart';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:silky_scroll/silky_scroll.dart';
import 'package:saturn/ui/smooth_scroll_config.dart';

import '../translations.i18n.dart';
import 'elements.dart';

class ApplicationLogViewer extends StatefulWidget {
  const ApplicationLogViewer({super.key});

  @override
  _ApplicationLogViewerState createState() => _ApplicationLogViewerState();
}

class _ApplicationLogViewerState extends State<ApplicationLogViewer> {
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
          'saturn_application_log_${DateTime.now().millisecondsSinceEpoch}.txt';
      final path = await FilePicker.saveFile(
        dialogTitle: 'Save application log'.i18n,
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

  Future<void> _clearLog() async {
    Directory? directory = await getFlavorSupportDirectory();
    String path = p.join(directory.path, 'saturn.log');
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
        content: Text(
          'Are you sure you want to clear the application log?'.i18n,
        ),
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

  //Load log from file
  Future _load() async {
    Directory? directory = await getFlavorSupportDirectory();
    String path = p.join(directory.path, 'saturn.log');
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
    if (line.startsWith('[log] SEVERE:')) return Colors.red;
    if (line.startsWith('[log] WARNING:')) return Colors.orange[600];
    return null;
  }

  @override
  void initState() {
    _load();
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar(
        'Application Log'.i18n,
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
              heroTag: 'application_log_scroll_bottom',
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
