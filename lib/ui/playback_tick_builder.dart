import 'dart:async';

import 'package:flutter/widgets.dart';

import '../service/audio_service.dart';
import '../utils/desktop_window_state.dart';

/// Rebuilds [builder] on playback/media changes and at [interval] only while
/// playback is active and the window is visible, avoiding idle/minimized ticks.
class PlaybackTickBuilder extends StatefulWidget {
  final AudioPlayerHandler audioHandler;
  final Duration interval;
  final bool isolateRepaint;
  final WidgetBuilder builder;

  const PlaybackTickBuilder({
    required this.audioHandler,
    required this.builder,
    this.interval = const Duration(milliseconds: 250),
    this.isolateRepaint = true,
    super.key,
  });

  @override
  State<PlaybackTickBuilder> createState() => _PlaybackTickBuilderState();
}

class _PlaybackTickBuilderState extends State<PlaybackTickBuilder> {
  StreamSubscription<PlaybackState>? _playbackSub;
  StreamSubscription<MediaItem?>? _mediaItemSub;
  Timer? _timer;
  Duration? _activeInterval;
  PlaybackState? _lastState;

  @override
  void initState() {
    super.initState();
    DesktopWindowState.instance.renderingActive.addListener(
      _onRenderingActiveChanged,
    );
    DesktopWindowState.instance.animationsActive.addListener(
      _onRenderingActiveChanged,
    );
    _subscribe(widget.audioHandler);
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant PlaybackTickBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.audioHandler, widget.audioHandler)) {
      _unsubscribe();
      _subscribe(widget.audioHandler);
    }
    if (oldWidget.interval != widget.interval) {
      _timer?.cancel();
      _timer = null;
    }
    _syncTimer();
  }

  void _subscribe(AudioPlayerHandler handler) {
    _lastState = handler.playbackState.value;
    _playbackSub = handler.playbackState.listen((state) {
      final prev = _lastState;
      _lastState = state;
      _syncTimer();
      final meaningfulChange =
          prev == null ||
          prev.playing != state.playing ||
          prev.processingState != state.processingState ||
          prev.queueIndex != state.queueIndex ||
          (!state.playing && prev.updatePosition != state.updatePosition);
      if (meaningfulChange && mounted) {
        setState(() {});
      }
    });
    _mediaItemSub = handler.mediaItem.listen((_) {
      _syncTimer();
      if (mounted) {
        setState(() {});
      }
    });
  }

  void _unsubscribe() {
    _playbackSub?.cancel();
    _playbackSub = null;
    _mediaItemSub?.cancel();
    _mediaItemSub = null;
  }

  void _onRenderingActiveChanged() {
    _syncTimer();
    if (mounted && DesktopWindowState.instance.isRenderingActive) {
      setState(() {});
    }
  }

  bool get _shouldTick =>
      DesktopWindowState.instance.isRenderingActive &&
      widget.audioHandler.playbackState.value.playing;

  Duration get _effectiveInterval =>
      DesktopWindowState.instance.isAnimationsActive
          ? widget.interval
          : const Duration(seconds: 1);

  void _syncTimer() {
    if (_shouldTick) {
      final desired = _effectiveInterval;
      if (_timer != null && _activeInterval == desired) return;
      _timer?.cancel();
      _activeInterval = desired;
      _timer = Timer.periodic(desired, (_) {
        if (!mounted) return;
        if (!_shouldTick) {
          _timer?.cancel();
          _timer = null;
          _activeInterval = null;
          return;
        }
        setState(() {});
      });
    } else {
      _timer?.cancel();
      _timer = null;
      _activeInterval = null;
    }
  }

  @override
  void dispose() {
    DesktopWindowState.instance.renderingActive.removeListener(
      _onRenderingActiveChanged,
    );
    DesktopWindowState.instance.animationsActive.removeListener(
      _onRenderingActiveChanged,
    );
    _unsubscribe();
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final child = widget.builder(context);
    return widget.isolateRepaint ? RepaintBoundary(child: child) : child;
  }
}
