import 'dart:async';
import 'dart:developer';
import 'dart:ui';

import 'package:flutter/widgets.dart';
import 'package:logging/logging.dart';

/// Low-volume release diagnostics: phase durations and the first 20s of frames.
/// These describe actual work rather than treating network wait as UI blocking.
class StartupDiagnostics {
  static final _log = Logger('StartupDiagnostics');
  final _clock = Stopwatch();
  final _buckets = <int, List<int>>{};
  Timer? _timer;
  bool _hasStarted = false;
  bool _timingsCallbackRegistered = false;

  void start() {
    if (_hasStarted) return;
    _hasStarted = true;
    _clock.start();
    WidgetsBinding.instance.addTimingsCallback(_onFrames);
    _timingsCallbackRegistered = true;
    _timer = Timer(const Duration(seconds: 20), stop);
  }

  void _onFrames(List<FrameTiming> frames) {
    final second = _clock.elapsed.inSeconds;
    final stats = _buckets.putIfAbsent(second, () => [0, 0, 0, 0]);
    final hz =
        WidgetsBinding
            .instance
            .platformDispatcher
            .implicitView
            ?.display
            .refreshRate ??
        60;
    final budget = 1000000 / (hz > 0 ? hz : 60);
    for (final frame in frames) {
      final build = frame.buildDuration.inMicroseconds;
      final raster = frame.rasterDuration.inMicroseconds;
      stats[0]++;
      if (build > budget || raster > budget) stats[1]++;
      if (build > stats[2]) stats[2] = build;
      if (raster > stats[3]) stats[3] = raster;
    }
  }

  void stop() {
    _timer?.cancel();
    _timer = null;
    if (_timingsCallbackRegistered) {
      WidgetsBinding.instance.removeTimingsCallback(_onFrames);
      _timingsCallbackRegistered = false;
    }
    if (!_clock.isRunning) return;
    _clock.stop();
    for (final entry in _buckets.entries) {
      final s = entry.value;
      _log.info(
        'startup second=${entry.key} frames=${s[0]} overBudget=${s[1]} '
        'worstBuildUs=${s[2]} worstRasterUs=${s[3]}',
      );
    }
  }

  static Future<T> measure<T>(String phase, Future<T> Function() work) async {
    final watch = Stopwatch()..start();
    final task = TimelineTask()..start('startup.$phase');
    try {
      return await work();
    } finally {
      task.finish();
      _log.info(
        '$phase took ${watch.elapsedMilliseconds}ms (including async waits)',
      );
    }
  }
}
