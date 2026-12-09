import 'package:http/http.dart' as http;

bool get sharedMode => false;
bool get initialized => true;

Future<void> init() async {}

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
