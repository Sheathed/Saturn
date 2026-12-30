import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:logging/logging.dart';

import '../../settings.dart';
import '../../utils/desktop_window_state.dart';
import '../audio_engine/saturn_audio_core_ffi.dart';
import 'discord_social_sdk_ffi.dart';
import 'saturn_discord_presence.dart';

/// Desktop backend talking directly to `discord-ipc-0..9` via native Rust (`saturn_audio_core`).
class DesktopRustDiscordBackend extends DiscordPresenceBackend {
  String? _appId;

  SaturnAudioCoreFfi? get _ffi => SaturnAudioCoreFfi.tryLoad();

  @override
  bool get isConnected => _ffi?.discordIsConnected() == 1;

  @override
  Stream<void> get onReady => const Stream<void>.empty();

  @override
  Future<bool> initialize(String applicationId) async {
    _appId = applicationId;
    final ffi = _ffi;
    if (ffi == null) return false;
    final ptr = applicationId.toNativeUtf8();
    try {
      return ffi.discordConnect(ptr) == 1;
    } finally {
      calloc.free(ptr);
    }
  }

  @override
  Future<bool> setActivity(DiscordPresenceActivity activity) async {
    final ffi = _ffi;
    if (ffi == null) return false;
    if (!isConnected && _appId != null) {
      await initialize(_appId!);
    }
    final payload = jsonEncode(activity.toJson()).toNativeUtf8();
    try {
      return ffi.discordSetActivity(payload) == 1;
    } finally {
      calloc.free(payload);
    }
  }

  @override
  Future<void> clearActivity() async {
    _ffi?.discordClearActivity();
  }

  @override
  Future<void> disconnect() async {
    _ffi?.discordDisconnect();
  }

  @override
  String? pollJoinSecret() {
    final poll = _ffi?.discordPollJoinSecret;
    if (poll == null) return null;
    const maxLen = 512;
    final buf = calloc<Uint8>(maxLen);
    try {
      final written = poll(buf.cast<Utf8>(), maxLen);
      if (written <= 0) return null;
      return buf.cast<Utf8>().toDartString(length: written);
    } finally {
      calloc.free(buf);
    }
  }

