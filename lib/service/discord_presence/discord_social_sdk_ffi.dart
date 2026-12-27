import 'dart:async';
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

typedef _DiscordClientResultCbNative = Void Function(
  Pointer<DiscordOpaqueC>,
  Pointer<Void>,
);

typedef _DiscordAuthorizeCbNative = Void Function(
  Pointer<DiscordOpaqueC>,
  DiscordStringC,
  DiscordStringC,
  Pointer<Void>,
);

typedef _DiscordTokenExchangeCbNative = Void Function(
  Pointer<DiscordOpaqueC>,
  DiscordStringC,
  DiscordStringC,
  Int32,
  Int32,
  DiscordStringC,
  Pointer<Void>,
);

typedef _DiscordActivityJoinCbNative = Void Function(
  DiscordStringC,
  Pointer<Void>,
);

typedef _DiscordActivityInviteCbNative = Void Function(
  Pointer<DiscordOpaqueC>,
  Pointer<Void>,
);

/// Result of a Discord Social SDK OAuth token exchange or refresh.
class DiscordOAuthTokenResult {
  final bool ok;
  final String accessToken;
  final String refreshToken;
  final int tokenType;
  final int expiresIn;
  final String scopes;
  final String? error;

  const DiscordOAuthTokenResult({
    required this.ok,
    this.accessToken = '',
    this.refreshToken = '',
    this.tokenType = 1,
    this.expiresIn = 0,
    this.scopes = '',
    this.error,
  });
}

/// Result of `Discord_Client_Authorize`.
class DiscordAuthCodeResult {
  final bool ok;
  final String code;
  final String redirectUri;
  final String? error;

  const DiscordAuthCodeResult({
    required this.ok,
    this.code = '',
    this.redirectUri = '',
    this.error,
  });
}

/// Direct `dart:ffi` wrapper over Discord Social SDK's C ABI (`cdiscord.h`)
/// supporting both Android (`libdiscord_partner_sdk.so`) and iOS
/// (`discord_partner_sdk.framework/discord_partner_sdk`), with zero-OAuth local
/// RPC (Android) and optional PKCE OAuth (Android & iOS) for full Rich Presence,
/// Activity Join, and Ask-to-Join request callbacks.
class DiscordSocialSdkFfi {
  static final _log = Logger('DiscordSocialSdkFfi');
  static DiscordSocialSdkFfi? _instance;
  static bool _loadAttempted = false;

  static void Function(int status, int error, int detail)? _statusListener;
  static void Function(String joinSecret)? _activityJoinListener;
  static void Function(Pointer<DiscordOpaqueC> invite)? _activityInviteListener;
  static Completer<DiscordAuthCodeResult>? _pendingAuth;
  static Completer<DiscordOAuthTokenResult>? _pendingTokenExchange;
  static Completer<bool>? _pendingUpdateToken;
  static Completer<bool>? _pendingRevokeToken;

  static final Pointer<NativeFunction<_DiscordStatusChangedNative>>
  _statusCallback = Pointer.fromFunction<_DiscordStatusChangedNative>(
    _handleStatusChanged,
  );
  static final Pointer<NativeFunction<_DiscordClientResultCbNative>>
  _rpcResultCallback = Pointer.fromFunction<_DiscordClientResultCbNative>(
    _handleRichPresenceResult,
  );
  static final Pointer<NativeFunction<_DiscordAuthorizeCbNative>>
  _authorizeCallback = Pointer.fromFunction<_DiscordAuthorizeCbNative>(
    _handleAuthorizeResult,
  );
  static final Pointer<NativeFunction<_DiscordTokenExchangeCbNative>>
  _tokenExchangeCallback = Pointer.fromFunction<_DiscordTokenExchangeCbNative>(
    _handleTokenExchangeResult,
  );
  static final Pointer<NativeFunction<_DiscordClientResultCbNative>>
  _updateTokenCallback = Pointer.fromFunction<_DiscordClientResultCbNative>(
    _handleUpdateTokenResult,
  );
  static final Pointer<NativeFunction<_DiscordClientResultCbNative>>
  _revokeTokenCallback = Pointer.fromFunction<_DiscordClientResultCbNative>(
    _handleRevokeTokenResult,
  );
  static final Pointer<NativeFunction<_DiscordClientResultCbNative>>
  _inviteReplyCallback = Pointer.fromFunction<_DiscordClientResultCbNative>(
    _handleInviteReplyResult,
  );
  static final Pointer<NativeFunction<_DiscordActivityJoinCbNative>>
  _activityJoinCallback = Pointer.fromFunction<_DiscordActivityJoinCbNative>(
    _handleActivityJoin,
  );
  static final Pointer<NativeFunction<_DiscordActivityInviteCbNative>>
  _activityInviteCallback = Pointer.fromFunction<_DiscordActivityInviteCbNative>(
    _handleActivityInviteCreated,
  );

