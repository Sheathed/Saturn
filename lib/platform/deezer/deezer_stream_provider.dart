import 'dart:convert';
import 'package:universal_io/io.dart';
import 'dart:async';
import 'dart:typed_data';

import 'package:saturn/service/saturn_audio_models.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';

import '../../platform/deezer/deezer_api.dart';
import '../../platform/deezer/deezer_decryptor.dart';
import '../../api/definitions.dart';
import '../../platform/stream_provider.dart';
import '../../settings.dart';
import '../../utils/format_utils.dart';

/// Deezer stream provider. Resolves direct CDN URLs + Blowfish keys for
/// inline Rust decryption in both playback and background downloads.
class DeezerStreamProvider extends StreamProvider {
  static const _flac24DisplayFormat = 'FLAC 24-bit';

  final DeezerAPI api;

  DeezerStreamProvider(this.api);

  final Map<
    String,
    ({
      String url,
      String streamTrackId,
      int quality,
      String format,
      bool encrypted,
    })
  >
  _resolvedUrls = {};
  bool _authorized = false;

  @override
  Future<bool> handleProxyRequest(
    HttpRequest request,
    Track track,
    AudioQuality quality,
  ) async {
    await _handleDeezerStream(request, track.toMediaItem());
    return true;
  }

  @override
  Future<StreamResponse> getStream(Track track, AudioQuality quality) async {
    final trackId = track.id!;
    final streamTrackId = track.fallback?.id ?? trackId;
    final direct = await resolveDirectStream(track, quality);
    if (direct == null || direct.url.isEmpty) {
      throw StreamUnavailableException(
        'Could not resolve Deezer stream for $trackId',
      );
    }
    final qualityCode = switch (quality) {
      AudioQuality.MP3_128 => 1,
      AudioQuality.MP3_320 => 3,
      AudioQuality.FLAC => 9,
      AudioQuality.ASK => 3,
    };
    final effectiveStreamTrackId =
        _resolvedUrls['$trackId:$qualityCode']?.streamTrackId ?? streamTrackId;
    return StreamResponse(
      url: direct.url,
      format: direct.format,
      bitrate: direct.bitrate,
      requiresFormatProbe: false,
      requiresDecryption: direct.blowfishStripeKey != null,
      requestHeaders: direct.headers,
      meta: {
        'trackId': trackId,
        'streamTrackId': effectiveStreamTrackId,
        if (direct.loudnessDb != null) 'loudnessDb': direct.loudnessDb,
      },
    );
  }

  @override
  Future<void> decryptFile(
    String trackId,
    String inputPath,
    String outputPath,
    Map<String, dynamic> meta,
  ) async {
    final streamTrackId = (meta['streamTrackId'] as String?) ?? trackId;
    await DeezerDecryptor.decryptFile(streamTrackId, inputPath, outputPath);
  }

  @override
  Future<int?> resolveBitrate(Track track, AudioQuality quality) async {
    final trackId = track.id;
    if (trackId == null) return null;
    final qualityCode = switch (quality) {
      AudioQuality.MP3_128 => 1,
      AudioQuality.MP3_320 => 3,
      AudioQuality.FLAC => 9,
      AudioQuality.ASK => 3,
    };
    var resolved = _resolvedUrls['$trackId:$qualityCode'];
    if (resolved == null) {
      try {
        await precacheStream(track, quality);
      } catch (_) {}
      resolved = _resolvedUrls['$trackId:$qualityCode'];
    }
    if (resolved == null) {
      final matchingEntry = _resolvedUrls.entries
          .where((e) => e.key.startsWith('$trackId:'))
          .map((e) => e.value)
          .firstOrNull;
      if (matchingEntry != null) resolved = matchingEntry;
    }
    if (resolved != null) {
      if (resolved.quality == 1) return 128;
      if (resolved.quality == 3) return 320;
    }
    final streamUrl = resolved?.url;
    if (streamUrl != null) {
      final duration = track.duration?.inSeconds;
      final info = await FormatUtils.resolveStreamInfo(
        streamUrl,
        durationSeconds: duration,
      );
      final detected = info['bitrate'] as int? ?? 0;
      if (detected > 0) return detected;

      final headerBitrate = await FormatUtils.resolveBitrateFromHeaders(
        streamUrl,
        durationSeconds: duration,
      );
      if (headerBitrate != null && headerBitrate > 0) return headerBitrate;
    }
    return null;
  }

