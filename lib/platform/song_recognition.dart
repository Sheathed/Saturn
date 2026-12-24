import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../api/definitions.dart';

/// Platform-generic result returned by [MusicPlatform.recognizeSong].
class SongRecognitionResult {
  final String title;
  final String artist;
  final String? album;
  final String? coverArtUrl;
  final String? genre;
  final String? releaseDate;
  final String? isrc;
  final String? externalUrl;
  final String? youtubeVideoId;
  final String platformId;

  /// Optional platform-native [Track] resolved for immediate playback.
  final Track? matchedTrack;

  const SongRecognitionResult({
    required this.title,
    required this.artist,
    required this.platformId,
    this.album,
    this.coverArtUrl,
    this.genre,
    this.releaseDate,
    this.isrc,
    this.externalUrl,
    this.youtubeVideoId,
    this.matchedTrack,
  });

  String get searchQuery =>
      artist.isNotEmpty ? '$title $artist'.trim() : title.trim();

  SongRecognitionResult copyWith({Track? matchedTrack}) {
    return SongRecognitionResult(
      title: title,
      artist: artist,
      platformId: platformId,
      album: album,
      coverArtUrl: coverArtUrl,
      genre: genre,
      releaseDate: releaseDate,
      isrc: isrc,
      externalUrl: externalUrl,
      youtubeVideoId: youtubeVideoId,
      matchedTrack: matchedTrack ?? this.matchedTrack,
    );
  }
}

/// Shared title/artist matching helper so platforms don't falsely treat an
/// unrelated fuzzy search result as a recognized track match.
class SongRecognitionMatcher {
  static String _normalize(String raw) {
    var s = raw.toLowerCase();
    // Strip parenthetical / bracketed suffixes like "(feat. X)", "[Remastered]"
    s = s.replaceAll(RegExp(r'\([^)]*\)|\[[^\]]*\]'), ' ');
    // Strip punctuation except letters, digits, and whitespace
    s = s.replaceAll(RegExp(r'[^\p{L}\p{N}\s]', unicode: true), ' ');
    return s.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  static Set<String> _tokens(String norm) =>
      norm.split(' ').where((t) => t.length >= 2).toSet();

  static bool _titlesMatch(String expectedNorm, String candidateNorm) {
    if (expectedNorm.isEmpty || candidateNorm.isEmpty) return false;
    if (expectedNorm == candidateNorm) return true;
    if (expectedNorm.length >= 3 && candidateNorm.contains(expectedNorm)) {
      return true;
    }
    if (candidateNorm.length >= 3 && expectedNorm.contains(candidateNorm)) {
      return true;
    }
    final expectedTokens = _tokens(expectedNorm);
    final candidateTokens = _tokens(candidateNorm);
    if (expectedTokens.isEmpty || candidateTokens.isEmpty) return false;
    final overlap = expectedTokens.intersection(candidateTokens).length;
    final ratio = overlap / expectedTokens.length;
    return ratio >= 0.65;
  }

  static bool _artistsMatch(String expectedArtist, Track candidate) {
    final expNorm = _normalize(expectedArtist);
    if (expNorm.isEmpty) return true;
    final primaryExp = _normalize(
      expectedArtist
          .split(RegExp(r'[,&]|feat\.?|ft\.?', caseSensitive: false))
          .first,
    );
    final names = (candidate.artists ?? const <Artist>[])
        .map((a) => _normalize(a.name ?? ''))
        .where((n) => n.isNotEmpty)
        .toList();
    if (names.isEmpty) return false;
    for (final name in names) {
      if (name == expNorm ||
          name == primaryExp ||
          (primaryExp.length >= 3 && name.contains(primaryExp)) ||
          (name.length >= 3 && expNorm.contains(name))) {
        return true;
      }
    }
    return false;
  }

  /// Picks the best matching [Track] from [candidates] for [result], or `null`
  /// if none of the search results actually match the recognized song.
  static Track? findBestMatch(
    List<Track> candidates,
    SongRecognitionResult result, {
    bool ignoreArtist = false,
  }) {
    if (candidates.isEmpty) return null;
    final expectedTitle = _normalize(result.title);
    if (expectedTitle.isEmpty) return null;

    final top = candidates.take(10).toList();

    if (!ignoreArtist && result.artist.trim().isNotEmpty) {
      for (final track in top) {
        final candTitle = _normalize(track.title ?? '');
        if (_titlesMatch(expectedTitle, candTitle) &&
            _artistsMatch(result.artist, track)) {
          return track;
        }
      }
    }

    for (final track in top) {
      final candTitle = _normalize(track.title ?? '');
      if (_titlesMatch(expectedTitle, candTitle)) {
        return track;
      }
    }

    return null;
  }
}

/// Thrown when song recognition finishes cleanly without finding a match.
class SongRecognitionNoMatchException implements Exception {
  final String message;
  const SongRecognitionNoMatchException([this.message = 'No matching song found']);