  final DynamicLibrary _lib;

  late final void Function(Pointer<Void>) discordFree;
  late final void Function() runCallbacks;
  late final void Function(Pointer<DiscordOpaqueC>) clientInit;
  late final void Function(Pointer<DiscordOpaqueC>) clientConnect;
  late final void Function(Pointer<DiscordOpaqueC>) clientDisconnect;
  late final int Function(Pointer<DiscordOpaqueC>) clientGetStatus;
  late final bool Function(Pointer<DiscordOpaqueC>) clientIsAuthenticated;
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
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
      clientResultError;
  late final void Function(Pointer<DiscordOpaqueC>) clientClearRichPresence;
  late final void Function(
    Pointer<DiscordOpaqueC>,
    Pointer<DiscordOpaqueC>,
    Pointer<NativeFunction<_DiscordClientResultCbNative>>,
    Pointer<Void>,
    Pointer<Void>,
  ) clientUpdateRichPresence;

  // OAuth / PKCE
  late final void Function(Pointer<DiscordStringC>)
      clientGetDefaultPresenceScopes;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
      clientCreateAuthorizationCodeVerifier;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
      verifierChallenge;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
      verifierVerifier;
  late final void Function(Pointer<DiscordOpaqueC>) verifierDrop;
  late final void Function(Pointer<DiscordOpaqueC>) challengeDrop;
  late final void Function(Pointer<DiscordOpaqueC>) authArgsInit;
  late final void Function(Pointer<DiscordOpaqueC>) authArgsDrop;
  late final void Function(Pointer<DiscordOpaqueC>, int) authArgsSetClientId;
  late final void Function(Pointer<DiscordOpaqueC>, DiscordStringC)
      authArgsSetScopes;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
      authArgsSetCodeChallenge;
  late final void Function(
    Pointer<DiscordOpaqueC>,
    Pointer<DiscordOpaqueC>,
    Pointer<NativeFunction<_DiscordAuthorizeCbNative>>,
    Pointer<Void>,
    Pointer<Void>,
  ) clientAuthorize;
  late final void Function(
    Pointer<DiscordOpaqueC>,
    int,
    DiscordStringC,
    DiscordStringC,
    DiscordStringC,
    Pointer<NativeFunction<_DiscordTokenExchangeCbNative>>,
    Pointer<Void>,
    Pointer<Void>,
  ) clientGetToken;
  late final void Function(
    Pointer<DiscordOpaqueC>,
    int,
    DiscordStringC,
    Pointer<NativeFunction<_DiscordTokenExchangeCbNative>>,
    Pointer<Void>,
    Pointer<Void>,
  ) clientRefreshToken;
  late final void Function(
    Pointer<DiscordOpaqueC>,
    int,
    DiscordStringC,
    Pointer<NativeFunction<_DiscordClientResultCbNative>>,
    Pointer<Void>,
    Pointer<Void>,
  ) clientUpdateToken;
  late final void Function(
    Pointer<DiscordOpaqueC>,
    int,
    DiscordStringC,
    Pointer<NativeFunction<_DiscordClientResultCbNative>>,
    Pointer<Void>,
    Pointer<Void>,
  ) clientRevokeToken;

