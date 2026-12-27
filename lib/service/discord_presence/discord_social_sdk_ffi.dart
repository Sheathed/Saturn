import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:logging/logging.dart';

import 'saturn_discord_presence.dart';

final class DiscordStringC extends Struct {
  external Pointer<Uint8> ptr;
  @Size()
  external int size;
}

final class DiscordOpaqueC extends Struct {
  external Pointer<Void> opaque;
}

typedef _DiscordStatusChangedNative = Void Function(
  Int32,
  Int32,
  Int32,
  Pointer<Void>,
);

typedef _DiscordRichPresenceResultNative = Void Function(
  Pointer<DiscordOpaqueC>,
  Pointer<Void>,
);

/// Direct `dart:ffi` wrapper over Discord Social SDK's `libdiscord_partner_sdk.so`
/// (`cdiscord.h` C ABI) for zero-OAuth local Android Rich Presence via the installed
/// Discord app's `IDiscordRpcService`.
class DiscordSocialSdkFfi {
  static final _log = Logger('DiscordSocialSdkFfi');
  static DiscordSocialSdkFfi? _instance;
  static bool _loadAttempted = false;
  static void Function(int status, int error, int detail)? _statusListener;
  static final Pointer<NativeFunction<_DiscordStatusChangedNative>>
  _statusCallback = Pointer.fromFunction<_DiscordStatusChangedNative>(
    _handleStatusChanged,
  );
  static final Pointer<NativeFunction<_DiscordRichPresenceResultNative>>
  _rpcResultCallback = Pointer.fromFunction<_DiscordRichPresenceResultNative>(
    _handleRichPresenceResult,
  );

  final DynamicLibrary _lib;

  late final void Function() runCallbacks;
  late final void Function(Pointer<DiscordOpaqueC>) clientInit;
  late final void Function(Pointer<DiscordOpaqueC>) clientConnect;
  late final int Function(Pointer<DiscordOpaqueC>) clientGetStatus;
  late final void Function(Pointer<DiscordOpaqueC>) clientDrop;
  late final void Function(Pointer<DiscordOpaqueC>, int) clientSetApplicationId;
  late final void Function(
    Pointer<DiscordOpaqueC>,
    Pointer<NativeFunction<_DiscordStatusChangedNative>>,
    Pointer<NativeFunction<Void Function(Pointer<Void>)>>,
    Pointer<Void>,
  ) clientSetStatusChangedCallback;
  late final bool Function(Pointer<DiscordOpaqueC>) clientResultSuccessful;
  late final int Function(Pointer<DiscordOpaqueC>) clientResultErrorCode;
  late final int Function(Pointer<DiscordOpaqueC>) clientResultStatus;
  late final void Function(Pointer<DiscordOpaqueC>) clientClearRichPresence;
  late final void Function(
    Pointer<DiscordOpaqueC>,
    Pointer<DiscordOpaqueC>,
    Pointer<NativeFunction<_DiscordRichPresenceResultNative>>,
    Pointer<Void>,
    Pointer<Void>,
  ) clientUpdateRichPresence;

