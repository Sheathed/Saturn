import 'package:http/http.dart' as http;

import 'web_backend.dart';

bool get sharedMode => false;
bool get profilesEnabled => false;
bool get hasProfiles => false;
bool get oidcEnabled => false;
String? get oidcDisplayName => null;
bool get isAuthenticated => true;
WebProfile? get activeProfile => null;
bool get initialized => true;

Future<void> init() async {}

Future<void> hydrateState() async {}

Future<List<WebProfile>> listProfiles() async => const [];

Future<WebProfile> setupAdminProfile({
  required String name,
  String? avatarColor,
  String lockType = 'none',
  String? secret,
}) => throw UnsupportedError('Web profiles are only available on Web');

Future<WebProfile> loginProfile({
  required String profileId,
  String? secret,
}) => throw UnsupportedError('Web profiles are only available on Web');

Future<void> logoutProfile({bool reloadPage = true}) async {}

void startOidcLogin() {}

Future<WebProfile> createProfile({
  required String name,
  String? avatarColor,
  String lockType = 'none',
  String? secret,
  bool isAdmin = false,
}) => throw UnsupportedError('Web profiles are only available on Web');

Future<WebProfile> updateProfile(
  String id, {
  String? name,
  String? avatarColor,
  String? lockType,
  String? secret,
  bool? isAdmin,
}) => throw UnsupportedError('Web profiles are only available on Web');

Future<void> deleteProfile(String id) async {}

void reloadApp() {}

String? readState(String key) => null;

Future<void> writeState(String key, String value) async {}

Future<void> deleteState(String key) async {}

Uri proxyUri(Uri target) => target;

String proxyImageUrl(String url) => url;

String streamUrl(
  String targetUrl, {
  List<int>? blowfishStripeKey,
  Map<String, String>? headers,
  String? contentType,
}) => targetUrl;

http.Client createHttpClient() => http.Client();