  // Activity Join & Invite callbacks / User lookup
  late final void Function(
    Pointer<DiscordOpaqueC>,
    Pointer<NativeFunction<_DiscordActivityJoinCbNative>>,
    Pointer<Void>,
    Pointer<Void>,
  ) clientSetActivityJoinCallback;
  late final void Function(
    Pointer<DiscordOpaqueC>,
    Pointer<NativeFunction<_DiscordActivityInviteCbNative>>,
    Pointer<Void>,
    Pointer<Void>,
  ) clientSetActivityInviteCreatedCallback;
  late final void Function(
    Pointer<DiscordOpaqueC>,
    Pointer<DiscordOpaqueC>,
    Pointer<NativeFunction<_DiscordClientResultCbNative>>,
    Pointer<Void>,
    Pointer<Void>,
  ) clientSendActivityJoinRequestReply;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
      inviteClone;
  late final void Function(Pointer<DiscordOpaqueC>) inviteDrop;
  late final int Function(Pointer<DiscordOpaqueC>) inviteSenderId;
  late final int Function(Pointer<DiscordOpaqueC>) inviteType;
  late final bool Function(Pointer<DiscordOpaqueC>) inviteIsValid;

  late final bool Function(
    Pointer<DiscordOpaqueC>,
    int,
    Pointer<DiscordOpaqueC>,
  ) clientGetUser;
  late final bool Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
      clientGetCurrentUserV2;
  late final void Function(Pointer<DiscordOpaqueC>) userHandleDrop;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
      userHandleUsername;
  late final void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
      userHandleDisplayName;
  late final bool Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
      userHandleGlobalName;
  late final bool Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
      userHandleAvatar;