  late final void Function(Pointer<DiscordOpaqueC>) activityInit;
  late final void Function(Pointer<DiscordOpaqueC>) activityDrop;
  late final void Function(Pointer<DiscordOpaqueC>, DiscordStringC)
      activitySetName;
  late final void Function(Pointer<DiscordOpaqueC>, int) activitySetType;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<Int32>)
      activitySetStatusDisplayType;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<Uint64>)
      activitySetApplicationId;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
      activitySetDetails;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
      activitySetState;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
      activitySetAssets;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
      activitySetTimestamps;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
      activitySetParty;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
      activitySetSecrets;
  late final void Function(Pointer<DiscordOpaqueC>, int)
      activitySetSupportedPlatforms;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
      activityAddButton;

  late final void Function(Pointer<DiscordOpaqueC>) partyInit;
  late final void Function(Pointer<DiscordOpaqueC>) partyDrop;
  late final void Function(Pointer<DiscordOpaqueC>, DiscordStringC) partySetId;
  late final void Function(Pointer<DiscordOpaqueC>, int) partySetCurrentSize;
  late final void Function(Pointer<DiscordOpaqueC>, int) partySetMaxSize;
  late final void Function(Pointer<DiscordOpaqueC>, int) partySetPrivacy;

  late final void Function(Pointer<DiscordOpaqueC>) secretsInit;
  late final void Function(Pointer<DiscordOpaqueC>) secretsDrop;
  late final void Function(Pointer<DiscordOpaqueC>, DiscordStringC)
      secretsSetJoin;

  late final void Function(Pointer<DiscordOpaqueC>) assetsInit;
  late final void Function(Pointer<DiscordOpaqueC>) assetsDrop;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
      assetsSetLargeImage;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
      assetsSetLargeText;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
      assetsSetSmallImage;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
      assetsSetSmallText;

  late final void Function(Pointer<DiscordOpaqueC>) timestampsInit;
  late final void Function(Pointer<DiscordOpaqueC>) timestampsDrop;
  late final void Function(Pointer<DiscordOpaqueC>, int) timestampsSetStart;
  late final void Function(Pointer<DiscordOpaqueC>, int) timestampsSetEnd;

  late final void Function(Pointer<DiscordOpaqueC>) buttonInit;
  late final void Function(Pointer<DiscordOpaqueC>) buttonDrop;
  late final void Function(Pointer<DiscordOpaqueC>, DiscordStringC)
      buttonSetLabel;
  late final void Function(Pointer<DiscordOpaqueC>, DiscordStringC)
      buttonSetUrl;

  DiscordSocialSdkFfi._(this._lib) {
    runCallbacks = _lib.lookupFunction<Void Function(), void Function()>(
      'Discord_RunCallbacks',
    );
    clientInit = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_Client_Init');
    clientConnect = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_Client_Connect');
    clientGetStatus = _lib.lookupFunction<
      Int32 Function(Pointer<DiscordOpaqueC>),
      int Function(Pointer<DiscordOpaqueC>)
    >('Discord_Client_GetStatus');
    clientDrop = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_Client_Drop');
    clientSetApplicationId = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Uint64),
      void Function(Pointer<DiscordOpaqueC>, int)
    >('Discord_Client_SetApplicationId');
    clientSetStatusChangedCallback = _lib.lookupFunction<
      Void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordStatusChangedNative>>,
        Pointer<NativeFunction<Void Function(Pointer<Void>)>>,
        Pointer<Void>,
      ),
      void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordStatusChangedNative>>,
        Pointer<NativeFunction<Void Function(Pointer<Void>)>>,
        Pointer<Void>,
      )
    >('Discord_Client_SetStatusChangedCallback');
    clientResultSuccessful = _lib.lookupFunction<
      Bool Function(Pointer<DiscordOpaqueC>),
      bool Function(Pointer<DiscordOpaqueC>)
    >('Discord_ClientResult_Successful');
    clientResultErrorCode = _lib.lookupFunction<
      Int32 Function(Pointer<DiscordOpaqueC>),
      int Function(Pointer<DiscordOpaqueC>)
    >('Discord_ClientResult_ErrorCode');
    clientResultStatus = _lib.lookupFunction<
      Int32 Function(Pointer<DiscordOpaqueC>),
      int Function(Pointer<DiscordOpaqueC>)
    >('Discord_ClientResult_Status');
    clientClearRichPresence = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_Client_ClearRichPresence');
    clientUpdateRichPresence = _lib.lookupFunction<
      Void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordRichPresenceResultNative>>,
        Pointer<Void>,
        Pointer<Void>,
      ),
      void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordRichPresenceResultNative>>,
        Pointer<Void>,
        Pointer<Void>,
      )
    >('Discord_Client_UpdateRichPresence');

    activityInit = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_Activity_Init');
    activityDrop = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_Activity_Drop');
    activitySetName = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, DiscordStringC),
      void Function(Pointer<DiscordOpaqueC>, DiscordStringC)
    >('Discord_Activity_SetName');
    activitySetType = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Int32),
      void Function(Pointer<DiscordOpaqueC>, int)
    >('Discord_Activity_SetType');
    activitySetStatusDisplayType = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<Int32>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<Int32>)
    >('Discord_Activity_SetStatusDisplayType');
    activitySetApplicationId = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<Uint64>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<Uint64>)
    >('Discord_Activity_SetApplicationId');
    activitySetDetails = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
    >('Discord_Activity_SetDetails');
    activitySetState = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
    >('Discord_Activity_SetState');
    activitySetAssets = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
    >('Discord_Activity_SetAssets');
    activitySetTimestamps = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
    >('Discord_Activity_SetTimestamps');
    activitySetParty = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
    >('Discord_Activity_SetParty');
    activitySetSecrets = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
    >('Discord_Activity_SetSecrets');
    activitySetSupportedPlatforms = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Uint32),
      void Function(Pointer<DiscordOpaqueC>, int)
    >('Discord_Activity_SetSupportedPlatforms');
    activityAddButton = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
    >('Discord_Activity_AddButton');

    partyInit = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivityParty_Init');
    partyDrop = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivityParty_Drop');
    partySetId = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, DiscordStringC),
      void Function(Pointer<DiscordOpaqueC>, DiscordStringC)
    >('Discord_ActivityParty_SetId');
    partySetCurrentSize = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Int32),
      void Function(Pointer<DiscordOpaqueC>, int)
    >('Discord_ActivityParty_SetCurrentSize');
    partySetMaxSize = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Int32),
      void Function(Pointer<DiscordOpaqueC>, int)
    >('Discord_ActivityParty_SetMaxSize');
    partySetPrivacy = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Int32),
      void Function(Pointer<DiscordOpaqueC>, int)
    >('Discord_ActivityParty_SetPrivacy');

    secretsInit = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivitySecrets_Init');
    secretsDrop = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivitySecrets_Drop');
    secretsSetJoin = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, DiscordStringC),
      void Function(Pointer<DiscordOpaqueC>, DiscordStringC)
    >('Discord_ActivitySecrets_SetJoin');

    assetsInit = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivityAssets_Init');
    assetsDrop = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivityAssets_Drop');
    assetsSetLargeImage = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
    >('Discord_ActivityAssets_SetLargeImage');
    assetsSetLargeText = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
    >('Discord_ActivityAssets_SetLargeText');
    assetsSetSmallImage = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
    >('Discord_ActivityAssets_SetSmallImage');
    assetsSetSmallText = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
    >('Discord_ActivityAssets_SetSmallText');

    timestampsInit = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivityTimestamps_Init');
    timestampsDrop = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivityTimestamps_Drop');
    timestampsSetStart = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Uint64),
      void Function(Pointer<DiscordOpaqueC>, int)
    >('Discord_ActivityTimestamps_SetStart');
    timestampsSetEnd = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Uint64),
      void Function(Pointer<DiscordOpaqueC>, int)
    >('Discord_ActivityTimestamps_SetEnd');

    buttonInit = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivityButton_Init');
    buttonDrop = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivityButton_Drop');
    buttonSetLabel = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, DiscordStringC),
      void Function(Pointer<DiscordOpaqueC>, DiscordStringC)
    >('Discord_ActivityButton_SetLabel');
    buttonSetUrl = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, DiscordStringC),
      void Function(Pointer<DiscordOpaqueC>, DiscordStringC)
    >('Discord_ActivityButton_SetUrl');
  }

  static DiscordSocialSdkFfi? tryLoad() {
    if (_instance != null) return _instance;
    if (_loadAttempted) return null;
    _loadAttempted = true;
    if (!Platform.isAndroid) return null;

    for (final loader in [
      () => DynamicLibrary.open('libdiscord_partner_sdk.so'),
      () => DynamicLibrary.process(),
    ]) {
      try {
        final lib = loader();
        _instance = DiscordSocialSdkFfi._(lib);
        return _instance;
      } catch (e) {
        _log.fine('DiscordSocialSdkFfi loader attempt failed: $e');
      }
    }
    return null;
  }

  void monitorClient(
    Pointer<DiscordOpaqueC> client,
    void Function(int status, int error, int detail) onStatusChanged,
  ) {
    _statusListener = onStatusChanged;
    clientSetStatusChangedCallback(
      client,
      _statusCallback,
      Pointer.fromAddress(0),
      Pointer.fromAddress(0),
    );
  }

  static void clearStatusListener() => _statusListener = null;

  static void _handleStatusChanged(
    int status,
    int error,
    int detail,
    Pointer<Void> userData,
  ) {
    _statusListener?.call(status, error, detail);
  }

  static void _handleRichPresenceResult(
    Pointer<DiscordOpaqueC> result,
    Pointer<Void> userData,
  ) {
    final sdk = _instance;
    if (sdk == null || result == nullptr) return;
    try {
      final ok = sdk.clientResultSuccessful(result);
      final code = sdk.clientResultErrorCode(result);
      final status = sdk.clientResultStatus(result);
      if (!ok) {
        _log.warning(
          'Discord Social SDK UpdateRichPresence failed: errorCode=$code status=$status',
        );
      } else {
        _log.fine('Discord Social SDK UpdateRichPresence ok');
      }
    } catch (e) {
      _log.fine('Discord Social SDK UpdateRichPresence callback error: $e');
    }
  }

  /// Helper to allocate a `DiscordStringC` (UTF-8 bytes + length) in [arena].
  static Pointer<DiscordStringC> allocString(Arena arena, String value) {
    final bytes = utf8.encode(value);
    final buf = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
    if (bytes.isNotEmpty) {
      buf.asTypedList(bytes.length).setAll(0, bytes);
    }
    final str = arena<DiscordStringC>();
    str.ref.ptr = buf;
    str.ref.size = bytes.length;
    return str;
  }

  /// Sends a [DiscordPresenceActivity] to the local Discord app via `client`.
  void updateActivity(
    Pointer<DiscordOpaqueC> client,
    int applicationId,
    DiscordPresenceActivity activity,
  ) {
    using((arena) {
      final act = arena<DiscordOpaqueC>();
      activityInit(act);
      try {
        final appIdPtr = arena<Uint64>();
        appIdPtr.value = applicationId;
        activitySetApplicationId(act, appIdPtr);

        final actType = switch (activity.activityType) {
          DiscordActivityType.playing => 0,
          DiscordActivityType.streaming => 1,
          DiscordActivityType.listening => 2,
          DiscordActivityType.watching => 3,
          DiscordActivityType.competing => 5,
        };
        activitySetType(act, actType);

        // Discord Social SDK defaults an unset activity name to "Game" — always
        // supply a real name ("Saturn" or the user's custom template).
        final effectiveName =
            (activity.name != null && activity.name!.isNotEmpty)
                ? activity.name!
                : 'Saturn';
        activitySetName(act, allocString(arena, effectiveName).ref);

        final sdt = arena<Int32>();
        sdt.value = activity.statusDisplayType.index;
        activitySetStatusDisplayType(act, sdt);

        if (activity.details != null && activity.details!.isNotEmpty) {
          activitySetDetails(act, allocString(arena, activity.details!));
        }
        if (activity.state != null && activity.state!.isNotEmpty) {
          activitySetState(act, allocString(arena, activity.state!));
        }

        final a = activity.assets;
        if (a != null) {
          final assets = arena<DiscordOpaqueC>();
          assetsInit(assets);
          try {
            if (a.largeImage != null && a.largeImage!.isNotEmpty) {
              assetsSetLargeImage(assets, allocString(arena, a.largeImage!));
            }
            if (a.largeText != null && a.largeText!.isNotEmpty) {
              assetsSetLargeText(assets, allocString(arena, a.largeText!));
            }
            if (a.smallImage != null && a.smallImage!.isNotEmpty) {
              assetsSetSmallImage(assets, allocString(arena, a.smallImage!));
            }
            if (a.smallText != null && a.smallText!.isNotEmpty) {
              assetsSetSmallText(assets, allocString(arena, a.smallText!));
            }
            activitySetAssets(act, assets);
          } finally {
            assetsDrop(assets);
          }
        }

        final ts = activity.timestamps;
        if (ts != null && (ts.start != null || ts.end != null)) {
          final timestamps = arena<DiscordOpaqueC>();
          timestampsInit(timestamps);
          try {
            if (ts.start != null) {
              final sec =
                  ts.start! > 100000000000 ? ts.start! ~/ 1000 : ts.start!;
              timestampsSetStart(timestamps, sec);
            }
            if (ts.end != null) {
              final sec = ts.end! > 100000000000 ? ts.end! ~/ 1000 : ts.end!;
              timestampsSetEnd(timestamps, sec);
            }
            activitySetTimestamps(act, timestamps);
          } finally {
            timestampsDrop(timestamps);
          }
        }

        final p = activity.party;
        if (p != null) {
          final party = arena<DiscordOpaqueC>();
          partyInit(party);
          try {
            partySetId(party, allocString(arena, p.id).ref);
            final safeCurrent = p.currentSize < 1 ? 1 : p.currentSize;
            final effectiveMax = p.maxSize > 0
                ? (p.maxSize < safeCurrent ? safeCurrent : p.maxSize)
                : (safeCurrent < 99 ? 99 : safeCurrent + 1);
            partySetCurrentSize(party, safeCurrent);
            partySetMaxSize(party, effectiveMax);
            partySetPrivacy(party, p.isPublic ? 1 : 0);
            activitySetParty(act, party);
          } finally {
            partyDrop(party);
          }
        }

        final sec = activity.secrets;
        final hasJoinSecret =
            sec != null && sec.join != null && sec.join!.isNotEmpty;
        if (hasJoinSecret) {
          final secrets = arena<DiscordOpaqueC>();
          secretsInit(secrets);
          try {
            secretsSetJoin(secrets, allocString(arena, sec.join!).ref);
            activitySetSecrets(act, secrets);
          } finally {
            secretsDrop(secrets);
          }
          // Desktop (1) | Android (16) so desktop and Android friends can join.
          activitySetSupportedPlatforms(act, 1 | 16);
        }

        final btns = activity.buttons;
        if (btns != null && !hasJoinSecret) {
          for (final b in btns.take(2)) {
            final btn = arena<DiscordOpaqueC>();
            buttonInit(btn);
            try {
              buttonSetLabel(btn, allocString(arena, b.label).ref);
              buttonSetUrl(btn, allocString(arena, b.url).ref);
              activityAddButton(act, btn);
            } finally {
              buttonDrop(btn);
            }
          }
        }

        clientUpdateRichPresence(
          client,
          act,
          _rpcResultCallback,
          nullptr,
          nullptr,
        );
        runCallbacks();
      } finally {
        activityDrop(act);
      }
    });
  }
}
