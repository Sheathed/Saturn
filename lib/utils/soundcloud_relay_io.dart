import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:http/http.dart' as http;
import '../service/saturn_audio_models.dart';
import 'windows_webview_proxy_relay.dart';

import 'logging.dart';

/// Private HTTPS gateway for SoundCloud API, artwork, and media URLs.
class SoundCloudRelay {
  static Uri? _endpoint;
  static String? _token;
  static bool _enabled = false;
  static bool get supported => true;
  static String? get bypassHost => _enabled ? _endpoint?.host : null;

  static final _webViewProxy = WindowsWebViewProxyRelay.withConnector(_connectLogin);
  static const _loginHosts = {'geo.captcha-delivery.com','ct.captcha-delivery.com',
    'www.google.com','www.gstatic.com','www.recaptcha.net','recaptcha.net','challenges.cloudflare.com'};
  static bool allowedHost(String host, {bool loginDependencies = false}) =>
      ['soundcloud.com', 'sndcdn.com', 'soundcloud.cloud'].any(
        (d) => host == d || host.endsWith('.$d'),
      ) || host == 'api-sdk.datadome.co' || host == 'snd.sc' ||
      (loginDependencies && _loginHosts.contains(host));

  static Future<String?> webViewProxyAddress(String? upstream, {String? username, String? password}) async {
    if (!_enabled || _endpoint == null) return null;
    _webViewProxy.update(upstream,username:username,password:password);
    return '127.0.0.1:${await _webViewProxy.ensureStarted()}';
  }

  static Future<Socket?> _connectLogin(String host, int port) async {
    if (!_enabled || _endpoint == null || !allowedHost(host.toLowerCase(),loginDependencies:true)) return null;
    if (port != 443) throw const SocketException('Only HTTPS login connections are allowed');
    final uri=_endpoint!.resolve('tunnel').replace(
      scheme:_endpoint!.scheme=='https' ? 'wss' : 'ws',queryParameters:{'host':host});
    final direct=HttpClient(); direct.findProxy=null;
    try {
      final ws=await WebSocket.connect(uri.toString(),headers:{'Authorization':'Bearer $_token'},
        customClient:direct).timeout(const Duration(seconds:15));
      ws.pingInterval=const Duration(seconds:25);
      return _TunnelSocket(ws,direct);
    } catch (_) {direct.close(force:true);rethrow;}
  }

  static Uri validateEndpoint(String value) {
    final uri = Uri.parse(value.trim());
    final local = InternetAddress.tryParse(uri.host)?.isLoopback == true || uri.host == 'localhost';
    if ((uri.scheme != 'https' && !(local && uri.scheme == 'http')) ||
        uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
      throw const FormatException('An HTTPS relay URL is required');
    }
    return uri.replace(path: '${uri.path.replaceFirst(RegExp(r'/+$'), '')}/');
  }

  static void configure({required bool enabled, String? endpoint, String? token}) {
    if (!enabled) {
      if (endpoint != null && endpoint.trim().isNotEmpty) {
        try {
          _endpoint = validateEndpoint(endpoint);
        } catch (_) {}
      }
      _enabled = false;
      _token = null;
      unawaited(_webViewProxy.close());
      return;
    }
    if (endpoint == null || token == null || token.trim().length < 32 ||
        RegExp(r'[\r\n]').hasMatch(token)) {
      throw const FormatException('Relay URL and token are required');
    }
    _endpoint = validateEndpoint(endpoint);
    _token = token.trim();
    _enabled = true;
  }

  static bool isRelayUri(Uri uri) => _endpoint != null &&
      (uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.origin == _endpoint!.origin && uri.path.startsWith(_endpoint!.path);
  static bool shouldRelay(Uri uri) => _enabled && _endpoint != null && !isRelayUri(uri) &&
      (uri.scheme == 'https' || uri.scheme == 'http') && allowedHost(uri.host.toLowerCase());
  static Uri relayUri(Uri uri) => _endpoint!.resolve('fetch').replace(queryParameters: {'url': uri.toString()});
  static Uri publicUri(Uri uri) {
    if (!isRelayUri(uri) || !uri.path.endsWith('/fetch')) return uri;
    final original = uri.queryParameters['url'];
    return original == null ? uri : (Uri.tryParse(original) ?? uri);
  }
  static Map<String, String> headersForRelayUri(Uri uri) => _enabled && isRelayUri(uri)
      ? {'Authorization': 'Bearer ${_token ?? ''}'}
      : const {};

  static SaturnAudioSource wrapSource(SaturnAudioSource source) {
    final prepared = prepareUrl(source.uri, headers: source.headers);
    return source.copyWith(uri: prepared.uri, headers: prepared.headers);
  }

  /// Rewrite a SoundCloud URL at the provider/model boundary and attach relay
  /// credentials plus any upstream authorization required by the source.
  static ({Uri uri, Map<String, String> headers}) prepareUrl(
    Uri uri, {
    Map<String, String> headers = const {},
  }) {
    if (!shouldRelay(uri)) {
      return (
        uri: !_enabled && isRelayUri(uri) ? publicUri(uri) : uri,
        headers: headers,
      );
    }
    final relayHeaders = Map<String, String>.from(headers);
    final authorizationKey = relayHeaders.keys
        .where((key) => key.toLowerCase() == 'authorization')
        .firstOrNull;
    if (authorizationKey != null) {
      relayHeaders['X-Saturn-Upstream-Authorization'] =
          relayHeaders.remove(authorizationKey)!;
    }
    relayHeaders['Authorization'] = 'Bearer $_token';
    return (uri: relayUri(uri), headers: relayHeaders);
  }

  static HttpClient wrapClient(HttpClient client) => _Client(client);
  static http.Client wrapPackageClient(http.Client client) =>
      _PackageClient(client);

}

/// Scoped package:http adapter for SoundCloud's own API transports. The global
/// HttpClient override remains as coverage for media and artwork fetches.
class _PackageClient extends http.BaseClient {
  final http.Client _inner;

