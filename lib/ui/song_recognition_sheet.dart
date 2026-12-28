import 'dart:async';
import 'dart:typed_data';

import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../api/definitions.dart';
import '../platform/music_platform.dart';
import '../platform/platform_manager.dart';
import '../platform/platform_registry.dart';
import '../platform/song_recognition.dart';
import '../service/audio_capture_service.dart';
import '../service/audio_service.dart';
import '../settings.dart';
import '../translations.i18n.dart';
import 'cached_image.dart';

/// Opens the platform-generic Shazam-style song recognition dialog (desktop)
/// or bottom sheet (mobile).
///
/// When [platform] is provided (e.g. user is on a single-platform view), that
/// platform is prioritized and pre-selected in the results. When `null` (e.g.
/// All Platforms), all connected platforms are resolved in parallel and the
/// user can switch between them in the results UI.
Future<void> showSongRecognitionSheet(
  BuildContext context, {
  MusicPlatform? platform,
}) {
  final isWide = MediaQuery.sizeOf(context).width >= 600;
  if (isWide) {
    return showDialog<void>(
      context: context,
      builder: (_) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        insetPadding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: _SongRecognitionContent(
            initialPlatform: platform,
            isDialog: true,
          ),
        ),
      ),
    );
  }
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => SafeArea(
      top: false,
      child: _SongRecognitionContent(
        initialPlatform: platform,
        isDialog: false,
      ),
    ),
  );
}

enum _RecognitionPhase { listening, identifying, matched, noMatch, error }

enum _PlatformResolveStatus { resolving, matched, notFound }

class _PlatformMatch {
  final _PlatformResolveStatus status;
  final Track? track;

  const _PlatformMatch.resolving()
    : status = _PlatformResolveStatus.resolving,
      track = null;

  const _PlatformMatch.matched(Track this.track)
    : status = _PlatformResolveStatus.matched;

  const _PlatformMatch.notFound()
    : status = _PlatformResolveStatus.notFound,
      track = null;
}

class _SongRecognitionContent extends StatefulWidget {
  final MusicPlatform? initialPlatform;
  final bool isDialog;

  const _SongRecognitionContent({
    required this.initialPlatform,
    required this.isDialog,
  });

  @override
  State<_SongRecognitionContent> createState() =>
      _SongRecognitionContentState();
}

