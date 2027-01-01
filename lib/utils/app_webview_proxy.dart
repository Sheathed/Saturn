import 'package:universal_io/io.dart';

import 'package:flutter/services.dart';
import 'package:logging/logging.dart';
import 'package:webview_all/webview_all.dart';
import 'package:webview_all_windows/webview_all_windows.dart';

import 'app_http_proxy.dart';
import 'soundcloud_relay.dart';
import 'windows_webview_proxy_relay.dart'
    if (dart.library.js_interop) 'windows_webview_proxy_relay_web.dart';

/// Applies the app's HTTP proxy to the supported native WebView network stacks.
class AppWebViewProxy {
  static const _channel = MethodChannel('s.s.saturn/webview_proxy');

  static bool get handlesAuthChallenges =>
      Platform.isAndroid || Platform.isLinux || Platform.isWindows;

  /// Allows native OAuth popup windows (such as "Continue with Google" on
  /// SoundCloud or Deezer) on Windows WebView2. `webview_all_windows` defaults
  /// to `sameWindow`, which intercepts `window.open()` into the parent view
  /// and breaks `window.opener.postMessage` OAuth popups.
  static Future<void> allowAuthPopups(WebViewController controller) async {
    if (!Platform.isWindows) return;
    try {
      final platformController = controller.platform;
      if (platformController is WindowsWebViewController) {
        await platformController.setPopupWindowPolicy(
          WindowsPopupWindowPolicy.allow,
        );
      }
    } catch (e) {
      Logger.root.warning('Failed to allow Windows WebView2 auth popups: $e');
    }
  }

  static bool _windowsEnvConfigured = false;

  static Future<void> configure(
    String? address, {
    String? username,
    String? password,
  }) async {
    final relayAddress = await SoundCloudRelay.webViewProxyAddress(address,username:username,password:password);
    if (relayAddress != null) {address=relayAddress;username=null;password=null;}
    if (Platform.isWindows) {
      WindowsWebViewProxyRelay.instance.update(
        address,
        username: username,
        password: password,
      );
      if (!_windowsEnvConfigured) {
        final relayPort = await WindowsWebViewProxyRelay.instance
            .ensureStarted();
        if (relayPort > 0) {
          await WindowsWebViewController.ensureEnvironment(
            additionalArguments: '--proxy-server=http://127.0.0.1:$relayPort',
          );
          _windowsEnvConfigured = true;
          Logger.root.info(
            'Windows WebView2 proxy relay active on 127.0.0.1:$relayPort '
            '(upstream: ${address ?? "direct"})',
          );
        }
      }
      return;
    }
    if (!Platform.isAndroid &&
        !Platform.isLinux &&
        !Platform.isIOS &&
        !Platform.isMacOS) {
      return;
    }
    await _channel.invokeMethod<void>('configure', {
      'address': address,
      'username': username,
      'password': password,
    });
  }

  static void handleHttpAuthRequest(HttpAuthRequest request) {
    final credentials = AppHttpProxy.credentialsForHost(request.host);
    if (handlesAuthChallenges && credentials != null) {
      request.onProceed(
        WebViewCredential(
          user: credentials.user,
          password: credentials.password,
        ),
      );
    } else {
      request.onCancel();
    }
  }
}