  List<int> _candidateQualities(int requestedQuality, String streamTrackId) {
    if (streamTrackId.startsWith('-')) {
      return <int>[requestedQuality];
    }
    final allowLossless = api.canStreamLossless != false;
    final allowHq = api.canStreamHq != false;
    return switch (requestedQuality) {
      9 => <int>[if (allowLossless) 9, if (allowHq) 3, 1],
      3 => <int>[if (allowHq) 3, 1],
      _ => <int>[1],
    };
  }

  int _qualityFromFormat(String? format, int fallbackQuality) {
    if (format == null || format.isEmpty) return fallbackQuality;
    final upper = format.toUpperCase();
    if (upper.startsWith('FLAC')) return 9;
    if (upper == 'MP3_320') return 3;
    if (upper == 'MP3_128') return 1;
    return fallbackQuality;
  }

  String? _displayFormat(String? apiFormat) {
    if (apiFormat == null || apiFormat.isEmpty) return null;
    if (apiFormat == 'FLAC_24') return _flac24DisplayFormat;
    if (apiFormat.startsWith('MP3_')) return 'MP3';
    return apiFormat;
  }

  @override
  Future<void> precacheStream(Track track, AudioQuality quality) async {
    final trackId = track.id;
    if (trackId == null || trackId.isEmpty) return;
    final streamTrackId = track.fallback?.id ?? trackId;
    if (streamTrackId.startsWith('radio:')) return;

    final qualityCode = switch (quality) {
      AudioQuality.MP3_128 => 1,
      AudioQuality.MP3_320 => 3,
      AudioQuality.FLAC => 9,
      AudioQuality.ASK => 3,
    };
    final cacheKey = '$trackId:$qualityCode';
    if (_resolvedUrls.containsKey(cacheKey)) return;

    if (api.licenseToken?.isNotEmpty != true) {
      _authorized =
          await api.authorize() && api.licenseToken?.isNotEmpty == true;
      if (!_authorized) return;
    } else {
      _authorized = true;
    }

    final resolvedDetails = await _playbackDetailsForTrack(
      track,
      streamTrackId,
    );
    if (resolvedDetails == null) return;
    final effectiveStreamTrackId = resolvedDetails.streamTrackId;
    final playbackDetails = resolvedDetails.details;
    final token = playbackDetails[2]?.toString() ?? '';
    if (token.isEmpty) return;

    final candidates = _candidateQualities(qualityCode, effectiveStreamTrackId);
    for (final candidateQuality in candidates) {
      final candidate = await _getTrackUrl(
        effectiveStreamTrackId,
        token,
        playbackDetails[0]?.toString() ?? '',
        playbackDetails[1]?.toString() ?? '',
        candidateQuality,
      );
      if (candidate == null || candidate.url.isEmpty) continue;
      final effectiveQuality = _qualityFromFormat(
        candidate.format,
        candidateQuality,
      );
      _resolvedUrls[cacheKey] = (
        url: candidate.url,
        streamTrackId: effectiveStreamTrackId,
        quality: effectiveQuality,
        format: candidate.format,
        encrypted: candidate.encrypted,
      );
      while (_resolvedUrls.length > 512) {
        _resolvedUrls.remove(_resolvedUrls.keys.first);
      }
      return;
    }
  }

  bool _hasTrackToken(List<dynamic>? details) =>
      details != null &&
      details.length >= 3 &&
      details[2]?.toString().trim().isNotEmpty == true;

