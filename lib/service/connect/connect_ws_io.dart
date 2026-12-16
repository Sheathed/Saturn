import 'dart:async';
import 'dart:io';

import 'connect_ws.dart';

class _IoConnectWsClient implements ConnectWsClient {
  final WebSocket _ws;
  final StreamController<String> _messages =
      StreamController<String>.broadcast();
  final Completer<void> _done = Completer<void>();

  _IoConnectWsClient(this._ws) {
    _ws.pingInterval = const Duration(seconds: 25);
    _ws.listen(
      (data) {
        if (data is String) {
          _messages.add(data);
        }
      },
      onError: (_) {
        if (!_done.isCompleted) _done.complete();
      },
      onDone: () {
        if (!_done.isCompleted) _done.complete();
        _messages.close();
      },
      cancelOnError: true,
    );
  }

  @override
  Stream<String> get messages => _messages.stream;

  @override
  Future<void> get done => _done.future;

  @override
  int? get closeCode => _ws.closeCode;

  @override
  String? get closeReason => _ws.closeReason;

  @override
  void send(String text) {
    if (_ws.readyState == WebSocket.open) {
      _ws.add(text);
    }
  }

  @override
  Future<void> close() async {
    try {
      await _ws.close();
    } catch (_) {}
    if (!_done.isCompleted) _done.complete();
  }
}

Future<ConnectWsClient> openConnectWebSocket(
  Uri uri, {
  Map<String, String>? headers,
}) async {
  final ws = await WebSocket.connect(uri.toString(), headers: headers);
  return _IoConnectWsClient(ws);
}
