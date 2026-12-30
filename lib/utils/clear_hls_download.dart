import 'dart:convert';
import 'package:universal_io/io.dart';

/// MP3 HLS segments form one continuous MPEG audio stream when joined in order.
/// Reject encryption and container features that require a real remuxer.
List<String> parseClearHlsSegments(Uri playlist, String text) {
  if (!text.trimLeft().startsWith('#EXTM3U')) {
    throw const FormatException('Expected an HLS playlist');
  }
  final lines = const LineSplitter()
      .convert(text)
      .map((l) => l.trim())
      .toList();
  if (lines.any(
        (l) =>
            l.startsWith('#EXT-X-KEY:') &&
            l.substring(11).split(',').first != 'METHOD=NONE',
      ) ||
      lines.any(
        (l) =>
            l.startsWith('#EXT-X-MAP:') ||
            l.startsWith('#EXT-X-BYTERANGE:') ||
            l.startsWith('#EXT-X-STREAM-INF:'),
      )) {
    throw UnsupportedError('This HLS playlist requires decryption or remuxing');
  }
  if (!lines.contains('#EXT-X-ENDLIST')) {
    throw UnsupportedError('Cannot save a live HLS stream as an offline track');
  }
  final urls = lines
      .where((l) => l.isNotEmpty && !l.startsWith('#'))
      .map((l) => playlist.resolve(l))
      .toList();
  if (urls.isEmpty ||
      urls.any((u) => u.scheme != 'https' && u.scheme != 'http')) {
    throw const FormatException(
      'HLS playlist has no valid HTTP audio segments',
    );
  }
  return urls.map((u) => u.toString()).toList();
}

Future<List<String>> resolveClearHlsSegments(Uri playlist) async {
  final client = HttpClient();
  try {
    for (var depth = 0; depth < 3; depth++) {
      final request = await client
          .getUrl(playlist)
          .timeout(const Duration(seconds: 15));
      final response = await request.close().timeout(
        const Duration(seconds: 15),
      );
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('HLS playlist HTTP ${response.statusCode}');
      }
      final text = await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 15));
      if (!text.contains('#EXT-X-STREAM-INF:')) {
        return parseClearHlsSegments(playlist, text);
      }
      final variant = const LineSplitter()
          .convert(text)
          .map((l) => l.trim())
          .firstWhere((l) => l.isNotEmpty && !l.startsWith('#'));
      playlist = playlist.resolve(variant);
    }
    throw const FormatException('Too many nested HLS playlists');
  } finally {
    client.close(force: true);
  }
}

Future<int?> downloadClearHlsSegments(
  List<String> segments,
  File output, {
  Map<String, String> requestHeaders = const {},
  required bool Function() isCancelled,
  required void Function(int) onProgress,
  required void Function(void Function()) addCancelListener,
  required void Function(void Function()) removeCancelListener,
}) async {
  final client = HttpClient()..autoUncompress = false;
  void abort() => client.close(force: true);
  addCancelListener(abort);
  IOSink? sink;
  var complete = false;
  try {
    if (isCancelled()) return null;
    // Restart incomplete assemblies: an arbitrary byte offset cannot identify
    // which HLS segment was fully committed by a previous attempt.
    sink = output.openWrite();
    var bytes = 0;
    for (final url in segments) {
      if (isCancelled()) return null;
      final request = await client
          .getUrl(Uri.parse(url))
          .timeout(const Duration(seconds: 20));
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      requestHeaders.forEach(request.headers.set);
      final response = await request.close().timeout(
        const Duration(seconds: 20),
      );
      if (response.statusCode != HttpStatus.ok) {
        throw HttpException('HLS segment HTTP ${response.statusCode}');
      }
      var received = 0;
      await for (final chunk in response.timeout(const Duration(seconds: 30))) {
        if (isCancelled()) return null;
        sink.add(chunk);
        received += chunk.length;
        bytes += chunk.length;
        onProgress(bytes);
      }
      if (received == 0 ||
          (response.contentLength >= 0 && received != response.contentLength)) {
        throw const HttpException('Incomplete HLS segment');
      }
      await sink.flush();
    }
    if (isCancelled()) return null;
    await sink.close();
    sink = null;
    complete = true;
    return bytes;
  } catch (_) {
    if (isCancelled()) return null;
    rethrow;
  } finally {
    removeCancelListener(abort);
    client.close(force: true);
    await sink?.close();
    if (!complete && await output.exists()) await output.delete();
  }
}
