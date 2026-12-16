import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import 'connect_ws.dart';

class _WebConnectWsClient implements ConnectWsClient {
  final web.WebSocket _ws;
  final StreamController<String> _messages =
      StreamController<String>.broadcast();
  final Completer<void> _done = Completer<void>();
  int? _closeCode;
  String? _closeReason;

  _WebConnectWsClient(this._ws) {
    _ws.onmessage = ((web.MessageEvent event) {
      final raw = event.data;
      if (raw.isA<JSString>()) {
        _messages.add((raw as JSString).toDart);
      }
    }).toJS;
    _ws.onerror = ((web.Event _) {
      if (!_done.isCompleted) _done.complete();
    }).toJS;
    _ws.onclose = ((web.CloseEvent event) {
      _closeCode = event.code;
      _closeReason = event.reason;
      if (!_done.isCompleted) _done.complete();
      _messages.close();
    }).toJS;
  }

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<void> get done => _done.future;

  @override
  int? get closeCode => _closeCode;

  @override
  String? get closeReason => _closeReason;

  @override
  void send(String text) {
    if (_ws.readyState == web.WebSocket.OPEN) {
      _ws.send(text.toJS);
    }
  }

  @override
  Future<void> close() async {
    try {
      _ws.close();
    } catch (_) {}
    if (!_done.isCompleted) _done.complete();
  }
}

Future<ConnectWsClient> openConnectWebSocket(
  Uri uri, {
  Map<String, String>? headers,
}) async {
  // Browsers cannot attach custom Authorization headers to WebSocket upgrades;
  // Saturn Connect's /api/connect/ws accepts `?token=<deviceToken>` for Web.
  final ws = web.WebSocket(uri.toString());
  final opened = Completer<void>();
  ws.onopen = ((web.Event _) {
    if (!opened.isCompleted) opened.complete();
  }).toJS;
  ws.onerror = ((web.Event _) {
    if (!opened.isCompleted) {
      opened.completeError(StateError('WebSocket connection failed'));
    }
  }).toJS;
  await opened.future.timeout(const Duration(seconds: 10));
  return _WebConnectWsClient(ws);
}