  /// Resolves both the Deezer playback details AND the exact Deezer track ID
  /// that owns the returned token (so Blowfish key derivation always matches
  /// the fallback track ID when Deezer redirects a track to a fallback).
  Future<({String streamTrackId, List<dynamic> details})?>
  _playbackDetailsForTrack(
    Track track,
    String streamTrackId,
  ) async {
    final isFallbackTrack =
        track.fallback?.id == streamTrackId && streamTrackId != track.id;

    if (isFallbackTrack) {
      if (_hasTrackToken(track.playbackDetailsFallback)) {
        return (
          streamTrackId: streamTrackId,
          details: track.playbackDetailsFallback!,
        );
      }
    } else {
      if (_hasTrackToken(track.playbackDetails)) {
        return (streamTrackId: streamTrackId, details: track.playbackDetails!);
      }
      if (_hasTrackToken(track.playbackDetailsFallback)) {
        return (
          streamTrackId: track.fallback?.id ?? streamTrackId,
          details: track.playbackDetailsFallback!,
        );
      }
    }

    // A track token is bound to its track ID. If the track is being played
    // through Deezer's supplied FALLBACK ID, never pair that ID with the
    // original track's token; fetch the fallback's own playback details.
    try {
      final fullTrack = await api.track(streamTrackId);
      if (fullTrack.id != null && fullTrack.id != streamTrackId) {
        Logger.root.warning(
          'Deezer returned track ${fullTrack.id} while resolving '
          'playback details for $streamTrackId',
        );
        return null;
      }
      if (_hasTrackToken(fullTrack.playbackDetailsFallback)) {
        final fallbackId = fullTrack.fallback?.id;
        return (
          streamTrackId:
              (fallbackId != null && fallbackId.isNotEmpty)
                  ? fallbackId
                  : streamTrackId,
          details: fullTrack.playbackDetailsFallback!,
        );
      }
      if (_hasTrackToken(fullTrack.playbackDetails)) {
        return (
          streamTrackId: streamTrackId,
          details: fullTrack.playbackDetails!,
        );
      }
      return null;
    } catch (error, stack) {
      Logger.root.warning(
        'Failed to fetch full track details for $streamTrackId: $error',
        error,
        stack,
      );
      return null;
    }
  }

  /// Resolves the direct Deezer CDN URL + optional 16-byte Blowfish decryption
  /// key so the audio engine (or web stream server) can stream and decrypt
  /// inline without bouncing audio bytes through Dart's local `StreamProxyServer`.
  @override
  Future<DirectStreamResult?> resolveDirectStream(
    Track track,
    AudioQuality quality,
  ) async {
    final trackId = track.id;
    if (trackId == null || trackId.isEmpty) return null;
    final streamTrackId = track.fallback?.id ?? trackId;

    if (api.licenseToken?.isNotEmpty != true) {
      _authorized =
          await api.authorize() && api.licenseToken?.isNotEmpty == true;
      if (!_authorized) return null;
    } else {
      _authorized = true;
    }

    if (streamTrackId.startsWith('radio:')) {
      final radioId = streamTrackId.substring(6);
      final url = await api.getLivestreamUrl(radioId);
      if (url == null || url.isEmpty) return null;
      return DirectStreamResult(url: url, format: 'MP3', bitrate: 128);
    }

    final requestedQuality = switch (quality) {
      AudioQuality.MP3_128 => 1,
      AudioQuality.MP3_320 => 3,
      AudioQuality.FLAC => 9,
      AudioQuality.ASK => 3,
    };
    final resolvedDetails = await _playbackDetailsForTrack(
      track,
      streamTrackId,
    );
    if (resolvedDetails == null) return null;
    final effectiveStreamTrackId = resolvedDetails.streamTrackId;
    final playbackDetails = resolvedDetails.details;

    final candidateQualities = _candidateQualities(
      requestedQuality,
      effectiveStreamTrackId,
    );

    ({
      String url,
      String streamTrackId,
      int quality,
      String format,
      bool encrypted,
    })?
    resolved;
    for (final candidateQuality in candidateQualities) {
      final candidate = await _getTrackUrl(
        effectiveStreamTrackId,
        playbackDetails[2]?.toString() ?? '',
        playbackDetails[0]?.toString() ?? '',
        playbackDetails[1]?.toString() ?? '',
        candidateQuality,
      );
      if (candidate != null) {
        final effectiveQuality = _qualityFromFormat(
          candidate.format,
          candidateQuality,
        );
        resolved = (
          url: candidate.url,
          streamTrackId: effectiveStreamTrackId,
          quality: effectiveQuality,
          format: candidate.format,
          encrypted: candidate.encrypted,
        );
        break;
      }
    }
    if (resolved == null) return null;

    final cacheKey = '$trackId:$requestedQuality';
    _resolvedUrls[cacheKey] = resolved;

    final isUploadedMp3 =
        effectiveStreamTrackId.startsWith('-') || resolved.format == 'MP3_MISC';
    final isEncrypted =
        resolved.encrypted && !resolved.url.contains('/mobile/media/v1/url/');
    final deezerKey = isEncrypted
        ? await DeezerDecryptor.getKey(effectiveStreamTrackId)
        : null;
    final displayFormat =
        _displayFormat(resolved.format) ??
        (isUploadedMp3
            ? 'MP3'
            : (resolved.quality == 9 ? 'FLAC' : 'MP3'));
    final bitrate =
        resolved.quality == 1
            ? 128
            : (resolved.quality == 3 ? 320 : null);

    return DirectStreamResult(
      url: resolved.url,
      format: displayFormat,
      bitrate: bitrate,
      blowfishStripeKey: deezerKey,
    );
  }