  @override
  DiscordJoinRequest? pollJoinRequest() {
    final poll = _ffi?.discordPollJoinRequest;
    if (poll == null) return null;
    const maxLen = 1024;
    final buf = calloc<Uint8>(maxLen);
    try {
      final written = poll(buf.cast<Utf8>(), maxLen);
      if (written <= 0) return null;
      final raw = buf.cast<Utf8>().toDartString(length: written);
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return DiscordJoinRequest.fromJson(Map<String, dynamic>.from(decoded));
      }
      return null;
    } catch (_) {
      return null;
    } finally {
      calloc.free(buf);
    }
  }

  @override
  Future<void> acceptJoinRequest(String userId) async {
    final fn = _ffi?.discordSendJoinInvite;
    if (fn == null || userId.isEmpty) return;
    final ptr = userId.toNativeUtf8();
    try {
      fn(ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  @override
  Future<void> declineJoinRequest(String userId) async {
    final fn = _ffi?.discordCloseJoinRequest;
    if (fn == null || userId.isEmpty) return;
    final ptr = userId.toNativeUtf8();
    try {
      fn(ptr);
    } finally {
      calloc.free(ptr);
    }
  }
}

/// Mobile backend (Android & iOS) using Discord Social SDK (`cdiscord.h` FFI).
///
/// - On Android, zero-OAuth local Rich Presence works out of the box via the
///   installed Discord app's `IDiscordRpcService`.
/// - On both Android and iOS, optional Discord OAuth (PKCE) enables full
///   authenticated Rich Presence, Activity Join callbacks, and Ask-to-Join
///   request notifications/dialogs.
class MobileDiscordSocialBackend extends DiscordPresenceBackend {
  static final _log = Logger('MobileDiscordSocialBackend');

  final StreamController<void> _readyController =
      StreamController<void>.broadcast();
  final Queue<String> _joinSecrets = Queue<String>();
  final Queue<DiscordJoinRequest> _joinRequests = Queue<DiscordJoinRequest>();
  final Map<String, Pointer<DiscordOpaqueC>> _pendingInvites = {};

  DiscordSocialSdkFfi? _sdk;
  Pointer<DiscordOpaqueC>? _client;
  int _applicationId = 0;
  Timer? _callbackTimer;
  bool _initialized = false;
  bool _hasActivePresence = false;
  bool _oauthInFlight = false;
  bool _oauthConnected = false;
  Completer<void>? _readyWaiter;

  @override
  bool get supportsOAuth =>
      (Platform.isAndroid || Platform.isIOS) &&
      DiscordSocialSdkFfi.tryLoad() != null;

  @override
  bool get isOAuthAuthenticated =>
      _oauthConnected ||
      (settings.discordOAuthAccessToken?.isNotEmpty == true) ||
      (settings.discordOAuthRefreshToken?.isNotEmpty == true);

  @override
  String? get oAuthUsername => settings.discordOAuthUsername;

  @override
  bool get isConnected {
    if (!_initialized || _client == null) return false;
    // Android supports zero-OAuth local RPC; iOS requires OAuth session.
    if (Platform.isIOS) return _oauthConnected;
    return true;
  }

  @override
  Stream<void> get onReady => _readyController.stream;

  @override
  String? pollJoinSecret() =>
      _joinSecrets.isEmpty ? null : _joinSecrets.removeFirst();

  @override
  DiscordJoinRequest? pollJoinRequest() =>
      _joinRequests.isEmpty ? null : _joinRequests.removeFirst();

  @override
  Future<void> acceptJoinRequest(String userId) async {
    final sdk = _sdk;
    final client = _client;
    final invite = _pendingInvites.remove(userId);
    if (invite == null) return;
    try {
      if (sdk != null && client != null && _oauthConnected) {
        sdk.sendJoinRequestReply(client, invite);
      }
    } finally {
      try {
        sdk?.inviteDrop(invite);
      } catch (_) {}
      calloc.free(invite);
    }
  }

  @override
  Future<void> declineJoinRequest(String userId) async {
    final invite = _pendingInvites.remove(userId);
    if (invite == null) return;
    try {
      _sdk?.inviteDrop(invite);
    } catch (_) {}
    calloc.free(invite);
  }

  void _clearPendingInvites() {
    final sdk = _sdk;
    for (final invite in _pendingInvites.values) {
      try {
        sdk?.inviteDrop(invite);
      } catch (_) {}
      calloc.free(invite);
    }
    _pendingInvites.clear();
  }

  @override
  Future<bool> initialize(String applicationId) async {
    if (Platform.isAndroid) {
      // During headless background boots (e.g. Android Media Resumption or
      // Android Auto before MainActivity.onCreate runs), DiscordSocialSdkInit
      // has no engine Activity/Context yet and calling native Client_Init +
      // connect crashes DiscordRpcClient.resolveServiceIntent() with a fatal
      // NPE on the Android main thread.
      try {
        final ready = await const MethodChannel(
          's.s.saturn/discord_social',
        ).invokeMethod<bool>('hasSdkContext');
        if (ready != true) {
          _log.fine(
            'Deferring Discord Social SDK init until MainActivity attaches context',
          );
          return false;
        }
      } catch (_) {
        return false;
      }
    }
    final sdk = DiscordSocialSdkFfi.tryLoad();
    if (sdk == null) {
      _log.fine('Discord Social SDK native library not bundled');
      return false;
    }
    final appIdInt = int.tryParse(applicationId);
    if (appIdInt == null || appIdInt <= 0) return false;
    if (_client != null && _sdk == sdk && _applicationId == appIdInt) {
      if (!_oauthConnected &&
          ((settings.discordOAuthAccessToken?.isNotEmpty == true) ||
              (settings.discordOAuthRefreshToken?.isNotEmpty == true))) {
        unawaited(_restoreSavedOAuthSession());
      }
      return isConnected;
    }
    if (_client != null) _dropClient(clearActivity: true);

    try {
      final client = calloc<DiscordOpaqueC>();
      try {
        sdk.clientInit(client);
        sdk.clientSetApplicationId(client, appIdInt);
        sdk.monitorClient(client, _onClientStatusChanged);
        sdk.registerJoinCallbacks(
          client,
          onActivityJoin: _onActivityJoin,
          onInviteCreated: _onActivityInviteCreated,
        );

        _sdk = sdk;
        _client = client;
        _applicationId = appIdInt;
        _initialized = true;
        DesktopWindowState.instance.renderingActive.removeListener(
          _rescheduleCallbackTimer,
        );
        DesktopWindowState.instance.renderingActive.addListener(
          _rescheduleCallbackTimer,
        );
        _rescheduleCallbackTimer();
        sdk.runCallbacks();

        if ((settings.discordOAuthAccessToken?.isNotEmpty == true) ||
            (settings.discordOAuthRefreshToken?.isNotEmpty == true)) {
          unawaited(_restoreSavedOAuthSession());
        }

        _log.info(
          'Mobile Discord Social SDK initialized (appId=$appIdInt, platform=${Platform.operatingSystem})',
        );
        return isConnected;
      } catch (_) {
        sdk.clientDrop(client);
        calloc.free(client);
        rethrow;
      }
    } catch (e) {
      _log.warning('Mobile Discord Social SDK init failed: $e');
      _dropClient(clearActivity: false);
      return false;
    }
  }

  void _onClientStatusChanged(int status, int error, int detail) {
    // Discord_Client_Status_Ready == 3
    if (status == 3) {
      _oauthConnected = true;
      final sdk = _sdk;
      final client = _client;
      if (sdk != null && client != null) {
        final name = sdk.getCurrentUserDisplayName(client);
        if (name != null &&
            name.isNotEmpty &&
            name != settings.discordOAuthUsername) {
          settings.discordOAuthUsername = name;
          unawaited(settings.save());
        }
      }
      _readyWaiter?.complete();
      _readyWaiter = null;
      _readyController.add(null);
      _rescheduleCallbackTimer();
    } else if (status == 0) {
      // Disconnected
      _oauthConnected = false;
      _rescheduleCallbackTimer();
    }
  }

  void _onActivityJoin(String joinSecret) {
    if (_joinSecrets.length < 16) {
      _joinSecrets.addLast(joinSecret);
    }
  }

  void _onActivityInviteCreated(Pointer<DiscordOpaqueC> invitePtr) {
    final sdk = _sdk;
    final client = _client;
    if (sdk == null || client == null) return;
    try {
      if (!sdk.inviteIsValid(invitePtr)) return;
      // Discord_ActivityActionTypes_JoinRequest == 5
      if (sdk.inviteType(invitePtr) != 5) return;
      final senderId = sdk.inviteSenderId(invitePtr);
      if (senderId == 0) return;
      final senderKey = senderId.toString();

      final old = _pendingInvites.remove(senderKey);
      if (old != null) {
        try {
          sdk.inviteDrop(old);
        } catch (_) {}
        calloc.free(old);
      }
      final cloned = calloc<DiscordOpaqueC>();
      sdk.inviteClone(cloned, invitePtr);
      _pendingInvites[senderKey] = cloned;

      final req = sdk.lookupUserAsJoinRequest(client, senderId);
      if (req != null && _joinRequests.length < 16) {
        _joinRequests.addLast(req);
      }
    } catch (e) {
      _log.fine('Failed handling Discord ActivityInviteCreated: $e');
    }
  }

  Future<void> _restoreSavedOAuthSession() async {
    if (_oauthInFlight) return;
    final sdk = _sdk;
    final client = _client;
    if (sdk == null || client == null || _applicationId <= 0) return;

    var accessToken = settings.discordOAuthAccessToken ?? '';
    final refreshToken = settings.discordOAuthRefreshToken ?? '';
    final expiresAt = settings.discordOAuthExpiresAtMs ?? 0;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final needsRefresh =
        accessToken.isEmpty ||
        (expiresAt > 0 && nowMs >= expiresAt - 5 * 60 * 1000);

    _oauthInFlight = true;
    _rescheduleCallbackTimer();
    try {
      if (needsRefresh && refreshToken.isNotEmpty) {
        final refreshed = await sdk.refreshToken(
          client,
          _applicationId,
          refreshToken,
        );
        if (refreshed.ok && refreshed.accessToken.isNotEmpty) {
          accessToken = refreshed.accessToken;
          settings.discordOAuthAccessToken = refreshed.accessToken;
          if (refreshed.refreshToken.isNotEmpty) {
            settings.discordOAuthRefreshToken = refreshed.refreshToken;
          }
          if (refreshed.expiresIn > 0) {
            settings.discordOAuthExpiresAtMs =
                DateTime.now().millisecondsSinceEpoch +
                refreshed.expiresIn * 1000;
          }
          await settings.save();
        } else {
          _log.warning('Discord OAuth refresh failed: ${refreshed.error}');
          return;
        }
      }
      if (accessToken.isEmpty) return;
      final updated = await sdk.updateToken(client, 1, accessToken);
      if (updated) {
        sdk.clientConnect(client);
        sdk.runCallbacks();
      }
    } catch (e) {
      _log.warning('Restoring Discord OAuth session failed: $e');
    } finally {
      _oauthInFlight = false;
      _rescheduleCallbackTimer();
    }
  }

  @override
  Future<String?> signInWithDiscord(String applicationId) async {
    if (_oauthInFlight) return 'Discord sign-in already in progress';
    if (!_initialized || _client == null) {
      await initialize(applicationId);
    }
    final sdk = _sdk;
    final client = _client;
    if (sdk == null || client == null || _applicationId <= 0) {
      return 'Discord Social SDK is not bundled in this build';
    }

    _oauthInFlight = true;
    _rescheduleCallbackTimer();
    try {
      final tokenRes = await sdk.authorizeAndGetToken(client, _applicationId);
      if (!tokenRes.ok || tokenRes.accessToken.isEmpty) {
        return tokenRes.error ?? 'Discord authorization failed';
      }

      settings.discordOAuthAccessToken = tokenRes.accessToken;
      if (tokenRes.refreshToken.isNotEmpty) {
        settings.discordOAuthRefreshToken = tokenRes.refreshToken;
      }
      if (tokenRes.expiresIn > 0) {
        settings.discordOAuthExpiresAtMs =
            DateTime.now().millisecondsSinceEpoch + tokenRes.expiresIn * 1000;
      }
      await settings.save();

      final updated = await sdk.updateToken(
        client,
        tokenRes.tokenType,
        tokenRes.accessToken,
      );
      if (!updated) {
        return 'Failed to apply Discord access token';
      }

      final waiter = Completer<void>();
      _readyWaiter = waiter;
      sdk.clientConnect(client);
      sdk.runCallbacks();
      try {
        await waiter.future.timeout(const Duration(seconds: 12));
      } on TimeoutException {
        _readyWaiter = null;
      }
      return null;
    } catch (e) {
      return 'Discord sign-in failed: $e';
    } finally {
      _oauthInFlight = false;
      _rescheduleCallbackTimer();
    }
  }

  @override
  Future<void> signOutOfDiscord() async {
    final sdk = _sdk;
    final client = _client;
    final token = settings.discordOAuthAccessToken;

    _oauthConnected = false;
    _clearPendingInvites();
    settings.discordOAuthAccessToken = null;
    settings.discordOAuthRefreshToken = null;
    settings.discordOAuthExpiresAtMs = null;
    settings.discordOAuthUsername = null;
    await settings.save();

    if (sdk != null && client != null) {
      try {
        sdk.clientDisconnect(client);
        if (token != null && token.isNotEmpty && _applicationId > 0) {
          await sdk.revokeToken(client, _applicationId, token);
        }
        sdk.runCallbacks();
      } catch (e) {
        _log.fine('Discord sign-out cleanup failed: $e');
      }
    }
    _rescheduleCallbackTimer();
  }

  void _dropClient({required bool clearActivity}) {
    final sdk = _sdk;
    final client = _client;
    _clearPendingInvites();
    _client = null;
    _initialized = false;
    _oauthConnected = false;
    _hasActivePresence = false;
    DiscordSocialSdkFfi.clearListeners();
    if (sdk != null && client != null) {
      try {
        if (clearActivity) sdk.clientClearRichPresence(client);
        sdk.clientDisconnect(client);
        sdk.runCallbacks();
        sdk.clientDrop(client);
      } catch (error) {
        _log.fine('Discord Social SDK client cleanup failed: $error');
      }
      calloc.free(client);
    }
  }

  void _rescheduleCallbackTimer() {
    _callbackTimer?.cancel();
    _callbackTimer = null;
    if (_client == null || _sdk == null) return;
    final visible = DesktopWindowState.instance.isRenderingActive;
    // When backgrounded with no active presence and no OAuth session/flow,
    // stop pumping completely (0% CPU).
    if (!visible && !_hasActivePresence && !_oauthConnected && !_oauthInFlight) {
      return;
    }
    final interval = _oauthInFlight
        ? const Duration(milliseconds: 250)
        : (visible ? const Duration(seconds: 1) : const Duration(seconds: 2));
    _callbackTimer = Timer.periodic(interval, (_) {
      try {
        _sdk?.runCallbacks();
      } catch (_) {}
    });
  }

  @override
  Future<bool> setActivity(DiscordPresenceActivity activity) async {
    final sdk = _sdk;
    final client = _client;
    if (!isConnected || sdk == null || client == null) return false;
    try {
      final wasActive = _hasActivePresence;
      _hasActivePresence = true;
      if (!wasActive) _rescheduleCallbackTimer();
      sdk.updateActivity(client, _applicationId, activity);
      sdk.runCallbacks();
      return true;
    } catch (e) {
      _log.warning('Mobile Discord Social SDK setActivity failed: $e');
      return false;
    }
  }

  @override
  Future<void> clearActivity() async {
    _hasActivePresence = false;
    _rescheduleCallbackTimer();
    final sdk = _sdk;
    final client = _client;
    if (sdk == null || client == null) return;
    try {
      sdk.clientClearRichPresence(client);
      sdk.runCallbacks();
    } catch (_) {}
  }

  @override
  Future<void> disconnect() async {
    DesktopWindowState.instance.renderingActive.removeListener(
      _rescheduleCallbackTimer,
    );
    _callbackTimer?.cancel();
    _callbackTimer = null;
    _dropClient(clearActivity: true);
  }
}

DiscordPresenceBackend createPlatformDiscordPresenceBackend() {
  if (Platform.isAndroid || Platform.isIOS) {
    return MobileDiscordSocialBackend();
  }
  return DesktopRustDiscordBackend();
}
