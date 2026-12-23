import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/scheduler.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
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

/// Notifies mounted player / lyrics screens immediately when visualizer
/// enablement or style changes in settings.
final ValueNotifier<int> visualizerConfigNotifier = ValueNotifier<int>(0);

void notifyVisualizerConfigChanged() {
  visualizerConfigNotifier.value++;
}

/// Real-time audio spectrum visualizer powered by `saturn_audio_core`'s
/// lock-free 1024-sample Hann-windowed FFT ring buffer.
///
/// Uses a vsync ticker, capped at 60 spectrum updates per second while focused
/// and 30 while unfocused. Hidden routes and idle playback stop the ticker.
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

class _SaturnAudioVisualizerState extends State<SaturnAudioVisualizer>
    with SingleTickerProviderStateMixin {
  Ticker? _ticker;
  Duration _lastTickElapsed = Duration.zero;
  int _nextSampleElapsedUs = 0;
  StreamSubscription<bool>? _playingSub;
  late List<double> _smoothed;
  late List<double> _peaks;
  final _VisualizerFrameState _frameState = _VisualizerFrameState();
  bool _isPlaying = false;
  bool _tickerModeEnabled = true;
  double _mobileSystemVolume = 1.0;
  Timer? _mobileVolumeTimer;

  static const _androidAudioChannel = MethodChannel('s.s.saturn/audio_bridge');
  static const _iosMediaChannel = MethodChannel('s.s.saturn/ios_media_bridge');

  bool get _isMobilePlatform =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  Future<void> _refreshMobileSystemVolume() async {
    if (!_isMobilePlatform || !mounted) return;
    try {
      final ch = defaultTargetPlatform == TargetPlatform.android
          ? _androidAudioChannel
          : _iosMediaChannel;
      final res = await ch.invokeMethod<dynamic>('getSystemVolume');
      if (res is num && res.isFinite) {
        _mobileSystemVolume = res.toDouble().clamp(0.0, 1.0);
      }
    } catch (_) {}
  }

  void _syncMobileVolumePolling(bool active) {
    if (!_isMobilePlatform) return;
    if (active) {
      if (_mobileVolumeTimer == null) {
        unawaited(_refreshMobileSystemVolume());
        _mobileVolumeTimer = Timer.periodic(
          const Duration(milliseconds: 350),
          (_) => unawaited(_refreshMobileSystemVolume()),
        );
      }
    } else {
      _mobileVolumeTimer?.cancel();
      _mobileVolumeTimer = null;
    }
  }

  @override
  void initState() {
    super.initState();
    _smoothed = List<double>.filled(widget.bandCount, 0.0);
    _peaks = List<double>.filled(widget.bandCount, 0.0);
    _ticker = createTicker(_onTick);
    DesktopWindowState.instance.renderingActive.addListener(_syncTicker);
    DesktopWindowState.instance.animationsActive.addListener(_syncTicker);
    if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
      final handler = GetIt.I<AudioPlayerHandler>();
      _isPlaying = handler.playbackState.value.playing;
      _playingSub = handler.playbackState
          .map((s) => s.playing)
          .distinct()
          .listen((playing) {
            _isPlaying = playing;
            _syncTicker();
          });
    }
    _syncTicker();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    if (enabled != _tickerModeEnabled) {
      _tickerModeEnabled = enabled;
      _syncTicker();
    }
  }

  bool get _hasEnergy => _smoothed.any((b) => b > 0.004);

  bool get _isVisible {
    final mobile = defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
    return _tickerModeEnabled && DesktopWindowState.instance.isRenderingActive &&
        (!mobile || DesktopWindowState.instance.isAnimationsActive);
  }

  void _syncTicker() {
    if (!mounted) return;
    final visible = _isVisible;
    final shouldRun =
        visible &&
        (_isPlaying || _hasEnergy) &&
        GetIt.I.isRegistered<AudioPlayerHandler>();

    if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
      GetIt.I<AudioPlayerHandler>().setVisualizerVisible(this, shouldRun);
    }
    _syncMobileVolumePolling(shouldRun);

    if (!shouldRun) {
      if (_ticker?.isActive == true) {
        _ticker!.stop();
      }
      _lastTickElapsed = Duration.zero;
      _nextSampleElapsedUs = 0;
      if ((!visible || !_isPlaying) && _hasEnergy) {
        for (int i = 0; i < _smoothed.length; i++) {
          _smoothed[i] = 0.0;
          _peaks[i] = 0.0;
        }
        if (visible) _frameState.notify();
      }
      return;
    }

    if (_ticker != null && !_ticker!.isActive) {
      _lastTickElapsed = Duration.zero;
      _nextSampleElapsedUs = 0;
      _ticker!.start();
    }
  }

  void _onTick(Duration elapsed) {
    if (!mounted || !GetIt.I.isRegistered<AudioPlayerHandler>()) return;
    if (!_isVisible) {
      _syncTicker();
      return;
    }
    final focused = DesktopWindowState.instance.isAnimationsActive;
    // Keep spectrum sampling modest even on 120/144Hz displays.
    final sampleIntervalUs = focused ? 16667 : 33333;
    final elapsedUs = elapsed.inMicroseconds;
    if (elapsedUs + 500 < _nextSampleElapsedUs) return;
    _nextSampleElapsedUs = elapsedUs > _nextSampleElapsedUs + sampleIntervalUs
        ? elapsedUs + sampleIntervalUs
        : _nextSampleElapsedUs + sampleIntervalUs;
    final dtUs =
        _lastTickElapsed == Duration.zero
            ? 16667
            : (elapsed - _lastTickElapsed).inMicroseconds;

    _lastTickElapsed = elapsed;

    final handler = GetIt.I<AudioPlayerHandler>();
    final playingNow = handler.playbackState.value.playing;
    if (playingNow != _isPlaying) {
      _isPlaying = playingNow;
    }

    final raw =
        _isPlaying && handler.playbackState.value.processingState == AudioProcessingState.ready
            ? handler.getVisualizerBands(bandCount: widget.bandCount)
            : null;
    final dtScale = (dtUs / 16667.0).clamp(0.25, 3.0);
    final attack = (0.55 * dtScale).clamp(0.1, 0.95);
    final decay = (0.18 * dtScale).clamp(0.05, 0.5);
    final peakFall = 0.012 * dtScale;

    final volumeScale = _isMobilePlatform
        ? (_mobileSystemVolume <= 0.001
              ? 0.0
              : math.pow(_mobileSystemVolume, 0.75).toDouble())
        : 1.0;

    bool anyActive = false;
    for (int i = 0; i < widget.bandCount; i++) {
      final target = (raw != null && i < raw.length)
          ? (raw[i] * volumeScale).clamp(0.0, 1.0)
          : 0.0;
      final cur = _smoothed[i];
      final next =
          target > cur
              ? cur + (target - cur) * attack
              : cur + (target - cur) * decay;
      final clamped = next < 0.004 ? 0.0 : next;
      _smoothed[i] = clamped;
      if (clamped > 0.0) anyActive = true;
      if (clamped >= _peaks[i]) {
        _peaks[i] = clamped;
      } else {
        _peaks[i] = math.max(0.0, _peaks[i] - peakFall);
      }
    }
    _frameState.phase += 0.014 * dtScale;
    _frameState.notify();

    if (!_isPlaying && !anyActive) {
      _syncTicker();
    }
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
    if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
      GetIt.I<AudioPlayerHandler>().setVisualizerVisible(this, false);
    }
    _mobileVolumeTimer?.cancel();
    _mobileVolumeTimer = null;
    _ticker?.dispose();
    _frameState.dispose();
    _playingSub?.cancel();
    DesktopWindowState.instance.renderingActive.removeListener(_syncTicker);
    DesktopWindowState.instance.animationsActive.removeListener(_syncTicker);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!GetIt.I.isRegistered<AudioPlayerHandler>()) {
      return widget.backgroundMode
          ? const SizedBox.shrink()
          : SizedBox(height: widget.height ?? 48);
    }

    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final rawPrimary = widget.color ?? theme.colorScheme.primary;
    final rawHsl = HSLColor.fromColor(rawPrimary);
    final primary =
        rawHsl
            .withSaturation(rawHsl.saturation.clamp(0.35, 0.92))
            .withLightness(
              isDark
                  ? rawHsl.lightness.clamp(0.62, 0.82)
                  : rawHsl.lightness.clamp(0.32, 0.54),
            )
            .toColor();
    final hsl = HSLColor.fromColor(primary);
    final secondary =
        hsl
            .withHue((hsl.hue + 24.0) % 360.0)
            .withSaturation((hsl.saturation * 0.95).clamp(0.30, 1.0))
            .withLightness((hsl.lightness + (isDark ? 0.06 : -0.06)).clamp(0.28, 0.88))
            .toColor();
    final tertiary =
        hsl
            .withHue((hsl.hue - 26.0 + 360.0) % 360.0)
            .withSaturation((hsl.saturation * 0.90).clamp(0.30, 1.0))
            .withLightness((hsl.lightness + (isDark ? 0.10 : -0.10)).clamp(0.28, 0.90))
            .toColor();
    final style = widget.style ?? VisualizerStyle.fromId(settings.visualizerStyle);

    final painter = RepaintBoundary(
      child: CustomPaint(
        size: Size.infinite,
        painter: _VisualizerPainter(
          bands: _smoothed,
          peaks: _peaks,
          frameState: _frameState,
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

class _VisualizerFrameState extends ChangeNotifier {
  double phase = 0.0;
  void notify() => notifyListeners();
}

class _VisualizerPainter extends CustomPainter {
  final List<double> bands;
  final List<double> peaks;
  final _VisualizerFrameState frameState;
  final VisualizerStyle style;
  final Color primary;
  final Color secondary;
  final Color tertiary;
  final double barSpacing;
  final double borderRadius;
  final bool backgroundMode;

  double get phase => frameState.phase;

  _VisualizerPainter({
    required this.bands,
    required this.peaks,
    required this.frameState,
    required this.style,
    required this.primary,
    required this.secondary,
    required this.tertiary,
    required this.barSpacing,
    required this.borderRadius,
    required this.backgroundMode,
  }) : super(repaint: frameState);

  @override
  void paint(Canvas canvas, Size size) {
    if (bands.isEmpty || size.width <= 0 || size.height <= 0) return;
    double maxLevel = 0.0;
    for (final b in bands) {
      if (b > maxLevel) maxLevel = b;
    }
    if (maxLevel <= 0.004) return;
    final presence = (maxLevel / 0.10).clamp(0.0, 1.0);

    switch (style) {
      case VisualizerStyle.bars:
        _paintBars(canvas, size);
      case VisualizerStyle.wave:
        _paintWave(canvas, size, presence);
      case VisualizerStyle.mirror:
        _paintMirror(canvas, size);
      case VisualizerStyle.orb:
        _paintOrb(canvas, size, presence);
      case VisualizerStyle.aurora:
        _paintAurora(canvas, size, presence);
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
    final spacing =
        backgroundMode ? (size.width / count * 0.26).clamp(2.0, 8.0) : barSpacing;
    final totalSpacing = spacing * (count - 1);
    final barWidth =
        backgroundMode
            ? ((size.width - totalSpacing) / count).clamp(2.0, 44.0)
            : ((size.width - totalSpacing) / count).clamp(2.0, 24.0);
    final startX = (size.width - (barWidth * count + totalSpacing)) * 0.5;
    final maxH = backgroundMode ? size.height * 0.42 : size.height;
    final radius = Radius.circular(
      backgroundMode ? (barWidth * 0.35).clamp(3.0, 10.0) : borderRadius,
    );
    final alphaScale = backgroundMode ? 0.48 : 1.0;

    final paint = Paint()..style = PaintingStyle.fill;
    for (int i = 0; i < count; i++) {
      final t = count > 1 ? i / (count - 1) : 0.0;
      final level = bands[i].clamp(0.0, 1.0);
      if (level <= 0.004) continue;
      final barHeight = maxH * level;
      if (barHeight < 0.5) continue;
      final x = startX + i * (barWidth + spacing);
      final y = size.height - barHeight;

      final barColor = Color.lerp(primary, secondary, t) ?? primary;
      final levelAlpha = ((level / 0.08).clamp(0.0, 1.0)) * (0.22 + level * 0.78);
      paint.color = barColor.withValues(alpha: levelAlpha * alphaScale);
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
    }
  }

  void _paintWave(Canvas canvas, Size size, double presence) {
    final baseY = size.height;
    final amp = backgroundMode ? size.height * 0.40 : size.height * 0.90;
    final alphaScale = (backgroundMode ? 0.65 : 0.92) * presence;

    // Single clean, silky-smooth wave ribbon with vertical gradient fade
    final count = bands.length;
    final stepX = size.width / math.max(1, count - 1);
    final fillPath = Path()..moveTo(0, size.height);
    final strokePath = Path();

    double yAt(int i) {
      final prev = (i - 1).clamp(0, count - 1);
      final next = (i + 1).clamp(0, count - 1);
      final smooth =
          (bands[prev] * 0.25 + bands[i] * 0.5 + bands[next] * 0.25).clamp(
            0.0,
            1.0,
          );
      final ripple = math.sin(phase * 1.2 + i * 0.30) * (smooth * 0.06);
      final h = ((smooth * 0.94 + ripple).clamp(0.0, 1.0)) * amp;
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

    final fillRect = Rect.fromLTWH(0, baseY - amp, size.width, size.height - (baseY - amp));
    canvas.drawPath(
      fillPath,
      Paint()
        ..style = PaintingStyle.fill
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            primary.withValues(alpha: 0.42 * alphaScale),
            secondary.withValues(alpha: 0.14 * alphaScale),
            primary.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.55, 1.0],
        ).createShader(fillRect),
    );
    canvas.drawPath(
      strokePath,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = backgroundMode ? 2.2 : 1.8
        ..strokeCap = StrokeCap.round
        ..color = primary.withValues(alpha: 0.80 * alphaScale),
    );
  }

  void _paintMirror(Canvas canvas, Size size) {
    final count = bands.length;
    final spacing =
        backgroundMode ? (size.width / count * 0.32).clamp(2.0, 10.0) : barSpacing;
    final totalSpacing = spacing * (count - 1);
    final barWidth =
        backgroundMode
            ? ((size.width - totalSpacing) / count).clamp(2.0, 28.0)
            : ((size.width - totalSpacing) / count).clamp(2.0, 18.0);
    final startX = (size.width - (barWidth * count + totalSpacing)) * 0.5;
    final midY = size.height * 0.5;
    final maxHalf = backgroundMode ? size.height * 0.22 : size.height * 0.46;
    final alphaScale = backgroundMode ? 0.44 : 1.0;

    final paint = Paint()..style = PaintingStyle.fill;
    final radius = Radius.circular(barWidth * 0.5);
    for (int i = 0; i < count; i++) {
      final distFromCenter =
          ((i - (count - 1) * 0.5).abs() / (count * 0.5)).clamp(0.0, 1.0);
      final bandIdx =
          (distFromCenter * (count - 1)).round().clamp(0, count - 1);
      final level = bands[bandIdx].clamp(0.0, 1.0);
      if (level <= 0.004) continue;
      final halfH = maxHalf * level;
      if (halfH < 0.5) continue;
      final x = startX + i * (barWidth + spacing);

      final color = Color.lerp(primary, secondary, distFromCenter) ?? primary;
      final levelAlpha = ((level / 0.08).clamp(0.0, 1.0)) * (0.24 + level * 0.76);
      paint.color = color.withValues(alpha: levelAlpha * alphaScale);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(x, midY - halfH, x + barWidth, midY + halfH),
          radius,
        ),
        paint,
      );
    }
  }

  void _paintOrb(Canvas canvas, Size size, double presence) {
    final center = Offset(size.width * 0.5, size.height * 0.5);
    final minDim = math.min(size.width, size.height);
    final baseRadius = backgroundMode ? minDim * 0.24 : minDim * 0.26;
    final maxExtend = backgroundMode ? minDim * 0.16 : minDim * 0.18;
    final bass = _energyRange(0, math.max(1, bands.length ~/ 6));
    final alphaScale = (backgroundMode ? 0.48 : 0.95) * presence;

    // Closed smooth radial spectrum loop (no spiky ticks, no circle quad artifacts)
    final count = bands.length;
    final step = (math.pi * 2) / count;
    final points = List<Offset>.generate(count, (i) {
      final folded = i < count ~/ 2 ? i * 2 : (count - 1 - i) * 2;
      final c = folded.clamp(0, count - 1);
      final p2 = (c - 2).clamp(0, count - 1);
      final p1 = (c - 1).clamp(0, count - 1);
      final n1 = (c + 1).clamp(0, count - 1);
      final n2 = (c + 2).clamp(0, count - 1);
      final level =
          (bands[p2] * 0.10 +
                  bands[p1] * 0.22 +
                  bands[c] * 0.36 +
                  bands[n1] * 0.22 +
                  bands[n2] * 0.10)
              .clamp(0.0, 1.0);
      final angle = i * step - math.pi / 2 + phase * 0.22;
      final r = baseRadius * (0.94 + bass * 0.12) + level * maxExtend;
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

    // Soft glowing fill + layered luminous strokes
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.fill
        ..color = primary.withValues(alpha: 0.10 * alphaScale),
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = backgroundMode ? 7.0 : 4.0
        ..color = secondary.withValues(alpha: 0.16 * alphaScale),
    );
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = backgroundMode ? 2.2 : 1.6
        ..color = primary.withValues(alpha: 0.78 * alphaScale),
    );
  }

  void _paintAurora(Canvas canvas, Size size, double presence) {
    final len = bands.length;
    final bass = _energyRange(0, math.max(1, len ~/ 5));
    final mids = _energyRange(len ~/ 5, math.max(2, (len * 3) ~/ 5));
    final highs = _energyRange((len * 3) ~/ 5, len);
    final alphaScale = (backgroundMode ? 0.50 : 0.90) * presence;

    // 2 flowing Northern-Lights curtain ribbons with vertical fade (transparent top & bottom)
    final curtains = [
      (
        yBase: backgroundMode ? size.height * 0.36 : size.height * 0.30,
        height: backgroundMode ? size.height * 0.44 : size.height * 0.70,
        phaseOffset: 0.0,
        energy: (bass * 0.65 + mids * 0.35).clamp(0.0, 1.0),
        colorA: primary,
        colorB: secondary,
      ),
      (
        yBase: backgroundMode ? size.height * 0.52 : size.height * 0.45,
        height: backgroundMode ? size.height * 0.40 : size.height * 0.65,
        phaseOffset: 2.1,
        energy: (mids * 0.55 + highs * 0.45).clamp(0.0, 1.0),
        colorA: secondary,
        colorB: tertiary,
      ),
    ];

    const segments = 24;
    final stepX = size.width / segments;

    for (final c in curtains) {
      final topPath = Path();
      final topPts = <Offset>[];
      final botPts = <Offset>[];

      for (int i = 0; i <= segments; i++) {
        final x = i * stepX;
        final frac = i / segments;
        final bandIdx = (frac * (len - 1)).round().clamp(0, len - 1);
        final level = bands[bandIdx].clamp(0.0, 1.0);
        final sway =
            math.sin(frac * math.pi * 2.2 + phase * 0.8 + c.phaseOffset) *
            (size.height * (0.04 + c.energy * 0.06));
        final lift = level * c.height * 0.35;
        final yTop = (c.yBase + sway - lift).clamp(0.0, size.height);
        final yBot = (yTop + c.height * (0.65 + level * 0.35)).clamp(
          yTop + 8.0,
          size.height,
        );
        topPts.add(Offset(x, yTop));
        botPts.add(Offset(x, yBot));
      }

      topPath.moveTo(topPts.first.dx, topPts.first.dy);
      for (int i = 1; i < topPts.length; i++) {
        final prev = topPts[i - 1];
        final cur = topPts[i];
        topPath.quadraticBezierTo(
          prev.dx,
          prev.dy,
          (prev.dx + cur.dx) * 0.5,
          (prev.dy + cur.dy) * 0.5,
        );
      }
      topPath.lineTo(topPts.last.dx, topPts.last.dy);
      topPath.lineTo(botPts.last.dx, botPts.last.dy);
      for (int i = botPts.length - 1; i >= 1; i--) {
        final cur = botPts[i];
        final prev = botPts[i - 1];
        topPath.quadraticBezierTo(
          cur.dx,
          cur.dy,
          (cur.dx + prev.dx) * 0.5,
          (cur.dy + prev.dy) * 0.5,
        );
      }
      topPath.lineTo(botPts.first.dx, botPts.first.dy);
      topPath.close();

      final rect = Rect.fromLTWH(0, 0, size.width, size.height);
      final peakAlpha = (0.14 + c.energy * 0.20) * alphaScale;
      canvas.drawPath(
        topPath,
        Paint()
          ..style = PaintingStyle.fill
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              c.colorA.withValues(alpha: 0.0),
              c.colorA.withValues(alpha: peakAlpha),
              c.colorB.withValues(alpha: peakAlpha * 0.8),
              c.colorB.withValues(alpha: 0.0),
            ],
            stops: const [0.0, 0.32, 0.68, 1.0],
          ).createShader(rect),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _VisualizerPainter oldDelegate) =>
      oldDelegate.frameState != frameState ||
      oldDelegate.style != style ||
      oldDelegate.primary != primary ||
      oldDelegate.secondary != secondary ||
      oldDelegate.tertiary != tertiary ||
      oldDelegate.backgroundMode != backgroundMode;
}
