import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:get_it/get_it.dart';
import '../../ui/toast.dart';
import 'package:webview_all/webview_all.dart';
import 'package:logging/logging.dart';

import '../../platform/deezer/deezer_api.dart';
import '../../platform/deezer/deezer_family_profile_ui.dart';
import '../../platform/deezer/deezer_login.dart';
import '../../platform/deezer/deezer_platform.dart';
import '../../settings.dart';
import '../../service/audio_service.dart';
import '../../translations.i18n.dart';
import '../../ui/app_webview_screen.dart';
import '../../ui/login_components.dart';
import '../../utils/app_webview_proxy.dart';
import '../../utils/page_cache.dart';
import '../../utils/logging.dart';
import '../platform_manager.dart';

class DeezerLoginWidget extends StatefulWidget {
  final Function? callback;
  const DeezerLoginWidget({required this.callback, super.key});

  @override
  _DeezerLoginWidgetState createState() => _DeezerLoginWidgetState();
}

class _DeezerLoginWidgetState extends State<DeezerLoginWidget> {
  final TextEditingController _emailController = TextEditingController();
  final TextEditingController _passwordController = TextEditingController();
  final TextEditingController _arlController = TextEditingController();

  String? _error;
  bool _isEmailLoading = false;
  bool _isArlLoading = false;
  bool _isVerifyingSession = false;
  bool premiumOpen = false;

  @override
  void dispose() {
    _emailController.dispose();
    _passwordController.dispose();
    _arlController.dispose();
    super.dispose();
  }

  Future<void> _promptFamilyProfileIfNeeded() async {
    try {
      final profiles = await DeezerPlatform.instance
          .getFamilyProfiles(forceRefresh: true)
          .timeout(const Duration(seconds: 10), onTimeout: () => const []);
      if (!mounted || profiles.length < 2) return;

      final selected = await showDeezerFamilyProfilePickerDialog(
        context,
        profiles: profiles,
        currentUserId: deezerAPI.userId,
      );
      if (!mounted || selected == null || selected.id == deezerAPI.userId) {
        return;
      }

      final switched = await DeezerPlatform.instance.switchFamilyProfile(
        selected.id,
      );
      if (!switched && mounted) {
        await Fluttertoast.showToast(
          msg: 'Failed to switch Deezer profile'.i18n,
        );
      }
    } catch (e, st) {
      appLogger.warning(
        'Could not check Deezer family profiles after login',
        e,
        st,
      );
    }
  }

