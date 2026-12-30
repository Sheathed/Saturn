import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get_it/get_it.dart';
import 'package:material_ui/material_ui.dart';
import 'package:rxdart/rxdart.dart';
import 'package:saturn/service/audio_service.dart';
import 'package:saturn/ui/audio_visualizer.dart';
import 'package:saturn/utils/desktop_window_state.dart';

class _Handler implements AudioPlayerHandler {
  @override
  final playbackState = BehaviorSubject<PlaybackState>.seeded(
    PlaybackState(playing: true, processingState: AudioProcessingState.ready),
  );
  int samples = 0;
  final visibleOwners = <Object>{};

  @override
  List<double> getVisualizerBands({int bandCount = 32}) {
    samples++;
    return List.filled(bandCount, 0.5);
  }

  @override
  void setVisualizerVisible(Object owner, bool visible) {
    if (visible) {
      visibleOwners.add(owner);
    } else {
      visibleOwners.remove(owner);
    }
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
    'spectrum stops when Android is inactive or backgrounded and resumes',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final state = DesktopWindowState.instance..markVisible();
      final handler = _Handler();
      GetIt.I.registerSingleton<AudioPlayerHandler>(handler);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await GetIt.I.reset();
        await handler.playbackState.close();
        state.markVisible();
        debugDefaultTargetPlatformOverride = null;
      });
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SaturnAudioVisualizer(style: VisualizerStyle.bars),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
      expect(handler.samples, greaterThan(0));
      expect(handler.visibleOwners, hasLength(1));
      for (final lifecycle in [
        AppLifecycleState.inactive,
        AppLifecycleState.paused,
      ]) {
        state.setAppLifecycleState(lifecycle);
        expect(handler.visibleOwners, isEmpty);
        final before = handler.samples;
        await tester.pump(const Duration(seconds: 5));
        expect(handler.samples, before);
      }
      state.setAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(handler.visibleOwners, hasLength(1));
      expect(handler.samples, greaterThan(1));
    },
  );

  testWidgets(
    'a covered visualizer stops sampling until its route is visible',
    (tester) async {
      final state = DesktopWindowState.instance..markVisible();
      final handler = _Handler();
      GetIt.I.registerSingleton<AudioPlayerHandler>(handler);
      final enabled = ValueNotifier<bool>(true);
      addTearDown(() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await GetIt.I.reset();
        enabled.dispose();
        await handler.playbackState.close();
        state.markVisible();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: enabled,
              builder: (_, value, child) =>
                  TickerMode(enabled: value, child: child!),
              child: const SaturnAudioVisualizer(style: VisualizerStyle.bars),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 20));
      expect(handler.samples, greaterThan(0));
      enabled.value = false;
      await tester.pump();
      final before = handler.samples;
      await tester.pump(const Duration(seconds: 5));
      expect(handler.samples, before);
      expect(handler.visibleOwners, isEmpty);
      enabled.value = true;
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      expect(handler.samples, greaterThan(before));
      expect(handler.visibleOwners, hasLength(1));
    },
  );
}
