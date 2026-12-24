import 'dart:async';

import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../api/definitions.dart';
import '../platform/music_platform.dart';
import '../platform/song_recognition.dart';
import '../service/audio_capture_service.dart';
import '../service/audio_service.dart';
import '../translations.i18n.dart';
import 'cached_image.dart';
import 'tiles.dart';

/// Opens the platform-generic Shazam-style song recognition sheet/dialog.
Future<void> showSongRecognitionSheet(
  BuildContext context, {
  required MusicPlatform platform,
}) {
  final isWide = MediaQuery.sizeOf(context).width >= 600;
  if (isWide) {
    return showDialog<void>(
      context: context,
      builder: (_) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: _SongRecognitionContent(platform: platform),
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
      child: _SongRecognitionContent(platform: platform),
    ),
  );
}

enum _RecognitionPhase { listening, identifying, matched, noMatch, error }

class _SongRecognitionContent extends StatefulWidget {
  final MusicPlatform platform;

  const _SongRecognitionContent({required this.platform});

  @override
  State<_SongRecognitionContent> createState() =>
      _SongRecognitionContentState();
}

class _SongRecognitionContentState extends State<_SongRecognitionContent>
    with SingleTickerProviderStateMixin {
  final AudioCaptureService _capture = AudioCaptureService();
  late final AnimationController _pulseController;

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
    _startRecognition();
  }

  @override
  void dispose() {
    _sessionId++;
    _amplitudeTimer?.cancel();
    _pulseController.dispose();
    unawaited(_capture.stop());
    super.dispose();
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

    // Pause active playback so the microphone doesn't capture Saturn's own audio.
    if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
      final handler = GetIt.I<AudioPlayerHandler>();
      if (handler.playbackState.value.playing) {
        unawaited(handler.pause());
      }
    }

    try {
      await _capture.start();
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

    // Stage 1: try an early match after ~4.5 seconds while keeping the mic open.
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
        _errorMessage = 'No audio was captured from the microphone.'.i18n;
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
      context.push('/search/results?q=${Uri.encodeComponent(query)}&offline=false');
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primary = theme.colorScheme.primary;

    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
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
                    color: theme.colorScheme.onPrimary,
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
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            Text(
              'Hold your device near the music'.i18n,
              textAlign: TextAlign.center,
              style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 20),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text('Cancel'.i18n),
            ),
          ] else if (_phase == _RecognitionPhase.matched &&
              _result != null) ...[
            Row(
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
                  const SizedBox(width: 16),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _result!.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 18,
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
                            color: theme.colorScheme.onSurfaceVariant,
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
                      const SizedBox(height: 6),
                      PlatformBadge(_result!.platformId),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 20),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: _startRecognition,
                  child: Text('Listen again'.i18n),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: () => _searchMatchedTrack(_result!),
                  child: Text('Search'.i18n),
                ),
                if (_result!.matchedTrack != null) ...[
                  const SizedBox(width: 8),
                  FilledButton.icon(
                    onPressed: () => _playMatchedTrack(_result!),
                    icon: const Icon(Icons.play_arrow_rounded, size: 20),
                    label: Text('Play'.i18n),
                  ),
                ],
              ],
            ),
          ] else ...[
            const SizedBox(height: 8),
            Icon(
              _phase == _RecognitionPhase.noMatch
                  ? Icons.music_off_rounded
                  : Icons.error_outline_rounded,
              size: 48,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 12),
            Text(
              _phase == _RecognitionPhase.noMatch
                  ? 'No matching song found'.i18n
                  : 'Recognition failed'.i18n,
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            Text(
              _phase == _RecognitionPhase.noMatch
                  ? 'Make sure the music is loud enough and try again.'.i18n
                  : (_errorMessage ?? 'Could not identify the song.'.i18n),
              textAlign: TextAlign.center,
              style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 20),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text('Close'.i18n),
                ),
                const SizedBox(width: 8),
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