  _PackageClient(this._inner);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final prepared = SoundCloudRelay.prepareUrl(
      request.url,
      headers: request.headers,
    );
    if (prepared.uri != request.url) {
      appLogger.info(
        '[SoundCloudRelay] Routing ${request.method} ${request.url.host} through ${prepared.uri.host}',
      );
    }
    final forwarded = http.StreamedRequest(request.method, prepared.uri)
      ..headers.addAll(prepared.headers)
      ..followRedirects = request.followRedirects
      ..maxRedirects = request.maxRedirects
      ..persistentConnection = request.persistentConnection
      ..contentLength = request.contentLength;
    final body = request.finalize();
    body.listen(
      forwarded.sink.add,
      onError: (Object error, StackTrace stack) =>
          forwarded.sink.addError(error, stack),
      onDone: forwarded.sink.close,
      cancelOnError: false,
    );
    final response = await _inner.send(forwarded);
    appLogger.info(
      '[SoundCloudRelay] ${request.method} ${request.url.host} response ${response.statusCode}',
    );
    return response;
  }

  @override
  void close() => _inner.close();
}

class _Client implements HttpClient {
  final HttpClient inner;
  _Client(this.inner);
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    if (SoundCloudRelay.isRelayUri(url) && url.path.endsWith('/fetch') &&
        SoundCloudRelay._enabled) {
      appLogger.info(
        '[SoundCloudRelay] $method ${url.host} request is using the relay',
      );
      return _Request(await inner.openUrl(method,url),url,SoundCloudRelay._token!);
    }
    if (SoundCloudRelay.isRelayUri(url) && !SoundCloudRelay._enabled) {
      return inner.openUrl(method, SoundCloudRelay.publicUri(url));
    }
    if (!SoundCloudRelay.shouldRelay(url)) return inner.openUrl(method,url);
    final token = SoundCloudRelay._token!;
    appLogger.info(
      '[SoundCloudRelay] Routing $method ${url.host} through ${SoundCloudRelay._endpoint!.host}',
    );
    return _Request(await inner.openUrl(method,SoundCloudRelay.relayUri(url)),url,token);
  }
  @override
  Future<HttpClientRequest> open(String method,String host,int port,String path) => openUrl(method,Uri(scheme:'http',host:host,port:port).resolve(path));
  @override
  Future<HttpClientRequest> getUrl(Uri u) => openUrl('GET',u);
  @override
  Future<HttpClientRequest> postUrl(Uri u) => openUrl('POST',u);
  @override
  Future<HttpClientRequest> putUrl(Uri u) => openUrl('PUT',u);
  @override
  Future<HttpClientRequest> headUrl(Uri u) => openUrl('HEAD',u);
  @override
  Future<HttpClientRequest> deleteUrl(Uri u) => openUrl('DELETE',u);
  @override
  Future<HttpClientRequest> patchUrl(Uri u) => openUrl('PATCH',u);
  @override
  Future<HttpClientRequest> get(String h,int p,String path) => open('GET',h,p,path);
  @override
  Future<HttpClientRequest> post(String h,int p,String path) => open('POST',h,p,path);
  @override
  Future<HttpClientRequest> put(String h,int p,String path) => open('PUT',h,p,path);
  @override
  Future<HttpClientRequest> head(String h,int p,String path) => open('HEAD',h,p,path);
  @override
  Future<HttpClientRequest> delete(String h,int p,String path) => open('DELETE',h,p,path);
  @override
  Future<HttpClientRequest> patch(String h,int p,String path) => open('PATCH',h,p,path);
  @override
  Duration get idleTimeout => inner.idleTimeout;
  @override
  set idleTimeout(Duration v) => inner.idleTimeout=v;
  @override
  Duration? get connectionTimeout => inner.connectionTimeout;
  @override
  set connectionTimeout(Duration? v) => inner.connectionTimeout=v;
  @override
  int? get maxConnectionsPerHost => inner.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? v) => inner.maxConnectionsPerHost=v;
  @override
  bool get autoUncompress => inner.autoUncompress;
  @override
  set autoUncompress(bool v) => inner.autoUncompress=v;
  @override
  String? get userAgent => inner.userAgent;
  @override
  set userAgent(String? v) => inner.userAgent=v;
  @override
  set authenticate(Future<bool> Function(Uri,String,String?)? f) => inner.authenticate=f;
  @override
  set authenticateProxy(Future<bool> Function(String,int,String,String?)? f) => inner.authenticateProxy=f;
  @override
  set badCertificateCallback(bool Function(X509Certificate,String,int)? f) => inner.badCertificateCallback=f;
  @override
  set findProxy(String Function(Uri)? f) => inner.findProxy=f;
  @override
  set connectionFactory(Future<ConnectionTask<Socket>> Function(Uri,String?,int?)? f) => inner.connectionFactory=f;
  @override
  set keyLog(void Function(String)? f) => inner.keyLog=f;
  @override
  void addCredentials(Uri url,String realm,HttpClientCredentials credentials) => inner.addCredentials(url,realm,credentials);
  @override
  void addProxyCredentials(String host,int port,String realm,HttpClientCredentials credentials) => inner.addProxyCredentials(host,port,realm,credentials);
  @override
  void close({bool force=false}) => inner.close(force:force);
}

