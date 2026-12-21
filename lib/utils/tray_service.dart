import 'dart:async';
import 'package:universal_io/io.dart';

import 'package:get_it/get_it.dart';
import 'package:logging/logging.dart';
import 'package:saturn/service/audio_service.dart';
import 'package:saturn/utils/desktop_window_state.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

class TrayService with TrayListener {
  static TrayService? _instance;

  final Logger _logger = Logger('TrayService');
  bool _isInitialized = false;

  TrayService._();

  static Future<TrayService> getInstance() async {
    _instance ??= TrayService._();
    return _instance!;
  }

  Future<void> initialize() async {
    if (_isInitialized ||
        (!Platform.isWindows && !Platform.isMacOS && !Platform.isLinux)) {
      return;
    }

    try {
      final iconPath = Platform.isWindows
          ? 'assets/icon-taskbar-white.ico'
          : 'assets/icon-taskbar-white.png';
      await trayManager.setIcon(iconPath);
      if (!Platform.isLinux) {
        await trayManager.setToolTip('Saturn');
      }
      await _createMenu();
      trayManager.addListener(this);
      _isInitialized = true;
    } catch (error, stackTrace) {
      _logger.warning(
        'Could not initialize the system tray.',
        error,
        stackTrace,
      );
    }
  }

  Future<void> _createMenu() async {
    final menu = Menu(
      items: [
        MenuItem(key: 'show_window', label: 'Open Saturn'),
        MenuItem(key: 'play_pause', label: 'Play/Pause'),
        MenuItem(key: 'next', label: 'Next'),
        MenuItem(key: 'previous', label: 'Previous'),
        MenuItem.separator(),
        MenuItem(key: 'exit_app', label: 'Exit'),
      ],
    );
    await trayManager.setContextMenu(menu);
  }

  @override
  void onTrayIconMouseDown() {
    unawaited(_showWindow());
  }

  @override
  void onTrayIconRightMouseDown() {
    unawaited(trayManager.popUpContextMenu());
  }

  @override
  void onTrayMenuItemClick(MenuItem menuItem) {
    switch (menuItem.key) {
      case 'show_window':
        unawaited(_showWindow());
      case 'play_pause':
        unawaited(() async {
          final player = GetIt.I<AudioPlayerHandler>();
          if (player.player.playing) {
            await player.pause();
          } else {
            await player.play();
          }
        }());
      case 'next':
        unawaited(GetIt.I<AudioPlayerHandler>().skipToNext());
      case 'previous':
        unawaited(GetIt.I<AudioPlayerHandler>().skipToPrevious());
      case 'exit_app':
        unawaited(() async {
          await destroy();
          exit(0);
        }());
    }
  }

  Future<void> _showWindow() async {
    if (await windowManager.isMinimized()) {
      await windowManager.restore();
    }
    await windowManager.show();
    await windowManager.focus();
    DesktopWindowState.instance.markVisible();
  }

  Future<void> destroy() async {
    if (!_isInitialized) return;
    trayManager.removeListener(this);
    await trayManager.destroy();
    _isInitialized = false;
  }
}
