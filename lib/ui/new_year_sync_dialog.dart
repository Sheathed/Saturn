import 'dart:async';

import 'package:get_it/get_it.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../api/definitions.dart';
import '../service/audio_service.dart';
import '../service/new_year_service.dart';
import '../translations.i18n.dart';
import 'cached_image.dart';
import 'toast.dart';

String _formatHms(Duration d) {
  final totalSeconds = d.inSeconds.clamp(0, 99 * 3600);
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final hh = hours.toString().padLeft(2, '0');
  final mm = minutes.toString().padLeft(2, '0');
  final ss = seconds.toString().padLeft(2, '0');
  return hours > 0 ? '$hh:$mm:$ss' : '$mm:$ss';
}

String _formatClockTime(DateTime dt) {
  final hh = dt.hour.toString().padLeft(2, '0');
  final mm = dt.minute.toString().padLeft(2, '0');
  final ss = dt.second.toString().padLeft(2, '0');
  return '$hh:$mm:$ss';
}

Future<void> showNewYearSyncDialog(BuildContext context, Track track) {
  return showDialog<void>(
    context: context,
    builder: (_) => _NewYearSyncDialog(track: track),
  );
}

class _NewYearSyncDialog extends StatefulWidget {
  final Track track;
  const _NewYearSyncDialog({required this.track});

  @override
  State<_NewYearSyncDialog> createState() => _NewYearSyncDialogState();
}

class _NewYearSyncDialogState extends State<_NewYearSyncDialog> {
  NewYearSyncMode _mode = NewYearSyncMode.hitTimestampAtMidnight;
  late Duration _targetPos;
  Timer? _clockTimer;

  Duration get _trackDuration =>
      widget.track.duration ?? const Duration(minutes: 3);

  bool get _hasKnownDuration =>
      widget.track.duration != null && widget.track.duration! > Duration.zero;

  @override
  void initState() {
    super.initState();
    final existing = NewYearCountdownService.instance.schedule;
    if (existing != null && existing.track.id == widget.track.id) {
      _mode = existing.mode;
      _targetPos = existing.targetPosition;
    } else {
      _targetPos = Duration(
        seconds: (_trackDuration.inSeconds ~/ 2).clamp(
          0,
          _trackDuration.inSeconds,
        ),
      );
      if (!_hasKnownDuration) {
        _mode = NewYearSyncMode.startAtMidnight;
      }
    }
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _clockTimer?.cancel();
    super.dispose();
  }

  bool get _isCurrentlyPlayingThisTrack {
    if (!GetIt.I.isRegistered<AudioPlayerHandler>()) return false;
    final handler = GetIt.I<AudioPlayerHandler>();
    return handler.mediaItem.value?.id == widget.track.id;
  }