  Future<void> _handleDeezerStream(
    HttpRequest request,
    MediaItem registeredItem,
  ) async {
    final params = request.uri.queryParameters;

    final streamTrackId =
        registeredItem.extras?['fallbackId'] as String? ?? registeredItem.id;
    final trackId = registeredItem.id;

    // Authorize if needed
    if (api.licenseToken?.isNotEmpty != true) {
      _authorized =
          await api.authorize() && api.licenseToken?.isNotEmpty == true;
      if (!_authorized) {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        await request.response.close();
        return;
      }
    } else {
      _authorized = true;
    }

    final requestedQuality = int.tryParse(params['quality'] ?? '') ?? 3;
    final quality = const {1, 3, 9}.contains(requestedQuality)
        ? requestedQuality
        : 3;

    final cacheKey = '$trackId:$quality';

    if (streamTrackId.startsWith('radio:')) {
      final radioId = streamTrackId.substring(6);
      final url = await api.getLivestreamUrl(radioId);
      if (url != null) {
        request.response
          ..statusCode = HttpStatus.found
          ..headers.set(HttpHeaders.locationHeader, url)
          ..close();
        return;
      }
    }

    var resolved = _resolvedUrls[cacheKey];
    if (resolved == null) {
      // Resolve once for HEAD/GET/range requests. The upstream URL remains
      // usable throughout an active stream, avoiding repeated API calls.
      final track = Track.fromMediaItem(registeredItem);
      final resolvedDetails = await _playbackDetailsForTrack(
        track,
        streamTrackId,
      );
      if (resolvedDetails == null) {
        Logger.root.warning('ERROR: Track $trackId missing playback details');
        request.response
          ..statusCode = HttpStatus.notFound
          ..write('Track not available')
          ..close();
        return;
      }
      final effectiveStreamTrackId = resolvedDetails.streamTrackId;
      final playbackDetails = resolvedDetails.details;
      // Some tracks have no FLAC or 320 kbps source. Fall back only after
      // Deezer cannot provide the requested format, then report the format
      // actually served to the player and quality probe.
      final candidateQualities = _candidateQualities(
        quality,
        effectiveStreamTrackId,
      );
      for (final candidateQuality in candidateQualities) {
        final candidate = await _getTrackUrl(
          effectiveStreamTrackId,
          playbackDetails[2]?.toString() ?? '',
          playbackDetails[0]?.toString() ?? '',
          playbackDetails[1]?.toString() ?? '',
          candidateQuality,
        );
        if (candidate != null) {
          final resolvedQuality = _qualityFromFormat(
            candidate.format,
            candidateQuality,
          );
          resolved = (
            url: candidate.url,
            streamTrackId: effectiveStreamTrackId,
            quality: resolvedQuality,
            format: candidate.format,
            encrypted: candidate.encrypted,
          );
          break;
        }
      }
      if (resolved != null) {
        _resolvedUrls.remove(cacheKey);
        _resolvedUrls[cacheKey] = resolved;
        while (_resolvedUrls.length > 512) {
          _resolvedUrls.remove(_resolvedUrls.keys.first);
        }
      }
    }
    if (resolved == null) {
      Logger.root.warning('ERROR: Failed to get track URL');
      request.response
        ..statusCode = HttpStatus.serviceUnavailable
        ..write('Stream temporarily unavailable')
        ..close();
      return;
    }
    final url = resolved.url;
    final effectiveStreamTrackId = resolved.streamTrackId;
    final effectiveQuality = resolved.quality;

    // Parse range header
    final rangeHeader = request.headers.value('range');
    int startBytes = 0;
    int? endBytes;
    bool isRanged = false;

    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      isRanged = true;
      final ranges = rangeHeader.substring(6).split('-');
      startBytes = int.parse(ranges[0]);
      if (ranges.length > 1 && ranges[1].isNotEmpty) {
        endBytes = int.parse(ranges[1]);
      }
    }

