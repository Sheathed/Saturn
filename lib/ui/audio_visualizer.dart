import 'dart:async';

import 'package:flutter/material.dart';
import 'package:get_it/get_it.dart';

import '../service/audio_service.dart';
import '../utils/desktop_window_state.dart';

/// Real-time audio spectrum visualizer powered by `saturn_audio_core`'s
/// lock-free 1024-sample Hann-windowed FFT ring buffer.
///
/// Uses a `Timer.periodic` gated on [DesktopWindowState.renderingActive] and
/// playback state rather than a Flutter [Ticker], so it keeps animating even
/// when the window is unfocused on a second monitor (where the app-wide
/// `TickerMode` pauses non-essential animations) while dropping to 0% CPU/GPU
/// whenever audio is paused or the window is minimized/occluded.
class SaturnAudioVisualizer extends StatefulWidget {
  final int bandCount;
  final double height;
  final Color? color;
  final double barSpacing;
  final double borderRadius;

  const SaturnAudioVisualizer({
    super.key,
    this.bandCount = 32,
    this.height = 48,
    this.color,
    this.barSpacing = 3.0,
    this.borderRadius = 3.0,
  });

  @override
  State<SaturnAudioVisualizer> createState() => _SaturnAudioVisualizerState();
}

class _SaturnAudioVisualizerState extends State<SaturnAudioVisualizer> {
  Timer? _timer;
  int _timerIntervalMs = 0;
  StreamSubscription<bool>? _playingSub;
  List<double> _bands = const [];
  bool _isPlaying = false;

  @override
  void initState() {
    super.initState();
    _bands = List<double>.filled(widget.bandCount, 0.0);
    DesktopWindowState.instance.renderingActive.addListener(_syncTimer);
    DesktopWindowState.instance.animationsActive.addListener(_syncTimer);
    if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
      final handler = GetIt.I<AudioPlayerHandler>();
      _isPlaying = handler.playbackState.value.playing;
      _playingSub = handler.playbackState
          .map((s) => s.playing)
          .distinct()
          .listen((playing) {
            _isPlaying = playing;
            _syncTimer();
          });
    }
    _syncTimer();
  }

  void _syncTimer() {
    if (!mounted) return;
    final visible = DesktopWindowState.instance.isRenderingActive;
    final focused = DesktopWindowState.instance.isAnimationsActive;
    final shouldRun =
        visible && _isPlaying && GetIt.I.isRegistered<AudioPlayerHandler>();

    if (!shouldRun) {
      _timer?.cancel();
      _timer = null;
      _timerIntervalMs = 0;
      if (!_isPlaying && _bands.any((b) => b != 0.0)) {
        setState(() {
          _bands = List<double>.filled(widget.bandCount, 0.0);
        });
      }
      return;
    }

    // 60fps when focused, 30fps when visible-unfocused (smooth, low overhead).
    final desiredIntervalMs = focused ? 16 : 33;
    if (_timer != null && _timerIntervalMs == desiredIntervalMs) return;

    _timer?.cancel();
    _timerIntervalMs = desiredIntervalMs;
    _timer = Timer.periodic(Duration(milliseconds: desiredIntervalMs), _onTick);
  }

  void _onTick(Timer _) {
    if (!mounted || !GetIt.I.isRegistered<AudioPlayerHandler>()) return;
    final handler = GetIt.I<AudioPlayerHandler>();
    if (!handler.playbackState.value.playing) {
      _isPlaying = false;
      _syncTimer();
      return;
    }
    final next = handler.getVisualizerBands(bandCount: widget.bandCount);
    setState(() {
      _bands = next;
    });
  }

  @override
  void didUpdateWidget(covariant SaturnAudioVisualizer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bandCount != widget.bandCount) {
      _bands = List<double>.filled(widget.bandCount, 0.0);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _playingSub?.cancel();
    DesktopWindowState.instance.renderingActive.removeListener(_syncTimer);
    DesktopWindowState.instance.animationsActive.removeListener(_syncTimer);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!GetIt.I.isRegistered<AudioPlayerHandler>()) {
      return SizedBox(height: widget.height);
    }
    final barColor = widget.color ?? Theme.of(context).colorScheme.primary;

    return SizedBox(
      height: widget.height,
      width: double.infinity,
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _VisualizerPainter(
            bands: _bands,
            color: barColor,
            barSpacing: widget.barSpacing,
            borderRadius: widget.borderRadius,
          ),
        ),
      ),
    );
  }
}

class _VisualizerPainter extends CustomPainter {
  final List<double> bands;
  final Color color;
  final double barSpacing;
  final double borderRadius;

  const _VisualizerPainter({
    required this.bands,
    required this.color,
    required this.barSpacing,
    required this.borderRadius,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (bands.isEmpty || size.width <= 0 || size.height <= 0) return;
    final count = bands.length;
    final totalSpacing = barSpacing * (count - 1);
    final barWidth = ((size.width - totalSpacing) / count).clamp(2.0, 24.0);
    final startX = (size.width - (barWidth * count + totalSpacing)) * 0.5;

    final paint = Paint()..style = PaintingStyle.fill;
    for (int i = 0; i < count; i++) {
      final level = bands[i].clamp(0.0, 1.0);
      final barHeight = (size.height * (0.06 + level * 0.94)).clamp(
        2.0,
        size.height,
      );
      final x = startX + i * (barWidth + barSpacing);
      final y = size.height - barHeight;
      paint.color = color.withValues(alpha: 0.35 + level * 0.65);
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(x, y, barWidth, barHeight),
        Radius.circular(borderRadius),
      );
      canvas.drawRRect(rect, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _VisualizerPainter oldDelegate) =>
      oldDelegate.bands != bands || oldDelegate.color != color;
}
