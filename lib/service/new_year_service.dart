import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:get_it/get_it.dart';

import '../api/definitions.dart';
import '../settings.dart';
import '../translations.i18n.dart';
import '../ui/toast.dart';
import 'audio_service.dart';

enum NewYearSyncMode {
  startAtMidnight,
  endAtMidnight,
  hitTimestampAtMidnight,
}

class NewYearSchedule {
  final Track track;
  final NewYearSyncMode mode;
  final Duration targetPosition;
  final DateTime targetMidnight;
  final DateTime startAt;
  bool triggered;

  NewYearSchedule({
    required this.track,
    required this.mode,
    required this.targetPosition,
    required this.targetMidnight,
    required this.startAt,
    this.triggered = false,
  });

  Duration get offsetFromStart {
    switch (mode) {
      case NewYearSyncMode.startAtMidnight:
        return Duration.zero;
      case NewYearSyncMode.endAtMidnight:
        return track.duration ?? Duration.zero;
      case NewYearSyncMode.hitTimestampAtMidnight:
        return targetPosition;
    }
  }
}

/// New Year's Eve / New Year's Day (24h before and 24h after midnight)
/// precision song-to-midnight scheduler.
class NewYearCountdownService extends ChangeNotifier {
  NewYearCountdownService._();
  static final NewYearCountdownService instance = NewYearCountdownService._();

  NewYearSchedule? _schedule;
  bool _testModeSyncedOnce = false;
  Timer? _tickTimer;
  Timer? _triggerTimer;
  Timer? _midnightTimer;
  Timer? _catchUpTimer;

  /// The New Year's season year (e.g. 2027 for Dec 31, 2026 and Jan 1, 2027).
  static int currentSeasonYear([DateTime? now]) {
    final d = now ?? DateTime.now();
    return d.month == 12 ? d.year + 1 : d.year;
  }

  /// Whether the idle promo banner should be hidden because the user already
  /// synced a song for this New Year's season (resets automatically next year,
  /// and resets whenever test mode is re-toggled on).
  bool get shouldHidePromoBanner {
    if (testModeEnabled) return _testModeSyncedOnce;
    return settings.newYearBannerSyncedYear == currentSeasonYear();
  }

  /// Temporary test overrides (toggled by tapping the egg icon in Settings 5x).
  static bool testModeEnabled = false;
  static DateTime? testTargetMidnight;

  void setTestMode(bool enabled) {
    testModeEnabled = enabled;
    if (enabled) {
      _testModeSyncedOnce = false;
    } else {
      testTargetMidnight = null;
    }
    notifyListeners();
  }

  void setTestMidnightFromNow(Duration offset) {
    testModeEnabled = true;
    testTargetMidnight = DateTime.now().add(offset);
    notifyListeners();
  }

  void clearTestMidnight() {
    testTargetMidnight = null;
    notifyListeners();
  }

  NewYearSchedule? get schedule => _schedule;
  bool get hasSchedule => _schedule != null;

  /// Active for 24 hours before and 24 hours after New Year's midnight
  /// (all of December 31 and January 1 in local time), unless easter eggs are
  /// disabled in settings.
  static bool isInNewYearWindow([DateTime? now]) {
    if (testModeEnabled) return true;
    if (settings.eastereggsDisabled) return false;
    final d = now ?? DateTime.now();
    return (d.month == 12 && d.day == 31) || (d.month == 1 && d.day == 1);
  }

  static bool isNewYearsDay([DateTime? now]) {
    final d = now ?? DateTime.now();
    return d.month == 1 && d.day == 1;
  }

  /// Next local midnight target. On Dec 31 this is Jan 1 00:00:00; on Jan 1
  /// this is Jan 2 00:00:00. Uses [testTargetMidnight] when testing.
  static DateTime nextMidnight([DateTime? now]) {
    final d = now ?? DateTime.now();
    final testTarget = testTargetMidnight;
    if (testModeEnabled && testTarget != null && testTarget.isAfter(d)) {
      return testTarget;
    }
    return DateTime(d.year, d.month, d.day + 1);
  }

  static Duration computeOffset({
    required Track track,
    required NewYearSyncMode mode,
    Duration targetPosition = Duration.zero,
  }) {
    final dur = track.duration ?? Duration.zero;
    switch (mode) {
      case NewYearSyncMode.startAtMidnight:
        return Duration.zero;
      case NewYearSyncMode.endAtMidnight:
        return dur;
      case NewYearSyncMode.hitTimestampAtMidnight:
        if (dur > Duration.zero && targetPosition > dur) {
          return dur;
        }
        return targetPosition.isNegative ? Duration.zero : targetPosition;
    }
  }