  @override
  String toString() => message;
}

/// Thrown when song recognition encounters a user-facing error.
class SongRecognitionException implements Exception {
  final String message;
  const SongRecognitionException(this.message);

  @override
  String toString() => message;
}

String _generateShazamSignatureIsolate(Uint8List pcmBytes) {
  return ShazamSignatureGenerator.fromI16(pcmBytes);
}

/// Pure-Dart port of Metrolist's `ShazamSignatureGenerator`.
///
/// Generates a `data:audio/vnd.shazam.sig;base64,...` acoustic fingerprint
/// from 16 kHz mono signed 16-bit little-endian PCM audio.
class ShazamSignatureGenerator {
  static const int sampleRate = 16000;
  static const int _fftSize = 2048;
  static const int _fftOutputSize = _fftSize ~/ 2 + 1;
  static const int _maxPeaks = 255;
  static const double _maxTimeSeconds = 12.0;
  static const int _ringBufSize = 256;

  static final Float64List _hanning = Float64List.fromList(
    List<double>.generate(
      _fftSize,
      (index) => 0.5 * (1.0 - math.cos(2.0 * math.pi * (index + 1) / 2049.0)),
    ),
  );

  /// Runs [fromI16] inside a background isolate so UI animations stay 60fps.
  static Future<String> fromI16Async(Uint8List pcm16LeBytes) {
    return compute(_generateShazamSignatureIsolate, pcm16LeBytes);
  }

  /// Synchronously computes a Shazam signature from 16 kHz mono 16-bit LE PCM.
  static String fromI16(Uint8List samples) {
    if (samples.length < 2 || samples.length.isOdd) {
      throw ArgumentError('samples must be non-empty 16-bit little-endian PCM');
    }
    final sampleCount = samples.length ~/ 2;
    final pcm = Int16List(sampleCount);
    final bd = ByteData.sublistView(samples);
    for (int i = 0; i < sampleCount; i++) {
      pcm[i] = bd.getInt16(i * 2, Endian.little);
    }
    return _ShazamState().process(pcm);
  }

  static int _crc32(Uint8List bytes, int offset) {
    int crc = 0xffffffff;
    for (int i = offset; i < bytes.length; i++) {
      crc ^= bytes[i] & 0xff;
      for (int bit = 0; bit < 8; bit++) {
        if ((crc & 1) != 0) {
          crc = (crc >>> 1) ^ 0xedb88320;
        } else {
          crc = crc >>> 1;
        }
      }
    }
    return (crc ^ 0xffffffff) & 0xffffffff;
  }

  static void _computeRfft(
    Float64List re,
    Float64List im,
    Float64List output,
  ) {
    final n = re.length;
    int j = 0;
    for (int i = 1; i < n; i++) {
      int bit = n >> 1;
      while ((j & bit) != 0) {
        j ^= bit;
        bit >>= 1;
      }
      j ^= bit;
      if (i < j) {
        final tr = re[i];
        re[i] = re[j];
        re[j] = tr;
        final ti = im[i];
        im[i] = im[j];
        im[j] = ti;
      }
    }
    for (int len = 2; len <= n; len <<= 1) {
      final half = len >> 1;
      final angle = -math.pi / half;
      final baseRe = math.cos(angle);
      final baseIm = math.sin(angle);
      for (int i = 0; i < n; i += len) {
        double wRe = 1.0;
        double wIm = 0.0;
        for (int k = 0; k < half; k++) {
          final u = i + k;
          final v = u + half;
          final oddRe = re[v] * wRe - im[v] * wIm;
          final oddIm = re[v] * wIm + im[v] * wRe;
          final evenRe = re[u];
          final evenIm = im[u];
          re[u] = evenRe + oddRe;
          im[u] = evenIm + oddIm;
          re[v] = evenRe - oddRe;
          im[v] = evenIm - oddIm;
          final newWRe = wRe * baseRe - wIm * baseIm;
          wIm = wRe * baseIm + wIm * baseRe;
          wRe = newWRe;
        }
      }
    }
    const scale = 1.0 / (1 << 17);
    for (int i = 0; i < output.length; i++) {
      final mag = (re[i] * re[i] + im[i] * im[i]) * scale;
      output[i] = mag > 1e-10 ? mag : 1e-10;
    }
  }
}

class _FrequencyPeak {
  final int fftPassNumber;
  final int peakMagnitude;
  final int correctedPeakFrequencyBin;

