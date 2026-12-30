import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../service/audio_engine/saturn_audio_core_ffi.dart';
import 'soundcloud_relay_io.dart';

typedef ProxyTestResult = ({bool ok, int? latencyMs, String message});

class AppHttpProxy {
  static String? _address;
  static String? _username;
  static String? _password;
  static ProxyTestResult? _lastTestResult;

  static ProxyTestResult? get lastTestResult => _lastTestResult;

  static ({String user, String password})? credentialsForHost(String host) {
    final address = _address;
    final username = _username;
    if (address == null || username == null) return null;
    final proxyHost = Uri.parse('http://$address').host;
    final requestedHost = Uri.tryParse('http://$host')?.host ?? host;
    if (requestedHost.toLowerCase() != proxyHost.toLowerCase()) return null;
    return (user: username, password: _password ?? '');
  }

  static String? normalize(String input) {
    final value = input.trim();
    if (value.isEmpty || RegExp(r'\s').hasMatch(value)) return null;
    final uri = Uri.tryParse(value.contains('://') ? value : 'http://$value');
    if (uri == null ||
        uri.scheme != 'http' ||
        uri.host.isEmpty ||
        !uri.hasPort ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.userInfo.isNotEmpty ||
        (uri.path.isNotEmpty && uri.path != '/') ||
        uri.hasQuery ||
        uri.hasFragment) {
      return null;
    }
    final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    return '$host:${uri.port}';
  }

  static void configure(String? address, {String? username, String? password}) {
    _address = address == null ? null : normalize(address);
    _username = _address == null || username == null || username.isEmpty
        ? null
        : username;
    _password = _username == null ? null : password ?? '';
    _lastTestResult = null;
    if (HttpOverrides.current is! _AppHttpOverrides) {
      HttpOverrides.global = _AppHttpOverrides(HttpOverrides.current);
    }
    _syncRustProxy();
  }

  /// Actively tests connectivity through [address] (with optional Basic
  /// credentials) and returns whether it connected cleanly, the latency in ms,
  /// or the exact failure reason (407 auth, connection refused, DNS, timeout).
  ///
  /// Uses a single-shot probe so wrong credentials fail immediately with `407`
  /// instead of triggering dart:io `HttpClient`'s infinite 407 retry loop.
  static Future<ProxyTestResult> testConnection(
    String address, {
    String? username,
    String? password,
    Uri? testUri,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final normalized = normalize(address);
    if (normalized == null) {
      return (ok: false, latencyMs: null, message: 'Invalid proxy address');
    }
    final user =
        (username == null || username.trim().isEmpty) ? null : username.trim();
    final pass = user == null ? '' : (password ?? '');
    final proxyEndpoint = Uri.parse('http://$normalized');
    final target =
        testUri ?? Uri.parse('https://clients3.google.com/generate_204');
    final basicAuth =
        user != null
            ? 'Basic ${base64Encode(utf8.encode('$user:$pass'))}'
            : null;

    final sw = Stopwatch()..start();
    Socket? socket;
    try {
      socket = await Socket.connect(
        proxyEndpoint.host,
        proxyEndpoint.port,
        timeout: timeout,
      );
      final reqBuf = StringBuffer();
      if (target.scheme == 'https') {
        final targetPort = target.hasPort ? target.port : 443;
        final authority = '${target.host}:$targetPort';
        reqBuf.write('CONNECT $authority HTTP/1.1\r\n');
        reqBuf.write('Host: $authority\r\n');
      } else {
        reqBuf.write('GET $target HTTP/1.1\r\n');
        reqBuf.write('Host: ${target.host}\r\n');
      }
      if (basicAuth != null) {
        reqBuf.write('Proxy-Authorization: $basicAuth\r\n');
      }
      reqBuf.write('Proxy-Connection: close\r\n');
      reqBuf.write('Connection: close\r\n\r\n');

      socket.add(ascii.encode(reqBuf.toString()));
      await socket.flush().timeout(timeout);

      // Read only until the HTTP status line arrives
      final bytes = <int>[];
      final completer = Completer<String>();
      late StreamSubscription<List<int>> sub;
      sub = socket.listen(
        (chunk) {
          bytes.addAll(chunk);
          final text = latin1.decode(bytes);
          final lineEnd = text.indexOf('\r\n');
          if (lineEnd != -1 && !completer.isCompleted) {
            completer.complete(text.substring(0, lineEnd));
            unawaited(sub.cancel());
          }
        },
        onError: (Object err) {
          if (!completer.isCompleted) completer.completeError(err);
        },
        onDone: () {
          if (!completer.isCompleted) {
            completer.complete(latin1.decode(bytes).split('\r\n').first);
          }
        },
      );

      final statusLine = await completer.future.timeout(timeout);
      sw.stop();

      final match = RegExp(r'^HTTP/\d\.\d\s+(\d{3})').firstMatch(statusLine);
      final code = match == null ? null : int.tryParse(match.group(1)!);
      ProxyTestResult result;
      if (code == null) {
        result = (
          ok: false,
          latencyMs: null,
          message:
              'Invalid response from proxy ($normalized): ${statusLine.isEmpty ? 'empty response' : statusLine}',
        );
      } else if (code == HttpStatus.proxyAuthenticationRequired) {
        result = (
          ok: false,
          latencyMs: null,
          message:
              'Proxy authentication failed (407). Check username & password.',
        );
      } else if (code >= 200 && code < 400) {
        result = (
          ok: true,
          latencyMs: sw.elapsedMilliseconds,
          message: 'Connected via $normalized (${sw.elapsedMilliseconds} ms)',
        );
      } else {
        result = (
          ok: false,
          latencyMs: sw.elapsedMilliseconds,
          message: 'Proxy returned HTTP $code ($statusLine)',
        );
      }
      if (normalized == _address) _lastTestResult = result;
      return result;
    } on TimeoutException {
      final r = (
        ok: false,
        latencyMs: null,
        message: 'Timed out connecting to $normalized (${timeout.inSeconds}s)',
      );
      if (normalized == _address) _lastTestResult = r;
      return r;
    } on SocketException catch (e) {
      final detail = e.osError?.message.isNotEmpty == true
          ? e.osError!.message
          : e.message;
      final r = (
        ok: false,
        latencyMs: null,
        message: 'Connection failed ($normalized): $detail',
      );
      if (normalized == _address) _lastTestResult = r;
      return r;
    } catch (e) {
      final r = (ok: false, latencyMs: null, message: 'Proxy test failed: $e');
      if (normalized == _address) _lastTestResult = r;
      return r;
    } finally {
      socket?.destroy();
    }
  }

  static void _syncRustProxy() {
    final ffi = SaturnAudioCoreFfi.tryLoad();
    if (ffi == null) return;
    ffi.configureRelayBypassHost(SoundCloudRelay.bypassHost);
    final addr = _address;
    if (addr == null) {
      ffi.configureHttpProxy(null);
      return;
    }
    final user = _username;
    if (user != null && user.isNotEmpty) {
      final encodedUser = Uri.encodeComponent(user);
      final encodedPass = Uri.encodeComponent(_password ?? '');
      ffi.configureHttpProxy('http://$encodedUser:$encodedPass@$addr');
    } else {
      ffi.configureHttpProxy('http://$addr');
    }
  }
}

class _AppHttpOverrides extends HttpOverrides {
  final HttpOverrides? previous;

