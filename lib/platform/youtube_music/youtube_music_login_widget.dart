import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:webview_all/webview_all.dart';

import 'youtube_music_auth.dart';
import 'youtube_music_platform.dart';
import '../../settings.dart';
import '../../translations.i18n.dart';
import '../../ui/app_webview_screen.dart';
import '../../ui/login_components.dart';
import '../../utils/app_webview_proxy.dart';

/// Interactive login widget allowing users to authenticate with YouTube Music
/// using a cookie string or SAPISID token.
class YouTubeMusicLoginWidget extends StatefulWidget {
  const YouTubeMusicLoginWidget({
    required this.platform,
    required this.onSuccess,
    super.key,
  });

  final YouTubeMusicPlatform platform;
  final VoidCallback onSuccess;

  @override
  State<YouTubeMusicLoginWidget> createState() =>
      _YouTubeMusicLoginWidgetState();
}

class _YouTubeMusicLoginWidgetState extends State<YouTubeMusicLoginWidget> {
  final TextEditingController _controller = TextEditingController();
  bool _isLoading = false;
  String? _errorMessage;
  bool _checkingWebViewSession = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final rawInput = _controller.text.trim();
    if (rawInput.isEmpty) {
      setState(() {
        _errorMessage =
            'Please paste your full YouTube Music Cookie header (or Metrolist / ytmusicapi export).';
      });
      return;
    }

