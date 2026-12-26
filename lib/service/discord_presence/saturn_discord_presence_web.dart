import 'saturn_discord_presence.dart';

class _NoopDiscordPresenceBackend implements DiscordPresenceBackend {
  @override
  bool get isConnected => false;

  @override
  Stream<void> get onReady => const Stream<void>.empty();

  @override
  Future<bool> initialize(String applicationId) async => false;

  @override
  Future<bool> setActivity(DiscordPresenceActivity activity) async => false;

  @override
  Future<void> clearActivity() async {}

  @override
  Future<void> disconnect() async {}

  @override
  String? pollJoinSecret() => null;
}

DiscordPresenceBackend createPlatformDiscordPresenceBackend() =>
    _NoopDiscordPresenceBackend();