  // Pre-cache homepage and notify parent once Deezer authorization succeeded.
  Future<void> _completeLogin({bool promptFamilyProfile = false}) async {
    if (promptFamilyProfile) {
      await _promptFamilyProfileIfNeeded();
    }
    deezerAPI.arl = DeezerPlatform.instance.arl;
    final access = await deezerAPI.checkAccountAccess();
    if (!access.allowed) {
      await DeezerPlatform.instance.logout();
      settings.noPremium = true;
      settings.tier = access.tier ?? '';
      await settings.save();
      await PlatformManager.instance.refreshLoggedInStatus(forceNotify: true);
      if (mounted) {
        setState(() {});
      }
      return;
    }
    settings.offlineMode = false;
    if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
      unawaited(GetIt.I<AudioPlayerHandler>().retryPendingListenLogs());
    }
    try {
      if (await PageCache.readJson('home_deezer') == null) {
        final hp = await PlatformManager.instance.active
            .getHomePage()
            .timeout(const Duration(seconds: 15));
        if (hp.sections.isNotEmpty) {
          await PageCache.writeJson('home_deezer', hp.toJson());
        }
      }
    } catch (e, st) {
      appLogger.warning('Could not pre-cache Deezer home page after login', e, st);
    }
    await PlatformManager.instance.refreshLoggedInStatus();
    if (mounted && widget.callback != null) {
      widget.callback!();
    }
  }

  // If a saved ARL is still present when the login screen opens (for example
  // because token verification failed during startup), verify it once instead
  // of trapping the UI in an infinite spinner.
  Future<void> _verifySavedSession() async {
    final savedArl = DeezerPlatform.instance.arl;
    if (savedArl == null || savedArl.isEmpty) return;

    if (deezerAPI.token != null) {
      if (mounted) setState(() => _isVerifyingSession = true);
      try {
        await _completeLogin();
      } finally {
        if (mounted) setState(() => _isVerifyingSession = false);
      }
      return;
    }

    if (mounted) {
      setState(() {
        _isVerifyingSession = true;
        _error = null;
      });
    }
    String? authError;
    bool authorized = false;
    try {
      deezerAPI.arl = savedArl;
      authorized = await deezerAPI
          .rawAuthorize(onError: (e) => authError = e.toString())
          .timeout(const Duration(seconds: 15));
    } catch (e) {
      authError = e.toString();
      if (kDebugMode) {
        appLogger.warning('Saved Deezer session check failed', e);
      }
    }

    if (authorized) {
      try {
        await _completeLogin(promptFamilyProfile: true);
      } finally {
        if (mounted) setState(() => _isVerifyingSession = false);
      }
      return;
    }

    // Token could not be verified: clear the stale session so the user is
    // shown the login form with an actionable error instead of spinning forever.
    DeezerPlatform.instance.arl = null;
    await settings.save();
    if (!mounted) return;
    setState(() {
      _isVerifyingSession = false;
      _error =
          authError ??
          'Could not verify your Deezer session. Please log in again.'.i18n;
    });
  }

  // Check if deezer available in current country
  void _checkAvailability() async {
    bool? available = await DeezerAPI.checkAvailability();
    if (!(available ?? false)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        showDialog(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('Deezer is unavailable'.i18n),
            content: Text(
              'Deezer is unavailable in your country, Saturn might not work properly. Please use a VPN'
                  .i18n,
            ),
            actions: [
              Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 4,
                children: [
                  TextButton(
                    child: Text('Continue'.i18n),
                    onPressed: () {
                      if (context.mounted) Navigator.of(context).pop();
                    },
                  ),
                ],
              ),
            ],
          ),
        );
        premiumOpen = false;
      });
    }
  }

  @override
  void initState() {
    super.initState();
    unawaited(_verifySavedSession());
    _checkAvailability();
  }

  Future<void> _update() async {
    if (mounted && !_isEmailLoading && !_isArlLoading) {
      setState(() {
        _isVerifyingSession = true;
        _error = null;
      });
    }
    bool authorized = false;
    String? authError;
    try {
      deezerAPI.arl = DeezerPlatform.instance.arl;
      authorized = await deezerAPI
          .rawAuthorize(onError: (e) => authError = e.toString())
          .timeout(const Duration(seconds: 20));
      if (!authorized) {
        final arlLength = (DeezerPlatform.instance.arl ?? '').length;
        if (arlLength != 175 && arlLength != 192) {
          authError = '${authError ?? ''} Invalid ARL length!'.trim();
        } else {
          authError = authError ?? 'Failed to authorize with Deezer.'.i18n;
        }
        DeezerPlatform.instance.arl = null;
      }
    } catch (e) {
      authError = e.toString();
      if (kDebugMode) {
        appLogger.warning('Login error', e);
      }
      DeezerPlatform.instance.arl = null;
    }

    await settings.save();

    if (authorized) {
      try {
        await _completeLogin(promptFamilyProfile: true);
      } finally {
        if (mounted) {
          setState(() {
            _isEmailLoading = false;
            _isArlLoading = false;
            _isVerifyingSession = false;
          });
        }
      }
      return;
    }

    if (mounted) {
      setState(() {
        _error = authError;
        _isEmailLoading = false;
        _isArlLoading = false;
        _isVerifyingSession = false;
      });
    }
  }

  Future<void> _loginWithEmail() async {
    final email = _emailController.text.trim();
    final password = _passwordController.text;

    if (email.isEmpty || password.isEmpty) {
      setState(() => _error = 'Missing email or password!'.i18n);
      return;
    }

    setState(() {
      _isEmailLoading = true;
      _error = null;
    });

    String? arl;
    String? exception;
    try {
      arl = await DeezerLogin.getArlByEmailAndPassword(email, password);
    } on DeezerLoginException catch (dle) {
      exception = dle.toString();
    } catch (e, st) {
      exception = e.toString();
      if (kDebugMode) {
        appLogger.warning('Deezer login failed', e, st);
      }
    }

    if (!mounted) return;

    if (exception == null && arl != null) {
      DeezerPlatform.instance.arl = arl;
      _update();
    } else {
      setState(() {
        _isEmailLoading = false;
        _error = exception ?? 'Could not log in with email.';
      });
    }
  }

  void _submitArl() {
    final input = _arlController.text.trim();
    if (input.isEmpty) {
      setState(() => _error = 'Please enter or paste your ARL token.'.i18n);
      return;
    }
    setState(() {
      _error = null;
      _isArlLoading = true;
    });
    DeezerPlatform.instance.arl = input;
    _update();
  }

  @override
  Widget build(BuildContext context) {
    if (_isVerifyingSession) {
      return const Padding(
        padding: EdgeInsets.all(32.0),
        child: Center(child: CircularProgressIndicator()),
      );
    }

    if (settings.noPremium == true && !premiumOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (!mounted) return;
        premiumOpen = true;
        String tier = settings.tier ?? 'Unknown';
        settings.noPremium = false;
        settings.tier = null;
        await settings.save();
        if (!context.mounted) return;
        await showDialog(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('Non-Premium Account'.i18n),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                const Icon(Icons.account_circle, color: Colors.red, size: 64.0),
                const SizedBox(height: 8.0),
                Text(
                  'Saturn doesn\'t allow for usage of non-paid accounts.'.i18n,
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
                const SizedBox(height: 4.0),
                Text(
                  '${'Current Tier:'.i18n} $tier',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ],
            ),
            actions: <Widget>[
              TextButton(
                child: Text('Dismiss'.i18n),
                onPressed: () async {
                  premiumOpen = false;
                  Navigator.of(context).pop();
                },
              ),
            ],
          ),
        );
        premiumOpen = false;
      });
    }

    final theme = Theme.of(context);
    final isBusy = _isEmailLoading || _isArlLoading;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16.0, vertical: 8.0),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            'Log in with your Deezer email and password, or use your ARL token.'
                .i18n,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.textTheme.bodyMedium?.color?.withValues(alpha: 0.75),
            ),
          ),
          const SizedBox(height: 16.0),
          LoginTextField(
            controller: _emailController,
            enabled: !isBusy,
            labelText: 'Email'.i18n,
            prefixIcon: const Icon(Icons.email_outlined),
          ),
          const SizedBox(height: 12.0),
          LoginTextField(
            controller: _passwordController,
            enabled: !isBusy,
            labelText: 'Password'.i18n,
            isPassword: true,
            prefixIcon: const Icon(Icons.lock_outline),
            onSubmitted: (_) => _loginWithEmail(),
          ),
          if (_error != null)
            LoginErrorBanner(
              message: _error!,
              onDismiss: () => setState(() => _error = null),
            ),
          const SizedBox(height: 16.0),
          LoginPrimaryButton(
            label: 'Log In'.i18n,
            onPressed: isBusy ? null : _loginWithEmail,
            isLoading: _isEmailLoading,
          ),
          const LoginDivider(),
          LoginTextField(
            controller: _arlController,
            enabled: !isBusy,
            maxLines: 2,
            minLines: 1,
            labelText: 'Token'.i18n,
            hintText: 'Paste your 192-character ARL token...'.i18n,
            prefixIcon: const Icon(Icons.key),
            onSubmitted: (_) => _submitArl(),
          ),
          const SizedBox(height: 10),
          LoginHelpSection(
            title: 'How to get your Deezer ARL token?'.i18n,
            content: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '1. Open deezer.com in a desktop web browser and sign in.\n'
                  '2. Press F12 to open Developer Tools.\n'
                  '3. Navigate to Application (Chrome/Edge) or Storage (Firefox) > Cookies > https://www.deezer.com.\n'
                  '4. Find the cookie named "arl" and copy its value (usually 192 characters).\n'
                  '5. Paste the value into the field above and click "Connect with Token".'.i18n,
                  style: const TextStyle(fontSize: 12, height: 1.45),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16.0),
          LoginPrimaryButton(
            label: 'Connect with Token'.i18n,
            onPressed: isBusy ? null : _submitArl,
            isLoading: _isArlLoading,
          ),
          if (!kIsWeb) ...[
            const SizedBox(height: 8.0),
            LoginBrowserButton(
              label: 'Login using browser'.i18n,
              onPressed: isBusy
                  ? null
                  : () => openAppWebView(
                      context: context,
                      serviceName: 'Deezer',
                      child: LoginBrowser(_update),
                    ),
            ),
          ],
        ],
      ),
    );
  }
}