  /// Schedules [track] so that it starts, ends, or hits [targetPosition] at
  /// local midnight.
  Future<void> scheduleTrack({
    required Track track,
    required NewYearSyncMode mode,
    Duration targetPosition = Duration.zero,
  }) async {
    _clearTimers();
    final now = DateTime.now();
    final midnight = nextMidnight(now);
    final offset = computeOffset(
      track: track,
      mode: mode,
      targetPosition: targetPosition,
    );
    final startAt = midnight.subtract(offset);

    final entry = NewYearSchedule(
      track: track,
      mode: mode,
      targetPosition: offset,
      targetMidnight: midnight,
      startAt: startAt,
    );
    _schedule = entry;
    if (testModeEnabled) {
      _testModeSyncedOnce = true;
    } else {
      final seasonYear = currentSeasonYear(now);
      if (settings.newYearBannerSyncedYear != seasonYear) {
        settings.newYearBannerSyncedYear = seasonYear;
        unawaited(settings.save());
      }
    }
    notifyListeners();

    // 1-second UI countdown ticker while a schedule is active.
    _tickTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      notifyListeners();
    });

    // Celebrate and clear once midnight arrives.
    final untilMidnight = midnight.difference(now);
    if (untilMidnight > Duration.zero) {
      _midnightTimer = Timer(untilMidnight, () {
        final active = _schedule;
        if (active == null || !identical(active, entry)) return;
        Fluttertoast.showToast(
          msg: '${'Happy New Year'.i18n} ${midnight.year}!',
          toastLength: Toast.LENGTH_LONG,
          gravity: ToastGravity.BOTTOM,
        );
        // If startAt was midnight itself, trigger playback first before clearing.
        if (!active.triggered) {
          unawaited(_triggerPlayback(active));
        }
        _schedule = null;
        _tickTimer?.cancel();
        _tickTimer = null;
        notifyListeners();
      });
    }

    final untilStart = startAt.difference(now);
    if (untilStart <= Duration.zero) {
      // Start time already passed (e.g. scheduling a 3:30 song at 23:58:00):
      // jump straight to the matching offset so the drop still lands at 00:00.
      await _triggerPlayback(entry);
    } else {
      _triggerTimer = Timer(untilStart, () {
        if (!identical(_schedule, entry)) return;
        unawaited(_triggerPlayback(entry));
      });
    }
  }

  Future<void> _triggerPlayback(NewYearSchedule entry) async {
    if (entry.triggered) return;
    entry.triggered = true;
    notifyListeners();

    if (!GetIt.I.isRegistered<AudioPlayerHandler>()) return;
    final handler = GetIt.I<AudioPlayerHandler>();
    final now = DateTime.now();
    final elapsedSinceStart = now.difference(entry.startAt);
    final trackDur = entry.track.duration ?? Duration.zero;
    var initialPos = elapsedSinceStart > Duration.zero
        ? elapsedSinceStart
        : Duration.zero;
    if (trackDur > Duration.zero && initialPos >= trackDur) {
      initialPos = Duration.zero;
    }

    try {
      final currentQueue = handler.queue.value;
      if (currentQueue.isNotEmpty) {
        final currentId = handler.mediaItem.value?.id;
        if (currentId == entry.track.id) {
          await handler.seek(initialPos);
          if (!handler.player.playing) {
            await handler.play();
          }
        } else {
          final currentIdx = handler.playbackState.value.queueIndex ?? 0;
          final insertIdx = (currentIdx + 1).clamp(0, currentQueue.length);
          final alreadyNext =
              insertIdx < currentQueue.length &&
              currentQueue[insertIdx].id == entry.track.id;
          if (!alreadyNext) {
            await handler.insertQueueItem(insertIdx, entry.track.toMediaItem());
          }
          await handler.skipToQueueItem(insertIdx);
          if (initialPos > Duration.zero) {
            await handler.seek(initialPos);
          }
          if (!handler.player.playing) {
            await handler.play();
          }
        }
      } else {
        await handler.playFromTrackList(
          [entry.track],
          entry.track.id ?? '',
          QueueSource(
            id: 'new_year:${entry.targetMidnight.millisecondsSinceEpoch}',
            source: 'new_year',
            text: 'New Year Midnight Sync'.i18n,
          ),
          initialPosition: initialPos,
          initialIndex: 0,
        );
        if (!handler.player.playing) {
          await handler.play();
        }
      }
      _scheduleCatchUpSeek(entry);
    } catch (_) {}
  }

  /// Compensates for stream-fetch and buffering latency so the scheduled
  /// timestamp lands dead-on at 00:00:00.
  void _scheduleCatchUpSeek(NewYearSchedule entry) {
    _catchUpTimer?.cancel();
    var attempts = 0;
    _catchUpTimer = Timer.periodic(const Duration(milliseconds: 200), (
      timer,
    ) async {
      attempts++;
      if (attempts > 50 || !GetIt.I.isRegistered<AudioPlayerHandler>()) {
        timer.cancel();
        return;
      }
      final handler = GetIt.I<AudioPlayerHandler>();
      if (handler.mediaItem.value?.id != entry.track.id) {
        timer.cancel();
        return;
      }
      if (handler.player.processingState != AudioProcessingState.ready ||
          !handler.player.playing) {
        return;
      }
      timer.cancel();

      await Future<void>.delayed(const Duration(milliseconds: 120));
      if (handler.mediaItem.value?.id != entry.track.id ||
          !handler.player.playing) {
        return;
      }
      final desired = DateTime.now().difference(entry.startAt);
      if (desired <= Duration.zero) return;
      final trackDur = entry.track.duration ?? handler.player.duration;
      if (trackDur != null && trackDur > Duration.zero && desired >= trackDur) {
        return;
      }
      final driftMs = (desired - handler.player.position).inMilliseconds;
      if (driftMs.abs() > 250) {
        try {
          await handler.seek(desired + const Duration(milliseconds: 50));
        } catch (_) {}
      }
    });
  }

  void cancel() {
    _clearTimers();
    if (_schedule != null) {
      _schedule = null;
      notifyListeners();
    }
  }

  void _clearTimers() {
    _tickTimer?.cancel();
    _tickTimer = null;
    _triggerTimer?.cancel();
    _triggerTimer = null;
    _midnightTimer?.cancel();
    _midnightTimer = null;
    _catchUpTimer?.cancel();
    _catchUpTimer = null;
  }

  @override
  void dispose() {
    _clearTimers();
    super.dispose();
  }
}
