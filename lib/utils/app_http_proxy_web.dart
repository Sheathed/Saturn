typedef ProxyTestResult = ({bool ok, int? latencyMs, String message});

class AppHttpProxy {
  static ProxyTestResult? get lastTestResult => null;

  static ({String user, String password})? credentialsForHost(String host) =>
      null;

  static String? normalize(String input) => null;

  static void configure(
    String? address, {
    String? username,
    String? password,
  }) {}

  static Future<ProxyTestResult> testConnection(
    String address, {
    String? username,
    String? password,
    Uri? testUri,
    Duration timeout = const Duration(seconds: 8),
  }) async =>
      (ok: false, latencyMs: null, message: 'HTTP proxy is not supported on Web');
}
