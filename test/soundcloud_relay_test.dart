import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saturn/service/saturn_audio_models.dart';
import 'package:saturn/utils/app_http_proxy.dart';
import 'package:saturn/utils/soundcloud_relay.dart';

const token = 'test-only-abcdefghijklmnopqrstuvwxyz123456';

void main() {
  tearDown(() {
    SoundCloudRelay.configure(enabled: false);
    AppHttpProxy.configure(null);
  });

  test('relay endpoint rejects remote cleartext and URL credentials', () {
    for (final url in ['http://relay.example', 'https://user:pass@relay.example', 'https://relay.example?token=x']) {
      expect(() => SoundCloudRelay.validateEndpoint(url), throwsFormatException);
    }
    expect(SoundCloudRelay.validateEndpoint('https://relay.example/path').path, '/path/');
  });

  test('API, POST body, ranges and rewritten segment URLs use header authentication', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final seen = <HttpRequest>[];
    server.listen((req) async {
      seen.add(req);
      expect(req.uri.path, '/private/fetch');
      expect(req.headers.value('authorization'), 'Bearer $token');
      expect(req.uri.toString(), isNot(contains(token)));
      if (seen.length == 1) {
        expect(req.uri.queryParameters['url'], 'https://api.soundcloud.com/session?x=1');
        expect(req.headers.value('x-saturn-upstream-authorization'), 'OAuth private-sc-token');
        expect(await utf8.decoder.bind(req).join(), 'hello');
      } else {
        expect(req.headers.value('x-saturn-upstream-authorization'), isNull);
        expect(req.headers.value('range'), 'bytes=2-5');
      }
      req.response.write('ok');
      await req.response.close();
    });
    SoundCloudRelay.configure(enabled: true, endpoint: 'http://127.0.0.1:${server.port}/private', token: token);
    AppHttpProxy.configure('127.0.0.1:1'); // relay must bypass the ordinary proxy
    final client = HttpClient();
    try {
      final request = await client.postUrl(Uri.parse('https://api.soundcloud.com/session?x=1'));
      request.headers.set('Authorization', 'OAuth private-sc-token');
      request.write('hello');
      expect(await utf8.decoder.bind(await request.close()).join(), 'ok');
      final segment = Uri.parse('http://127.0.0.1:${server.port}/private/fetch?url=https%3A%2F%2Fmedia.sndcdn.com%2Fsegment.ts');
      final range = await client.getUrl(segment);
      range.headers.set('Range', 'bytes=2-5');
      range.headers.set('Authorization', 'Bearer $token');
      expect(await utf8.decoder.bind(await range.close()).join(), 'ok');
      expect(seen.length, 2);
    } finally {
      client.close(force: true);
      await server.close(force: true);
    }
  });

  test('native sources preserve HLS detection and separate credentials', () {
    SoundCloudRelay.configure(enabled: true, endpoint: 'https://relay.example/private', token: token);
    final source = SoundCloudRelay.wrapSource(SaturnAudioSource(
      uri: Uri.parse('https://media.sndcdn.com/playlist.m3u8'),
      tag: const MediaItem(id: 'sc-test', title: 'Test'),
      headers: const {'Authorization': 'OAuth sc-token'},
    ));
    expect(source.uri.host, 'relay.example');
    expect(source.isHls, isTrue);
    expect(source.headers['Authorization'], 'Bearer $token');
    expect(source.headers['X-Saturn-Upstream-Authorization'], 'OAuth sc-token');
    expect(source.uri.toString(), isNot(contains(token)));
    expect(SoundCloudRelay.shouldRelay(Uri.parse('https://soundcloud.com.evil.test')), isFalse);
  });

  test('WebView CONNECT uses an authenticated binary tunnel with the real target host', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final tunnels = <WebSocket>[];
    server.listen((req) async {
      expect(req.uri.path, '/tunnel');
      expect(req.uri.queryParameters['host'], 'secure.soundcloud.com');
      expect(req.headers.value('authorization'), 'Bearer $token');
      final ws = await WebSocketTransformer.upgrade(req);
      tunnels.add(ws);
      ws.listen((data) => ws.add(data));
    });
    SoundCloudRelay.configure(enabled: true, endpoint: 'http://127.0.0.1:${server.port}', token: token);
    AppHttpProxy.configure(null);
    final address = await SoundCloudRelay.webViewProxyAddress(null);
    final client = await Socket.connect('127.0.0.1', int.parse(address!.split(':').last));
    final received = <int>[];
    final header = Completer<void>();
    final echoed = Completer<void>();
    final sub = client.listen((bytes) {
      received.addAll(bytes);
      final text = latin1.decode(received);
      if (text.contains('\r\n\r\n') && !header.isCompleted) header.complete();
      if (text.endsWith('test-binary-payload') && !echoed.isCompleted) echoed.complete();
    });
    try {
      client.write('CONNECT secure.soundcloud.com:443 HTTP/1.1\r\nHost: secure.soundcloud.com:443\r\n\r\n');
      await header.future.timeout(const Duration(seconds: 5));
      expect(latin1.decode(received), contains('200 Connection Established'));
      client.add(utf8.encode('test-binary-payload'));
      await echoed.future.timeout(const Duration(seconds: 5));
    } finally {
      client.destroy();
      await sub.cancel();
      for (final ws in tunnels) { await ws.close(); }
      await server.close(force: true);
    }
  });
}