  // Activity builders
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
    discordFree = _lib.lookupFunction<
      Void Function(Pointer<Void>),
      void Function(Pointer<Void>)
    >('Discord_Free');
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
    clientDisconnect = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_Client_Disconnect');
    clientGetStatus = _lib.lookupFunction<
      Int32 Function(Pointer<DiscordOpaqueC>),
      int Function(Pointer<DiscordOpaqueC>)
    >('Discord_Client_GetStatus');
    clientIsAuthenticated = _lib.lookupFunction<
      Bool Function(Pointer<DiscordOpaqueC>),
      bool Function(Pointer<DiscordOpaqueC>)
    >('Discord_Client_IsAuthenticated');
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
    clientResultError = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
    >('Discord_ClientResult_Error');
    clientClearRichPresence = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_Client_ClearRichPresence');
    clientUpdateRichPresence = _lib.lookupFunction<
      Void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordClientResultCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      ),
      void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordClientResultCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      )
    >('Discord_Client_UpdateRichPresence');

    // OAuth / PKCE
    clientGetDefaultPresenceScopes = _lib.lookupFunction<
      Void Function(Pointer<DiscordStringC>),
      void Function(Pointer<DiscordStringC>)
    >('Discord_Client_GetDefaultPresenceScopes');
    clientCreateAuthorizationCodeVerifier = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
    >('Discord_Client_CreateAuthorizationCodeVerifier');
    verifierChallenge = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
    >('Discord_AuthorizationCodeVerifier_Challenge');
    verifierVerifier = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
    >('Discord_AuthorizationCodeVerifier_Verifier');
    verifierDrop = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_AuthorizationCodeVerifier_Drop');
    challengeDrop = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_AuthorizationCodeChallenge_Drop');
    authArgsInit = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_AuthorizationArgs_Init');
    authArgsDrop = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_AuthorizationArgs_Drop');
    authArgsSetClientId = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Uint64),
      void Function(Pointer<DiscordOpaqueC>, int)
    >('Discord_AuthorizationArgs_SetClientId');
    authArgsSetScopes = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, DiscordStringC),
      void Function(Pointer<DiscordOpaqueC>, DiscordStringC)
    >('Discord_AuthorizationArgs_SetScopes');
    authArgsSetCodeChallenge = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
    >('Discord_AuthorizationArgs_SetCodeChallenge');
    clientAuthorize = _lib.lookupFunction<
      Void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordAuthorizeCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      ),
      void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordAuthorizeCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      )
    >('Discord_Client_Authorize');
    clientGetToken = _lib.lookupFunction<
      Void Function(
        Pointer<DiscordOpaqueC>,
        Uint64,
        DiscordStringC,
        DiscordStringC,
        DiscordStringC,
        Pointer<NativeFunction<_DiscordTokenExchangeCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      ),
      void Function(
        Pointer<DiscordOpaqueC>,
        int,
        DiscordStringC,
        DiscordStringC,
        DiscordStringC,
        Pointer<NativeFunction<_DiscordTokenExchangeCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      )
    >('Discord_Client_GetToken');
    clientRefreshToken = _lib.lookupFunction<
      Void Function(
        Pointer<DiscordOpaqueC>,
        Uint64,
        DiscordStringC,
        Pointer<NativeFunction<_DiscordTokenExchangeCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      ),
      void Function(
        Pointer<DiscordOpaqueC>,
        int,
        DiscordStringC,
        Pointer<NativeFunction<_DiscordTokenExchangeCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      )
    >('Discord_Client_RefreshToken');
    clientUpdateToken = _lib.lookupFunction<
      Void Function(
        Pointer<DiscordOpaqueC>,
        Int32,
        DiscordStringC,
        Pointer<NativeFunction<_DiscordClientResultCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      ),
      void Function(
        Pointer<DiscordOpaqueC>,
        int,
        DiscordStringC,
        Pointer<NativeFunction<_DiscordClientResultCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      )
    >('Discord_Client_UpdateToken');
    clientRevokeToken = _lib.lookupFunction<
      Void Function(
        Pointer<DiscordOpaqueC>,
        Uint64,
        DiscordStringC,
        Pointer<NativeFunction<_DiscordClientResultCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      ),
      void Function(
        Pointer<DiscordOpaqueC>,
        int,
        DiscordStringC,
        Pointer<NativeFunction<_DiscordClientResultCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      )
    >('Discord_Client_RevokeToken');

    // Join & Invite callbacks / User lookup
    clientSetActivityJoinCallback = _lib.lookupFunction<
      Void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordActivityJoinCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      ),
      void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordActivityJoinCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      )
    >('Discord_Client_SetActivityJoinCallback');
    clientSetActivityInviteCreatedCallback = _lib.lookupFunction<
      Void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordActivityInviteCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      ),
      void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordActivityInviteCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      )
    >('Discord_Client_SetActivityInviteCreatedCallback');
    clientSendActivityJoinRequestReply = _lib.lookupFunction<
      Void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordClientResultCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      ),
      void Function(
        Pointer<DiscordOpaqueC>,
        Pointer<DiscordOpaqueC>,
        Pointer<NativeFunction<_DiscordClientResultCbNative>>,
        Pointer<Void>,
        Pointer<Void>,
      )
    >('Discord_Client_SendActivityJoinRequestReply');
    inviteClone = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
    >('Discord_ActivityInvite_Clone');
    inviteDrop = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivityInvite_Drop');
    inviteSenderId = _lib.lookupFunction<
      Uint64 Function(Pointer<DiscordOpaqueC>),
      int Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivityInvite_SenderId');
    inviteType = _lib.lookupFunction<
      Int32 Function(Pointer<DiscordOpaqueC>),
      int Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivityInvite_Type');
    inviteIsValid = _lib.lookupFunction<
      Bool Function(Pointer<DiscordOpaqueC>),
      bool Function(Pointer<DiscordOpaqueC>)
    >('Discord_ActivityInvite_IsValid');

    clientGetUser = _lib.lookupFunction<
      Bool Function(Pointer<DiscordOpaqueC>, Uint64, Pointer<DiscordOpaqueC>),
      bool Function(Pointer<DiscordOpaqueC>, int, Pointer<DiscordOpaqueC>)
    >('Discord_Client_GetUser');
    clientGetCurrentUserV2 = _lib.lookupFunction<
      Bool Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>),
      bool Function(Pointer<DiscordOpaqueC>, Pointer<DiscordOpaqueC>)
    >('Discord_Client_GetCurrentUserV2');
    userHandleDrop = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>),
      void Function(Pointer<DiscordOpaqueC>)
    >('Discord_UserHandle_Drop');
    userHandleUsername = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
    >('Discord_UserHandle_Username');
    userHandleDisplayName = _lib.lookupFunction<
      Void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>),
      void Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
    >('Discord_UserHandle_DisplayName');
    userHandleGlobalName = _lib.lookupFunction<
      Bool Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>),
      bool Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
    >('Discord_UserHandle_GlobalName');
    userHandleAvatar = _lib.lookupFunction<
      Bool Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>),
      bool Function(Pointer<DiscordOpaqueC>, Pointer<DiscordStringC>)
    >('Discord_UserHandle_Avatar');

    // Activity builders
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
    if (!Platform.isAndroid && !Platform.isIOS) return null;

    final loaders = Platform.isIOS
        ? <DynamicLibrary Function()>[
            () => DynamicLibrary.open(
              'discord_partner_sdk.framework/discord_partner_sdk',
            ),
            () => DynamicLibrary.process(),
          ]
        : <DynamicLibrary Function()>[
            () => DynamicLibrary.open('libdiscord_partner_sdk.so'),
            () => DynamicLibrary.process(),
          ];

    for (final loader in loaders) {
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

  static String readString(DiscordStringC s) {
    if (s.ptr == nullptr || s.size <= 0) return '';
    return utf8.decode(s.ptr.asTypedList(s.size), allowMalformed: true);
  }

  String _readAndFreeString(Pointer<DiscordStringC> out) {
    final s = out.ref;
    final result = readString(s);
    if (s.ptr != nullptr) {
      discordFree(s.ptr.cast());
    }
    return result;
  }

  String _readResultError(Pointer<DiscordOpaqueC> result) {
    if (result == nullptr) return 'Unknown error';
    return using((arena) {
      final out = arena<DiscordStringC>();
      clientResultError(result, out);
      final msg = _readAndFreeString(out);
      if (msg.isNotEmpty) return msg;
      return 'code=${clientResultErrorCode(result)} status=${clientResultStatus(result)}';
    });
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

  void registerJoinCallbacks(
    Pointer<DiscordOpaqueC> client, {
    required void Function(String joinSecret) onActivityJoin,
    required void Function(Pointer<DiscordOpaqueC> invite) onInviteCreated,
  }) {
    _activityJoinListener = onActivityJoin;
    _activityInviteListener = onInviteCreated;
    clientSetActivityJoinCallback(
      client,
      _activityJoinCallback,
      nullptr,
      nullptr,
    );
    clientSetActivityInviteCreatedCallback(
      client,
      _activityInviteCallback,
      nullptr,
      nullptr,
    );
  }

  static void clearListeners() {
    _statusListener = null;
    _activityJoinListener = null;
    _activityInviteListener = null;
  }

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

  static void _handleAuthorizeResult(
    Pointer<DiscordOpaqueC> result,
    DiscordStringC code,
    DiscordStringC redirectUri,
    Pointer<Void> userData,
  ) {
    final c = _pendingAuth;
    _pendingAuth = null;
    if (c == null || c.isCompleted) return;
    final sdk = _instance;
    if (sdk == null || result == nullptr || !sdk.clientResultSuccessful(result)) {
      c.complete(
        DiscordAuthCodeResult(
          ok: false,
          error: sdk?._readResultError(result) ?? 'Authorization failed',
        ),
      );
      return;
    }
    c.complete(
      DiscordAuthCodeResult(
        ok: true,
        code: readString(code),
        redirectUri: readString(redirectUri),
      ),
    );
  }

  static void _handleTokenExchangeResult(
    Pointer<DiscordOpaqueC> result,
    DiscordStringC accessToken,
    DiscordStringC refreshToken,
    int tokenType,
    int expiresIn,
    DiscordStringC scopes,
    Pointer<Void> userData,
  ) {
    final c = _pendingTokenExchange;
    _pendingTokenExchange = null;
    if (c == null || c.isCompleted) return;
    final sdk = _instance;
    if (sdk == null || result == nullptr || !sdk.clientResultSuccessful(result)) {
      c.complete(
        DiscordOAuthTokenResult(
          ok: false,
          error: sdk?._readResultError(result) ?? 'Token exchange failed',
        ),
      );
      return;
    }
    c.complete(
      DiscordOAuthTokenResult(
        ok: true,
        accessToken: readString(accessToken),
        refreshToken: readString(refreshToken),
        tokenType: tokenType,
        expiresIn: expiresIn,
        scopes: readString(scopes),
      ),
    );
  }

  static void _handleUpdateTokenResult(
    Pointer<DiscordOpaqueC> result,
    Pointer<Void> userData,
  ) {
    final c = _pendingUpdateToken;
    _pendingUpdateToken = null;
    if (c == null || c.isCompleted) return;
    final sdk = _instance;
    final ok = sdk != null && result != nullptr && sdk.clientResultSuccessful(result);
    c.complete(ok);
  }

  static void _handleRevokeTokenResult(
    Pointer<DiscordOpaqueC> result,
    Pointer<Void> userData,
  ) {
    final c = _pendingRevokeToken;
    _pendingRevokeToken = null;
    if (c == null || c.isCompleted) return;
    final sdk = _instance;
    final ok = sdk != null && result != nullptr && sdk.clientResultSuccessful(result);
    c.complete(ok);
  }

  static void _handleInviteReplyResult(
    Pointer<DiscordOpaqueC> result,
    Pointer<Void> userData,
  ) {
    final sdk = _instance;
    if (sdk == null || result == nullptr) return;
    if (!sdk.clientResultSuccessful(result)) {
      _log.warning(
        'Discord Social SDK SendActivityJoinRequestReply failed: ${sdk._readResultError(result)}',
      );
    }
  }

  static void _handleActivityJoin(
    DiscordStringC joinSecret,
    Pointer<Void> userData,
  ) {
    final secret = readString(joinSecret).trim();
    if (secret.isNotEmpty) {
      _activityJoinListener?.call(secret);
    }
  }

  static void _handleActivityInviteCreated(
    Pointer<DiscordOpaqueC> invite,
    Pointer<Void> userData,
  ) {
    if (invite != nullptr) {
      _activityInviteListener?.call(invite);
    }
  }

  /// Launches Discord Social SDK PKCE OAuth authorization and exchanges the
  /// returned code for an access/refresh token pair.
  Future<DiscordOAuthTokenResult> authorizeAndGetToken(
    Pointer<DiscordOpaqueC> client,
    int applicationId,
  ) async {
    String verifierStr = '';
    final authFuture = using((arena) {
      final verifier = arena<DiscordOpaqueC>();
      clientCreateAuthorizationCodeVerifier(client, verifier);
      try {
        final challenge = arena<DiscordOpaqueC>();
        verifierChallenge(verifier, challenge);
        try {
          final vOut = arena<DiscordStringC>();
          verifierVerifier(verifier, vOut);
          verifierStr = _readAndFreeString(vOut);

          final scopesOut = arena<DiscordStringC>();
          clientGetDefaultPresenceScopes(scopesOut);
          final scopesStr = _readAndFreeString(scopesOut);
          final effectiveScopes =
              scopesStr.isNotEmpty ? scopesStr : 'openid sdk.social_layer_presence';

          final args = arena<DiscordOpaqueC>();
          authArgsInit(args);
          try {
            authArgsSetClientId(args, applicationId);
            authArgsSetScopes(args, allocString(arena, effectiveScopes).ref);
            authArgsSetCodeChallenge(args, challenge);

            final completer = Completer<DiscordAuthCodeResult>();
            _pendingAuth = completer;
            clientAuthorize(
              client,
              args,
              _authorizeCallback,
              nullptr,
              nullptr,
            );
            runCallbacks();
            return completer.future;
          } finally {
            authArgsDrop(args);
          }
        } finally {
          challengeDrop(challenge);
        }
      } finally {
        verifierDrop(verifier);
      }
    });

    final authRes = await authFuture.timeout(
      const Duration(minutes: 3),
      onTimeout: () {
        _pendingAuth = null;
        return const DiscordAuthCodeResult(
          ok: false,
          error: 'Discord authorization timed out',
        );
      },
    );
    if (!authRes.ok || authRes.code.isEmpty) {
      return DiscordOAuthTokenResult(
        ok: false,
        error: authRes.error ?? 'Authorization cancelled',
      );
    }

    return using((arena) {
      final completer = Completer<DiscordOAuthTokenResult>();
      _pendingTokenExchange = completer;
      clientGetToken(
        client,
        applicationId,
        allocString(arena, authRes.code).ref,
        allocString(arena, verifierStr).ref,
        allocString(arena, authRes.redirectUri).ref,
        _tokenExchangeCallback,
        nullptr,
        nullptr,
      );
      runCallbacks();
      return completer.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () {
          _pendingTokenExchange = null;
          return const DiscordOAuthTokenResult(
            ok: false,
            error: 'Token exchange timed out',
          );
        },
      );
    });
  }

  Future<DiscordOAuthTokenResult> refreshToken(
    Pointer<DiscordOpaqueC> client,
    int applicationId,
    String refreshTokenStr,
  ) {
    return using((arena) {
      final completer = Completer<DiscordOAuthTokenResult>();
      _pendingTokenExchange = completer;
      clientRefreshToken(
        client,
        applicationId,
        allocString(arena, refreshTokenStr).ref,
        _tokenExchangeCallback,
        nullptr,
        nullptr,
      );
      runCallbacks();
      return completer.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () {
          _pendingTokenExchange = null;
          return const DiscordOAuthTokenResult(
            ok: false,
            error: 'Token refresh timed out',
          );
        },
      );
    });
  }

  Future<bool> updateToken(
    Pointer<DiscordOpaqueC> client,
    int tokenType,
    String accessToken,
  ) {
    return using((arena) {
      final completer = Completer<bool>();
      _pendingUpdateToken = completer;
      clientUpdateToken(
        client,
        tokenType,
        allocString(arena, accessToken).ref,
        _updateTokenCallback,
        nullptr,
        nullptr,
      );
      runCallbacks();
      return completer.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () {
          _pendingUpdateToken = null;
          return false;
        },
      );
    });
  }

  Future<bool> revokeToken(
    Pointer<DiscordOpaqueC> client,
    int applicationId,
    String token,
  ) {
    return using((arena) {
      final completer = Completer<bool>();
      _pendingRevokeToken = completer;
      clientRevokeToken(
        client,
        applicationId,
        allocString(arena, token).ref,
        _revokeTokenCallback,
        nullptr,
        nullptr,
      );
      runCallbacks();
      return completer.future.timeout(
        const Duration(seconds: 10),
        onTimeout: () {
          _pendingRevokeToken = null;
          return false;
        },
      );
    });
  }

  /// Looks up a Discord user's profile fields (returns null if unavailable).
  DiscordJoinRequest? lookupUserAsJoinRequest(
    Pointer<DiscordOpaqueC> client,
    int userId,
  ) {
    return using((arena) {
      final handle = arena<DiscordOpaqueC>();
      final ok = clientGetUser(client, userId, handle);
      if (!ok) {
        return DiscordJoinRequest(
          id: userId.toString(),
          username: 'Discord User',
        );
      }
      try {
        final uOut = arena<DiscordStringC>();
        userHandleUsername(handle, uOut);
        final username = _readAndFreeString(uOut);

        final gOut = arena<DiscordStringC>();
        final hasGlobal = userHandleGlobalName(handle, gOut);
        final globalName = hasGlobal ? _readAndFreeString(gOut) : null;

        final aOut = arena<DiscordStringC>();
        final hasAvatar = userHandleAvatar(handle, aOut);
        final avatar = hasAvatar ? _readAndFreeString(aOut) : null;

        return DiscordJoinRequest(
          id: userId.toString(),
          username: username.isNotEmpty ? username : 'Discord User',
          globalName: (globalName != null && globalName.isNotEmpty)
              ? globalName
              : null,
          avatar: (avatar != null && avatar.isNotEmpty) ? avatar : null,
        );
      } finally {
        userHandleDrop(handle);
      }
    });
  }

  String? getCurrentUserDisplayName(Pointer<DiscordOpaqueC> client) {
    return using((arena) {
      final handle = arena<DiscordOpaqueC>();
      if (!clientGetCurrentUserV2(client, handle)) return null;
      try {
        final dOut = arena<DiscordStringC>();
        userHandleDisplayName(handle, dOut);
        final display = _readAndFreeString(dOut);
        if (display.isNotEmpty) return display;
        final uOut = arena<DiscordStringC>();
        userHandleUsername(handle, uOut);
        final username = _readAndFreeString(uOut);
        return username.isNotEmpty ? username : null;
      } finally {
        userHandleDrop(handle);
      }
    });
  }

  void sendJoinRequestReply(
    Pointer<DiscordOpaqueC> client,
    Pointer<DiscordOpaqueC> invite,
  ) {
    clientSendActivityJoinRequestReply(
      client,
      invite,
      _inviteReplyCallback,
      nullptr,
      nullptr,
    );
    runCallbacks();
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

  /// Sends a [DiscordPresenceActivity] via Discord Social SDK `client`.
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
          // Desktop (1) | iOS (8) | Android (16)
          activitySetSupportedPlatforms(act, 1 | 8 | 16);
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
