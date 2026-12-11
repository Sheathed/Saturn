import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:saturn/platform/music_platform.dart';
import 'package:saturn/platform/platform_manager.dart';
import 'package:saturn/platform/platform_registry.dart';

class _Platform implements MusicPlatform {
  bool authenticated = false;
  Future<bool>? pendingStatus;
  @override
  String get platformId => 'authentication-test';
  @override
  Future<bool> isLoggedIn() => pendingStatus ?? Future.value(authenticated);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final platform = _Platform();
  final manager = PlatformManager.instance;
  setUpAll(() {
    PlatformRegistry.instance.register(platform);
    manager.initialize(platformId: platform.platformId);
  });
  setUp(() async {
    platform.authenticated = false;
    platform.pendingStatus = null;
    await manager.refreshLoggedInStatus();
  });

  test('logout invalidates cached authentication even if the count is already zero', () async {
    final before = manager.authenticationRevision;
    var notifications = 0;
    void listener() => notifications++;
    manager.addListener(listener);
    addTearDown(() => manager.removeListener(listener));
    await manager.refreshLoggedInStatus(forceNotify: true);
    expect(manager.loggedInCount, 0);
    expect(manager.authenticationRevision, before + 1);
    expect(notifications, 1);
  });

  test('an in-flight login check cannot restore signed-in state after logout', () async {
    final stale = Completer<bool>();
    platform.pendingStatus = stale.future;
    final oldRequest = manager.refreshLoggedInStatus();
    platform.pendingStatus = null;
    await manager.refreshLoggedInStatus(forceNotify: true);
    final logoutRevision = manager.authenticationRevision;
    stale.complete(true);
    await oldRequest;
    expect(manager.loggedInCount, 0);
    expect(manager.authenticationRevision, logoutRevision);
  });

  test('last-account logout notifies authentication listeners without a restart', () async {
    platform.authenticated = true;
    await manager.refreshLoggedInStatus();
    expect(manager.loggedInCount, 1);
    final signedInRevision = manager.authenticationRevision;
    platform.authenticated = false;
    await manager.refreshLoggedInStatus(forceNotify: true);
    expect(manager.loggedInCount, 0);
    expect(manager.authenticationRevision, signedInRevision + 1);
  });
}
