import 'dart:ui';
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'toast.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';

import '../api/cache.dart';
import '../api/definitions.dart';
import '../platform/platform_manager.dart';
import '../service/audio_service.dart';
import '../service/club_service.dart';
import '../service/saturn_connect_service.dart';
import '../router/app_router.dart';
import '../settings.dart';
import '../translations.i18n.dart';
import 'cached_image.dart';
import 'connect_devices_sheet.dart';
import 'playback_tick_builder.dart';
import 'player_screen.dart';
import 'play_pause_button.dart';
import '../utils/desktop_window_state.dart';
import '../utils/seasonal_track_matcher.dart';

export 'play_pause_button.dart';

bool get _isDesktopPlatform =>
    kIsWeb ||
    defaultTargetPlatform == TargetPlatform.macOS ||
    defaultTargetPlatform == TargetPlatform.windows ||
    defaultTargetPlatform == TargetPlatform.linux;

class PlayerBar extends StatefulWidget {
  const PlayerBar({super.key});

  @override
  PlayerBarState createState() => PlayerBarState();
}

class PlayerBarState extends State<PlayerBar> {
  final double iconSize = 28;
  ImageProvider? _blurImage;
  LinearGradient? _bgGradient;
  Color scaffoldBackgroundColor = Colors.black;
  AudioPlayerHandler audioHandler = GetIt.I<AudioPlayerHandler>();
  StreamSubscription? _mediaItemSub;
  String? _lastPaletteSource;
  int _paletteRequestId = 0;
  double? _dragProgress;
  late final FocusNode _focusNode;

  double get _progress {
    if (audioHandler.playbackState.value.processingState ==
        AudioProcessingState.idle) {
      return 0.0;
    }
    final dur = audioHandler.effectiveDuration;
    if (dur == null || dur.inMilliseconds == 0) {
      return 0.0; // Avoid division by 0 and null pointer exception
    }
    if (audioHandler.isRadio && !audioHandler.hasRadioClock) {
      return 0.0;
    }
    final pos = audioHandler.syncedPosition;
    return (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0);
  }

  Future<void> _updateBackground({bool force = false}) async {
    final item = audioHandler.mediaItem.value;
    if (item == null) {
      if (force && mounted) setState(() {});
      return;
    }
    if (!settings.themeAdditonalItems ||
        (!settings.colorGradientBackground && !settings.blurPlayerBackground)) {
      if (mounted) {
        setState(() {
          _blurImage = null;
          _bgGradient = null;
          _lastPaletteSource = null;
        });
      }
      return;
    }
    final source =
        item.extras?['saturnOriginalArtUri'] ??
        item.artUri?.toString() ??
        item.extras?['thumb'];
    if (source == null || source.isEmpty) {
      if (force && mounted) setState(() {});
      return;
    }
    final needsBlur = settings.blurPlayerBackground;
    final alreadyLoaded =
        !force &&
        source == _lastPaletteSource &&
        (needsBlur ? _blurImage != null : _bgGradient != null);
    if (alreadyLoaded) {
      return;
    }
    _lastPaletteSource = source;
    final requestId = ++_paletteRequestId;

    // Load downscaled image for blur background (avoids decoding 1000px+ art
    // just to apply a sigma-20 Gaussian blur).
    if (needsBlur) {
      if (mounted) {
        setState(() {
          _blurImage = ResizeImage(imageProviderForSource(source), width: 128);
          _bgGradient = null;
        });
      }
      // _bgGradient is only rendered when !settings.blurPlayerBackground, so
      // skip expensive PaletteGeneratorMaster quantization here.
      return;
    }

    if (!force) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (!mounted || requestId != _paletteRequestId) return;
    }

    // Generate a color palette from the image
    final palette = await imagesDatabase.getPaletteGenerator(source);
    if (!mounted || requestId != _paletteRequestId) return;