  const _FrequencyPeak(
    this.fftPassNumber,
    this.peakMagnitude,
    this.correctedPeakFrequencyBin,
  );
}

class _ShazamState {
  static const _neighborOffsets = <int>[-10, -7, -4, -3, 1, 2, 5, 8];
  static const _otherOffsets = <int>[
    -53,
    -45,
    165,
    172,
    179,
    186,
    193,
    200,
    214,
    221,
    228,
    235,
    242,
    249,
  ];
  static const _spreadTimeOffsets = <int>[-1, -3, -6];

  final Int32List _samplesRing = Int32List(ShazamSignatureGenerator._fftSize);
  int _samplesPos = 0;
  final Float64List _fftReal = Float64List(ShazamSignatureGenerator._fftSize);
  final Float64List _fftImaginary = Float64List(
    ShazamSignatureGenerator._fftSize,
  );
  final List<Float64List> _fftOutputs = List<Float64List>.generate(
    ShazamSignatureGenerator._ringBufSize,
    (_) => Float64List(ShazamSignatureGenerator._fftOutputSize),
  );
  int _fftPos = 0;
  final List<Float64List> _spreadFfts = List<Float64List>.generate(
    ShazamSignatureGenerator._ringBufSize,
    (_) => Float64List(ShazamSignatureGenerator._fftOutputSize),
  );
  int _spreadPos = 0;
  int _spreadNumWritten = 0;
  int _numSamples = 0;
  final List<List<_FrequencyPeak>> _bandPeaks = List<List<_FrequencyPeak>>.generate(
    4,
    (_) => <_FrequencyPeak>[],
  );
  int _totalPeaks = 0;

  String process(Int16List pcm) {
    int offset = 0;
    while (offset + 128 <= pcm.length) {
      if (_numSamples / ShazamSignatureGenerator.sampleRate >=
              ShazamSignatureGenerator._maxTimeSeconds &&
          _totalPeaks >= ShazamSignatureGenerator._maxPeaks) {
        break;
      }
      _numSamples += 128;
      for (int i = offset; i < offset + 128; i++) {
        _samplesRing[_samplesPos] = pcm[i];
        _samplesPos = (_samplesPos + 1) % ShazamSignatureGenerator._fftSize;
      }
      _doFft();
      _doPeakSpreadingAndRecognition();
      offset += 128;
    }
    return _encodeSignature();
  }

  void _doFft() {
    for (int i = 0; i < ShazamSignatureGenerator._fftSize; i++) {
      _fftReal[i] =
          _samplesRing[(_samplesPos + i) % ShazamSignatureGenerator._fftSize] *
          ShazamSignatureGenerator._hanning[i];
    }
    _fftImaginary.fillRange(0, ShazamSignatureGenerator._fftSize, 0.0);
    ShazamSignatureGenerator._computeRfft(
      _fftReal,
      _fftImaginary,
      _fftOutputs[_fftPos],
    );
    _fftPos = (_fftPos + 1) % ShazamSignatureGenerator._ringBufSize;
  }

