import '../service/saturn_audio_models.dart';
class SoundCloudRelay {
  static bool get supported => false;
  static bool shouldRelay(Uri uri) => false;
  static Uri validateEndpoint(String value) => throw UnsupportedError('Native app required');
  static SaturnAudioSource wrapSource(SaturnAudioSource source) => source;
  static String? get bypassHost => null;
  static Future<String?> webViewProxyAddress(String? upstream,{String? username,String? password}) async => null;
  static void configure({required bool enabled, String? endpoint, String? token}) {}
}