  _AppHttpOverrides(this.previous);

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client =
        previous?.createHttpClient(context) ?? super.createHttpClient(context);
    client.idleTimeout = const Duration(seconds: 10);
    client.maxConnectionsPerHost ??= 16;
    // Pre-seed Basic proxy credentials so dart:io sends Proxy-Authorization
    // proactively on the very first HTTPS CONNECT (like curl/browsers/Steam),
    // avoiding Squid 407 + Connection: close failures and saving 1 RTT.
    final initialAddress = AppHttpProxy._address;
    final initialUsername = AppHttpProxy._username;
    if (initialAddress != null && initialUsername != null) {
      final endpoint = Uri.parse('http://$initialAddress');
      client.addProxyCredentials(
        endpoint.host,
        endpoint.port,
        '',
        HttpClientBasicCredentials(
          initialUsername,
          AppHttpProxy._password ?? '',
        ),
      );
    }
    client.authenticateProxy = (host, port, scheme, realm) async {
      final address = AppHttpProxy._address;
      final username = AppHttpProxy._username;
      if (address == null || username == null) return false;
      final endpoint = Uri.parse('http://$address');
      if (port != endpoint.port) return false;
      final hostMatches =
          host.toLowerCase() == endpoint.host.toLowerCase() ||
          InternetAddress.tryParse(host) != null;
      if (!hostMatches) return false;
      final normalizedScheme = scheme.trim().split(RegExp(r'\s+')).first.toLowerCase();
      final credentials = switch (normalizedScheme) {
        'basic' => HttpClientBasicCredentials(
          username,
          AppHttpProxy._password ?? '',
        ),
        'digest' => HttpClientDigestCredentials(
          username,
          AppHttpProxy._password ?? '',
        ),
        _ => null,
      };
      if (credentials == null) return false;
      client.addProxyCredentials(host, port, realm ?? '', credentials);
      return true;
    };
    // Relay routing is limited to SoundCloud's explicit host allowlist, so
    // artwork and API requests use it while unrelated traffic stays direct.
    return SoundCloudRelay.wrapClient(client);
  }

  @override
  String findProxyFromEnvironment(Uri url, Map<String, String>? environment) {
    if (SoundCloudRelay.isRelayUri(url)) return 'DIRECT';
    final host = url.host;
    if (host == 'localhost' ||
        host.endsWith('.localhost') ||
        (InternetAddress.tryParse(host)?.isLoopback ?? false)) {
      return 'DIRECT';
    }
    final address = AppHttpProxy._address;
    if (address != null && (url.scheme == 'http' || url.scheme == 'https')) {
      return 'PROXY $address';
    }
    return previous?.findProxyFromEnvironment(url, environment) ??
        super.findProxyFromEnvironment(url, environment);
  }
}
