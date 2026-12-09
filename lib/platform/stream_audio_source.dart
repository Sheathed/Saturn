import 'package:universal_io/io.dart';

import '../api/definitions.dart';
import '../service/saturn_audio_models.dart';
import 'stream_provider.dart';

/// Chooses the [SaturnAudioSource] descriptor for a platform stream.
/// All non-DRM streams play through Saturn's unified Rust engine (`saturn_audio_core`),
/// while Widevine DRM SoundCloud streams on Android route to the thin Media3 DRM fallback.
class PlatformAudioSourceFactory {
  static SaturnAudioSource forUri(
    Uri uri,
    MediaItem item, {
    Map<String, String> headers = const {},
    List<int>? blowfishStripeKey,
    double? loudnessDb,
  }) {
    final isHls = uri.path.toLowerCase().endsWith('.m3u8');
    return SaturnAudioSource(
      uri: uri,
      tag: item,
      headers: headers,
      format: isHls ? 'HLS' : null,
      blowfishStripeKey: blowfishStripeKey,
      loudnessDb: loudnessDb ?? _extractLoudnessDb(item),
    );
  }

  static SaturnAudioSource forProvider({
    required StreamProvider provider,
    required Track track,
    required Uri streamUri,
    required Uri licenseUri,
    required MediaItem item,
  }) {
    final loudnessDb = _extractLoudnessDb(item);
    if (!Platform.isAndroid) {
      return SaturnAudioSource(
        uri: streamUri,
        tag: item,
        loudnessDb: loudnessDb,
      );
    }
    final hint = provider.playbackHint(track, licenseUri);
    return SaturnAudioSource(
      uri: streamUri,
      tag: item,
      format: hint?.format.toUpperCase(),
      drm: hint?.drm,
      loudnessDb: loudnessDb,
    );
  }

  static double? _extractLoudnessDb(MediaItem item) {
    final raw =
        item.extras?['loudnessDb'] ??
        item.extras?['gain'] ??
        item.extras?['trackGain'];
    if (raw is num) return raw.toDouble();
    if (raw is String) return double.tryParse(raw);
    return null;
  }
}