    // Trust Deezer's returned cipher metadata (both catalog tracks and My MP3s
    // served via /v1/get_url use BF_CBC_STRIPE unless cipher=NONE).
    final encrypted =
        resolved.encrypted && !url.contains('/mobile/media/v1/url/');
    int deezerStart = startBytes;
    if (encrypted) {
      deezerStart = startBytes - (startBytes % 2048);
    }
    final dropBytes = encrypted ? (startBytes % 2048) : 0;

    // Align end range to full 2048-byte chunk boundaries so Blowfish-CBC
    // can decrypt the trailing chunk if needed.
    int? deezerEnd = endBytes;
    if (encrypted && endBytes != null) {
      final endChunk = endBytes ~/ 2048;
      deezerEnd = ((endChunk + 1) * 2048) - 1;
    }

    // Make request to Deezer
    final client = HttpClient();
    try {
      Future<HttpClientResponse> openStreamUrl(String streamUrl) async {
        final upstreamRequest = request.method == 'HEAD'
            ? await client.headUrl(Uri.parse(streamUrl))
            : await client.getUrl(Uri.parse(streamUrl));
        upstreamRequest.headers.set(
          'User-Agent',
          'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/79.0.3945.130 Safari/537.36',
        );
        upstreamRequest.headers.set(
          'Range',
          'bytes=$deezerStart-${deezerEnd ?? ""}',
        );
        return upstreamRequest.close();
      }

      var deezerResponse = await openStreamUrl(url);

      if (deezerResponse.statusCode != HttpStatus.ok &&
          deezerResponse.statusCode != HttpStatus.partialContent) {
        final failedStatus = deezerResponse.statusCode;
        final expiredStatus =
            failedStatus == HttpStatus.forbidden ||
            failedStatus == HttpStatus.unauthorized ||
            failedStatus == HttpStatus.notFound ||
            failedStatus == HttpStatus.gone;
        if (expiredStatus) {
          await deezerResponse.drain<void>();
          _resolvedUrls.remove(cacheKey);
          if (failedStatus == HttpStatus.unauthorized) {
            _authorized = false;
            api.licenseToken = null;
          }

          // A cached CDN URL or queue-provided token may have expired. Refresh
          // the token once in the proxy and retry this same range request.
          if (failedStatus == HttpStatus.unauthorized) {
            _authorized =
                await api.authorize() && api.licenseToken?.isNotEmpty == true;
          }
          final freshToken = _authorized
              ? await _getFreshTrackToken(effectiveStreamTrackId)
              : null;
          if (freshToken?.isNotEmpty == true) {
            final refreshedUrl = (await _getTrackUrlFromAPI(
              effectiveStreamTrackId,
              freshToken!,
              effectiveQuality,
            )).result;
            if (refreshedUrl != null && refreshedUrl.url.isNotEmpty) {
              _resolvedUrls[cacheKey] = (
                url: refreshedUrl.url,
                streamTrackId: effectiveStreamTrackId,
                quality: effectiveQuality,
                format: refreshedUrl.format,
                encrypted: refreshedUrl.encrypted,
              );
              deezerResponse = await openStreamUrl(refreshedUrl.url);
            }
          }
        }
        if (deezerResponse.statusCode != HttpStatus.ok &&
            deezerResponse.statusCode != HttpStatus.partialContent) {
          Logger.root.warning(
            'ERROR: Deezer returned non-success status: ${deezerResponse.statusCode}',
          );
          request.response
            ..statusCode = HttpStatus.badGateway
            ..write('Deezer CDN error')
            ..close();
          return;
        }
      }

      final upstreamRange = deezerResponse.headers.value('content-range');
      int totalSize = 0;
      if (upstreamRange != null && upstreamRange.contains('/')) {
        totalSize = int.tryParse(upstreamRange.split('/')[1]) ?? 0;
      } else if (deezerResponse.contentLength >= 0) {
        totalSize = deezerResponse.contentLength + deezerStart;
      }

      int? outContentLength;
      if (endBytes != null) {
        var effectiveEnd = endBytes;
        if (totalSize > 0 && effectiveEnd >= totalSize) {
          effectiveEnd = totalSize - 1;
        }
        if (effectiveEnd >= startBytes) {
          outContentLength = effectiveEnd - startBytes + 1;
        }
      } else if (totalSize > 0) {
        outContentLength = totalSize - startBytes;
      } else if (deezerResponse.contentLength >= 0) {
        final available = deezerResponse.contentLength - dropBytes;
        if (available > 0) {
          outContentLength = available;
        }
      }

      // user-uploaded MP3s have negative streamTrackId so it has to be an MP3
      String format;
      if (streamTrackId.startsWith('-')) {
        format = 'MP3';
      } else {
        format = effectiveQuality == 9 ? 'FLAC' : 'MP3';
      }

      if (request.method == 'HEAD') {
        request.response
          ..statusCode = isRanged ? HttpStatus.partialContent : HttpStatus.ok
          ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
          ..headers.contentType = ContentType(
            'audio',
            format == 'FLAC' ? 'flac' : 'mpeg',
          );
        if (isRanged && outContentLength != null && outContentLength > 0) {
          request.response.headers.contentLength = outContentLength;
          final rangeEnd = startBytes + outContentLength - 1;
          final totalStr = totalSize > 0 ? '$totalSize' : '*';
          request.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $startBytes-$rangeEnd/$totalStr',
          );
        } else if (totalSize > 0) {
          request.response.headers.contentLength = totalSize;
        }
        await request.response.close();
        return;
      }

