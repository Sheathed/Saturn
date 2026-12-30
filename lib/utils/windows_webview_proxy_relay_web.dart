/// No-op web stub for [WindowsWebViewProxyRelay].
class WindowsWebViewProxyRelay {
  WindowsWebViewProxyRelay._();

  static final WindowsWebViewProxyRelay instance = WindowsWebViewProxyRelay._();

  int? get port => null;

  void update(String? address, {String? username, String? password}) {}

  Future<int> ensureStarted() async => 0;

  Future<void> close() async {}
}
