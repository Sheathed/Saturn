import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:universal_io/io.dart';
import 'package:windows_single_instance/windows_single_instance.dart';
import 'package:unix_single_instance/unix_single_instance.dart';
import 'package:window_manager/window_manager.dart';

import 'desktop_window_state.dart';

class SingleInstanceService {
  static SingleInstanceService? _instance;
  static void Function(String url)? onExternalUrl;
  static String? pendingInitialUrl;

  dynamic _singleInstance;
  bool _isInitialized = false;

  SingleInstanceService._();

  static Future<SingleInstanceService> getInstance() async {
    _instance ??= SingleInstanceService._();
    return _instance!;
  }

  /// Brings the main desktop window to the front and focuses it.
  static void focusMainWindow() {
    if (kIsWeb || !(Platform.isWindows || Platform.isLinux || Platform.isMacOS)) {
      return;
    }
    try {
      final window = WindowManager.instance.getCurrent();
      if (window != null) {
        if (window.isMinimized) window.restore();
        window.show();
        window.focus();
        DesktopWindowState.instance.markVisible();
      }
    } catch (_) {}
  }

  static String? _extractLaunchUrl(List<String> args) {
    for (final raw in args) {
      final arg = raw.trim();
      final lower = arg.toLowerCase();
      if (lower.startsWith('discord-') ||
          lower.startsWith('saturn://') ||
          lower.startsWith('http://') ||
          lower.startsWith('https://')) {
        return arg;
      }
    }
    return null;
  }

  static void _handleForwardedArgs(List<String> args) {
    focusMainWindow();
    final url = _extractLaunchUrl(args);
    if (url != null) {
      final cb = onExternalUrl;
      if (cb != null) {
        cb(url);
      } else {
        pendingInitialUrl = url;
      }
    }
  }

  Future<void> initialize([List<String> args = const []]) async {
    if (_isInitialized) return;

    final initialUrl = _extractLaunchUrl(args);
    if (initialUrl != null) {
      pendingInitialUrl = initialUrl;
    }

    if (Platform.isWindows) {
      await WindowsSingleInstance.ensureSingleInstance(
        args,
        'saturn_music_app',
        onSecondWindow: (receivedArgs) async {
          _handleForwardedArgs(receivedArgs);
        },
      );
    } else if (Platform.isLinux || Platform.isMacOS) {
      _singleInstance = await unixSingleInstance(args, (receivedArgs) async {
        _handleForwardedArgs(receivedArgs.map((e) => e.toString()).toList());
      });
    }

    _isInitialized = true;
  }

  Future<bool> isFirstInstance() async {
    if (!_isInitialized) return true;

    if (Platform.isLinux || Platform.isMacOS) {
      return _singleInstance ?? true;
    }
    return true;
  }
}
