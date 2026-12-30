import 'connect_ws_io.dart'
    if (dart.library.js_interop) 'connect_ws_web.dart'
    as impl;

/// Minimal cross-platform WebSocket abstraction supporting both native
/// (`dart:io` `WebSocket`) and Flutter Web (`package:web` `WebSocket`).
abstract class ConnectWsClient {
  Stream<String> get messages;
  Future<void> get done;
  int? get closeCode;
  String? get closeReason;
  void send(String text);
  Future<void> close();
}

Future<ConnectWsClient> openConnectWebSocket(
  Uri uri, {
  Map<String, String>? headers,
}) => impl.openConnectWebSocket(uri, headers: headers);
