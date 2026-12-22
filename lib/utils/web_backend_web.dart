import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/browser_client.dart';
import 'package:logging/logging.dart';
import 'package:web/web.dart' as web;

bool _sharedMode = false;
bool _initialized = false;
String _proxyPath = '/api/proxy';
String _streamPath = '/api/stream';

final Map<String, String> _memoryState = {};
final Map<String, Future<void>> _inFlightWrites = {};
final Map<String, String> _pendingWriteValues = {};

bool get sharedMode => _sharedMode;
bool get initialized => _initialized;

Uri get _originUri {
  final base = Uri.base;
  return Uri(
    scheme: base.scheme,
    host: base.host,
    port: base.hasPort ? base.port : null,
  );
}

bool _isSameOrigin(Uri uri) {
  if (!uri.hasScheme) return true;
  final base = Uri.base;
  return uri.scheme == base.scheme &&
      uri.host == base.host &&
      uri.port == base.port;
}

Future<void> init() async {
  if (_initialized) return;
  final rawClient = BrowserClient();
  try {
    final configUri = _originUri.resolve('/api/config');
    final resp = await rawClient
        .get(configUri)
        .timeout(const Duration(seconds: 6));
    if (resp.statusCode == 200) {
      final map = jsonDecode(resp.body) as Map<String, dynamic>;
      _sharedMode = map['sharedMode'] == true;
      final p = map['proxyPath']?.toString();
      if (p != null && p.isNotEmpty) _proxyPath = p;
      final s = map['streamPath']?.toString();
      if (s != null && s.isNotEmpty) _streamPath = s;
    }

    if (_sharedMode) {
      final stateUri = _originUri.resolve('/api/state');
      final stateResp = await rawClient
          .get(stateUri)
          .timeout(const Duration(seconds: 10));
      if (stateResp.statusCode == 200) {
        final decoded = jsonDecode(stateResp.body);
        if (decoded is Map<String, dynamic>) {
          for (final entry in decoded.entries) {
            if (entry.value is String) {
              _memoryState[entry.key] = entry.value as String;
            }
          }
        }
      }
    }
  } catch (e) {
    Logger.root.warning('WebBackend.init fallback (running without server?): $e');
  } finally {
    rawClient.close();
    _initialized = true;
  }
}

String? readState(String key) {
  if (_sharedMode) {
    return _memoryState[key];
  }
  try {
    return web.window.localStorage.getItem('saturn_$key');
  } catch (_) {
    return _memoryState[key];
  }
}

Future<void> writeState(String key, String value) async {
  _memoryState[key] = value;
  if (!_sharedMode) {
    try {
      web.window.localStorage.setItem('saturn_$key', value);
    } catch (_) {}
    return;
  }

  // Coalesce concurrent writes for the same key so rapid saves never race.
  _pendingWriteValues[key] = value;
  if (_inFlightWrites.containsKey(key)) {
    return _inFlightWrites[key]!;
  }

  final future = _drainWrites(key);
  _inFlightWrites[key] = future;
  try {
    await future;
  } finally {
    _inFlightWrites.remove(key);
  }
}

Future<void> _drainWrites(String key) async {
  final rawClient = BrowserClient();
  try {
    while (_pendingWriteValues.containsKey(key)) {
      final payload = _pendingWriteValues.remove(key)!;
      try {
        final uri = _originUri.resolve('/api/state/$key');
        await rawClient.put(
          uri,
          headers: const {'content-type': 'application/json; charset=utf-8'},
          body: payload,
        );
      } catch (e) {
        Logger.root.warning('Failed to persist shared web state "$key": $e');
      }
    }
  } finally {
    rawClient.close();
  }
}

Future<void> deleteState(String key) async {
  _memoryState.remove(key);
  _pendingWriteValues.remove(key);
  if (!_sharedMode) {
    try {
      web.window.localStorage.removeItem('saturn_$key');
    } catch (_) {}
    return;
  }
  final rawClient = BrowserClient();
  try {
    await rawClient.delete(_originUri.resolve('/api/state/$key'));
  } catch (e) {
    Logger.root.warning('Failed to delete shared web state "$key": $e');
  } finally {
    rawClient.close();
  }
}

Uri proxyUri(Uri target) {
  if (_isSameOrigin(target)) return target;
  if (target.scheme != 'http' && target.scheme != 'https') return target;
  return _originUri
      .resolve(_proxyPath)
      .replace(queryParameters: {'url': target.toString()});
}

String proxyImageUrl(String url) {
  final trimmed = url.trim();
  if (trimmed.isEmpty) return trimmed;
  final parsed = Uri.tryParse(trimmed);
  if (parsed == null) return trimmed;
  if (parsed.scheme != 'http' && parsed.scheme != 'https') return trimmed;
  if (_isSameOrigin(parsed)) return trimmed;
  return proxyUri(parsed).toString();
}