class LoginBrowser extends StatefulWidget {
  final Function updateParent;
  const LoginBrowser(this.updateParent, {super.key});

  @override
  State<LoginBrowser> createState() => _LoginBrowserState();
}

class _LoginBrowserState extends State<LoginBrowser> {
  late final WebViewController controller;
  bool _cookieCheckInProgress = false;
  bool _loginCompleted = false;

  Future<void> _finishBrowserLogin(String? arl) async {
    final value = arl?.trim();
    if (_loginCompleted || value == null || value.isEmpty) return;
    _loginCompleted = true;
    DeezerPlatform.instance.arl = value;
    try {
      await WebViewCookieManager().clearCookies();
    } catch (error) {
      Logger.root.warning('Could not clear Deezer WebView cookies', error);
    }
    if (!mounted) return;
    if (Navigator.canPop(context)) Navigator.of(context).pop();
    widget.updateParent();
  }

  Future<void> _checkForArlCookie(String url) async {
    if (_cookieCheckInProgress || _loginCompleted) return;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        (uri.host != 'deezer.com' && !uri.host.endsWith('.deezer.com')) ||
        uri.path.contains('/login') ||
        uri.path.contains('/register')) {
      return;
    }

    _cookieCheckInProgress = true;
    try {
      final cookies = await WebViewCookieManager().getCookies(
        domain: Uri(scheme: uri.scheme, host: uri.host),
      );
      final arlCookie = cookies.where((cookie) => cookie.name == 'arl');
      if (arlCookie.isNotEmpty) {
        Logger.root.info('Found Deezer ARL cookie after browser login');
        await _finishBrowserLogin(arlCookie.first.value);
      }
    } catch (error, stackTrace) {
      Logger.root.warning(
        'Could not check Deezer WebView cookies',
        error,
        stackTrace,
      );
    } finally {
      _cookieCheckInProgress = false;
    }
  }

  @override
  void initState() {
    super.initState();
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onHttpAuthRequest:
              !AppWebViewProxy.handlesAuthChallenges ||
                  settings.proxyUsername == null
              ? null
              : AppWebViewProxy.handleHttpAuthRequest,
          onNavigationRequest: (NavigationRequest request) async {
            final loadedUri = Uri.parse(request.url);

            // Parse arl from url
            if (request.url.startsWith('intent://deezer.page.link') ||
                request.url.startsWith('intent://dzr.page.link')) {
              try {
                final nestedLink = loadedUri.queryParameters['link'];
                final linkUri = nestedLink == null
                    ? null
                    : Uri.tryParse(nestedLink);
                await _finishBrowserLogin(linkUri?.queryParameters['arl']);
              } catch (e) {
                Logger.root.severe('Error loading ARL from browser login: $e');
              }
              return NavigationDecision.prevent;
            }

            return NavigationDecision.navigate;
          },
          onPageFinished: (url) => unawaited(_checkForArlCookie(url)),
        ),
      )
      ..loadRequest(Uri.parse('https://deezer.com/login'));
    unawaited(AppWebViewProxy.allowAuthPopups(controller));
  }

  @override
  Widget build(BuildContext context) {
    return WebViewWidget(controller: controller);
  }
}