class _SongRecognitionContentState extends State<_SongRecognitionContent>
    with SingleTickerProviderStateMixin {
  final AudioCaptureService _capture = AudioCaptureService();
  late final AnimationController _pulseController;

  List<AudioCaptureDevice> _devices = const [];
  AudioCaptureDevice? _selectedDevice;
  bool _loadingDevices = true;

  List<MusicPlatform> _platforms = const [];
  String? _selectedPlatformId;
  bool _userPickedPlatform = false;
  Map<String, _PlatformMatch> _platformMatches = {};

  Timer? _amplitudeTimer;
  _RecognitionPhase _phase = _RecognitionPhase.listening;
  double _amplitude = 0.0;
  SongRecognitionResult? _result;
  String? _errorMessage;
  int _sessionId = 0;

  @override
  void initState() {
    super.initState();
    _pulseController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1400),
    )..repeat();
    _initAndStart();
  }

  @override
  void dispose() {
    _sessionId++;
    _amplitudeTimer?.cancel();
    _pulseController.dispose();
    unawaited(_capture.stop());
    super.dispose();
  }

  Future<List<MusicPlatform>> _loadCandidatePlatforms() async {
    final loggedIn = await PlatformRegistry.instance.loggedInPlatforms;
    final candidates = loggedIn
        .where((p) => p.capabilities.supportsSongRecognition)
        .toList();
    if (candidates.isEmpty) {
      candidates.addAll(
        PlatformRegistry.instance.allPlatforms.where(
          (p) => p.capabilities.supportsSongRecognition,
        ),
      );
    }

    // Ensure the initial platform (if explicitly passed) is included and first.
    final preferred = widget.initialPlatform;
    if (preferred != null && preferred.capabilities.supportsSongRecognition) {
      candidates.removeWhere((p) => p.platformId == preferred.platformId);
      candidates.insert(0, preferred);
    } else if (PlatformManager.instance.isInitialized &&
        !PlatformManager.instance.isAllPlatformsSelected) {
      final active = PlatformManager.instance.active;
      if (active.capabilities.supportsSongRecognition &&
          candidates.any((p) => p.platformId == active.platformId)) {
        candidates.removeWhere((p) => p.platformId == active.platformId);
        candidates.insert(0, active);
      }
    }

    return candidates;
  }

  Future<void> _initAndStart() async {
    final results = await Future.wait([
      AudioCaptureService.listDevices(),
      _loadCandidatePlatforms(),
    ]);
    if (!mounted) return;

    final devices = results[0] as List<AudioCaptureDevice>;
    final platforms = results[1] as List<MusicPlatform>;

    AudioCaptureDevice? chosen;
    if (devices.isNotEmpty) {
      final savedId = settings.songRecognitionDeviceId;
      final savedIsOutput = settings.songRecognitionDeviceIsOutput;
      if (savedId != null && savedId.isNotEmpty) {
        for (final d in devices) {
          if (d.id == savedId &&
              (savedIsOutput == null || d.isOutput == savedIsOutput)) {
            chosen = d;
            break;
          }
        }
      }
      chosen ??= devices.firstWhere(
        (d) => !d.isOutput && d.isDefault,
        orElse: () => devices.first,
      );
    }

    setState(() {
      _devices = devices;
      _selectedDevice = chosen;
      _platforms = platforms;
      _selectedPlatformId =
          widget.initialPlatform?.platformId ??
          (platforms.isNotEmpty ? platforms.first.platformId : null);
      _loadingDevices = false;
    });

    await _startRecognition();
  }

  Future<SongRecognitionResult> _identifyAudio(
    Uint8List pcm16Mono16k, {
    required int sampleDurationMs,
  }) async {
    final signature = await ShazamSignatureGenerator.fromI16Async(
      pcm16Mono16k,
    );
    return ShazamRecognitionClient.recognize(
      signature: signature,
      sampleDurationMs: sampleDurationMs,
      platformId:
          _selectedPlatformId ??
          (_platforms.isNotEmpty ? _platforms.first.platformId : ''),
    );
  }

  void _onSongIdentified(int session, SongRecognitionResult result) {
    if (!mounted || session != _sessionId) return;
    _amplitudeTimer?.cancel();
    unawaited(_capture.stop());

    final initialMatches = <String, _PlatformMatch>{
      for (final p in _platforms) p.platformId: const _PlatformMatch.resolving(),
    };

    setState(() {
      _result = result;
      _phase = _RecognitionPhase.matched;
      _userPickedPlatform = false;
      _platformMatches = initialMatches;
      if (_selectedPlatformId == null && _platforms.isNotEmpty) {
        _selectedPlatformId = _platforms.first.platformId;
      }
    });

    for (final platform in _platforms) {
      unawaited(_resolveOnPlatform(session, platform, result));
    }
  }

  Future<void> _resolveOnPlatform(
    int session,
    MusicPlatform platform,
    SongRecognitionResult result,
  ) async {
    Track? matched;
    try {
      matched = await platform.resolveRecognizedTrack(result);
      if (matched != null) {
        matched.platformId = platform.platformId;
      }
    } catch (_) {
      matched = null;
    }

    if (!mounted || session != _sessionId) return;

    setState(() {
      _platformMatches = {
        ..._platformMatches,
        platform.platformId: matched != null
            ? _PlatformMatch.matched(matched)
            : const _PlatformMatch.notFound(),
      };

      // If the user hasn't manually picked a platform yet and the currently
      // selected platform didn't match (or we're in All Platforms mode and
      // haven't landed on a match yet), auto-select the first matched platform.
      if (!_userPickedPlatform) {
        final current = _platformMatches[_selectedPlatformId];
        final currentMatched =
            current?.status == _PlatformResolveStatus.matched;
        if (!currentMatched) {
          if (widget.initialPlatform == null) {
            // All Platforms: pick the first platform (in order) that matched.
            for (final p in _platforms) {
              if (_platformMatches[p.platformId]?.status ==
                  _PlatformResolveStatus.matched) {
                _selectedPlatformId = p.platformId;
                break;
              }
            }
          } else if (current?.status == _PlatformResolveStatus.notFound) {
            // Single-platform view: if the active platform didn't have the
            // song, fall back to another platform that did.
            for (final p in _platforms) {
              if (_platformMatches[p.platformId]?.status ==
                  _PlatformResolveStatus.matched) {
                _selectedPlatformId = p.platformId;
                break;
              }
            }
          }
        }
      }
    });
  }

  Future<void> _startRecognition() async {
    final session = ++_sessionId;
    _amplitudeTimer?.cancel();
    setState(() {
      _phase = _RecognitionPhase.listening;
      _result = null;
      _platformMatches = {};
      _userPickedPlatform = false;
      _errorMessage = null;
      _amplitude = 0.0;
    });

    // Pause active playback so Saturn doesn't identify its own track.
    if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
      final handler = GetIt.I<AudioPlayerHandler>();
      if (handler.playbackState.value.playing) {
        unawaited(handler.pause());
      }
    }

    try {
      await _capture.start(device: _selectedDevice);
    } catch (e) {
      if (!mounted || session != _sessionId) return;
      setState(() {
        _phase = _RecognitionPhase.error;
        _errorMessage = e.toString();
      });
      return;
    }

    if (!mounted || session != _sessionId) {
      unawaited(_capture.stop());
      return;
    }

    _amplitudeTimer = Timer.periodic(const Duration(milliseconds: 80), (_) {
      unawaited(_pollAmplitude(session));
    });

    // Stage 1: try an early match after ~4.5 seconds while keeping capture open.
    await Future<void>.delayed(const Duration(milliseconds: 4500));
    if (!mounted || session != _sessionId) return;

    final earlyPcm = await _capture.snapshot();
    if (!mounted || session != _sessionId) return;

    if (earlyPcm.length >= AudioCaptureService.sampleRate * 2 * 2) {
      try {
        final earlyMs =
            (earlyPcm.length ~/ 2) * 1000 ~/ AudioCaptureService.sampleRate;
        final match = await _identifyAudio(
          earlyPcm,
          sampleDurationMs: earlyMs,
        );
        _onSongIdentified(session, match);
        return;
      } on SongRecognitionNoMatchException {
        // Keep listening for a longer sample.
      } catch (_) {
        // Fall through to full-length attempt.
      }
    }

    if (!mounted || session != _sessionId) return;

    // Stage 2: capture up to ~9 seconds total, then run final recognition.
    await Future<void>.delayed(const Duration(milliseconds: 4500));
    if (!mounted || session != _sessionId) return;

    _amplitudeTimer?.cancel();
    setState(() {
      _phase = _RecognitionPhase.identifying;
      _amplitude = 0.0;
    });

    final fullPcm = await _capture.stop();
    if (!mounted || session != _sessionId) return;

    if (fullPcm.length < AudioCaptureService.sampleRate * 2) {
      setState(() {
        _phase = _RecognitionPhase.error;
        _errorMessage = _selectedDevice?.isOutput == true
            ? 'No audio was captured from the selected output.'.i18n
            : 'No audio was captured from the microphone.'.i18n;
      });
      return;
    }

    final durationMs =
        (fullPcm.length ~/ 2) * 1000 ~/ AudioCaptureService.sampleRate;
    try {
      final match = await _identifyAudio(
        fullPcm,
        sampleDurationMs: durationMs,
      );
      _onSongIdentified(session, match);
    } on SongRecognitionNoMatchException {
      if (!mounted || session != _sessionId) return;
      setState(() {
        _phase = _RecognitionPhase.noMatch;
      });
    } catch (e) {
      if (!mounted || session != _sessionId) return;
      setState(() {
        _phase = _RecognitionPhase.error;
        _errorMessage = e.toString();
      });
    }
  }

  Future<void> _pollAmplitude(int session) async {
    if (!mounted || session != _sessionId) return;
    final amp = await _capture.getAmplitude();
    if (!mounted || session != _sessionId) return;
    setState(() => _amplitude = _amplitude * 0.55 + amp * 0.45);
  }

  void _onSelectDevice(AudioCaptureDevice? device) {
    if (device == null || device == _selectedDevice) return;
    settings.songRecognitionDeviceId = device.id;
    settings.songRecognitionDeviceIsOutput = device.isOutput;
    unawaited(settings.save());
    setState(() => _selectedDevice = device);
    unawaited(_startRecognition());
  }

  void _playMatchedTrack(Track track) {
    if (track.id == null) return;
    Navigator.of(context).pop();
    GetIt.I<AudioPlayerHandler>().playFromTrackList(
      [track],
      track.id!,
      QueueSource(
        id: 'song_recognition',
        source: 'song_recognition',
        text: 'Recognize song'.i18n,
      ),
    );
  }

  void _searchMatchedTrack(SongRecognitionResult result) {
    final query = result.searchQuery;
    Navigator.of(context).pop();
    if (query.isNotEmpty) {
      context.push(
        '/search/results?q=${Uri.encodeComponent(query)}&offline=false',
      );
    }
  }

  MusicPlatform? get _selectedPlatform {
    if (_selectedPlatformId == null) return null;
    for (final p in _platforms) {
      if (p.platformId == _selectedPlatformId) return p;
    }
    return null;
  }

  Widget _buildDeviceSelector(ThemeData theme) {
    if (_loadingDevices || _devices.isEmpty) return const SizedBox.shrink();

    final colorScheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Material(
        color: colorScheme.surfaceContainerHighest.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(12),
        clipBehavior: Clip.antiAlias,
        child: DropdownButtonHideUnderline(
          child: DropdownButton<AudioCaptureDevice>(
            value: _selectedDevice,
            isExpanded: true,
            isDense: false,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            borderRadius: BorderRadius.circular(12),
            icon: Icon(
              Icons.keyboard_arrow_down_rounded,
              color: colorScheme.onSurfaceVariant,
            ),
            items: _devices.map((dev) {
              return DropdownMenuItem<AudioCaptureDevice>(
                value: dev,
                child: Row(
                  children: [
                    Icon(
                      dev.isOutput ? Icons.volume_up_rounded : Icons.mic_rounded,
                      size: 18,
                      color: dev.isOutput
                          ? colorScheme.primary
                          : colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        dev.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 13.5),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      dev.isOutput ? 'Output'.i18n : 'Mic'.i18n,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              );
            }).toList(),
            onChanged: _onSelectDevice,
          ),
        ),
      ),
    );
  }

  Widget _buildPlatformSwitcher(ThemeData theme) {
    if (_platforms.isEmpty) return const SizedBox.shrink();
    final colorScheme = theme.colorScheme;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_platforms.length > 1)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              'Play on'.i18n,
              style: theme.textTheme.labelSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: _platforms.map((platform) {
            final match =
                _platformMatches[platform.platformId] ??
                const _PlatformMatch.resolving();
            final isSelected = platform.platformId == _selectedPlatformId;
            final isResolving =
                match.status == _PlatformResolveStatus.resolving;
            final isMatched = match.status == _PlatformResolveStatus.matched;
            final isNotFound = match.status == _PlatformResolveStatus.notFound;

            final bgColor = isSelected
                ? colorScheme.primaryContainer
                : colorScheme.surfaceContainerHighest.withValues(
                    alpha: isNotFound ? 0.28 : 0.6,
                  );
            final fgColor = isSelected
                ? colorScheme.onPrimaryContainer
                : isNotFound
                ? colorScheme.onSurfaceVariant.withValues(alpha: 0.55)
                : colorScheme.onSurface;
            final borderColor = isSelected
                ? colorScheme.primary.withValues(alpha: 0.6)
                : colorScheme.outlineVariant.withValues(
                    alpha: isNotFound ? 0.25 : 0.5,
                  );

            return Material(
              color: bgColor,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: BorderSide(color: borderColor),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: () {
                  setState(() {
                    _selectedPlatformId = platform.platformId;
                    _userPickedPlatform = true;
                  });
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 7,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Opacity(
                        opacity: isNotFound && !isSelected ? 0.45 : 1.0,
                        child: platform.buildPlatformIcon(size: 15),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        platform.platformName,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: isSelected
                              ? FontWeight.w600
                              : FontWeight.w500,
                          color: fgColor,
                        ),
                      ),
                      const SizedBox(width: 6),
                      if (isResolving)
                        SizedBox(
                          width: 11,
                          height: 11,
                          child: CircularProgressIndicator(
                            strokeWidth: 1.8,
                            color: fgColor,
                          ),
                        )
                      else if (isMatched)
                        Icon(
                          Icons.check_circle_rounded,
                          size: 14,
                          color: isSelected
                              ? colorScheme.primary
                              : colorScheme.primary.withValues(alpha: 0.8),
                        )
                      else
                        Icon(
                          Icons.remove_circle_outline_rounded,
                          size: 14,
                          color: fgColor.withValues(alpha: 0.65),
                        ),
                    ],
                  ),
                ),
              ),
            );
          }).toList(),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final primary = colorScheme.primary;
    final selectedPlatform = _selectedPlatform;
    final selectedMatch = _selectedPlatformId != null
        ? _platformMatches[_selectedPlatformId]
        : null;
    final selectedTrack = selectedMatch?.track;
    final isSelectedResolving =
        selectedMatch?.status == _PlatformResolveStatus.resolving;
    final isSelectedNotFound =
        selectedMatch?.status == _PlatformResolveStatus.notFound;

    return Padding(
      padding: EdgeInsets.fromLTRB(24, widget.isDialog ? 18 : 8, 24, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.isDialog) ...[
            Row(
              children: [
                Text(
                  'Recognize song'.i18n,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const Spacer(),
                IconButton(
                  icon: const Icon(Icons.close_rounded, size: 20),
                  visualDensity: VisualDensity.compact,
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const SizedBox(height: 12),
          ],
          _buildDeviceSelector(theme),
          if (_phase == _RecognitionPhase.listening ||
              _phase == _RecognitionPhase.identifying) ...[
            const SizedBox(height: 8),
            SizedBox(
              width: 148,
              height: 148,
              child: AnimatedBuilder(
                animation: _pulseController,
                builder: (context, child) {
                  final pulse = _pulseController.value;
                  final ampBoost = _phase == _RecognitionPhase.listening
                      ? _amplitude * 28.0
                      : 0.0;
                  final ringSize = 84.0 + pulse * 44.0 + ampBoost;
                  final ringOpacity = (1.0 - pulse) * 0.35;
                  return Stack(
                    alignment: Alignment.center,
                    children: [
                      Container(
                        width: ringSize.clamp(84.0, 148.0),
                        height: ringSize.clamp(84.0, 148.0),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: primary.withValues(alpha: ringOpacity),
                        ),
                      ),
                      Container(
                        width: (78.0 + ampBoost * 0.6).clamp(78.0, 110.0),
                        height: (78.0 + ampBoost * 0.6).clamp(78.0, 110.0),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: primary.withValues(alpha: 0.18),
                        ),
                      ),
                      child!,
                    ],
                  );
                },
                child: Container(
                  width: 72,
                  height: 72,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: primary,
                  ),
                  child: Icon(
                    _phase == _RecognitionPhase.listening
                        ? Icons.graphic_eq_rounded
                        : Icons.hourglass_top_rounded,
                    color: colorScheme.onPrimary,
                    size: 36,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 20),
            Text(
              _phase == _RecognitionPhase.listening
                  ? 'Listening...'.i18n
                  : 'Identifying...'.i18n,
              style: theme.textTheme.titleLarge?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _selectedDevice?.isOutput == true
                  ? 'Listening to system audio'.i18n
                  : 'Hold your device near the music'.i18n,
              textAlign: TextAlign.center,
              style: TextStyle(color: colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 24),
            OutlinedButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text('Cancel'.i18n),
            ),
          ] else if (_phase == _RecognitionPhase.matched &&
              _result != null) ...[
            const SizedBox(height: 4),
            Builder(
              builder: (context) {
                final trackCover =
                    selectedTrack?.albumArt?.full?.trim().isNotEmpty == true
                    ? selectedTrack!.albumArt!.full!.trim()
                    : selectedTrack?.albumArt?.thumb?.trim().isNotEmpty == true
                    ? selectedTrack!.albumArt!.thumb!.trim()
                    : null;
                final displayCoverUrl = trackCover ?? _result!.coverArtUrl;
                final displayTitle =
                    selectedTrack?.title?.trim().isNotEmpty == true
                    ? selectedTrack!.title!.trim()
                    : _result!.title;
                final displayArtist =
                    selectedTrack?.artistString?.trim().isNotEmpty == true
                    ? selectedTrack!.artistString!.trim()
                    : _result!.artist;
                final trackAlbum = selectedTrack?.album?.title?.trim();
                final displayMeta = selectedTrack != null
                    ? (trackAlbum != null && trackAlbum.isNotEmpty
                          ? trackAlbum
                          : null)
                    : [
                        if (_result!.album?.isNotEmpty == true) _result!.album!,
                        if (_result!.releaseDate?.isNotEmpty == true)
                          _result!.releaseDate!,
                      ].join(' • ');

                return Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerHighest.withValues(
                      alpha: 0.45,
                    ),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      if (displayCoverUrl != null) ...[
                        ClipRRect(
                          borderRadius: BorderRadius.circular(10),
                          child: CachedImage(
                            url: displayCoverUrl,
                            width: 76,
                            height: 76,
                          ),
                        ),
                        const SizedBox(width: 14),
                      ],
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              displayTitle,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            if (displayArtist.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                displayArtist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 14,
                                  color: colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                            if (displayMeta != null &&
                                displayMeta.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                displayMeta,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: theme.disabledColor,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
            if (_platforms.isNotEmpty) ...[
              const SizedBox(height: 14),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: _buildPlatformSwitcher(theme),
              ),
            ],
            if (isSelectedNotFound && selectedPlatform != null) ...[
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: colorScheme.errorContainer.withValues(alpha: 0.45),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.info_outline_rounded,
                      size: 18,
                      color: colorScheme.onErrorContainer,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Found "${_result!.title}"${_result!.artist.isNotEmpty ? ' by ${_result!.artist}' : ''}, but it wasn\'t found on ${selectedPlatform.platformName}.',
                        style: TextStyle(
                          fontSize: 12.5,
                          color: colorScheme.onErrorContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: 20),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 10,
              runSpacing: 8,
              children: [
                if (selectedTrack != null)
                  FilledButton.icon(
                    onPressed: () => _playMatchedTrack(selectedTrack),
                    icon: const Icon(Icons.play_arrow_rounded, size: 20),
                    label: Text('Play'.i18n),
                  )
                else if (isSelectedResolving)
                  FilledButton.icon(
                    onPressed: null,
                    icon: const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    label: Text('Searching...'.i18n),
                  ),
                OutlinedButton(
                  onPressed: () => _searchMatchedTrack(_result!),
                  child: Text('Search'.i18n),
                ),
                TextButton(
                  onPressed: _startRecognition,
                  child: Text('Listen again'.i18n),
                ),
              ],
            ),
          ] else ...[
            const SizedBox(height: 12),
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: colorScheme.surfaceContainerHighest,
              ),
              child: Icon(
                _phase == _RecognitionPhase.noMatch
                    ? Icons.music_off_rounded
                    : Icons.error_outline_rounded,
                size: 30,
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 16),
            Text(
              _phase == _RecognitionPhase.noMatch
                  ? 'No matching song found'.i18n
                  : 'Recognition failed'.i18n,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              _phase == _RecognitionPhase.noMatch
                  ? 'Make sure the music is loud enough and try again.'.i18n
                  : (_errorMessage ?? 'Could not identify the song.'.i18n),
              textAlign: TextAlign.center,
              style: TextStyle(color: colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 24),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                OutlinedButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text('Close'.i18n),
                ),
                const SizedBox(width: 12),
                FilledButton(
                  onPressed: _startRecognition,
                  child: Text('Try again'.i18n),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
