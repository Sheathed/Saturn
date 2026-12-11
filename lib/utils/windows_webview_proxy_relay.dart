import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'app_http_proxy.dart';

/// Local loopback HTTP/`CONNECT` proxy relay for Windows WebView2.
///
/// WebView2 bakes `--proxy-server=...` into its shared Chromium environment at
/// initialization time and cannot change it at runtime. By pointing WebView2 at
/// this loopback relay once on startup, Saturn can enable, disable, or change
/// upstream proxy settings & credentials live with zero app restart—and
/// proactively injects `Proxy-Authorization: Basic ...` on the first `CONNECT`
/// so Squid never rejects WebView2 background probes with `407`.
class WindowsWebViewProxyRelay {
  WindowsWebViewProxyRelay._() : connectOverride = null;
  WindowsWebViewProxyRelay.withConnector(this.connectOverride);
  final Future<Socket?> Function(String host, int port)? connectOverride;

  static final WindowsWebViewProxyRelay instance = WindowsWebViewProxyRelay._();

  ServerSocket? _server;
  String? _upstreamHost;
  int? _upstreamPort;
  String? _basicAuthHeader;

  int? get port => _server?.port;

  /// Updates the live upstream proxy target (or `null` for direct connections).
  void update(String? address, {String? username, String? password}) {
    final normalized = address == null ? null : AppHttpProxy.normalize(address);
    if (normalized == null) {
      _upstreamHost = null;
      _upstreamPort = null;
      _basicAuthHeader = null;
      return;
    }
    final uri = Uri.parse('http://$normalized');
    _upstreamHost = uri.host;
    _upstreamPort = uri.port;
    final user = username?.trim();
    if (user != null && user.isNotEmpty) {
      final pass = password ?? '';
      _basicAuthHeader =
          'Basic ${base64Encode(utf8.encode('$user:$pass'))}';
    } else {
      _basicAuthHeader = null;
    }
  }

  /// Starts the loopback listener if not already running and returns its port.
  Future<int> ensureStarted() async {
    final existing = _server;
    if (existing != null) return existing.port;
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    server.listen(
      (Socket client) {
        unawaited(_handleClient(client));
      },
      onError: (_) {},
      cancelOnError: false,
    );
    return server.port;
  }

  /// Stops the loopback listener (primarily for tests).
  Future<void> close() async {
    final server = _server;
    _server = null;
    await server?.close();
  }

