import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saturn/utils/desktop_window_state.dart';

void main() {
  tearDown(() {
    DesktopWindowState.instance.markVisible();
  });

  test('pauses rendering when minimized, occluded, or backgrounded', () {
    final state = DesktopWindowState.instance;
    state.markVisible();
    expect(state.isRenderingActive, isTrue);

    state.setRenderingStateForTesting(minimized: true);
    expect(state.isRenderingActive, isFalse);

    state.setRenderingStateForTesting(minimized: false);
    expect(state.isRenderingActive, isTrue);

    state.setRenderingStateForTesting(occluded: true);
    expect(state.isRenderingActive, isFalse);

    state.markVisible();
    expect(state.isRenderingActive, isTrue);

    state.setAppLifecycleState(AppLifecycleState.hidden);
    expect(state.isRenderingActive, isFalse);

    // Unfocused (inactive) desktop windows keep lightweight UI updates active
    // (renderingActive = true) while pausing 60fps animations (animationsActive = false).
    state.setAppLifecycleState(AppLifecycleState.inactive);
    expect(state.isRenderingActive, isTrue);
    expect(state.isAnimationsActive, isFalse);

    state.setAppLifecycleState(AppLifecycleState.resumed);
    expect(state.isRenderingActive, isTrue);
    expect(state.isAnimationsActive, isTrue);

    state.setRenderingStateForTesting(unfocused: true);
    expect(state.isRenderingActive, isTrue);
    expect(state.isAnimationsActive, isFalse);

    state.setRenderingStateForTesting(unfocused: false);
    expect(state.isRenderingActive, isTrue);
    expect(state.isAnimationsActive, isTrue);

    state.setAppLifecycleState(AppLifecycleState.paused);
    expect(state.isRenderingActive, isFalse);

    state.setAppLifecycleState(AppLifecycleState.resumed);
    expect(state.isRenderingActive, isTrue);
  });

  testWidgets(
    'schedules zero frames when backgrounded via AppLifecycleState.paused',
    (tester) async {
      final state = DesktopWindowState.instance;
      state.markVisible();

      int tickerTicks = 0;
      await tester.pumpWidget(
        ValueListenableBuilder<bool>(
          valueListenable: state.renderingActive,
          builder: (context, visible, child) =>
              TickerMode(enabled: visible, child: child!),
          child: _TickCounter(onTick: () => tickerTicks++),
        ),
      );

      // Foreground: animation ticks normally.
      await tester.pump(const Duration(milliseconds: 50));
      expect(tickerTicks, greaterThan(0));

      // Background (mobile home / screen off): TickerMode disables and 0 frames schedule.
      state.setAppLifecycleState(AppLifecycleState.paused);
      await tester.pump();
      final ticksAtPause = tickerTicks;
      await tester.pump(const Duration(seconds: 5));
      expect(tickerTicks, ticksAtPause);
      expect(tester.binding.hasScheduledFrame, isFalse);

      // Resume: animation cleanly resumes.
      state.setAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tickerTicks, greaterThan(ticksAtPause));
    },
  );
}

class _TickCounter extends StatefulWidget {
  final VoidCallback onTick;
  const _TickCounter({required this.onTick});

  @override
  State<_TickCounter> createState() => _TickCounterState();
}

class _TickCounterState extends State<_TickCounter>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
    )..addListener(widget.onTick)
     ..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