class _Request implements HttpClientRequest {
  final HttpClientRequest inner;
  @override
  final Uri uri;
  final String token;
  bool prepared=false;
  _Request(this.inner,this.uri,this.token);
  void prepare() {
    if (prepared) return;
    prepared=true;
    final auth=inner.headers.value(HttpHeaders.authorizationHeader);
    if(auth!=null && auth!='Bearer $token') inner.headers.set('X-Saturn-Upstream-Authorization',auth);
    if(!inner.followRedirects) inner.headers.set('X-Saturn-Follow-Redirects','0');
    inner.headers.set(HttpHeaders.authorizationHeader,'Bearer $token');
  }
  @override
  String get method => inner.method;
  @override
  HttpHeaders get headers => inner.headers;
  @override
  List<Cookie> get cookies => inner.cookies;
  @override
  HttpConnectionInfo? get connectionInfo => inner.connectionInfo;
  @override
  bool get persistentConnection => inner.persistentConnection;
  @override
  set persistentConnection(bool v) => inner.persistentConnection=v;
  @override
  bool get followRedirects => inner.followRedirects;
  @override
  set followRedirects(bool v) => inner.followRedirects=v;
  @override
  int get maxRedirects => inner.maxRedirects;
  @override
  set maxRedirects(int v) => inner.maxRedirects=v;
  @override
  int get contentLength => inner.contentLength;
  @override
  set contentLength(int v) => inner.contentLength=v;
  @override
  bool get bufferOutput => inner.bufferOutput;
  @override
  set bufferOutput(bool v) => inner.bufferOutput=v;
  @override
  Encoding get encoding => inner.encoding;
  @override
  set encoding(Encoding v) => inner.encoding=v;
  @override
  void add(List<int> data) { prepare(); inner.add(data); }
  @override
  void addError(Object error,[StackTrace? trace]) => inner.addError(error,trace);
  @override
  Future<void> addStream(Stream<List<int>> stream) { prepare(); return inner.addStream(stream); }
  @override
  void write(Object? value) { prepare(); inner.write(value); }
  @override
  void writeAll(Iterable objects,[String separator='']) { prepare(); inner.writeAll(objects,separator); }
  @override
  void writeln([Object? value='']) { prepare(); inner.writeln(value); }
  @override
  void writeCharCode(int charCode) { prepare(); inner.writeCharCode(charCode); }
  @override
  Future<void> flush() { prepare(); return inner.flush(); }
  @override
  Future<HttpClientResponse> close() async {
    prepare();
    final response = await inner.close();
    appLogger.info(
      '[SoundCloudRelay] ${inner.method} ${uri.host} response ${response.statusCode}',
    );
    return response;
  }
  @override
  Future<HttpClientResponse> get done => inner.done;
  @override
  void abort([Object? exception,StackTrace? trace]) => inner.abort(exception,trace);
}

class _TunnelSocket implements Socket {
  final WebSocket ws;
  final HttpClient client;
  _TunnelSocket(this.ws,this.client);
  @override
  StreamSubscription<Uint8List> listen(void Function(Uint8List)? onData,
    {Function? onError,void Function()? onDone,bool? cancelOnError}) =>
    ws.map((data) {
      if(data is! List<int>) throw const SocketException('Invalid relay frame');
      return Uint8List.fromList(data);
    }).listen(onData,onError:onError,onDone:(){client.close(force:true);onDone?.call();},cancelOnError:cancelOnError);
  @override
  void add(List<int> data) => ws.add(data);
  @override
  Future<void> addStream(Stream<List<int>> stream) => ws.addStream(stream);
  @override
  Future<void> flush() async {}
  @override
  Future get done => ws.done;
  @override
  Future<void> close() async {await ws.close();client.close(force:true);}
  @override
  void destroy() {unawaited(close());}
  @override
  bool setOption(SocketOption option,bool enabled) => false;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
