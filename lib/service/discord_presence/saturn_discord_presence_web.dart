import 'saturn_discord_presence.dart';

class _NoopDiscordPresenceBackend implements DiscordPresenceBackend {
  @override
  bool get isConnected => false;

  @override
  Future<bool> initialize(String applicationId) async => false;

  @override
  Future<bool> setActivity(DiscordPresenceActivity activity) async => false;

  @override
  Future<void> clearActivity() async {}

  @override
  Future<void> disconnect() async {}
}

DiscordPresenceBackend createPlatformDiscordPresenceBackend() =>
    _NoopDiscordPresenceBackend();
