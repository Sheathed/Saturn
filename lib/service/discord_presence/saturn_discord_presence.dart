import 'dart:async';

import 'saturn_discord_presence_io.dart'
    if (dart.library.js_interop) 'saturn_discord_presence_web.dart'
    as backend;

/// Saturn-owned Discord Rich Presence activity model (replaces `flutter_discord_rpc`).
class RPCTimestamps {
  final int? start;
  final int? end;

  const RPCTimestamps({this.start, this.end});

  static int _toUnixSeconds(int ts) => ts > 100000000000 ? ts ~/ 1000 : ts;

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{};
    if (start != null) map['start'] = _toUnixSeconds(start!);
    if (end != null) map['end'] = _toUnixSeconds(end!);
    return map;
  }
}

class RPCAssets {
  final String? largeImage;
  final String? largeText;
  final String? smallImage;
  final String? smallText;

  const RPCAssets({
    this.largeImage,
    this.largeText,
    this.smallImage,
    this.smallText,
  });

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{};
    if (largeImage != null && largeImage!.isNotEmpty) {
      map['large_image'] = largeImage;
    }
    if (largeText != null && largeText!.isNotEmpty) {
      map['large_text'] = largeText;
    }
    if (smallImage != null && smallImage!.isNotEmpty) {
      map['small_image'] = smallImage;
    }
    if (smallText != null && smallText!.isNotEmpty) {
      map['small_text'] = smallText;
    }
    return map;
  }
}

class RPCButton {
  final String label;
  final String url;

  const RPCButton({required this.label, required this.url});

  Map<String, dynamic> toJson() => {'label': label, 'url': url};
}

class RPCParty {
  final String id;
  final int currentSize;
  /// `0` means unlimited in Saturn; Discord requires a `size: [current, max]`
  /// pair with `current < max` to render the "Join" button on Game Invitations,
  /// so unlimited clubs report a generous cap (99, or `currentSize + 1` if larger).
  final int maxSize;
  /// `true` (`1`) = Public (shows direct "Join" button on Discord profile),
  /// `false` (`0`) = Private (shows "Ask to Join" on Discord profile).
  final bool isPublic;

  const RPCParty({
    required this.id,
    required this.currentSize,
    required this.maxSize,
    this.isPublic = true,
  });

  Map<String, dynamic> toJson() {
    final safeCurrent = currentSize < 1 ? 1 : currentSize;
    final effectiveMax = maxSize > 0
        ? (maxSize < safeCurrent ? safeCurrent : maxSize)
        : (safeCurrent < 99 ? 99 : safeCurrent + 1);
    return {
      'id': id,
      'size': [safeCurrent, effectiveMax],
      'privacy': isPublic ? 1 : 0,
    };
  }
}

class DiscordJoinRequest {
  final String id;
  final String username;
  final String? globalName;
  final String? avatar;

  const DiscordJoinRequest({
    required this.id,
    required this.username,
    this.globalName,
    this.avatar,
  });

  String get displayName =>
      (globalName != null && globalName!.trim().isNotEmpty)
          ? globalName!.trim()
          : username;

  String? get avatarUrl => (avatar != null && avatar!.isNotEmpty)
      ? 'https://cdn.discordapp.com/avatars/$id/$avatar.png?size=128'
      : null;

  factory DiscordJoinRequest.fromJson(Map<String, dynamic> json) =>
      DiscordJoinRequest(
        id: json['id']?.toString() ?? '',
        username: json['username']?.toString() ?? 'Discord User',
        globalName: json['global_name']?.toString(),
        avatar: json['avatar']?.toString(),
      );
}

class RPCSecrets {
  final String? join;

  const RPCSecrets({this.join});

  Map<String, dynamic> toJson() => {
    if (join != null && join!.isNotEmpty) 'join': join,
  };
}

enum DiscordActivityType { playing, streaming, listening, watching, competing }

