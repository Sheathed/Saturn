import 'dart:async';

import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../api/definitions.dart';
import '../platform/music_platform.dart';
import '../platform/song_recognition.dart';
import '../service/audio_capture_service.dart';
import '../service/audio_service.dart';
import '../settings.dart';
import '../translations.i18n.dart';
import 'cached_image.dart';
import 'tiles.dart';

/// Opens the platform-generic Shazam-style song recognition dialog (desktop)
/// or bottom sheet (mobile).
Future<void> showSongRecognitionSheet(
  BuildContext context, {
  required MusicPlatform platform,
}) {
  final isWide = MediaQuery.sizeOf(context).width >= 600;
  if (isWide) {
    return showDialog<void>(
      context: context,
      builder: (_) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        insetPadding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: _SongRecognitionContent(platform: platform, isDialog: true),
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
      child: _SongRecognitionContent(platform: platform, isDialog: false),
    ),
  );
}

enum _RecognitionPhase { listening, identifying, matched, noMatch, error }

class _SongRecognitionContent extends StatefulWidget {
  final MusicPlatform platform;
  final bool isDialog;

  const _SongRecognitionContent({
    required this.platform,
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

  Future<void> _initAndStart() async {
    final devices = await AudioCaptureService.listDevices();
    if (!mounted) return;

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
      _loadingDevices = false;
    });

    await _startRecognition();
  }

  Future<void> _startRecognition() async {
    final session = ++_sessionId;
    _amplitudeTimer?.cancel();
    setState(() {
      _phase = _RecognitionPhase.listening;
      _result = null;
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
        final match = await widget.platform.recognizeSong(
          earlyPcm,
          sampleDurationMs: earlyMs,
        );
        if (!mounted || session != _sessionId) return;
        _amplitudeTimer?.cancel();
        unawaited(_capture.stop());
        setState(() {
          _result = match;
          _phase = _RecognitionPhase.matched;
        });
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
      final match = await widget.platform.recognizeSong(
        fullPcm,
        sampleDurationMs: durationMs,
      );
      if (!mounted || session != _sessionId) return;
      setState(() {
        _result = match;
        _phase = _RecognitionPhase.matched;
      });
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

  void _playMatchedTrack(SongRecognitionResult result) {
    final track = result.matchedTrack;
    if (track == null || track.id == null) return;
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

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final primary = colorScheme.primary;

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
            Container(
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
                  if (_result!.coverArtUrl != null) ...[
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: CachedImage(
                        url: _result!.coverArtUrl!,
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
                          _result!.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        if (_result!.artist.isNotEmpty) ...[
                          const SizedBox(height: 4),
                          Text(
                            _result!.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                        if (_result!.album != null ||
                            _result!.releaseDate != null) ...[
                          const SizedBox(height: 4),
                          Text(
                            [
                              if (_result!.album?.isNotEmpty == true)
                                _result!.album!,
                              if (_result!.releaseDate?.isNotEmpty == true)
                                _result!.releaseDate!,
                            ].join(' • '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: theme.disabledColor,
                            ),
                          ),
                        ],
                        const SizedBox(height: 8),
                        if (_result!.matchedTrack != null)
                          PlatformBadge(_result!.platformId),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (_result!.matchedTrack == null) ...[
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
                        'Found "${_result!.title}"${_result!.artist.isNotEmpty ? ' by ${_result!.artist}' : ''}, but it wasn\'t found on ${widget.platform.platformName}.',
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
                if (_result!.matchedTrack != null)
                  FilledButton.icon(
                    onPressed: () => _playMatchedTrack(_result!),
                    icon: const Icon(Icons.play_arrow_rounded, size: 20),
                    label: Text('Play'.i18n),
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