  void _doPeakSpreadingAndRecognition() {
    const ring = ShazamSignatureGenerator._ringBufSize;
    const outSize = ShazamSignatureGenerator._fftOutputSize;
    final lastFftIdx = (_fftPos - 1 + ring) % ring;
    final spread = _spreadFfts[_spreadPos];
    spread.setAll(0, _fftOutputs[lastFftIdx]);

    for (int pos = 0; pos < outSize - 2; pos++) {
      double m = spread[pos];
      if (spread[pos + 1] > m) m = spread[pos + 1];
      if (spread[pos + 2] > m) m = spread[pos + 2];
      spread[pos] = m;
    }
    for (int pos = 0; pos < outSize; pos++) {
      double maxValue = spread[pos];
      for (final off in _spreadTimeOffsets) {
        final idx = ((_spreadPos + off) % ring + ring) % ring;
        final cur = _spreadFfts[idx][pos];
        if (cur > maxValue) maxValue = cur;
        _spreadFfts[idx][pos] = maxValue;
      }
    }

    _spreadPos = (_spreadPos + 1) % ring;
    _spreadNumWritten++;
    if (_spreadNumWritten < 47) return;

    final fftMinus46 = _fftOutputs[(_fftPos - 46 + ring * 2) % ring];
    final spreadMinus49 = _spreadFfts[(_spreadPos - 49 + ring * 2) % ring];

    for (int binPos = 10; binPos < outSize - 8; binPos++) {
      final fftValue = fftMinus46[binPos];
      if (fftValue < 1.0 / 64.0 || fftValue < spreadMinus49[binPos]) continue;

      double maxNeighbor = 0.0;
      for (final nOff in _neighborOffsets) {
        final v = spreadMinus49[binPos + nOff];
        if (v > maxNeighbor) maxNeighbor = v;
      }
      if (fftValue <= maxNeighbor) continue;

      for (final oOff in _otherOffsets) {
        final idx = ((_spreadPos + oOff) % ring + ring) % ring;
        final v = _spreadFfts[idx][binPos - 1];
        if (v > maxNeighbor) maxNeighbor = v;
      }
      if (fftValue <= maxNeighbor) continue;

      final peakMag = math.log(math.max(1.0 / 64.0, fftValue)) * 1477.3 + 6144;
      final peakMagBefore =
          math.log(math.max(1.0 / 64.0, fftMinus46[binPos - 1])) * 1477.3 +
          6144;
      final peakMagAfter =
          math.log(math.max(1.0 / 64.0, fftMinus46[binPos + 1])) * 1477.3 +
          6144;
      final denom = peakMag * 2 - peakMagBefore - peakMagAfter;
      if (denom == 0) continue;
      final correctedBin =
          binPos * 64.0 + (peakMagAfter - peakMagBefore) * 32.0 / denom;
      final frequencyHz =
          correctedBin *
          (ShazamSignatureGenerator.sampleRate / 2.0 / 1024.0 / 64.0);

      final int band;
      if (frequencyHz < 250.0) {
        continue;
      } else if (frequencyHz < 520.0) {
        band = 0;
      } else if (frequencyHz < 1450.0) {
        band = 1;
      } else if (frequencyHz < 3500.0) {
        band = 2;
      } else if (frequencyHz <= 5500.0) {
        band = 3;
      } else {
        continue;
      }

      _bandPeaks[band].add(
        _FrequencyPeak(
          _spreadNumWritten - 46,
          peakMag.toInt(),
          correctedBin.toInt(),
        ),
      );
      _totalPeaks++;
    }
  }

  static void _writeLe32(BytesBuilder out, int value) {
    out.addByte(value & 0xff);
    out.addByte((value >>> 8) & 0xff);
    out.addByte((value >>> 16) & 0xff);
    out.addByte((value >>> 24) & 0xff);
  }

  static void _writeLe16(BytesBuilder out, int value) {
    out.addByte(value & 0xff);
    out.addByte((value >>> 8) & 0xff);
  }