    // Set gradient based on the dominant color
    setState(() {
      _blurImage = null;
      _bgGradient = LinearGradient(
        begin: Alignment.centerLeft,
        end: Alignment.centerRight,
        colors: [
          palette.dominantColor?.color.withValues(alpha: 0.7) ?? Colors.black,
          Colors.transparent,
        ],
        stops: const [0.0, 0.6],
      );
    });
  }

  void _handleFocusChange() {
    if (mounted) setState(() {});
  }

  void updateBackground({bool force = true}) {
    _updateBackground(force: force);
  }

  late final Stream<MediaItem?> _displayItemStream = audioHandler.mediaItem
      .distinct(mediaItemDisplayEquals);

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode();
    _focusNode.addListener(_handleFocusChange);
    _mediaItemSub = audioHandler.mediaItem.listen((event) {
      if (event == null) return;
      final source =
          event.extras?['saturnOriginalArtUri'] ??
          event.artUri?.toString() ??
          event.extras?['thumb'];
      if (source != _lastPaletteSource) _updateBackground();
    });

    updateColor = _updateBackground;
    // Only register if not already registered (prevents duplicate during layout transitions)
    if (!GetIt.I.isRegistered<PlayerBarState>()) {
      GetIt.I.registerSingleton<PlayerBarState>(this);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateBackground();
  }

  @override
  void dispose() {
    super.dispose();
    _mediaItemSub?.cancel();
    _focusNode.removeListener(_handleFocusChange);
    _focusNode.dispose();
    // Only unregister if this instance is the registered one
    if (GetIt.I.isRegistered<PlayerBarState>() &&
        GetIt.I.get<PlayerBarState>() == this) {
      GetIt.I.unregister<PlayerBarState>();
    }
  }

  @override
  Widget build(BuildContext context) {
    final useDesktopLayout =
        _isDesktopPlatform && MediaQuery.sizeOf(context).width >= 900;
    final baseBackgroundColor =
        Theme.of(context).bottomAppBarTheme.color ??
        Theme.of(context).colorScheme.surface;

    return Stack(
      children: [
        // Base mini-player background so seasonal effects render above it
        // (even when themeAdditonalItems is off) and ancestor Material ink
        // splashes never bleed through semi-transparent gradients.
        Positioned.fill(child: ColoredBox(color: baseBackgroundColor)),

        // Blur background image
        if (settings.themeAdditonalItems &&
            settings.blurPlayerBackground &&
            _blurImage != null)
          Positioned.fill(
            child: RepaintBoundary(
              child: ClipRect(
                child: FittedBox(
                  fit: BoxFit.cover,
                  child: SizedBox(
                    width: 160,
                    height: 160,
                    child: ImageFiltered(
                      imageFilter: ImageFilter.blur(
                        sigmaX: 4.5,
                        sigmaY: 4.5,
                        tileMode: TileMode.clamp,
                      ),
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          image: DecorationImage(
                            image: _blurImage!,
                            fit: BoxFit.cover,
                            filterQuality: FilterQuality.low,
                            colorFilter: ColorFilter.mode(
                              Colors.black.withValues(alpha: 0.25),
                              BlendMode.dstATop,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),

        // Gradient overlay
        if (settings.themeAdditonalItems &&
            !settings.blurPlayerBackground &&
            settings.colorGradientBackground &&
            _bgGradient != null)
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(gradient: _bgGradient),
            ),
          ),

        StreamBuilder<MediaItem?>(
          stream: _displayItemStream,
          initialData: audioHandler.mediaItem.valueOrNull,
          builder: (context, snapshot) {
            final season = settings.eastereggsDisabled
                ? null
                : seasonalEffectForTrack(snapshot.data);
            final activeSeason =
                seasonalEffectIsInDateWindow(season, DateTime.now())
                ? season
                : null;
            return Positioned.fill(
              child: IgnorePointer(
                child: ClipRect(
                  // Keep the animation state mounted while tracks change. If the
                  // effect widget is removed between stream events its ticker
                  // restarts at zero and falling decorations visibly jump.
                  child: _PlayerBarSeasonalDecoration(season: activeSeason),
                ),
              ),
            );
          },
        ),

        GestureDetector(
          onHorizontalDragEnd: useDesktopLayout
              ? null
              : (DragEndDetails details) async {
                  if ((details.primaryVelocity ?? 0) < -100) {
                    // Swiped left
                    await audioHandler.skipToPrevious();
                  } else if ((details.primaryVelocity ?? 0) > 100) {
                    // Swiped right
                    await audioHandler.skipToNext();
                  }
                },
          onVerticalDragEnd: useDesktopLayout
              ? null
              : (DragEndDetails details) async {
                  if ((details.primaryVelocity ?? 0) < -100) {
                    // Swiped up
                    openPlayerScreen();
                    SystemChrome.setSystemUIOverlayStyle(
                      SystemUiOverlayStyle(
                        systemNavigationBarColor:
                            settings.themeData.scaffoldBackgroundColor,
                      ),
                    );
                  }
                },
          child: StreamBuilder(
            stream: _displayItemStream,
            initialData: audioHandler.mediaItem.valueOrNull,
            builder: (BuildContext context, AsyncSnapshot snapshot) {
              if (audioHandler.mediaItem.value == null) {
                return const SizedBox.shrink();
              }

              if (useDesktopLayout) {
                return _buildDesktopBar(context, audioHandler.mediaItem.value!);
              }

              return Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Container(
                    color: _focusNode.hasFocus
                        ? Colors.black26
                        : Colors.transparent,
                    child: ListTile(
                      dense: true,
                      focusNode: _focusNode,
                      splashColor: Colors.transparent,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 8.0,
                      ),
                      onTap: () {
                        openPlayerScreen();
                        SystemChrome.setSystemUIOverlayStyle(
                          SystemUiOverlayStyle(
                            systemNavigationBarColor:
                                settings.themeData.scaffoldBackgroundColor,
                          ),
                        );
                      },
                      leading: ClipRRect(
                        borderRadius: BorderRadius.circular(4.0),
                        child: AspectRatio(
                          aspectRatio: 1.0,
                          child: CachedImage(
                            width: 50,
                            height: 50,
                            url:
                                audioHandler
                                    .mediaItem
                                    .value
                                    ?.extras?['saturnOriginalArtUri'] ??
                                audioHandler.mediaItem.value?.artUri
                                    ?.toString() ??
                                audioHandler
                                    .mediaItem
                                    .value
                                    ?.extras?['thumb'] ??
                                '',
                          ),
                        ),
                      ),
                      title: Text(
                        audioHandler.mediaItem.value?.displayTitle ?? '',
                        overflow: TextOverflow.clip,
                        maxLines: 1,
                      ),
                      subtitle: Text(
                        audioHandler.mediaItem.value?.displaySubtitle ?? '',
                        overflow: TextOverflow.clip,
                        maxLines: 1,
                      ),
                      trailing: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          if (!audioHandler.isRadio &&
                              !AudioPlayerHandler.isRadioItem(
                                audioHandler.mediaItem.value,
                              ))
                            PrevNextButton(
                              iconSize,
                              prev: true,
                              hidePrev: true,
                            ),
                          PlayPauseButton(iconSize),
                          if (!audioHandler.isRadio &&
                              !AudioPlayerHandler.isRadioItem(
                                audioHandler.mediaItem.value,
                              ))
                            PrevNextButton(iconSize),
                        ],
                      ),
                    ),
                  ),
                  SizedBox(
                    height: 3.0,
                    child: PlaybackTickBuilder(
                      audioHandler: audioHandler,
                      builder: (context) {
                        final duration = audioHandler.effectiveDuration;
                        if (audioHandler.isRadio &&
                            (!audioHandler.hasRadioClock ||
                                duration == null ||
                                duration <= Duration.zero)) {
                          return const SizedBox.shrink();
                        }
                        return LinearProgressIndicator(
                          color: Theme.of(context).primaryColor,
                          backgroundColor: Theme.of(
                            context,
                          ).primaryColor.withValues(alpha: 0.1),
                          value: _dragProgress ?? _progress,
                        );
                      },
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _buildDesktopBar(BuildContext context, MediaItem item) {
    final foreground = Theme.of(context).colorScheme.onSurface;
    final transport =
        AudioPlayerHandler.isRadioItem(item) || audioHandler.isRadio;

    return SizedBox(
      height: 68,
      child: Stack(
        children: [
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              InkWell(
                focusNode: _focusNode,
                splashColor: Colors.transparent,
                highlightColor: Colors.transparent,
                hoverColor: Colors.transparent,
                onTap: () {
                  openPlayerScreen();
                  SystemChrome.setSystemUIOverlayStyle(
                    SystemUiOverlayStyle(
                      systemNavigationBarColor:
                          settings.themeData.scaffoldBackgroundColor,
                    ),
                  );
                },
                child: Container(
                  height: 64,
                  color: _focusNode.hasFocus
                      ? Colors.black26
                      : Colors.transparent,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      // At compact widths, keep the title group leading and
                      // tuck all playback controls, metadata, Connect, and
                      // volume into a single naturally-sized trailing group so
                      // the title area absorbs width changes cleanly without
                      // stretching the volume slider.
                      final compact = constraints.maxWidth < 1200;
                      final showCompactMetadata = constraints.maxWidth >= 780;
                      final compactVolumeWidth = constraints.maxWidth < 920
                          ? (230.0 - (920.0 - constraints.maxWidth) * 0.5)
                              .clamp(140.0, 230.0)
                          : 230.0;
                      final transportButtons = Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (!transport) PrevNextButton(iconSize, prev: true),
                          PlayPauseButton(iconSize),
                          if (!transport) PrevNextButton(iconSize),
                          _DesktopPlayerFavoriteButton(
                            key: ValueKey(
                              '${item.id}:${item.extras?['radioTrackId']}',
                            ),
                            item: item,
                          ),
                        ],
                      );
                      final metadata = Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (!transport) ...[
                            PlaybackTickBuilder(
                              audioHandler: audioHandler,
                              interval: const Duration(milliseconds: 500),
                              builder: (context) {
                                final pos = _formatPosition(
                                  audioHandler.syncedPosition,
                                );
                                final dur = audioHandler.effectiveDuration;
                                final label = dur != null && dur > Duration.zero
                                    ? '$pos / ${_formatPosition(dur)}'
                                    : pos;
                                return Text(
                                  label,
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: foreground.withValues(alpha: 0.88),
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                );
                              },
                            ),
                            const SizedBox(width: 16),
                          ],
                          const QualityInfoWidget(),
                        ],
                      );
                      return Row(
                        children: [
                          // Left: artwork + title/artist.
                          Expanded(
                            child: Row(
                              children: [
                                ClipRRect(
                                  borderRadius: BorderRadius.circular(4),
                                  child: CachedImage(
                                    width: 48,
                                    height: 48,
                                    url:
                                        item.extras?['saturnOriginalArtUri'] ??
                                        item.artUri?.toString() ??
                                        item.extras?['thumb'] ??
                                        '',
                                  ),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    mainAxisAlignment: MainAxisAlignment.center,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        item.displayTitle ?? '',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(fontSize: 15),
                                      ),
                                      const SizedBox(height: 3),
                                      Text(
                                        item.displaySubtitle ?? '',
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 13,
                                          color: foreground.withValues(
                                            alpha: 0.82,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                              ],
                            ),
                          ),
                          if (compact)
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                transportButtons,
                                if (showCompactMetadata) ...[
                                  const SizedBox(width: 12),
                                  metadata,
                                ],
                                const SizedBox(width: 12),
                                const ConnectDevicesButton(),
                                const SizedBox(width: 8),
                                DesktopVolumeControl(
                                  width: compactVolumeWidth,
                                ),
                              ],
                            )
                          else ...[
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                const SizedBox(width: 40),
                                transportButtons,
                              ],
                            ),
                            Expanded(
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Center(
                                      child: SingleChildScrollView(
                                        scrollDirection: Axis.horizontal,
                                        child: metadata,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 16),
                                  const ConnectDevicesButton(),
                                  const SizedBox(width: 12),
                                  const DesktopVolumeControl(),
                                ],
                              ),
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                ),
              ),
              SizedBox(
                height: 4,
                child: ListenableBuilder(
                  listenable: ClubService.instance,
                  builder: (context, _) {
                    final seekLocked = ClubService.instance.isClubListener;
                    return PlaybackTickBuilder(
                      audioHandler: audioHandler,
                      interval: const Duration(milliseconds: 500),
                      builder: (context) {
                        final duration = audioHandler.effectiveDuration;
                        if (transport &&
                            (!audioHandler.hasRadioClock ||
                                duration == null ||
                                duration <= Duration.zero)) {
                          return const SizedBox.shrink();
                        }
                        final barColor = seekLocked
                            ? Theme.of(context).disabledColor
                            : Theme.of(context).primaryColor;
                        return LinearProgressIndicator(
                          minHeight: 4,
                          color: barColor,
                          backgroundColor: barColor.withValues(alpha: 0.14),
                          value: seekLocked
                              ? _progress
                              : (_dragProgress ?? _progress),
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
          ListenableBuilder(
            listenable: ClubService.instance,
            builder: (context, _) {
              if (transport ||
                  ClubService.instance.isClubListener ||
                  audioHandler.effectiveDuration == null) {
                return const SizedBox.shrink();
              }
              return Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 8,
                child: LayoutBuilder(
                  builder: (context, constraints) => GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapUp: (details) => _seekFromProgress(
                      details.localPosition.dx,
                      constraints.maxWidth,
                      audioHandler.effectiveDuration!,
                    ),
                    onHorizontalDragStart: (details) => _updateDragProgress(
                      details.localPosition.dx,
                      constraints.maxWidth,
                    ),
                    onHorizontalDragUpdate: (details) => _updateDragProgress(
                      details.localPosition.dx,
                      constraints.maxWidth,
                    ),
                    onHorizontalDragEnd: (_) {
                      final target = _dragProgress;
                      setState(() => _dragProgress = null);
                      if (target != null &&
                          audioHandler.effectiveDuration != null) {
                        _commitProgressSeek(
                          target,
                          audioHandler.effectiveDuration!,
                        );
                      }
                    },
                    onHorizontalDragCancel: () {
                      if (_dragProgress != null) {
                        setState(() => _dragProgress = null);
                      }
                    },
                    child: const SizedBox.expand(),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  String _formatPosition(Duration position) {
    final minutes = position.inMinutes;
    final seconds = position.inSeconds.remainder(60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  void _updateDragProgress(double offset, double width) {
    if (width <= 0) return;
    final next = (offset / width).clamp(0.0, 1.0);
    if (_dragProgress != next) {
      setState(() => _dragProgress = next);
    }
  }

  void _commitProgressSeek(double progress, Duration duration) {
    if (duration <= Duration.zero) return;
    unawaited(
      audioHandler.seek(
        Duration(milliseconds: (duration.inMilliseconds * progress).round()),
      ),
    );
  }

  void _seekFromProgress(double offset, double width, Duration duration) {
    if (width <= 0 || duration <= Duration.zero) return;
    final progress = (offset / width).clamp(0.0, 1.0);
    _commitProgressSeek(progress, duration);
  }
}

class _DesktopPlayerFavoriteButton extends StatefulWidget {
  final MediaItem item;

  const _DesktopPlayerFavoriteButton({super.key, required this.item});

  @override
  State<_DesktopPlayerFavoriteButton> createState() =>
      _DesktopPlayerFavoriteButtonState();
}

class _DesktopPlayerFavoriteButtonState
    extends State<_DesktopPlayerFavoriteButton> {
  bool _isSaving = false;

  Track? get _track {
    final item = widget.item;
    final baseTrack = Track.fromMediaItem(item);
    final id =
        item.extras?['radioTrackId'] as String? ??
        (item.extras?['isRadio'] == true ? null : item.id);
    if (id == null || id.isEmpty) return null;
    return Track(id: id, platformId: baseTrack.platformId);
  }

  bool get _canFavorite {
    final track = _track;
    if (track == null) return false;
    return PlatformManager.instance
        .getPlatform(track.platformId)
        .capabilities
        .supportsLibrarySync;
  }

  Future<void> _toggleFavorite() async {
    final track = _track;
    if (track == null || _isSaving) return;
    final wasFavorite = cache.checkTrackFavorite(track);
    final nextFavorite = !wasFavorite;
    setState(() => _isSaving = true);
    cache.updateTrackFavorite(track, favorite: nextFavorite);
    final platform = PlatformManager.instance.getPlatform(track.platformId);
    try {
      if (nextFavorite) {
        await platform.addFavoriteTrack(track.id!);
      } else {
        await platform.removeFavoriteTrack(track.id!);
      }
      await cache.save();
    } catch (error) {
      cache.updateTrackFavorite(track, favorite: wasFavorite);
      if (mounted) {
        Fluttertoast.showToast(msg: 'Could not update favorite: $error');
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (!_canFavorite) return const SizedBox.shrink();
    return ValueListenableBuilder<int>(
      valueListenable: cache.trackFavoriteRevision,
      builder: (context, _, _) {
        final track = _track;
        final isFavorite = track != null && cache.checkTrackFavorite(track);
        return IconButton(
          visualDensity: VisualDensity.compact,
          constraints: const BoxConstraints.tightFor(width: 36, height: 36),
          padding: EdgeInsets.zero,
          onPressed: _isSaving ? null : _toggleFavorite,
          icon: Icon(isFavorite ? Icons.favorite : Icons.favorite_border),
        );
      },
    );
  }
}

class _PlayerBarSeasonalDecoration extends StatefulWidget {
  final SeasonalTrackEffect? season;

  const _PlayerBarSeasonalDecoration({required this.season});

  @override
  State<_PlayerBarSeasonalDecoration> createState() =>
      _PlayerBarSeasonalDecorationState();
}

class _PlayerBarSeasonalDecorationState
    extends State<_PlayerBarSeasonalDecoration>
    with SingleTickerProviderStateMixin {
  late final AnimationController _animation;
  final Stopwatch _clock = Stopwatch();

  @override
  void initState() {
    super.initState();
    _animation = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 1),
    );
    DesktopWindowState.instance.renderingActive.addListener(_syncEffectClock);
    _syncEffectClock();
  }

  @override
  void didUpdateWidget(covariant _PlayerBarSeasonalDecoration oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.season != widget.season) {
      if (widget.season == null) {
        _stopEffectClock(resetClock: true);
      } else {
        _syncEffectClock();
      }
    }
  }

  void _syncEffectClock() {
    if (!mounted) return;
    final shouldRun =
        widget.season != null && DesktopWindowState.instance.isRenderingActive;
    if (shouldRun) {
      _clock.start();
      if (!_animation.isAnimating) _animation.repeat();
    } else {
      _stopEffectClock(resetClock: widget.season == null);
    }
  }

  void _stopEffectClock({required bool resetClock}) {
    _animation.stop();
    _clock.stop();
    if (resetClock) {
      _clock.reset();
    }
  }

  @override
  void dispose() {
    DesktopWindowState.instance.renderingActive.removeListener(
      _syncEffectClock,
    );
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: AnimatedBuilder(
      animation: _animation,
      builder: (context, _) => CustomPaint(
        painter: _PlayerBarSeasonalPainter(
          widget.season,
          _clock.elapsedMicroseconds / 1000000,
        ),
        size: Size.infinite,
      ),
    ),
  );
}

class _PlayerBarSeasonalPainter extends CustomPainter {
  final SeasonalTrackEffect? season;
  final double timeSeconds;

  const _PlayerBarSeasonalPainter(this.season, this.timeSeconds);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    if (season == null) return;
    if (season == SeasonalTrackEffect.christmas) {
      _paintSnow(canvas, size);
      _paintChristmasLights(canvas, size);
    } else {
      _paintHalloweenDetails(canvas, size);
    }
  }

  void _paintChristmasLights(Canvas canvas, Size size) {
    final droops = (size.width / 380).ceil().clamp(1, 6).toInt();
    final layoutRandom = math.Random(0xC417);
    final baseBulbs = (size.width / 105).round().clamp(4, 18).toInt();
    final bulbs = (baseBulbs - 1 + layoutRandom.nextInt(3))
        .clamp(4, 18)
        .toInt();
    final segmentWidth = size.width / droops;
    const top = 1.5;
    final sag = (segmentWidth * 0.06).clamp(5.0, 10.0).toDouble();
    final wire = Path()..moveTo(0, top);
    for (var i = 0; i < droops; i++) {
      final x = segmentWidth * i;
      wire.cubicTo(
        x + segmentWidth * 0.25,
        top + sag,
        x + segmentWidth * 0.75,
        top + sag,
        x + segmentWidth,
        top,
      );
    }
    canvas.drawPath(
      wire,
      Paint()
        ..color = const Color(0xFF52705B).withValues(alpha: 0.42)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round
        ..isAntiAlias = true,
    );
    const colors = [
      Color(0xFFFF626B),
      Color(0xFFFFD166),
      Color(0xFF73D99A),
      Color(0xFF74C9FF),
    ];
    for (var i = 0; i < bulbs; i++) {
      final globalT = (i + 0.5) / bulbs;
      final position = globalT * droops;
      final segment = math.min(position.floor(), droops - 1).toInt();
      final t = position - segment;
      final inverseT = 1 - t;
      final x0 = segmentWidth * segment;
      final x1 = segmentWidth * (segment + 1);
      final x =
          inverseT * inverseT * inverseT * x0 +
          3 * inverseT * inverseT * t * (x0 + segmentWidth * 0.25) +
          3 * inverseT * t * t * (x0 + segmentWidth * 0.75) +
          t * t * t * x1;
      final y =
          inverseT * inverseT * inverseT * top +
          3 * inverseT * inverseT * t * (top + sag) +
          3 * inverseT * t * t * (top + sag) +
          t * t * t * top;
      final phaseOffset = i.isEven ? 0.0 : math.pi;
      final phase = (math.sin(timeSeconds * 5.2 + phaseOffset) + 1) / 2;
      final glowStrength = 0.12 + 0.88 * phase * phase;
      final color = colors[i % colors.length];
      final socket = RRect.fromRectAndRadius(
        Rect.fromCenter(center: Offset(x, y + 1.5), width: 5.5, height: 4.5),
        const Radius.circular(1.5),
      );
      canvas.drawRRect(
        socket,
        Paint()
          ..isAntiAlias = true
          ..color = const Color(0xFF9A9A78),
      );
      final bulb = Path()
        ..moveTo(x - 3.2, y + 2)
        ..quadraticBezierTo(x - 4.8, y + 6, x, y + 12)
        ..quadraticBezierTo(x + 4.8, y + 6, x + 3.2, y + 2)
        ..close();
      canvas.drawPath(
        bulb,
        Paint()
          ..isAntiAlias = true
          ..color = color.withValues(alpha: 0.30 + 0.60 * glowStrength),
      );
      canvas.drawCircle(
        Offset(x, y + 5),
        8 * glowStrength,
        Paint()
          ..isAntiAlias = true
          ..color = color.withValues(alpha: 0.22 * glowStrength),
      );
    }
  }

  void _paintHalloweenDetails(Canvas canvas, Size size) {
    // Match the full player: cobwebs sit in both upper corners and stay
    // clipped to the player bar's own bounds.
    final webRadius = math.min(54.0, size.height * 0.82);
    _paintCobweb(canvas, Offset.zero, webRadius, flipX: false);
    _paintCobweb(canvas, Offset(size.width, 0), webRadius, flipX: true);
    final batPaint = Paint()
      ..color = const Color(0xFF28182B).withValues(alpha: 0.34);
    final count = (size.width / 24).ceil().clamp(5, 50).toInt();
    for (var i = 0; i < count; i++) {
      final random = math.Random(0xA110 + i * 104729);
      final xSeed = random.nextDouble();
      final ySeed = random.nextDouble();
      final swayPhase = random.nextDouble() * math.pi * 2;
      final swayAmplitude = 4 + random.nextDouble() * 10;
      final fallDuration = 3.5 + random.nextDouble() * 9;
      final scale = 0.30 + random.nextDouble() * 0.25;
      final kind = random.nextDouble();
      const verticalMargin = 18.0;
      final fallDistance = size.height + verticalMargin * 2;
      final laneWidth = size.width / count;
      final x =
          (i + xSeed) * laneWidth +
          math.sin(timeSeconds * 0.62 + swayPhase) * swayAmplitude;
      final y =
          ((ySeed + timeSeconds / fallDuration) % 1).toDouble() * fallDistance -
          verticalMargin;
      canvas.save();
      canvas.translate(x, y);
      canvas.scale(scale);
      if (i == 0 || kind < 0.32) {
        _drawMiniPumpkin(canvas);
      } else {
        _drawBat(canvas, batPaint);
      }
      canvas.restore();
    }
  }

  void _paintCobweb(
    Canvas canvas,
    Offset corner,
    double radius, {
    required bool flipX,
  }) {
    final sign = flipX ? -1.0 : 1.0;
    final paint = Paint()
      ..color = const Color(0xFFE6D8EE).withValues(alpha: 0.42)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.8;
    for (var ray = 0; ray <= 4; ray++) {
      final angle = ray * math.pi / 8;
      canvas.drawLine(
        corner,
        corner +
            Offset(math.cos(angle) * radius * sign, math.sin(angle) * radius),
        paint,
      );
    }
    for (var ring = 1; ring <= 3; ring++) {
      final r = radius * ring / 3;
      final path = Path();
      for (var ray = 0; ray <= 4; ray++) {
        final angle = ray * math.pi / 8;
        final point =
            corner + Offset(math.cos(angle) * r * sign, math.sin(angle) * r);
        if (ray == 0) {
          path.moveTo(point.dx, point.dy);
        } else {
          path.quadraticBezierTo(
            corner.dx + math.cos(angle - math.pi / 16) * r * 0.92 * sign,
            corner.dy + math.sin(angle - math.pi / 16) * r * 0.92,
            point.dx,
            point.dy,
          );
        }
      }
      canvas.drawPath(path, paint);
    }
  }

  void _paintSnow(Canvas canvas, Size size) {
    final count = (size.width / 12).ceil().clamp(8, 64).toInt();
    final snowPaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.30)
      ..strokeWidth = 0.8
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i < count; i++) {
      final random = math.Random(0x51A0 + i * 104729);
      final xSeed = random.nextDouble();
      final ySeed = random.nextDouble();
      final swayPhase = random.nextDouble() * math.pi * 2;
      final swayAmplitude = 4 + random.nextDouble() * 8;
      final fallDuration = 4 + random.nextDouble() * 10;
      final radius = 0.7 + random.nextDouble() * 1.05;
      const verticalMargin = 5.0;
      final fallDistance = size.height + verticalMargin * 2;
      final sway = math.sin(timeSeconds * 0.7 + swayPhase) * swayAmplitude;
      final laneWidth = size.width / count;
      final x = (i + xSeed) * laneWidth + sway;
      final y =
          ((ySeed + timeSeconds / fallDuration) % 1).toDouble() * fallDistance -
          verticalMargin;
      canvas.drawCircle(Offset(x, y), radius, snowPaint);
      if (random.nextDouble() < 0.17) {
        _drawSnowflake(canvas, Offset(x, y), radius * 1.6, snowPaint);
      }
    }
  }

  void _drawSnowflake(
    Canvas canvas,
    Offset center,
    double radius,
    Paint paint,
  ) {
    for (var arm = 0; arm < 6; arm++) {
      final angle = arm * math.pi / 3;
      final direction = Offset(math.cos(angle), math.sin(angle));
      final end = center + direction * radius;
      canvas.drawLine(center, end, paint);
      final branch = center + direction * radius * 0.58;
      for (final side in [-1, 1]) {
        final branchAngle = angle + side * math.pi / 3;
        final branchEnd =
            branch +
            Offset(math.cos(branchAngle), math.sin(branchAngle)) *
                radius *
                0.24;
        canvas.drawLine(branch, branchEnd, paint);
      }
    }
  }

  void _drawBat(Canvas canvas, Paint paint) {
    final bat = Path()
      ..moveTo(-19, -1)
      ..quadraticBezierTo(-13, -12, -4, -5)
      ..lineTo(-1, -9)
      ..lineTo(0, -3)
      ..lineTo(1, -9)
      ..lineTo(4, -5)
      ..quadraticBezierTo(13, -12, 19, -1)
      ..lineTo(10, 7)
      ..lineTo(4, 4)
      ..lineTo(0, 10)
      ..lineTo(-4, 4)
      ..lineTo(-10, 7)
      ..close();
    canvas.drawPath(bat, paint);
  }

  void _drawMiniPumpkin(Canvas canvas) {
    canvas.drawOval(
      Rect.fromCenter(center: Offset.zero, width: 34, height: 25),
      Paint()..color = const Color(0xFFF47720).withValues(alpha: 0.65),
    );
    canvas.drawLine(
      const Offset(-7, -10),
      const Offset(-8, 10),
      Paint()
        ..color = const Color(0xFFFFC15B).withValues(alpha: 0.65)
        ..strokeWidth = 1.5,
    );
    final stem = Path()
      ..moveTo(-2, -11)
      ..quadraticBezierTo(-4, -18, 2, -18)
      ..lineTo(4, -17)
      ..lineTo(2, -10)
      ..close();
    canvas.drawPath(stem, Paint()..color = const Color(0xFF69864C));
    final face = Path()
      ..moveTo(-10, -4)
      ..lineTo(-5, 0)
      ..lineTo(-10, 3)
      ..close()
      ..moveTo(10, -4)
      ..lineTo(5, 0)
      ..lineTo(10, 3)
      ..close()
      ..moveTo(-9, 6)
      ..lineTo(-5, 4)
      ..lineTo(-2, 7)
      ..lineTo(2, 4)
      ..lineTo(5, 7)
      ..lineTo(9, 6)
      ..quadraticBezierTo(0, 12, -9, 6)
      ..close();
    canvas.drawPath(face, Paint()..color = const Color(0xFFFFE28A));
  }

  @override
  bool shouldRepaint(covariant _PlayerBarSeasonalPainter oldDelegate) =>
      oldDelegate.season != season || oldDelegate.timeSeconds != timeSeconds;
}

class DesktopVolumeControl extends StatelessWidget {
  final double width;

  const DesktopVolumeControl({super.key, this.width = 230.0});

  @override
  Widget build(BuildContext context) {
    final player = GetIt.I<AudioPlayerHandler>().player;
    final connect = SaturnConnectService.instance;
    return ListenableBuilder(
      listenable: connect,
      builder: (context, _) {
        final isRemote = connect.isControllingRemoteDevice;
        return StreamBuilder<double>(
          stream: player.volumeStream,
          initialData: player.volume,
          builder: (context, snapshot) {
            final volume =
                (isRemote
                        ? connect.remotePlayback.volume
                        : (snapshot.data ?? 1.0))
                    .clamp(0.0, 1.0);
            void setVol(double v) {
              if (isRemote) {
                connect.sendRemoteVolume(v);
              } else {
                player.setVolume(v);
              }
            }

            return SizedBox(
              width: width,
              child: Row(
                    children: [
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints.tightFor(
                          width: 28,
                          height: 28,
                        ),
                        icon: Icon(
                          volume == 0 ? Icons.volume_off : Icons.volume_up,
                          size: 21,
                        ),
                        onPressed: () => setVol(volume == 0 ? 1 : 0),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: SliderTheme(
                          data: SliderTheme.of(context).copyWith(
                            trackHeight: 2,
                            thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 5,
                            ),
                            overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 10,
                            ),
                          ),
                          child: Slider(value: volume, onChanged: setVol),
                        ),
                      ),
                      if (width >= 140)
                        SizedBox(
                          width: 42,
                          child: Text(
                            '${(volume * 100).round()}%',
                            textAlign: TextAlign.right,
                            style: const TextStyle(
                              fontFeatures: [FontFeature.tabularFigures()],
                            ),
                          ),
                        ),
                    ],
                  ),
                );
              },
            );
          },
        );
      }
    }

class PrevNextButton extends StatelessWidget {
  final double size;
  final bool prev;
  final bool hidePrev;

  const PrevNextButton(
    this.size, {
    super.key,
    this.prev = false,
    this.hidePrev = false,
  });

  @override
  Widget build(BuildContext context) {
    final handler = GetIt.I<AudioPlayerHandler>();
    return ListenableBuilder(
      listenable: ClubService.instance,
      builder: (context, _) {
        final locked = ClubService.instance.isClubListener;
        return StreamBuilder<bool>(
          stream: handler.queueStateStream
              .map((q) => prev ? q.hasPrevious : q.hasNext)
              .distinct(),
          initialData: prev
              ? handler.queueState.hasPrevious
              : handler.queueState.hasNext,
          builder: (context, snapshot) {
            final enabled = !locked && (snapshot.data ?? false);
            if (!prev) {
              return IconButton(
                icon: Icon(Icons.skip_next, semanticLabel: 'Play next'.i18n),
                iconSize: size,
                onPressed: enabled ? () => handler.skipToNext() : null,
              );
            }
            if (!enabled && hidePrev && !locked) {
              return const SizedBox(height: 0, width: 0);
            }
            return IconButton(
              icon: Icon(
                Icons.skip_previous,
                semanticLabel: 'Play previous'.i18n,
              ),
              iconSize: size,
              onPressed: enabled ? () => handler.skipToPrevious() : null,
            );
          },
        );
      },
    );
  }
}