      // Set response headers
      request.response
        ..statusCode = isRanged ? HttpStatus.partialContent : HttpStatus.ok
        ..headers.contentType = ContentType(
          'audio',
          format == 'FLAC' ? 'flac' : 'mpeg',
        )
        ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes');

      if (outContentLength != null && outContentLength > 0) {
        request.response.headers.contentLength = outContentLength;
      }

      if (isRanged && outContentLength != null && outContentLength > 0) {
        final rangeEnd = startBytes + outContentLength - 1;
        final totalStr = totalSize > 0 ? '$totalSize' : '*';
        request.response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $startBytes-$rangeEnd/$totalStr',
        );
      }

      // Stream directly for unencrypted uploads (My MP3s / cipher=NONE),
      // or decrypt inline in 2048-byte Blowfish-CBC stripes for catalog tracks.
      try {
        if (!encrypted) {
          await request.response.addStream(deezerResponse);
          await request.response.close();
        } else {
          await _streamWithDecryption(
            deezerResponse,
            request.response,
            effectiveStreamTrackId,
            deezerStart,
            dropBytes,
            outContentLength,
          );
        }
      } catch (e, st) {
        Logger.root.warning('ERROR during streaming: $e\n$st');
        rethrow;
      }
    } catch (e, st) {
      Logger.root.warning('ERROR in _handleDeezerStream: $e\n$st');
      try {
        request.response
          ..statusCode = HttpStatus.badGateway
          ..write('Stream error')
          ..close();
      } catch (_) {
        // The downstream response may already have started streaming.
      }
    } finally {
      client.close(force: true);
    }
  }

  /// Stream with decryption - matches Java FilterInputStream implementation.
  /// Uses a fixed 2048-byte Uint8List staging buffer and [HttpResponse.addStream]
  /// so TCP backpressure pauses upstream reads and Blowfish decryption whenever
  /// the player stops consuming data (e.g. while paused/buffered).
  Future<void> _streamWithDecryption(
    HttpClientResponse input,
    HttpResponse output,
    String trackId,
    int deezerStart,
    int dropBytes,
    int? maxOutputBytes,
  ) async {
    final key = await DeezerDecryptor.getKey(trackId);
    final decryptor = DeezerChunkDecryptor(key);

    Stream<List<int>> decryptedBlocks() async* {
      int counter = deezerStart ~/ 2048;
      int drop = dropBytes;
      int bytesWritten = 0;
      final block = Uint8List(2048);
      int blockFill = 0;

      List<int>? sliceForOutput(Uint8List data, int length) {
        int startOffset = 0;
        if (drop > 0) {
          startOffset = drop.clamp(0, length);
          drop = 0;
        }
        int endOffset = length;
        if (maxOutputBytes != null) {
          final available = endOffset - startOffset;
          final needed = maxOutputBytes - bytesWritten;
          if (available > needed) {
            endOffset = startOffset + needed;
          }
        }
        if (endOffset <= startOffset) return null;
        bytesWritten += endOffset - startOffset;
        if (startOffset == 0 && endOffset == data.length) {
          return Uint8List.fromList(data);
        }
        return Uint8List.sublistView(data, startOffset, endOffset).sublist(0);
      }

      await for (final chunk in input) {
        int offset = 0;
        while (offset < chunk.length &&
            (maxOutputBytes == null || bytesWritten < maxOutputBytes)) {
          final take = (2048 - blockFill).clamp(0, chunk.length - offset);
          block.setRange(blockFill, blockFill + take, chunk, offset);
          blockFill += take;
          offset += take;

          if (blockFill == 2048) {
            final Uint8List processed = (counter % 3) == 0
                ? decryptor.decrypt(block)
                : block;
            counter++;
            blockFill = 0;

            final out = sliceForOutput(processed, 2048);
            if (out != null) {
              yield out;
            }
          }
        }
        if (maxOutputBytes != null && bytesWritten >= maxOutputBytes) {
          return;
        }
      }

      if (blockFill > 0 &&
          (maxOutputBytes == null || bytesWritten < maxOutputBytes)) {
        final out = sliceForOutput(block, blockFill);
        if (out != null) {
          yield out;
        }
      }
    }

    try {
      await output.addStream(decryptedBlocks());
    } catch (e) {
      // Ignore errors if output is already closed (skip/stop)
    } finally {
      try {
        await output.close();
      } catch (_) {
        // Ignore errors if already closed
      }
    }
  }

  /// Fetch fresh track token from Deezer API
  Future<String?> _getFreshTrackToken(String trackId) async {
    try {
      Map<dynamic, dynamic> data = await api.callGwApi(
        'song.getListData',
        params: {
          'sng_ids': [trackId],
        },
      );

      if (data['results']?['data'] != null &&
          (data['results']['data'] as List).isNotEmpty) {
        final trackData = data['results']['data'][0];
        final fallbackData = trackData['FALLBACK'];
        final freshToken = (fallbackData is Map
                ? fallbackData['TRACK_TOKEN']
                : null) ??
            trackData['TRACK_TOKEN'];
        return freshToken?.toString();
      }

      Logger.root.warning('No track data returned for trackId: $trackId');
      return null;
    } catch (e, st) {
      Logger.root.warning('Error fetching fresh track token: $e\n$st');
      return null;
    }
  }

  /// Get track URL - tries modern API first, falls back to legacy
  Future<({String url, String format, bool encrypted})?> _getTrackUrl(
    String trackId,
    String trackToken,
    String md5origin,
    String mediaVersion,
    int quality,
  ) async {
    try {
      if (api.licenseToken != null && api.licenseToken!.isNotEmpty == true) {
        var resolved = await _getTrackUrlFromAPI(
          trackId,
          trackToken,
          quality,
        );
        if (resolved.result == null && !resolved.formatUnavailable) {
          final freshToken = await _getFreshTrackToken(trackId);
          if (freshToken != null && freshToken.isNotEmpty) {
            resolved = await _getTrackUrlFromAPI(trackId, freshToken, quality);
          }
        }

        if (resolved.result != null && resolved.result!.url.isNotEmpty) {
          return resolved.result;
        }
      } else {
        Logger.root.warning(
          'No license token available (licenseToken: ${api.licenseToken})',
        );
      }
      return null;
    } catch (e, st) {
      Logger.root.warning('Error getting track URL: $e\n$st');
      return null;
    }
  }

  /// Get track URL from Deezer API (modern method)
  Future<
    ({
      ({String url, String format, bool encrypted})? result,
      bool formatUnavailable,
    })
  >
  _getTrackUrlFromAPI(
    String trackId,
    String trackToken,
    int quality,
  ) async {
    try {
      final isUploadedTrack = trackId.startsWith('-');
      final deezerCfg = settings.platformConfigs['deezer'];
      final disableFlac24 =
          deezerCfg is Map && deezerCfg['disableFlac24'] == true;
      final formats = isUploadedTrack
          ? <String>['MP3_MISC']
          : switch (quality) {
              9 => disableFlac24
                  ? <String>['FLAC']
                  : <String>['FLAC_24', 'FLAC'],
              3 => <String>['MP3_320'],
              _ => <String>['MP3_128'],
            };

      final requestedFormats = formats
          .map(
            (format) => {
              'cipher': 'BF_CBC_STRIPE',
              'format': format,
            },
          )
          .toList();

      final payload = {
        'license_token': api.licenseToken,
        'media': [
          {
            'type': 'FULL',
            'formats': requestedFormats,
          },
        ],
        'track_tokens': [trackToken],
      };

      final headers = {
        'Content-Type': 'application/json',
        'Cookie': 'arl=${api.arl}',
      };

      final response = await http.post(
        Uri.parse('https://media.deezer.com/v1/get_url'),
        headers: headers,
        body: jsonEncode(payload),
      );

      if (response.statusCode == 200) {
        final body = jsonDecode(response.body);
        if (body['data'] != null) {
          final data = body['data'] as List;
          var formatUnavailable = false;
          for (var item in data) {
            if (item['media'] != null && (item['media'] as List).isNotEmpty) {
              final media = item['media'][0];
              if (media['sources'] != null &&
                  (media['sources'] as List).isNotEmpty) {
                final url = media['sources'][0]['url']?.toString();
                if (url == null || url.isEmpty) continue;
                // The API's returned format is authoritative. When older API
                // responses omit it, report regular FLAC for a FLAC request
                // rather than claiming 24-bit based only on request order.
                final format = media['format']?.toString() ??
                    (quality == 9 ? 'FLAC' : formats.first);
                final rawCipher = media['cipher'];
                final cipherType = (rawCipher is Map
                        ? rawCipher['type']
                        : rawCipher)
                    ?.toString()
                    .toUpperCase();
                final encrypted =
                    cipherType != 'NONE' &&
                    !url.contains('/mobile/media/v1/url/');
                return (
                  result: (url: url, format: format, encrypted: encrypted),
                  formatUnavailable: false,
                );
              } else {
                Logger.root.warning('No sources in media item');
              }
            } else {
              final errors = item['errors'];
              if (errors is List && errors.isNotEmpty) {
                for (final err in errors) {
                  final code = err is Map ? err['code'] : null;
                  final message =
                      (err is Map ? err['message']?.toString() : null)
                          ?.toLowerCase() ??
                      '';
                  // 2002 = Wrong license / quality tier not entitled for this
                  // account (e.g. FLAC/MP3_320 on a free account).
                  if (code == 2002 ||
                      message.contains('license') ||
                      message.contains('rights')) {
                    formatUnavailable = true;
                  }
                }
              } else if (item['media'] is List &&
                  (item['media'] as List).isEmpty) {
                // Empty media list without token error means the requested
                // format is not available for this account/track.
                formatUnavailable = true;
              }
              Logger.root.warning(
                'No media in data item (quality=$quality, formatUnavailable=$formatUnavailable)',
              );
            }
          }
          Logger.root.warning('No valid URL found in API response data');
          return (result: null, formatUnavailable: formatUnavailable);
        } else {
          Logger.root.warning('API response has no data field');
        }
      } else {
        Logger.root.warning(
          'API returned status ${response.statusCode}: ${response.body}',
        );
      }
    } catch (e, st) {
      Logger.root.warning('Error getting track URL from API: $e\n$st');
    }
    return (result: null, formatUnavailable: false);
  }
}
