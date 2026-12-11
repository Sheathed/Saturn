import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saturn/api/definitions.dart';
import 'package:saturn/platform/soundcloud/soundcloud_api.dart';
import 'package:saturn/platform/soundcloud/soundcloud_client.dart';
import 'package:saturn/platform/soundcloud/soundcloud_stream_provider.dart';
import 'package:saturn/settings.dart';
import 'package:saturn/utils/clear_hls_download.dart';

class _MediaClient extends SoundCloudInternalClient {
  final Map<String, String> media;
  _MediaClient(this.media);
  @override
  Future<dynamic> getMedia(Uri uri) async => {'url': media[uri.path]!};
}

Track _track(List<String> protocols) => Track(
  id: '1',
  platformId: 'soundcloud',
  playbackDetails: [
    '',
    '',
    '',
    '',
    '',
    jsonEncode([
      for (final protocol in protocols)
        {
          'url': 'https://api.example.com/$protocol',
          'format': {'protocol': protocol, 'mime_type': 'audio/mpeg'},
          'snipped': false,
        },
    ]),
  ],
);

void main() {
  test(
    'SoundCloud downloads prefer progressive over mobile playback HLS',
    () async {
      final api = SoundCloudApi(
        client: _MediaClient({
          '/hls': 'https://media.example.com/stream.m3u8',
          '/progressive': 'https://media.example.com/track.mp3',
        }),
      );
      final provider = SoundCloudStreamProvider(api, preferHls: true);
      final track = _track(['hls', 'progressive']);
      expect(
        (await provider.getStream(track, AudioQuality.MP3_128)).format,
        'HLS',
      );
      final download = await provider.getDownloadStream(
        track,
        AudioQuality.MP3_128,
      );
      expect(download.format, 'MP3');
      expect(download.url, endsWith('/track.mp3'));
    },
  );

  test(
    'clear HLS playlist resolves relative segments and rejects encryption',
    () {
      final uri = Uri.parse('https://cdn.example.com/audio/playlist.m3u8');
      expect(
        parseClearHlsSegments(
          uri,
          '#EXTM3U\n#EXTINF:1,\na.mp3?key=1\n../b.mp3\n#EXT-X-ENDLIST\n',
        ),
        [
          'https://cdn.example.com/audio/a.mp3?key=1',
          'https://cdn.example.com/b.mp3',
        ],
      );
      for (final tag in [
        '#EXT-X-KEY:METHOD=AES-128,URI="key"',
        '#EXT-X-MAP:URI="init"',
        '#EXT-X-BYTERANGE:40@0',
      ]) {
        expect(
          () => parseClearHlsSegments(
            uri,
            '#EXTM3U\n$tag\na.mp3\n#EXT-X-ENDLIST',
          ),
          throwsUnsupportedError,
        );
      }
    },
  );

  test('HLS-only SoundCloud track downloads all segments in order', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final root = 'http://127.0.0.1:${server.port}';
    final paths = <String>[];
    var failSecond = false;
    server.listen((request) async {
      paths.add(request.uri.path);
      if (request.uri.path == '/playlist') {
        request.response.write(
          '#EXTM3U\n#EXTINF:1,\na\n#EXTINF:1,\nb\n#EXT-X-ENDLIST\n',
        );
      } else if (failSecond && request.uri.path == '/b') {
        request.response.statusCode = 503;
      } else {
        request.response.add(request.uri.path == '/a' ? [1, 2, 3] : [4, 5]);
      }
      await request.response.close();
    });
    final dir = await Directory.systemTemp.createTemp('saturn-hls-test');
    addTearDown(() async {
      await server.close(force: true);
      await dir.delete(recursive: true);
    });
    final provider = SoundCloudStreamProvider(
      SoundCloudApi(client: _MediaClient({'/hls': '$root/playlist'})),
      preferHls: true,
    );
    final stream = await provider.getDownloadStream(
      _track(['hls']),
      AudioQuality.MP3_128,
    );
    expect(stream.format, 'MP3');
    final output = File('${dir.path}/track');
    Future<int?> download({bool Function()? cancelled}) =>
        downloadClearHlsSegments(
          (stream.meta['segmentUrls'] as List).cast<String>(),
          output,
          isCancelled: cancelled ?? () => false,
          onProgress: (_) {},
          addCancelListener: (_) {},
          removeCancelListener: (_) {},
        );
    expect(await download(), 5);
    expect(await output.readAsBytes(), [1, 2, 3, 4, 5]);
    expect(paths, ['/playlist', '/a', '/b']);
    failSecond = true;
    await expectLater(download(), throwsA(isA<HttpException>()));
    expect(await output.exists(), isFalse);
    expect(await download(cancelled: () => true), isNull);
    expect(await output.exists(), isFalse);
  });
}