  String _encodeSignature() {
    final contentsStream = BytesBuilder(copy: false);
    for (int bandId = 0; bandId < 4; bandId++) {
      final peaks = _bandPeaks[bandId];
      if (peaks.isEmpty) continue;
      final peakBuf = BytesBuilder(copy: false);
      int previous = 0;
      for (final peak in peaks) {
        final diff = peak.fftPassNumber - previous;
        if (diff >= 255) {
          peakBuf.addByte(0xff);
          _writeLe32(peakBuf, peak.fftPassNumber);
          previous = peak.fftPassNumber;
        }
        peakBuf.addByte((peak.fftPassNumber - previous) & 0xff);
        _writeLe16(peakBuf, peak.peakMagnitude);
        _writeLe16(peakBuf, peak.correctedPeakFrequencyBin);
        previous = peak.fftPassNumber;
      }
      final peakBytes = peakBuf.takeBytes();
      _writeLe32(contentsStream, 0x60030040 + bandId);
      _writeLe32(contentsStream, peakBytes.length);
      contentsStream.add(peakBytes);
      final pad = (4 - (peakBytes.length % 4)) % 4;
      for (int p = 0; p < pad; p++) {
        contentsStream.addByte(0);
      }
    }
    final contents = contentsStream.takeBytes();

    final header = BytesBuilder(copy: false);
    _writeLe32(header, 0xcafe2580);
    _writeLe32(header, 0);
    _writeLe32(header, contents.length + 8);
    _writeLe32(header, 0x94119c00);
    for (int i = 0; i < 3; i++) {
      _writeLe32(header, 0);
    }
    _writeLe32(header, 3 << 27);
    for (int i = 0; i < 2; i++) {
      _writeLe32(header, 0);
    }
    _writeLe32(
      header,
      (_numSamples + ShazamSignatureGenerator.sampleRate * 0.24).toInt(),
    );
    _writeLe32(header, (15 << 19) + 0x40000);

    final full = BytesBuilder(copy: false);
    full.add(header.takeBytes());
    _writeLe32(full, 0x40000000);
    _writeLe32(full, contents.length + 8);
    full.add(contents);

    final bytes = full.takeBytes();
    final crc = ShazamSignatureGenerator._crc32(bytes, 8);
    bytes[4] = crc & 0xff;
    bytes[5] = (crc >>> 8) & 0xff;
    bytes[6] = (crc >>> 16) & 0xff;
    bytes[7] = (crc >>> 24) & 0xff;
    return 'data:audio/vnd.shazam.sig;base64,${base64Encode(bytes)}';
  }
}

/// Shazam Discovery v5 HTTP client ported from Metrolist's `ShazamRecognitionClient`.
class ShazamRecognitionClient {
  ShazamRecognitionClient._();

  static const _minRequestInterval = Duration(milliseconds: 1200);
  static const _userAgents = <String>[
    'Dalvik/2.1.0 (Linux; U; Android 13; Pixel 7 Build/TQ3A)',
    'Dalvik/2.1.0 (Linux; U; Android 12; SM-G991B Build/SP1A)',
    'Dalvik/2.1.0 (Linux; U; Android 14; Pixel 8 Build/UQ1A)',
  ];
  static const _timezones = <String>[
    'Europe/London',
    'Europe/Paris',
    'America/New_York',
    'America/Los_Angeles',
    'Asia/Tokyo',
  ];

  static final math.Random _rng = math.Random.secure();
  static DateTime? _lastRequestAt;

