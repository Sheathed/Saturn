import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:get_it/get_it.dart';

import '../service/audio_service.dart';
import '../settings.dart';
import '../utils/desktop_window_state.dart';

/// Available visual styles for [SaturnAudioVisualizer].
enum VisualizerStyle {
  bars('bars', 'Bars'),
  wave('wave', 'Wave'),
  mirror('mirror', 'Mirror'),
  orb('orb', 'Orb'),
  aurora('aurora', 'Aurora');

  final String id;
  final String label;
  const VisualizerStyle(this.id, this.label);

  static VisualizerStyle fromId(String? id) {
    for (final v in VisualizerStyle.values) {
      if (v.id == id) return v;
    }
    return VisualizerStyle.bars;
  }
}

/// Where the visualizer is displayed in the player & lyrics screens.
enum VisualizerPlacement {
  background('background', 'Background'),
  inline('inline', 'Inline'),
  both('both', 'Both');

  final String id;
  final String label;
  const VisualizerPlacement(this.id, this.label);

  static VisualizerPlacement fromId(String? id) {
    for (final v in VisualizerPlacement.values) {
      if (v.id == id) return v;
    }
    return VisualizerPlacement.background;
  }

  bool get showsInBackground =>
      this == VisualizerPlacement.background ||
      this == VisualizerPlacement.both;

  bool get showsInline =>
      this == VisualizerPlacement.inline || this == VisualizerPlacement.both;
}

/// Notifies mounted player / lyrics screens immediately when visualizer
/// enablement, style, or placement changes in settings.
final ValueNotifier<int> visualizerConfigNotifier = ValueNotifier<int>(0);

void notifyVisualizerConfigChanged() {
  visualizerConfigNotifier.value++;
}

/// Real-time audio spectrum visualizer powered by `saturn_audio_core`'s
/// lock-free 1024-sample Hann-windowed FFT ring buffer.
///
/// Uses a `Timer.periodic` gated on [DesktopWindowState.renderingActive] and
/// playback state rather than a Flutter [Ticker], so it keeps animating even
/// when the window is unfocused on a second monitor while dropping to 0% CPU/GPU
/// whenever audio is paused or the window is minimized/occluded.
class SaturnAudioVisualizer extends StatefulWidget {
  final int bandCount;
  final double? height;
  final Color? color;
  final double barSpacing;
  final double borderRadius;
  final VisualizerStyle? style;

  /// When `true`, renders full-bleed at softer ambient opacity designed to sit
  /// cleanly behind player controls and lyrics without hurting readability.
  final bool backgroundMode;

  const SaturnAudioVisualizer({
    super.key,
    this.bandCount = 36,
    this.height = 48,
    this.color,
    this.barSpacing = 3.0,
    this.borderRadius = 3.0,
    this.style,
    this.backgroundMode = false,
  });

  @override
  State<SaturnAudioVisualizer> createState() => _SaturnAudioVisualizerState();
}

class _SaturnAudioVisualizerState extends State<SaturnAudioVisualizer> {
  Timer? _timer;
  int _timerIntervalMs = 0;
  StreamSubscription<bool>? _playingSub;
  late List<double> _smoothed;
  late List<double> _peaks;
  double _phase = 0.0;
  bool _isPlaying = false;
  int _frameTick = 0;

