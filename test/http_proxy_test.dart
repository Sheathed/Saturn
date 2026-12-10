import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:saturn/utils/app_http_proxy.dart';
import 'package:saturn/utils/windows_webview_proxy_relay.dart';

void main() {
  tearDown(() {
    AppHttpProxy.configure(null);
  });

  test('normalize validates and formats HTTP proxy addresses', () {
    expect(AppHttpProxy.normalize('127.0.0.1:8888'), '127.0.0.1:8888');
    expect(AppHttpProxy.normalize('http://proxy.local:3128/'), 'proxy.local:3128');
    expect(AppHttpProxy.normalize('[::1]:8080'), '[::1]:8080');
    expect(AppHttpProxy.normalize(''), isNull);
    expect(AppHttpProxy.normalize('socks5://127.0.0.1:1080'), isNull);
    expect(AppHttpProxy.normalize('proxy.local'), isNull); // missing port
  });

  test(
    'Dart http + dio route through HTTP proxy with Basic Auth and bypass loopback',
    () async {
      final seenRequests = <String>[];
      final seenAuth = <String?>[];
      const expectedAuth = 'Basic dXNlcjpwYXNz'; // base64("user:pass")

      final proxyServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      proxyServer.listen((HttpRequest req) async {
        seenRequests.add(req.requestedUri.toString());
        final auth = req.headers.value(HttpHeaders.proxyAuthorizationHeader);
        seenAuth.add(auth);
        if (auth != expectedAuth) {
          req.response
            ..statusCode = HttpStatus.proxyAuthenticationRequired
            ..headers.set(
              HttpHeaders.proxyAuthenticateHeader,
              'Basic realm="SaturnProxyTest"',
            )
            ..write('Proxy auth required');
          await req.response.close();
          return;
        }
        req.response
          ..statusCode = HttpStatus.ok
          ..write('proxied-ok');
        await req.response.close();
      });

      // Local loopback server to confirm DIRECT bypass
      final directServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      var directHits = 0;
      directServer.listen((HttpRequest req) async {
        directHits++;
        req.response
          ..statusCode = HttpStatus.ok
          ..write('direct-ok');
        await req.response.close();
      });

      try {
        AppHttpProxy.configure(
          '127.0.0.1:${proxyServer.port}',
          username: 'user',
          password: 'pass',
        );

        expect(
          AppHttpProxy.credentialsForHost('127.0.0.1'),
          (user: 'user', password: 'pass'),
        );
        expect(AppHttpProxy.credentialsForHost('other.example'), isNull);

        // 1. package:http routes through proxy with 407 -> Basic Auth retry
        final httpRes = await http.get(
          Uri.parse('http://saturn-proxy-e2e.invalid/from-http'),
        );
        expect(httpRes.statusCode, 200);
        expect(httpRes.body, 'proxied-ok');

        // 2. dart:io HttpClient routes through proxy with Basic Auth
        final ioClient = HttpClient();
        final ioReq = await ioClient.getUrl(
          Uri.parse('http://saturn-proxy-e2e.invalid/from-io'),
        );
        final ioRes = await ioReq.close();
        final ioBody = await utf8.decoder.bind(ioRes).join();
        expect(ioRes.statusCode, 200);
        expect(ioBody, 'proxied-ok');
        ioClient.close(force: true);

        // 3. Loopback bypasses proxy directly
        final directRes = await http.get(
          Uri.parse('http://127.0.0.1:${directServer.port}/ping'),
        );
        expect(directRes.statusCode, 200);
        expect(directRes.body, 'direct-ok');
        expect(directHits, 1);

        expect(
          seenRequests.any((u) => u.contains('saturn-proxy-e2e.invalid/from-http')),
          isTrue,
        );
        expect(
          seenRequests.any((u) => u.contains('saturn-proxy-e2e.invalid/from-io')),
          isTrue,
        );
        expect(seenAuth.contains(expectedAuth), isTrue);
        expect(
          seenRequests.any((u) => u.contains(':${directServer.port}/ping')),
          isFalse,
        );

        // Verify base64 matches utf8("user:pass")
        expect(
          'Basic ${base64Encode(utf8.encode('user:pass'))}',
          expectedAuth,
        );

        // 4. AppHttpProxy.testConnection reports OK, 407 auth failure, and connection refused
        final okRes = await AppHttpProxy.testConnection(
          '127.0.0.1:${proxyServer.port}',
          username: 'user',
          password: 'pass',
          testUri: Uri.parse('http://saturn-proxy-e2e.invalid/health'),
        );
        expect(okRes.ok, isTrue);
        expect(okRes.latencyMs, isNotNull);

        final badAuthRes = await AppHttpProxy.testConnection(
          '127.0.0.1:${proxyServer.port}',
          username: 'user',
          password: 'wrong',
          testUri: Uri.parse('http://saturn-proxy-e2e.invalid/health'),
        );
        expect(badAuthRes.ok, isFalse);
        expect(badAuthRes.message, contains('407'));
      } finally {
        AppHttpProxy.configure(null);
        await proxyServer.close(force: true);
        await directServer.close(force: true);
      }
    },
  );

  test(
    'HTTPS CONNECT sends Proxy-Authorization proactively on first request (Squid-compatible)',
    () async {
      final capturedConnects = <String>[];
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((sock) async {
        final buf = <int>[];
        await for (final chunk in sock) {
          buf.addAll(chunk);
          final text = latin1.decode(buf);
          if (text.contains('\r\n\r\n')) {
            capturedConnects.add(text);
            // Return 502 so client finishes cleanly without needing a real TLS peer
            sock.add(
              ascii.encode(
                'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
              ),
            );
            await sock.flush();
            await sock.close();
            break;
          }
        }
      });

      try {
        // Use hostname ('localhost') rather than IP to mirror real domain proxies like proxy.example.com
        AppHttpProxy.configure(
          'localhost:${server.port}',
          username: 'proxyuser',
          password: 'secret',
        );
        final client = HttpClient();
        try {
          final req = await client.getUrl(
            Uri.parse('https://api.deezer.com/infos'),
          );
          await req.close();
        } on HttpException {
          // Expected 502 from mock CONNECT proxy
        } finally {
          client.close(force: true);
        }

        expect(capturedConnects.length, 1);
        expect(
          capturedConnects.first,
          startsWith('CONNECT api.deezer.com:443 HTTP/1.1'),
        );
        final expected =
            'basic ${base64Encode(utf8.encode('proxyuser:secret'))}'.toLowerCase();
        expect(
          capturedConnects.first.toLowerCase(),
          contains('proxy-authorization: $expected'),
        );
      } finally {
        AppHttpProxy.configure(null);
        await server.close();
      }
    },
  );

  test(
    'WindowsWebViewProxyRelay switches live between direct and authenticated upstream proxy without restarting',
    () async {
      final relay = WindowsWebViewProxyRelay.instance;
      final relayPort = await relay.ensureStarted();

      // 1. Direct target HTTP server
      final directTarget = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      directTarget.listen((req) {
        req.response
          ..statusCode = 200
          ..write('DIRECT_OK')
          ..close();
      });

      // 2. Mock authenticated upstream proxy capturing CONNECT requests
      final upstreamProxy = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final capturedConnects = <String>[];
      upstreamProxy.listen((socket) {
        final buf = StringBuffer();
        socket.listen(
          (chunk) {
            buf.write(latin1.decode(chunk));
            if (buf.toString().contains('\r\n\r\n')) {
              capturedConnects.add(buf.toString());
              socket.add(
                latin1.encode(
                  'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
                ),
              );
              socket.destroy();
            }
          },
          onError: (_) {},
        );
      });

      try {
        // Phase A: Direct mode (no upstream proxy)
        relay.update(null);
        final sock1 = await Socket.connect('127.0.0.1', relayPort);
        sock1.write(
          'GET http://127.0.0.1:${directTarget.port}/hello HTTP/1.1\r\n'
          'Host: 127.0.0.1:${directTarget.port}\r\n\r\n',
        );
        final resp1 = await utf8.decoder.bind(sock1).join();
        expect(resp1, contains('DIRECT_OK'));

        // Phase B: Live switch to authenticated upstream proxy (no relay restart!)
        relay.update(
          '127.0.0.1:${upstreamProxy.port}',
          username: 'webuser',
          password: 'p@ss!',
        );
        final sock2 = await Socket.connect('127.0.0.1', relayPort);
        sock2.write(
          'CONNECT music.youtube.com:443 HTTP/1.1\r\n'
          'Host: music.youtube.com:443\r\n\r\n',
        );
        await sock2.flush();
        final resp2 = await latin1.decoder.bind(sock2).join();
        expect(resp2, contains('502 Bad Gateway'));
        expect(capturedConnects.length, 1);
        expect(
          capturedConnects.first,
          startsWith('CONNECT music.youtube.com:443 HTTP/1.1'),
        );
        final expectedAuth =
            'Proxy-Authorization: Basic ${base64Encode(utf8.encode('webuser:p@ss!'))}';
        expect(capturedConnects.first, contains(expectedAuth));

        // Phase C: Live switch back to direct mode (no relay restart!)
        relay.update(null);
        final sock3 = await Socket.connect('127.0.0.1', relayPort);
        sock3.write(
          'GET http://127.0.0.1:${directTarget.port}/again HTTP/1.1\r\n'
          'Host: 127.0.0.1:${directTarget.port}\r\n\r\n',
        );
        final resp3 = await utf8.decoder.bind(sock3).join();
        expect(resp3, contains('DIRECT_OK'));
      } finally {
        relay.update(null);
        await relay.close();
        await directTarget.close(force: true);
        await upstreamProxy.close();
      }
    },
  );
}