/// Controls what Discord shows in the member list after "Listening to ...":
/// - [name] (`0`): "Listening to Saturn"
// ignore: unintended_html_in_doc_comment
/// - [state] (`1`): "Listening to <artist>"
// ignore: unintended_html_in_doc_comment
/// - [details] (`2`): "Listening to <song title>"
enum DiscordStatusDisplayType { name, state, details }

class DiscordPresenceActivity {
  /// Optional custom activity `name` override (used when `statusDisplayType`
  /// is [DiscordStatusDisplayType.name], e.g. for custom templates).
  final String? name;
  final String? details;
  final String? state;
  final RPCTimestamps? timestamps;
  final RPCAssets? assets;
  final List<RPCButton>? buttons;
  final RPCParty? party;
  final RPCSecrets? secrets;
  final DiscordActivityType activityType;
  final DiscordStatusDisplayType statusDisplayType;

  const DiscordPresenceActivity({
    this.name,
    this.details,
    this.state,
    this.timestamps,
    this.assets,
    this.buttons,
    this.party,
    this.secrets,
    this.activityType = DiscordActivityType.listening,
    this.statusDisplayType = DiscordStatusDisplayType.details,
  });

  int get _typeCode {
    switch (activityType) {
      case DiscordActivityType.playing:
        return 0;
      case DiscordActivityType.streaming:
        return 1;
      case DiscordActivityType.listening:
        return 2;
      case DiscordActivityType.watching:
        return 3;
      case DiscordActivityType.competing:
        return 5;
    }
  }

  int get _statusDisplayTypeCode {
    switch (statusDisplayType) {
      case DiscordStatusDisplayType.name:
        return 0;
      case DiscordStatusDisplayType.state:
        return 1;
      case DiscordStatusDisplayType.details:
        return 2;
    }
  }

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{
      'type': _typeCode,
      'status_display_type': _statusDisplayTypeCode,
    };
    if (name != null && name!.isNotEmpty) map['name'] = name;
    if (details != null && details!.isNotEmpty) map['details'] = details;
    if (state != null && state!.isNotEmpty) map['state'] = state;
    if (timestamps != null) {
      final ts = timestamps!.toJson();
      if (ts.isNotEmpty) map['timestamps'] = ts;
    }
    if (assets != null) {
      final a = assets!.toJson();
      if (a.isNotEmpty) map['assets'] = a;
    }
    if (party != null) {
      map['party'] = party!.toJson();
    }
    final sec = secrets?.toJson();
    if (sec != null && sec.isNotEmpty) {
      // Discord IPC rejects activities that specify both `secrets` and `buttons`,
      // and requires `instance: true` to enable the "+ Invite" option in chat.
      map['secrets'] = sec;
      map['instance'] = true;
    } else if (buttons != null && buttons!.isNotEmpty) {
      map['buttons'] = buttons!.map((b) => b.toJson()).toList();
    }
    return map;
  }
}

/// Abstract Discord presence backend interface so Desktop IPC, Android Social SDK,
/// and any future iOS/OAuth backend plug in cleanly.
abstract class DiscordPresenceBackend {
  bool get isConnected;
  Stream<void> get onReady;
  bool get supportsOAuth => false;
  bool get isOAuthAuthenticated => false;
  String? get oAuthUsername => null;
  Future<bool> initialize(String applicationId);
  Future<bool> setActivity(DiscordPresenceActivity activity);
  Future<void> clearActivity();
  Future<void> disconnect();
  Future<String?> signInWithDiscord(String applicationId) async =>
      'Discord sign-in is only used on mobile';
  Future<void> signOutOfDiscord() async {}
  String? pollJoinSecret() => null;
  DiscordJoinRequest? pollJoinRequest() => null;
  Future<void> acceptJoinRequest(String userId) async {}
  Future<void> declineJoinRequest(String userId) async {}
}

/// Factory picking the right Discord Presence backend for the current platform.
DiscordPresenceBackend createDiscordPresenceBackend() =>
    backend.createPlatformDiscordPresenceBackend();