  @override
  void initState() {
    super.initState();
    _smoothed = List<double>.filled(widget.bandCount, 0.0);
    _peaks = List<double>.filled(widget.bandCount, 0.0);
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
      if (!_isPlaying && _smoothed.any((b) => b > 0.001)) {
        setState(() {
          _smoothed = List<double>.filled(widget.bandCount, 0.0);
          _peaks = List<double>.filled(widget.bandCount, 0.0);
          _frameTick++;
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
    final raw = handler.getVisualizerBands(bandCount: widget.bandCount);
    final dtScale = _timerIntervalMs / 16.0;
    final attack = (0.55 * dtScale).clamp(0.1, 0.95);
    final decay = (0.16 * dtScale).clamp(0.05, 0.5);
    final peakFall = 0.012 * dtScale;

    for (int i = 0; i < widget.bandCount && i < raw.length; i++) {
      final target = raw[i].clamp(0.0, 1.0);
      final cur = _smoothed[i];
      final next =
          target > cur
              ? cur + (target - cur) * attack
              : cur + (target - cur) * decay;
      _smoothed[i] = next < 0.001 ? 0.0 : next;
      if (next >= _peaks[i]) {
        _peaks[i] = next;
      } else {
        _peaks[i] = math.max(0.0, _peaks[i] - peakFall);
      }
    }
    _phase = (_phase + 0.014 * dtScale) % (math.pi * 2);
    setState(() {
      _frameTick++;
    });
  }

  @override
  void didUpdateWidget(covariant SaturnAudioVisualizer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bandCount != widget.bandCount) {
      _smoothed = List<double>.filled(widget.bandCount, 0.0);
      _peaks = List<double>.filled(widget.bandCount, 0.0);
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
      return widget.backgroundMode
          ? const SizedBox.shrink()
          : SizedBox(height: widget.height ?? 48);
    }

    final primary = widget.color ?? settings.effectivePrimaryColor;
    final hsl = HSLColor.fromColor(primary);
    final secondary =
        hsl
            .withHue((hsl.hue + 24.0) % 360.0)
            .withSaturation((hsl.saturation * 0.95).clamp(0.25, 1.0))
            .withLightness((hsl.lightness + 0.06).clamp(0.25, 0.85))
            .toColor();
    final tertiary =
        hsl
            .withHue((hsl.hue - 26.0 + 360.0) % 360.0)
            .withSaturation((hsl.saturation * 0.90).clamp(0.25, 1.0))
            .withLightness((hsl.lightness + 0.10).clamp(0.25, 0.88))
            .toColor();
    final style = widget.style ?? VisualizerStyle.fromId(settings.visualizerStyle);

    final painter = RepaintBoundary(
      child: CustomPaint(
        size: Size.infinite,
        painter: _VisualizerPainter(
          bands: _smoothed,
          peaks: _peaks,
          frameTick: _frameTick,
          phase: _phase,
          style: style,
          primary: primary,
          secondary: secondary,
          tertiary: tertiary,
          barSpacing: widget.barSpacing,
          borderRadius: widget.borderRadius,
          backgroundMode: widget.backgroundMode,
        ),
      ),
    );

    if (widget.backgroundMode) {
      return SizedBox.expand(child: painter);
    }

    return SizedBox(
      height: widget.height ?? 48,
      width: double.infinity,
      child: painter,
    );
  }
}

class _VisualizerPainter extends CustomPainter {
  final List<double> bands;
  final List<double> peaks;
  final int frameTick;
  final double phase;
  final VisualizerStyle style;
  final Color primary;
  final Color secondary;
  final Color tertiary;
  final double barSpacing;
  final double borderRadius;
  final bool backgroundMode;

  const _VisualizerPainter({
    required this.bands,
    required this.peaks,
    required this.frameTick,
    required this.phase,
    required this.style,
    required this.primary,
    required this.secondary,
    required this.tertiary,
    required this.barSpacing,
    required this.borderRadius,
    required this.backgroundMode,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (bands.isEmpty || size.width <= 0 || size.height <= 0) return;

    switch (style) {
      case VisualizerStyle.bars:
        _paintBars(canvas, size);
      case VisualizerStyle.wave:
        _paintWave(canvas, size);
      case VisualizerStyle.mirror:
        _paintMirror(canvas, size);
      case VisualizerStyle.orb:
        _paintOrb(canvas, size);
      case VisualizerStyle.aurora:
        _paintAurora(canvas, size);
    }
  }

  double _energyRange(int startFracIndex, int endFracIndex) {
    final len = bands.length;
    if (len == 0) return 0.0;
    final s = startFracIndex.clamp(0, len - 1);
    final e = endFracIndex.clamp(s + 1, len);
    double sum = 0.0;
    for (int i = s; i < e; i++) {
      sum += bands[i];
    }
    return (sum / (e - s)).clamp(0.0, 1.0);
  }

  void _paintBars(Canvas canvas, Size size) {
    final count = bands.length;
    final spacing = backgroundMode ? (size.width / count * 0.22).clamp(2.0, 8.0) : barSpacing;
    final totalSpacing = spacing * (count - 1);
    final barWidth =
        backgroundMode
            ? ((size.width - totalSpacing) / count).clamp(2.0, 48.0)
            : ((size.width - totalSpacing) / count).clamp(2.0, 24.0);
    final startX = (size.width - (barWidth * count + totalSpacing)) * 0.5;
    final maxH = backgroundMode ? size.height * 0.46 : size.height;
    final radius = Radius.circular(backgroundMode ? barWidth * 0.35 : borderRadius);
    final alphaScale = backgroundMode ? 0.34 : 1.0;

    final paint = Paint()..style = PaintingStyle.fill;
    final capPaint = Paint()..style = PaintingStyle.fill;

    for (int i = 0; i < count; i++) {
      final t = count > 1 ? i / (count - 1) : 0.0;
      final level = bands[i].clamp(0.0, 1.0);
      final barHeight = (maxH * (0.04 + level * 0.96)).clamp(2.0, maxH);
      final x = startX + i * (barWidth + spacing);
      final y = size.height - barHeight;

      final barColor = Color.lerp(primary, secondary, t) ?? primary;
      paint.color = barColor.withValues(
        alpha: (0.28 + level * 0.72) * alphaScale,
      );
      canvas.drawRRect(
        RRect.fromRectAndCorners(
          Rect.fromLTWH(x, y, barWidth, barHeight),
          topLeft: radius,
          topRight: radius,
          bottomLeft: backgroundMode ? Radius.zero : radius,
          bottomRight: backgroundMode ? Radius.zero : radius,
        ),
        paint,
      );

      // Soft peak-hold cap
      final peak = peaks[i].clamp(0.0, 1.0);
      if (peak > 0.06) {
        final peakY = size.height - (maxH * (0.04 + peak * 0.96)).clamp(2.0, maxH);
        capPaint.color = (Color.lerp(barColor, tertiary, 0.4) ?? barColor)
            .withValues(alpha: (0.55 + peak * 0.45) * alphaScale);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(x, (peakY - 4.0).clamp(0.0, size.height - 3.0), barWidth, 3.0),
            const Radius.circular(1.5),
          ),
          capPaint,
        );
      }
    }
  }

  void _paintWave(Canvas canvas, Size size) {
    final count = bands.length;
    final baseY = backgroundMode ? size.height * 0.88 : size.height;
    final amp = backgroundMode ? size.height * 0.40 : size.height * 0.92;
    final alphaScale = backgroundMode ? 0.36 : 0.85;

    // Draw 3 layered smooth Bezier ribbons (tertiary back, secondary mid, primary front)
    _drawWaveLayer(
      canvas,
      size,
      baseY: baseY,
      amp: amp * 0.72,
      phaseShift: 1.6,
      bandOffset: 2,
      fillColor: tertiary.withValues(alpha: 0.22 * alphaScale),
      strokeColor: tertiary.withValues(alpha: 0.45 * alphaScale),
      strokeWidth: backgroundMode ? 1.5 : 1.2,
    );
    _drawWaveLayer(
      canvas,
      size,
      baseY: baseY + (backgroundMode ? 10 : 0),
      amp: amp * 0.88,
      phaseShift: 0.8,
      bandOffset: 1,
      fillColor: secondary.withValues(alpha: 0.26 * alphaScale),
      strokeColor: secondary.withValues(alpha: 0.60 * alphaScale),
      strokeWidth: backgroundMode ? 2.0 : 1.5,
    );
    _drawWaveLayer(
      canvas,
      size,
      baseY: baseY + (backgroundMode ? 20 : 0),
      amp: amp,
      phaseShift: 0.0,
      bandOffset: 0,
      fillColor: primary.withValues(alpha: 0.32 * alphaScale),
      strokeColor: primary.withValues(alpha: 0.85 * alphaScale),
      strokeWidth: backgroundMode ? 2.4 : 1.8,
    );
    // Keep unused warning quiet if needed
    assert(count > 0);
  }

  void _drawWaveLayer(
    Canvas canvas,
    Size size, {
    required double baseY,
    required double amp,
    required double phaseShift,
    required int bandOffset,
    required Color fillColor,
    required Color strokeColor,
    required double strokeWidth,
  }) {
    final count = bands.length;
    final stepX = size.width / math.max(1, count - 1);
    final fillPath = Path()..moveTo(0, size.height);
    final strokePath = Path();

    double yAt(int i) {
      final idx = (i + bandOffset) % count;
      final level = bands[idx].clamp(0.0, 1.0);
      final ripple =
          math.sin(phase * 1.4 + i * 0.35 + phaseShift) * (0.04 + level * 0.08);
      final h = ((level * 0.92 + ripple).clamp(0.0, 1.0)) * amp;
      return (baseY - h).clamp(0.0, size.height);
    }

    double prevX = 0;
    double prevY = yAt(0);
    fillPath.lineTo(prevX, prevY);
    strokePath.moveTo(prevX, prevY);

    for (int i = 1; i < count; i++) {
      final x = i * stepX;
      final y = yAt(i);
      final midX = (prevX + x) * 0.5;
      final midY = (prevY + y) * 0.5;
      fillPath.quadraticBezierTo(prevX, prevY, midX, midY);
      strokePath.quadraticBezierTo(prevX, prevY, midX, midY);
      prevX = x;
      prevY = y;
    }

    fillPath
      ..lineTo(size.width, prevY)
      ..lineTo(size.width, size.height)
      ..close();
    strokePath.lineTo(size.width, prevY);

    canvas.drawPath(
      fillPath,
      Paint()
        ..style = PaintingStyle.fill
        ..color = fillColor,
    );
    canvas.drawPath(
      strokePath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..color = strokeColor,
    );
  }

  void _paintMirror(Canvas canvas, Size size) {
    final count = bands.length;
    final spacing =
        backgroundMode ? (size.width / count * 0.24).clamp(2.0, 8.0) : barSpacing;
    final totalSpacing = spacing * (count - 1);
    final barWidth =
        backgroundMode
            ? ((size.width - totalSpacing) / count).clamp(2.0, 36.0)
            : ((size.width - totalSpacing) / count).clamp(2.0, 20.0);
    final startX = (size.width - (barWidth * count + totalSpacing)) * 0.5;
    final midY = size.height * 0.5;
    final maxHalf = backgroundMode ? size.height * 0.26 : size.height * 0.48;
    final alphaScale = backgroundMode ? 0.34 : 1.0;

    // Subtle center horizon line
    canvas.drawLine(
      Offset(startX, midY),
      Offset(size.width - startX, midY),
      Paint()
        ..color = primary.withValues(alpha: 0.22 * alphaScale)
        ..strokeWidth = 1.0,
    );

    final paint = Paint()..style = PaintingStyle.fill;
    final radius = Radius.circular(barWidth * 0.45);
    for (int i = 0; i < count; i++) {
      // Mirror frequency energy from center outward for symmetry
      final distFromCenter = ((i - (count - 1) * 0.5).abs() / (count * 0.5)).clamp(0.0, 1.0);
      final bandIdx = (distFromCenter * (count - 1)).round().clamp(0, count - 1);
      final level = bands[bandIdx].clamp(0.0, 1.0);
      final halfH = (maxHalf * (0.05 + level * 0.95)).clamp(1.5, maxHalf);
      final x = startX + i * (barWidth + spacing);

      final color = Color.lerp(primary, secondary, distFromCenter) ?? primary;
      paint.color = color.withValues(alpha: (0.30 + level * 0.70) * alphaScale);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(x, midY - halfH, x + barWidth, midY + halfH),
          radius,
        ),
        paint,
      );
    }
  }

  void _paintOrb(Canvas canvas, Size size) {
    final center = Offset(size.width * 0.5, size.height * 0.5);
    final minDim = math.min(size.width, size.height);
    final baseRadius = backgroundMode ? minDim * 0.24 : minDim * 0.26;
    final maxExtend = backgroundMode ? minDim * 0.22 : minDim * 0.22;
    final bass = _energyRange(0, math.max(1, bands.length ~/ 6));
    final mids = _energyRange(bands.length ~/ 6, math.max(2, bands.length ~/ 2));
    final alphaScale = backgroundMode ? 0.42 : 0.95;

    // Soft concentric bass halos (pure translucent circles, zero blur cost)
    final haloPaint = Paint()..style = PaintingStyle.fill;
    haloPaint.color = primary.withValues(alpha: (0.08 + bass * 0.12) * alphaScale);
    canvas.drawCircle(center, baseRadius * (1.28 + bass * 0.45), haloPaint);
    haloPaint.color = secondary.withValues(alpha: (0.09 + mids * 0.12) * alphaScale);
    canvas.drawCircle(center, baseRadius * (1.02 + mids * 0.28), haloPaint);

    // Closed smooth radial spectrum loop using neighbor-smoothed quadratic Beziers
    final count = bands.length;
    final step = (math.pi * 2) / count;
    final points = List<Offset>.generate(count, (i) {
      final folded = i < count ~/ 2 ? i * 2 : (count - 1 - i) * 2;
      final c = folded.clamp(0, count - 1);
      final prev = (c - 1).clamp(0, count - 1);
      final next = (c + 1).clamp(0, count - 1);
      final level = (bands[prev] * 0.25 + bands[c] * 0.5 + bands[next] * 0.25)
          .clamp(0.0, 1.0);
      final angle = i * step - math.pi / 2 + phase * 0.25;
      final r = baseRadius * (0.95 + bass * 0.12) + level * maxExtend;
      return Offset(
        center.dx + math.cos(angle) * r,
        center.dy + math.sin(angle) * r,
      );
    });

    final path = Path();
    final firstMid = Offset(
      (points.last.dx + points.first.dx) * 0.5,
      (points.last.dy + points.first.dy) * 0.5,
    );
    path.moveTo(firstMid.dx, firstMid.dy);
    for (int i = 0; i < count; i++) {
      final p0 = points[i];
      final p1 = points[(i + 1) % count];
      final mid = Offset((p0.dx + p1.dx) * 0.5, (p0.dy + p1.dy) * 0.5);
      path.quadraticBezierTo(p0.dx, p0.dy, mid.dx, mid.dy);
    }
    path.close();

    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.fill
        ..color = primary.withValues(alpha: 0.16 * alphaScale),
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = backgroundMode ? 2.2 : 1.6
        ..color = primary.withValues(alpha: 0.72 * alphaScale),
    );

    // Radial spectrum ticks around the ring
    final tickPaint =
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = backgroundMode ? 2.6 : 1.8;
    for (int i = 0; i < count; i++) {
      final t = i / count;
      final level = bands[i].clamp(0.0, 1.0);
      final angle = i * step - math.pi / 2 + phase * 0.25;
      final r0 = baseRadius * (0.94 + bass * 0.10);
      final r1 = r0 + (0.06 + level * 0.94) * maxExtend;
      tickPaint.color = (Color.lerp(primary, tertiary, t) ?? primary)
          .withValues(alpha: (0.28 + level * 0.72) * alphaScale);
      canvas.drawLine(
        Offset(center.dx + math.cos(angle) * r0, center.dy + math.sin(angle) * r0),
        Offset(center.dx + math.cos(angle) * r1, center.dy + math.sin(angle) * r1),
        tickPaint,
      );
    }
  }

  void _paintAurora(Canvas canvas, Size size) {
    final len = bands.length;
    final bass = _energyRange(0, math.max(1, len ~/ 5));
    final mids = _energyRange(len ~/ 5, math.max(2, (len * 3) ~/ 5));
    final highs = _energyRange((len * 3) ~/ 5, len);
    final alphaScale = backgroundMode ? 0.45 : 0.90;

    // 3 drifting audio-reactive layered light washes (fast nested circles, no GPU blur!)
    final blobs = [
      (
        Offset(
          size.width * (0.25 + 0.12 * math.cos(phase * 0.7)),
          size.height * (0.62 + 0.10 * math.sin(phase * 0.5)),
        ),
        math.max(size.width, size.height) * (0.26 + bass * 0.16),
        primary,
        bass,
      ),
      (
        Offset(
          size.width * (0.72 + 0.12 * math.sin(phase * 0.6)),
          size.height * (0.40 + 0.12 * math.cos(phase * 0.8)),
        ),
        math.max(size.width, size.height) * (0.22 + mids * 0.15),
        secondary,
        mids,
      ),
      (
        Offset(
          size.width * (0.50 + 0.15 * math.cos(phase * 0.4 + 1.2)),
          size.height * (0.76 + 0.08 * math.sin(phase * 0.9)),
        ),
        math.max(size.width, size.height) * (0.18 + highs * 0.14),
        tertiary,
        highs,
      ),
    ];

    final blobPaint = Paint()..style = PaintingStyle.fill;
    for (final (center, radius, color, energy) in blobs) {
      final baseAlpha = (0.06 + energy * 0.12) * alphaScale;
      // 4 concentric translucent shells simulate a soft radial glow with zero shader allocation
      for (int ring = 4; ring >= 1; ring--) {
        final frac = ring / 4.0;
        blobPaint.color = color.withValues(alpha: baseAlpha * (1.25 - frac * 0.75));
        canvas.drawCircle(center, radius * frac, blobPaint);
      }
    }

    // Subtle flowing frequency ribbon near the bottom so you still feel the beat
    _drawWaveLayer(
      canvas,
      size,
      baseY: backgroundMode ? size.height * 0.94 : size.height,
      amp: backgroundMode ? size.height * 0.24 : size.height * 0.82,
      phaseShift: 0.4,
      bandOffset: 0,
      fillColor: primary.withValues(alpha: 0.18 * alphaScale),
      strokeColor: secondary.withValues(alpha: 0.50 * alphaScale),
      strokeWidth: backgroundMode ? 1.8 : 1.4,
    );
  }

  @override
  bool shouldRepaint(covariant _VisualizerPainter oldDelegate) =>
      oldDelegate.frameTick != frameTick ||
      oldDelegate.style != style ||
      oldDelegate.primary != primary ||
      oldDelegate.secondary != secondary ||
      oldDelegate.tertiary != tertiary ||
      oldDelegate.backgroundMode != backgroundMode;
}