  static String _randomUuid() {
    final bytes = List<int>.generate(16, (_) => _rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    String hex(int start, int end) => bytes
        .sublist(start, end)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${hex(0, 4)}-${hex(4, 6)}-${hex(6, 8)}-${hex(8, 10)}-${hex(10, 16)}';
  }

  static Future<SongRecognitionResult> recognize({
    required String signature,
    required int sampleDurationMs,
    required String platformId,
    String hl = 'en',
    String gl = 'US',
    http.Client? client,
  }) async {
    final ownedClient = client == null;
    final httpClient = client ?? http.Client();
    try {
      for (int attempt = 0; attempt < 3; attempt++) {
        if (_lastRequestAt != null) {
          final elapsed = DateTime.now().difference(_lastRequestAt!);
          if (elapsed < _minRequestInterval) {
            await Future<void>.delayed(_minRequestInterval - elapsed);
          }
        }
        _lastRequestAt = DateTime.now();

        try {
          return await _performRecognition(
            httpClient: httpClient,
            signature: signature,
            sampleDurationMs: sampleDurationMs,
            platformId: platformId,
            hl: hl,
            gl: gl,
          );
        } on SongRecognitionNoMatchException {
          rethrow;
        } catch (e) {
          if (attempt == 2) rethrow;
          await Future<void>.delayed(Duration(seconds: attempt + 1));
        }
      }
      throw const SongRecognitionException('Song recognition failed');
    } finally {
      if (ownedClient) httpClient.close();
    }
  }

  static Future<SongRecognitionResult> _performRecognition({
    required http.Client httpClient,
    required String signature,
    required int sampleDurationMs,
    required String platformId,
    required String hl,
    required String gl,
  }) async {
    final timestamp = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final payload = jsonEncode(<String, dynamic>{
      'geolocation': <String, dynamic>{
        'altitude': 100.0 + _rng.nextDouble() * 400.0,
        'latitude': -90.0 + _rng.nextDouble() * 180.0,
        'longitude': -180.0 + _rng.nextDouble() * 360.0,
      },
      'signature': <String, dynamic>{
        'samplems': sampleDurationMs,
        'timestamp': timestamp,
        'uri': signature,
      },
      'timestamp': timestamp,
      'timezone': _timezones[_rng.nextInt(_timezones.length)],
    });

    final resolvedHl = hl.split('-').first.toLowerCase();
    final resolvedGl = gl.toUpperCase();
    final url = Uri.parse(
      'https://amp.shazam.com/discovery/v5/$resolvedHl/$resolvedGl/android/-/tag/'
      '${_randomUuid().toUpperCase()}/${_randomUuid()}'
      '?sync=true&webv3=true&sampling=true&connected=&shazamapiversion=v3&sharehub=true&video=v3',
    );

    final response = await httpClient
        .post(
          url,
          headers: <String, String>{
            'User-Agent': _userAgents[_rng.nextInt(_userAgents.length)],
            'Content-Language': '${resolvedHl}_$resolvedGl',
            'Content-Type': 'application/json',
          },
          body: payload,
        )
        .timeout(const Duration(seconds: 25));

    if (response.statusCode < 200 || response.statusCode >= 300) {
      if (response.statusCode == 404) {
        throw const SongRecognitionNoMatchException();
      }
      if (response.statusCode == 429) {
        throw const SongRecognitionException(
          'Too many recognition requests. Please try again in a moment.',
        );
      }
      if (response.statusCode >= 500 && response.statusCode <= 599) {
        throw const SongRecognitionException(
          'Song recognition service is temporarily unavailable.',
        );
      }
      throw SongRecognitionException(
        'Recognition request failed (HTTP ${response.statusCode})',
      );
    }

    final parsed = parseResult(response.body, platformId: platformId);
    if (parsed == null) {
      throw const SongRecognitionNoMatchException();
    }
    return parsed;
  }

  static String? _extractYouTubeVideoId(String? uri) {
    if (uri == null || uri.isEmpty) return null;
    final parsed = Uri.tryParse(uri);
    if (parsed == null) return null;
    final host = parsed.host.toLowerCase();
    if (host.contains('youtu.be') && parsed.pathSegments.isNotEmpty) {
      return parsed.pathSegments.first;
    }
    if (host.contains('youtube.com')) {
      final v = parsed.queryParameters['v'];
      if (v != null && v.isNotEmpty) return v;
      if (parsed.pathSegments.length >= 2 &&
          (parsed.pathSegments[0] == 'embed' ||
              parsed.pathSegments[0] == 'shorts')) {
        return parsed.pathSegments[1];
      }
    }
    return null;
  }

  static SongRecognitionResult? parseResult(
    String responseText, {
    required String platformId,
  }) {
    final decoded = jsonDecode(responseText);
    if (decoded is! Map) return null;
    final track = decoded['track'];
    if (track is! Map) return null;

    final title = track['title']?.toString().trim() ?? '';
    if (title.isEmpty) return null;
    final artist = track['subtitle']?.toString().trim() ?? '';

    final metadata = <String, String>{};
    final sections = track['sections'];
    if (sections is List) {
      for (final s in sections) {
        if (s is Map && s['type']?.toString() == 'SONG') {
          final metaList = s['metadata'];
          if (metaList is List) {
            for (final item in metaList) {
              if (item is Map) {
                final k = item['title']?.toString();
                final v = item['text']?.toString();
                if (k != null && v != null) metadata[k] = v;
              }
            }
          }
          break;
        }
      }
    }

    String? youtubeVideoId;
    final hub = track['hub'];
    if (hub is Map) {
      final options = hub['options'];
      if (options is List) {
        for (final opt in options) {
          if (opt is Map &&
              (opt['type']?.toString().toLowerCase().contains('video') ==
                  true)) {
            final actions = opt['actions'];
            if (actions is List && actions.isNotEmpty && actions.first is Map) {
              youtubeVideoId = _extractYouTubeVideoId(
                (actions.first as Map)['uri']?.toString(),
              );
              if (youtubeVideoId != null) break;
            }
          }
        }
      }
    }

    final images = track['images'];
    final coverArtUrl = images is Map
        ? (images['coverarthq']?.toString() ?? images['coverart']?.toString())
        : null;
    final genres = track['genres'];
    final genre = genres is Map ? genres['primary']?.toString() : null;

    return SongRecognitionResult(
      title: title,
      artist: artist,
      platformId: platformId,
      album: metadata['Album'],
      coverArtUrl: coverArtUrl,
      genre: genre,
      releaseDate: metadata['Released'],
      isrc: track['isrc']?.toString(),
      externalUrl: track['url']?.toString(),
      youtubeVideoId: youtubeVideoId,
    );
  }
}
