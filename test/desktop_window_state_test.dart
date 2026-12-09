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

    // Unfocused (inactive) desktop windows pause animations and periodic UI ticks.
    state.setAppLifecycleState(AppLifecycleState.inactive);
    expect(state.isRenderingActive, isFalse);

    state.setAppLifecycleState(AppLifecycleState.resumed);
    expect(state.isRenderingActive, isTrue);

    state.setRenderingStateForTesting(unfocused: true);
    expect(state.isRenderingActive, isFalse);

    state.setRenderingStateForTesting(unfocused: false);
    expect(state.isRenderingActive, isTrue);

    state.setAppLifecycleState(AppLifecycleState.paused);
    expect(state.isRenderingActive, isFalse);

    state.setAppLifecycleState(AppLifecycleState.resumed);
    expect(state.isRenderingActive, isTrue);
  });
}
