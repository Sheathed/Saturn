import 'package:http/http.dart' as http;
import '../service/saturn_audio_models.dart';
class SoundCloudRelay {
  static bool get supported => false;
  static bool shouldRelay(Uri uri) => false;
  static bool isRelayUri(Uri uri) => false;
  static Uri publicUri(Uri uri) => uri;
  static Map<String, String> headersForRelayUri(Uri uri) => const {};
  static SaturnAudioSource wrapSource(SaturnAudioSource source) => source;
  static http.Client wrapPackageClient(http.Client client) => client;
  static ({Uri uri, Map<String, String> headers}) prepareUrl(
    Uri uri, {Map<String, String> headers = const {}}) => (uri: uri, headers: headers);
  static Uri validateEndpoint(String value) => throw UnsupportedError('Native app required');
  static String? get bypassHost => null;
  static Future<String?> webViewProxyAddress(String? upstream,{String? username,String? password}) async => null;
  static void configure({required bool enabled, String? endpoint, String? token}) {}
}