  void _useCurrentPosition() {
    if (!GetIt.I.isRegistered<AudioPlayerHandler>()) return;
    final pos = GetIt.I<AudioPlayerHandler>().player.position;
    final clamped = pos > _trackDuration ? _trackDuration : pos;
    setState(() {
      _mode = NewYearSyncMode.hitTimestampAtMidnight;
      _targetPos = Duration(seconds: clamped.inSeconds);
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final now = DateTime.now();
    final midnight = NewYearCountdownService.nextMidnight(now);
    final untilMidnight = midnight.difference(now);
    final offset = NewYearCountdownService.computeOffset(
      track: widget.track,
      mode: _mode,
      targetPosition: _targetPos,
    );
    final startAt = midnight.subtract(offset);
    final startsImmediately = !startAt.isAfter(now);
    final maxSeconds = _trackDuration.inSeconds.clamp(1, 36000);
    final sliderSec = _targetPos.inSeconds.clamp(0, maxSeconds);

    return AlertDialog(
      title: Row(
        children: [
          Icon(Icons.celebration, color: theme.colorScheme.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              'New Year Midnight Sync'.i18n,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: CachedImage(
                      url: widget.track.albumArt?.thumb ?? '',
                      width: 48,
                      height: 48,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          widget.track.title ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          widget.track.artistString ?? '',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primary.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'Midnight in'.i18n,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    Text(
                      _formatHms(untilMidnight),
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                        color: theme.colorScheme.primary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              RadioGroup<NewYearSyncMode>(
                groupValue: _mode,
                onChanged: (v) {
                  if (v != null) setState(() => _mode = v);
                },
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    RadioListTile<NewYearSyncMode>(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      value: NewYearSyncMode.startAtMidnight,
                      title: Text('Start song at midnight'.i18n),
                    ),
                    if (_hasKnownDuration)
                      RadioListTile<NewYearSyncMode>(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        value: NewYearSyncMode.endAtMidnight,
                        title: Text('End song at midnight'.i18n),
                      ),
                    RadioListTile<NewYearSyncMode>(
                      contentPadding: EdgeInsets.zero,
                      dense: true,
                      value: NewYearSyncMode.hitTimestampAtMidnight,
                      title: Text('Hit timestamp at midnight'.i18n),
                    ),
                  ],
                ),
              ),
              if (_mode == NewYearSyncMode.hitTimestampAtMidnight) ...[
                const SizedBox(height: 4),
                Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.remove_circle_outline, size: 20),
                      onPressed: sliderSec > 0
                          ? () => setState(
                              () => _targetPos = Duration(
                                seconds: sliderSec - 1,
                              ),
                            )
                          : null,
                    ),
                    Expanded(
                      child: Slider(
                        min: 0,
                        max: maxSeconds.toDouble(),
                        value: sliderSec.toDouble(),
                        label: _formatHms(Duration(seconds: sliderSec)),
                        onChanged: (v) => setState(
                          () => _targetPos = Duration(seconds: v.round()),
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.add_circle_outline, size: 20),
                      onPressed: sliderSec < maxSeconds
                          ? () => setState(
                              () => _targetPos = Duration(
                                seconds: sliderSec + 1,
                              ),
                            )
                          : null,
                    ),
                  ],
                ),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '${'Target position'.i18n}: ${_formatHms(Duration(seconds: sliderSec))}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    if (_isCurrentlyPlayingThisTrack)
                      TextButton(
                        onPressed: _useCurrentPosition,
                        child: Text('Use current position'.i18n),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: 8),
              if (NewYearCountdownService.testModeEnabled) ...[
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ActionChip(
                      label: const Text('Test: +30s'),
                      onPressed: () {
                        NewYearCountdownService.instance.setTestMidnightFromNow(
                          const Duration(seconds: 30),
                        );
                        setState(() {});
                      },
                    ),
                    ActionChip(
                      label: const Text('Test: +2m'),
                      onPressed: () {
                        NewYearCountdownService.instance.setTestMidnightFromNow(
                          const Duration(minutes: 2),
                        );
                        setState(() {});
                      },
                    ),
                    if (NewYearCountdownService.testTargetMidnight != null)
                      ActionChip(
                        label: const Text('Real midnight'),
                        onPressed: () {
                          NewYearCountdownService.instance.clearTestMidnight();
                          setState(() {});
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
              Text(
                startsImmediately
                    ? 'Will start immediately to stay synced with midnight'.i18n
                    : '${'Starts at'.i18n} ${_formatClockTime(startAt)}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Keep Saturn open so playback can start on time for midnight.'
                    .i18n,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant.withValues(
                    alpha: 0.85,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text('Cancel'.i18n),
        ),
        FilledButton.icon(
          icon: const Icon(Icons.celebration, size: 18),
          label: Text('Schedule'.i18n),
          onPressed: () async {
            Navigator.of(context).pop();
            await NewYearCountdownService.instance.scheduleTrack(
              track: widget.track,
              mode: _mode,
              targetPosition: _targetPos,
            );
            Fluttertoast.showToast(
              msg: 'Synced to midnight!'.i18n,
              toastLength: Toast.LENGTH_SHORT,
              gravity: ToastGravity.BOTTOM,
            );
          },
        ),
      ],
    );
  }
}

/// Compact seasonal banner displayed on the Home screen during New Year's Eve
/// and New Year's Day (24h before and after midnight).
class NewYearCountdownBanner extends StatelessWidget {
  const NewYearCountdownBanner({super.key});

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: NewYearCountdownService.instance,
      builder: (context, _) {
        if (!NewYearCountdownService.isInNewYearWindow()) {
          return const SizedBox.shrink();
        }
        final theme = Theme.of(context);
        final primary = theme.colorScheme.primary;
        final service = NewYearCountdownService.instance;
        final schedule = service.schedule;
        final now = DateTime.now();

        if (schedule != null) {
          final remaining = schedule.startAt.difference(now);
          final subtitle = schedule.triggered || remaining <= Duration.zero
              ? '${'Playing for midnight'.i18n} · ${_formatHms(schedule.targetMidnight.difference(now))}'
              : '${'Starts in'.i18n} ${_formatHms(remaining)} (${_formatClockTime(schedule.startAt)})';

          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Material(
              color: primary.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(14),
              child: InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () => showNewYearSyncDialog(context, schedule.track),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: CachedImage(
                          url: schedule.track.albumArt?.thumb ?? '',
                          width: 40,
                          height: 40,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              schedule.track.title ?? '',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Cancel'.i18n,
                        icon: const Icon(Icons.close, size: 20),
                        onPressed: service.cancel,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        }

        if (service.shouldHidePromoBanner) {
          return const SizedBox.shrink();
        }

        final isNewYearsDay = NewYearCountdownService.isNewYearsDay(now);
        final currentItem = GetIt.I.isRegistered<AudioPlayerHandler>()
            ? GetIt.I<AudioPlayerHandler>().mediaItem.value
            : null;
        final canScheduleCurrent =
            currentItem != null && !AudioPlayerHandler.isRadioItem(currentItem);

        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Material(
            color: primary.withValues(alpha: 0.1),
            borderRadius: BorderRadius.circular(14),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(
                children: [
                  Icon(Icons.celebration, color: primary, size: 24),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          isNewYearsDay
                              ? '${'Happy New Year'.i18n} ${now.year}!'
                              : 'New Year Midnight Sync'.i18n,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Text(
                          'Sync a song to start, end, or hit a beat drop at midnight'
                              .i18n,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    onPressed: () {
                      if (canScheduleCurrent) {
                        showNewYearSyncDialog(
                          context,
                          Track.fromMediaItem(currentItem),
                        );
                      } else {
                        context.push('/search');
                      }
                    },
                    child: Text(
                      canScheduleCurrent
                          ? 'Sync current'.i18n
                          : 'Pick song'.i18n,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