  Future<void> _handleClient(Socket client) async {
    unawaited(client.done.catchError((_) {}));
    try {
      client.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    final buffer = BytesBuilder(copy: false);
    final headerDone = Completer<int>();
    final pendingChunks = <Uint8List>[];
    StreamController<Uint8List>? bodyForwarder;
    var clientClosed = false;

    late final StreamSubscription<Uint8List> sub;
    sub = client.listen(
      (chunk) {
        if (!headerDone.isCompleted) {
          buffer.add(chunk);
          final bytes = buffer.toBytes();
          final endIdx = _findHeaderEnd(bytes);
          if (endIdx >= 0) {
            headerDone.complete(endIdx);
          } else if (bytes.length > 64 * 1024) {
            headerDone.completeError(
              const FormatException('HTTP proxy header too large'),
            );
          }
        } else if (bodyForwarder != null) {
          final forwarder = bodyForwarder;
          if (!forwarder.isClosed) {
            forwarder.add(chunk);
          }
        } else {
          pendingChunks.add(chunk);
        }
      },
      onError: (_) {
        clientClosed = true;
        if (!headerDone.isCompleted) {
          headerDone.completeError(const SocketException('Client read error'));
        }
        bodyForwarder?.close();
      },
      onDone: () {
        clientClosed = true;
        if (!headerDone.isCompleted) {
          headerDone.completeError(const SocketException('Client closed'));
        }
        bodyForwarder?.close();
      },
      cancelOnError: true,
    );

    Socket? upstream;
    try {
      final headerEnd = await headerDone.future.timeout(
        const Duration(seconds: 15),
      );
      final allBytes = buffer.takeBytes();
      final headerBytes = allBytes.sublist(0, headerEnd);
      final leftover = allBytes.length > headerEnd
          ? allBytes.sublist(headerEnd)
          : Uint8List(0);

      final headerText = latin1.decode(headerBytes);
      final lines = headerText.split('\r\n');
      if (lines.isEmpty) {
        client.destroy();
        return;
      }
      final requestLine = lines.first;
      final parts = requestLine.split(' ');
      if (parts.length < 3) {
        client.destroy();
        return;
      }
      final method = parts[0].toUpperCase();
      final target = parts[1];
      final httpVersion = parts[2];

      final proxyHost = _upstreamHost;
      final proxyPort = _upstreamPort;
      final authHeader = _basicAuthHeader;

      if (method == 'CONNECT') {
        final (host, port) = _parseAuthority(target, defaultPort: 443);
        final routed = await connectOverride?.call(host, port);
        if (routed != null) {
          upstream = routed;
          client.add(latin1.encode('$httpVersion 200 Connection Established\r\n\r\n'));
        } else if (proxyHost != null && proxyPort != null) {
          upstream = await Socket.connect(
            proxyHost,
            proxyPort,
            timeout: const Duration(seconds: 15),
          );
          final forwarded = _rewriteProxyHeaders(
            requestLine,
            lines.skip(1),
            authHeader: authHeader,
          );
          upstream.add(latin1.encode(forwarded));
        } else {
          final (host, port) = _parseAuthority(target, defaultPort: 443);
          upstream = await Socket.connect(
            host,
            port,
            timeout: const Duration(seconds: 15),
          );
          client.add(
            latin1.encode('$httpVersion 200 Connection Established\r\n\r\n'),
          );
        }
      } else {
        if (proxyHost != null && proxyPort != null) {
          upstream = await Socket.connect(
            proxyHost,
            proxyPort,
            timeout: const Duration(seconds: 15),
          );
          final forwarded = _rewriteProxyHeaders(
            requestLine,
            lines.skip(1),
            authHeader: authHeader,
            forceClose: true,
          );
          upstream.add(latin1.encode(forwarded));
        } else {
          final parsed = Uri.parse(target);
          final host = parsed.host;
          final port = parsed.hasPort
              ? parsed.port
              : (parsed.scheme == 'https' ? 443 : 80);
          final originPath =
              '${parsed.path.isEmpty ? '/' : parsed.path}'
              '${parsed.hasQuery ? '?${parsed.query}' : ''}';
          upstream = await Socket.connect(
            host,
            port,
            timeout: const Duration(seconds: 15),
          );
          final forwarded = _rewriteDirectHttpHeaders(
            '$method $originPath $httpVersion',
            lines.skip(1),
            hostHeader: parsed.hasPort ? '$host:$port' : host,
          );
          upstream.add(latin1.encode(forwarded));
        }
      }

      final remote = upstream;
      unawaited(remote.done.catchError((_) {}));
      try {
        remote.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {}
      if (leftover.isNotEmpty) {
        remote.add(leftover);
      }
      for (final chunk in pendingChunks) {
        remote.add(chunk);
      }
      pendingChunks.clear();

      if (clientClosed) {
        remote.destroy();
        return;
      }

      bodyForwarder = StreamController<Uint8List>();
      final clientToRemote = bodyForwarder.stream.listen(
        (data) {
          try {
            remote.add(data);
          } catch (_) {}
        },
        onError: (_) => remote.destroy(),
        onDone: () {
          try {
            remote.destroy();
          } catch (_) {}
        },
      );

      final remoteDone = Completer<void>();
      final remoteToClient = remote.listen(
        (data) {
          try {
            client.add(data);
          } catch (_) {}
        },
        onError: (_) {
          if (!remoteDone.isCompleted) remoteDone.complete();
        },
        onDone: () {
          if (!remoteDone.isCompleted) remoteDone.complete();
        },
      );

      await remoteDone.future;
      await clientToRemote.cancel();
      await remoteToClient.cancel();
    } catch (_) {
      try {
        client.add(
          latin1.encode(
            'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
          ),
        );
      } catch (_) {}
    } finally {
      await sub.cancel();
      await bodyForwarder?.close();
      try {
        upstream?.destroy();
      } catch (_) {}
      try {
        client.destroy();
      } catch (_) {}
    }
  }

  static int _findHeaderEnd(Uint8List bytes) {
    for (var i = 0; i + 3 < bytes.length; i++) {
      if (bytes[i] == 13 &&
          bytes[i + 1] == 10 &&
          bytes[i + 2] == 13 &&
          bytes[i + 3] == 10) {
        return i + 4;
      }
    }
    return -1;
  }

  static (String, int) _parseAuthority(String authority, {int defaultPort = 443}) {
    if (authority.startsWith('[')) {
      final close = authority.indexOf(']');
      if (close > 0) {
        final host = authority.substring(1, close);
        final rest = authority.substring(close + 1);
        final port = rest.startsWith(':')
            ? (int.tryParse(rest.substring(1)) ?? defaultPort)
            : defaultPort;
        return (host, port);
      }
    }
    final colon = authority.lastIndexOf(':');
    if (colon > 0) {
      final host = authority.substring(0, colon);
      final port = int.tryParse(authority.substring(colon + 1)) ?? defaultPort;
      return (host, port);
    }
    return (authority, defaultPort);
  }

  static String _rewriteProxyHeaders(
    String requestLine,
    Iterable<String> headerLines, {
    String? authHeader,
    bool forceClose = false,
  }) {
    final out = StringBuffer('$requestLine\r\n');
    for (final line in headerLines) {
      if (line.isEmpty) continue;
      final lower = line.toLowerCase();
      if (lower.startsWith('proxy-authorization:')) continue;
      if (forceClose &&
          (lower.startsWith('connection:') ||
              lower.startsWith('proxy-connection:'))) {
        continue;
      }
      out.write('$line\r\n');
    }
    if (authHeader != null) {
      out.write('Proxy-Authorization: $authHeader\r\n');
    }
    if (forceClose) {
      out.write('Proxy-Connection: close\r\n');
      out.write('Connection: close\r\n');
    }
    out.write('\r\n');
    return out.toString();
  }

  static String _rewriteDirectHttpHeaders(
    String requestLine,
    Iterable<String> headerLines, {
    required String hostHeader,
  }) {
    final out = StringBuffer('$requestLine\r\n');
    var sawHost = false;
    for (final line in headerLines) {
      if (line.isEmpty) continue;
      final lower = line.toLowerCase();
      if (lower.startsWith('proxy-authorization:') ||
          lower.startsWith('proxy-connection:') ||
          lower.startsWith('connection:')) {
        continue;
      }
      if (lower.startsWith('host:')) sawHost = true;
      out.write('$line\r\n');
    }
    if (!sawHost) {
      out.write('Host: $hostHeader\r\n');
    }
    out.write('Connection: close\r\n\r\n');
    return out.toString();
  }
}