    await _authenticateCookie(rawInput);
  }

  Future<void> _authenticateCookie(String cookie, {String? visitorData}) async {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final result = await widget.platform.login({
        'cookie': cookie,
        if (visitorData != null && visitorData.isNotEmpty)
          'visitorData': visitorData,
      });
      if (!mounted) return;

      if (result.success) {
        widget.onSuccess();
      } else {
        setState(() {
          _errorMessage =
              result.error ??
              'Authentication failed. Please verify that your cookie contains a valid SAPISID session.';
          _isLoading = false;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = 'Login error: $e';
        _isLoading = false;
      });
    }
  }

  Future<void> _startWebViewLogin() async {
    final controller = WebViewController();
    await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await AppWebViewProxy.allowAuthPopups(controller);
    BuildContext? currentWebViewContext;

    void closeWebView() {
      if (currentWebViewContext != null && currentWebViewContext!.mounted) {
        Navigator.of(currentWebViewContext!).pop(true);
      }
    }

    await controller.setNavigationDelegate(
      NavigationDelegate(
        onPageFinished: (_) => _captureWebViewSession(
          controller: controller,
          onCaptured: closeWebView,
        ),
        onHttpAuthRequest:
            !AppWebViewProxy.handlesAuthChallenges ||
                settings.proxyUsername == null
            ? null
            : AppWebViewProxy.handleHttpAuthRequest,
      ),
    );

    await controller.loadRequest(
      Uri.parse(
        'https://accounts.google.com/ServiceLogin?continue='
        'https%3A%2F%2Fmusic.youtube.com',
      ),
    );

    if (!mounted) return;
    setState(() => _errorMessage = null);

    await openAppWebView(
      context: context,
      serviceName: 'YouTube Music',
      controller: controller,
      actions: [
        IconButton(
          icon: const Icon(Icons.refresh),
          tooltip: 'Reload'.i18n,
          onPressed: () => controller.reload(),
        ),
        Builder(
          builder: (actionContext) {
            currentWebViewContext = actionContext;
            return TextButton.icon(
              icon: const Icon(Icons.verified_user_outlined),
              label: Text('Use session'.i18n),
              onPressed: () => _captureWebViewSession(
                controller: controller,
                onCaptured: closeWebView,
              ),
            );
          },
        ),
      ],
    );
  }

  Future<void> _captureWebViewSession({
    required WebViewController controller,
    VoidCallback? onCaptured,
  }) async {
    if (_isLoading || _checkingWebViewSession) {
      return;
    }
    _checkingWebViewSession = true;
    try {
      final cookie = await widget.platform.readWebViewCookieHeader();
      if (!hasMusicSessionCookie(cookie)) return;

      String? visitorData;
      try {
        final result = await controller.runJavaScriptReturningResult(
          'window.yt&&window.yt.config_?window.yt.config_.VISITOR_DATA:""',
        );
        var text = result.toString().trim();
        if (text.length >= 2 && text.startsWith('"') && text.endsWith('"')) {
          try {
            final decoded = jsonDecode(text);
            if (decoded is String) text = decoded.trim();
          } catch (_) {
            text = text.substring(1, text.length - 1).trim();
          }
        }
        if (text.isNotEmpty && text != 'null' && text != 'undefined') {
          visitorData = text;
        }
      } catch (_) {}
      onCaptured?.call();
      await _authenticateCookie(cookie, visitorData: visitorData);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _errorMessage =
            'Could not read the YouTube Music WebView session: $error';
      });
    } finally {
      _checkingWebViewSession = false;
    }
  }

  Future<void> _continueAsGuest() async {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });
    try {
      final result = await widget.platform.login({
        'guest': true,
      });
      if (!mounted) return;
      if (result.success) {
        widget.onSuccess();
      } else {
        setState(() {
          _errorMessage =
              result.error ?? 'Failed to enter guest mode.';
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = 'Guest login error: $e';
      });
    } finally {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'Log in to access your personal library, liked songs, and playlists.'.i18n,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.textTheme.bodyMedium?.color?.withValues(
                alpha: 0.75,
              ),
            ),
          ),
          const SizedBox(height: 16),
          if (!kIsWeb) ...[
            LoginBrowserButton(
              label: 'Sign in with Google'.i18n,
              onPressed: _isLoading ? null : _startWebViewLogin,
            ),
            const LoginDivider(),
          ],
          LoginTextField(
            controller: _controller,
            enabled: !_isLoading,
            maxLines: 3,
            minLines: 1,
            labelText: 'Cookie Header'.i18n,
            hintText: 'Paste full Cookie header from music.youtube.com...'.i18n,
            prefixIcon: const Icon(Icons.key),
            onSubmitted: (_) => _submit(),
          ),
          if (_errorMessage != null)
            LoginErrorBanner(
              message: _errorMessage!,
              onDismiss: () => setState(() => _errorMessage = null),
            ),
          if (widget.platform.sessionExpired) ...[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Colors.amber.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: Colors.amber.withValues(alpha: 0.4)),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.warning_amber_rounded,
                    color: Colors.amber,
                    size: 22,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'Your previous YouTube Music session expired. You are currently browsing as a guest. Paste a new cookie or SAPISID token to re-link your library.'.i18n,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),
          LoginHelpSection(
            title: 'How to get your YouTube Music cookie?'.i18n,
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Follow these steps:'.i18n,
                  style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                ),
                const SizedBox(height: 6),
                Text(
                  '1. Open music.youtube.com in your web browser and sign in.\n'
                  '2. Open Developer Tools (F12) > Network tab, then reload the page.\n'
                  '3. Click any request to music.youtube.com (e.g. "browse") and find "cookie" under Request Headers.\n'
                  '4. Copy the entire Cookie header value (not just SAPISID alone), paste it here, and click "Log In".'.i18n,
                  style: const TextStyle(fontSize: 12, height: 1.45),
                ),
                const SizedBox(height: 6),
                Text(
                  'Supported formats: Full Cookie header, curl -H Cookie, and Metrolist/ytmusicapi exports. Once signed in, cookies are stored in the WebView and renewed automatically.'.i18n,
                  style: const TextStyle(
                    fontSize: 11,
                    fontStyle: FontStyle.italic,
                    color: Colors.grey,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          LoginPrimaryButton(
            label: 'Log In'.i18n,
            onPressed: _submit,
            isLoading: _isLoading,
          ),
          const SizedBox(height: 8),
          LoginSecondaryButton(
            label: 'Continue as Guest'.i18n,
            onPressed: _isLoading ? null : _continueAsGuest,
          ),
        ],
      ),
    );
  }
}
