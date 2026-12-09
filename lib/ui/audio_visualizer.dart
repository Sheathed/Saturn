import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:get_it/get_it.dart';

import '../service/audio_service.dart';
import '../utils/desktop_window_state.dart';

/// Real-time 60fps audio spectrum visualizer powered by `saturn_audio_core`'s
/// lock-free 1024-sample Hann-windowed FFT ring buffer.
///
/// Stays animating while the window is visible (even unfocused on a second
/// monitor), and automatically pauses its [Ticker] whenever audio is paused or
/// the window is minimized/occluded so idle GPU stays at 0.000 ms/s.
class SaturnAudioVisualizer extends StatelessWidget {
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
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: DesktopWindowState.instance.renderingActive,
      builder: (context, visible, _) {
        return TickerMode(
          enabled: visible,
          child: _SaturnAudioVisualizerView(
            bandCount: bandCount,
            height: height,
            color: color,
            barSpacing: barSpacing,
            borderRadius: borderRadius,
          ),
        );
      },
    );
  }
}

class _SaturnAudioVisualizerView extends StatefulWidget {
  final int bandCount;
  final double height;
  final Color? color;
  final double barSpacing;
  final double borderRadius;

  const _SaturnAudioVisualizerView({
    required this.bandCount,
    required this.height,
    this.color,
    required this.barSpacing,
    required this.borderRadius,
  });

  @override
  State<_SaturnAudioVisualizerView> createState() =>
      _SaturnAudioVisualizerViewState();
}

class _SaturnAudioVisualizerViewState extends State<_SaturnAudioVisualizerView>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  List<double> _bands = const [];
  bool _isPlaying = false;

  @override
  void initState() {
    super.initState();
    _bands = List<double>.filled(widget.bandCount, 0.0);
    _ticker = createTicker(_onTick);
    _syncTickerState();
  }

  void _syncTickerState() {
    if (!GetIt.I.isRegistered<AudioPlayerHandler>()) return;
    final playing = GetIt.I<AudioPlayerHandler>().playbackState.value.playing;
    _isPlaying = playing;
    if (playing && !_ticker.isActive) {
      _ticker.start();
    } else if (!playing && _ticker.isActive) {
      _ticker.stop();
      if (mounted) {
        setState(() {
          _bands = List<double>.filled(widget.bandCount, 0.0);
        });
      }
    }
  }

  void _onTick(Duration elapsed) {
    if (!mounted || !GetIt.I.isRegistered<AudioPlayerHandler>()) return;
    final handler = GetIt.I<AudioPlayerHandler>();
    if (!handler.playbackState.value.playing) {
      _syncTickerState();
      return;
    }
    final next = handler.getVisualizerBands(bandCount: widget.bandCount);
    setState(() {
      _bands = next;
    });
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!GetIt.I.isRegistered<AudioPlayerHandler>()) {
      return SizedBox(height: widget.height);
    }
    final handler = GetIt.I<AudioPlayerHandler>();
    final barColor = widget.color ?? Theme.of(context).colorScheme.primary;

    return StreamBuilder<bool>(
      stream: handler.playbackState.map((s) => s.playing).distinct(),
      initialData: handler.playbackState.value.playing,
      builder: (context, snapshot) {
        final playing = snapshot.data ?? false;
        if (playing != _isPlaying) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _syncTickerState();
          });
        }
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
      },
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