String streamUrl(
  String targetUrl, {
  List<int>? blowfishStripeKey,
  Map<String, String>? headers,
  String? contentType,
}) {
  final parsed = Uri.tryParse(targetUrl);
  if (parsed == null || (parsed.scheme != 'http' && parsed.scheme != 'https')) {
    return targetUrl;
  }
  if (_isSameOrigin(parsed) && parsed.path.startsWith(_streamPath)) {
    return targetUrl;
  }
  final params = <String, String>{'url': targetUrl};
  if (blowfishStripeKey != null && blowfishStripeKey.isNotEmpty) {
    final hex = blowfishStripeKey
        .map((b) => (b & 0xff).toRadixString(16).padLeft(2, '0'))
        .join();
    params['bf_key'] = hex;
  }
  if (headers != null && headers.isNotEmpty) {
    final encoded = base64Url
        .encode(utf8.encode(jsonEncode(headers)))
        .replaceAll('=', '');
    params['h'] = encoded;
  }
  if (contentType != null && contentType.isNotEmpty) {
    params['ct'] = contentType;
  }
  return _originUri.resolve(_streamPath).replace(queryParameters: params).toString();
}

http.Client createHttpClient() => _WebProxyHttpClient();

/// Transparently routes all external `package:http` requests through Saturn's
/// same-origin `/api/proxy` endpoint on Flutter Web.
///
/// Packs custom/browser-forbidden headers (`Cookie`, `User-Agent`, `Referer`,
/// `Origin`, `Authorization`, etc.) into `X-Saturn-Headers` and unpacks
/// upstream `Set-Cookie` headers from `X-Saturn-Set-Cookie`.
class _WebProxyHttpClient extends http.BaseClient {
  final BrowserClient _inner = BrowserClient();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final target = request.url;
    if (_isSameOrigin(target) ||
        (target.scheme != 'http' && target.scheme != 'https')) {
      return _inner.send(request);
    }

    final proxiedUri = proxyUri(target);
    final bodyBytes = await request.finalize().toBytes();

    final forwarded = http.Request(request.method, proxiedUri);
    forwarded.followRedirects = request.followRedirects;
    forwarded.maxRedirects = request.maxRedirects;
    forwarded.persistentConnection = request.persistentConnection;

    if (!request.followRedirects) {
      forwarded.headers['x-saturn-no-redirect'] = '1';
    }

    if (request.headers.isNotEmpty) {
      forwarded.headers['x-saturn-headers'] = jsonEncode(request.headers);
      // Also preserve safe Content-Type / Accept on the outer fetch request
      for (final entry in request.headers.entries) {
        final lower = entry.key.toLowerCase();
        if (lower == 'content-type' || lower == 'accept') {
          forwarded.headers[lower] = entry.value;
        }
      }
    }

    if (bodyBytes.isNotEmpty) {
      forwarded.bodyBytes = bodyBytes;
    }

    final response = await _inner.send(forwarded);

    // Unpack X-Saturn-Set-Cookie and X-Saturn-Redirect-Status / X-Saturn-Location
    // back into standard HTTP status/headers so API clients work unchanged.
    final packedCookies = response.headers['x-saturn-set-cookie'];
    final redirectStatusRaw = response.headers['x-saturn-redirect-status'];
    final redirectLocation = response.headers['x-saturn-location'];
    if ((packedCookies == null || packedCookies.isEmpty) &&
        redirectStatusRaw == null &&
        redirectLocation == null) {
      return response;
    }

    final mergedHeaders = Map<String, String>.from(response.headers);
    if (packedCookies != null && packedCookies.isEmpty == false) {
      try {
        final decoded = jsonDecode(packedCookies);
        if (decoded is List) {
          mergedHeaders['set-cookie'] = decoded
              .map((e) => e.toString())
              .join(', ');
        }
      } catch (_) {
        mergedHeaders['set-cookie'] = packedCookies;
      }
    }
    if (redirectLocation != null) {
      mergedHeaders['location'] = redirectLocation;
    }
    final effectiveStatus =
        int.tryParse(redirectStatusRaw ?? '') ?? response.statusCode;

    return http.StreamedResponse(
      response.stream,
      effectiveStatus,
      contentLength: response.contentLength,
      request: request,
      headers: mergedHeaders,
      isRedirect: response.isRedirect || redirectStatusRaw != null,
      persistentConnection: response.persistentConnection,
      reasonPhrase: response.reasonPhrase,
    );
  }

  @override
  void close() {
    _inner.close();
  }
}
