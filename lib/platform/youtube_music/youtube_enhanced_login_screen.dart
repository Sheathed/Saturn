import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../translations.i18n.dart';
import '../../ui/elements.dart';
import '../../ui/toast.dart';
import 'youtube_data_api_oauth.dart';

/// Settings screen for YouTube Music "Enhanced Login" — lets the user connect
/// their own Google Cloud OAuth app (TVs and Limited-Input devices) so Saturn
/// can fetch exact Liked Songs & playlist `addedDate` timestamps via the
/// official YouTube Data API v3.
class YouTubeEnhancedLoginScreen extends StatefulWidget {
  const YouTubeEnhancedLoginScreen({super.key});

  @override
  State<YouTubeEnhancedLoginScreen> createState() =>
      _YouTubeEnhancedLoginScreenState();
}

class _YouTubeEnhancedLoginScreenState
    extends State<YouTubeEnhancedLoginScreen> {
  final YouTubeDataApiOAuth _oauth = YouTubeDataApiOAuth.instance;
  late final TextEditingController _clientIdController = TextEditingController(
    text: _oauth.clientId,
  );
  late final TextEditingController _clientSecretController =
      TextEditingController(text: _oauth.clientSecret);

  bool _obscureSecret = true;
  bool _startingAuth = false;
  bool _syncing = false;
  String? _errorMessage;

  YouTubeDeviceCodeResponse? _deviceAuth;
  Timer? _pollTimer;
  DateTime? _deviceCodeExpiresAt;
  int _pollIntervalSeconds = 5;

  @override
  void dispose() {
    _cancelPolling();
    _clientIdController.dispose();
    _clientSecretController.dispose();
    super.dispose();
  }

  void _cancelPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
    _deviceAuth = null;
    _deviceCodeExpiresAt = null;
  }

  Future<void> _pasteClientJson() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = clip?.text ?? '';
    final parsed = YouTubeDataApiOAuth.parseClientJson(raw);
    if (parsed == null) {
      await Fluttertoast.showToast(
        msg: 'Clipboard does not contain a valid Google OAuth JSON file.'.i18n,
      );
      return;
    }
    setState(() {
      _clientIdController.text = parsed.clientId;
      if (parsed.clientSecret.isNotEmpty) {
        _clientSecretController.text = parsed.clientSecret;
      }
      _errorMessage = null;
    });
    await Fluttertoast.showToast(
      msg: 'OAuth Client ID and Secret filled from JSON.'.i18n,
    );
  }

  Future<void> _startDeviceAuth() async {
    final clientId = _clientIdController.text.trim();
    final clientSecret = _clientSecretController.text.trim();
    if (clientId.isEmpty || clientSecret.isEmpty) {
      setState(() {
        _errorMessage =
            'Please enter both your Google OAuth Client ID and Client Secret.'
                .i18n;
      });
      return;
    }

    _cancelPolling();
    setState(() {
      _startingAuth = true;
      _errorMessage = null;
    });

    try {
      final response = await _oauth.startDeviceAuth(
        clientId: clientId,
        clientSecret: clientSecret,
      );
      if (!mounted) return;
      setState(() {
        _startingAuth = false;
        _deviceAuth = response;
        _pollIntervalSeconds = response.interval.clamp(3, 30);
        _deviceCodeExpiresAt = DateTime.now().add(
          Duration(seconds: response.expiresIn),
        );
      });
      _scheduleNextPoll();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _startingAuth = false;
        _errorMessage = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  void _scheduleNextPoll() {
    _pollTimer?.cancel();
    final active = _deviceAuth;
    if (active == null || !mounted) return;
    _pollTimer = Timer(
      Duration(seconds: _pollIntervalSeconds),
      () => _pollOnce(active),
    );
  }

  Future<void> _pollOnce(YouTubeDeviceCodeResponse active) async {
    if (!mounted || !identical(_deviceAuth, active)) return;
    if (_deviceCodeExpiresAt != null &&
        DateTime.now().isAfter(_deviceCodeExpiresAt!)) {
      setState(() {
        _cancelPolling();
        _errorMessage = 'Device code expired. Please try again.'.i18n;
      });
      return;
    }

    final result = await _oauth.pollDeviceToken(
      clientId: _clientIdController.text.trim(),
      clientSecret: _clientSecretController.text.trim(),
      deviceCode: active.deviceCode,
    );
    if (!mounted || !identical(_deviceAuth, active)) return;

    switch (result.status) {
      case YouTubeDevicePollStatus.pending:
        _scheduleNextPoll();
        break;
      case YouTubeDevicePollStatus.slowDown:
        _pollIntervalSeconds = (_pollIntervalSeconds + 5).clamp(5, 60);
        _scheduleNextPoll();
        break;
      case YouTubeDevicePollStatus.authorized:
        setState(() {
          _cancelPolling();
          _errorMessage = null;
        });
        await Fluttertoast.showToast(
          msg: 'YouTube Enhanced Login connected! Syncing timestamps...'.i18n,
        );
        await _syncTimestamps(forceFullSync: true);
        break;
      case YouTubeDevicePollStatus.denied:
      case YouTubeDevicePollStatus.expired:
      case YouTubeDevicePollStatus.error:
        setState(() {
          _cancelPolling();
          _errorMessage = result.errorMessage ?? 'Authorization failed.'.i18n;
        });
        break;
    }
  }

  Future<void> _copyCodeAndOpenDevicePage() async {
    final active = _deviceAuth;
    if (active == null) return;
    await Clipboard.setData(ClipboardData(text: active.userCode));
    await Fluttertoast.showToast(
      msg: 'Code copied! Paste it at google.com/device.'.i18n,
    );
    final uri = Uri.tryParse(active.verificationUrl);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _syncTimestamps({bool forceFullSync = false}) async {
    if (_syncing) return;
    setState(() {
      _syncing = true;
      _errorMessage = null;
    });
    try {
      final map = await _oauth.syncLikedTimestamps(
        forceFullSync: forceFullSync,
      );
      if (!mounted) return;
      await Fluttertoast.showToast(
        msg: '${'Synced liked timestamps from YouTube'.i18n}: ${map.length}',
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = '${'Sync failed'.i18n}: $e';
      });
    } finally {
      if (mounted) {
        setState(() => _syncing = false);
      }
    }
  }

  Future<void> _disconnect() async {
    _cancelPolling();
    await _oauth.disconnect(clearClientCredentials: false);
    if (!mounted) return;
    setState(() => _errorMessage = null);
    await Fluttertoast.showToast(
      msg: 'YouTube Enhanced Login disconnected.'.i18n,
    );
  }

  Future<void> _openUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Widget _buildGuideStep(
    ThemeData theme,
    String num,
    String title,
    String detail,
  ) {
    return ListTile(
      dense: true,
      leading: CircleAvatar(
        radius: 12,
        backgroundColor: theme.primaryColor.withValues(alpha: 0.18),
        child: Text(
          num,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.bold,
            color: theme.primaryColor,
          ),
        ),
      ),
      title: Text(
        title,
        style: theme.textTheme.bodyMedium?.copyWith(
          fontWeight: FontWeight.w600,
        ),
      ),
      subtitle: Text(detail),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final connected = _oauth.isConnected;
    final busy = _startingAuth || _deviceAuth != null;
    final cachedCount = _oauth.cachedLikedTimestamps.length;
    final lastSyncedMs = _oauth.lastSyncedAtMs;
    final lastSyncedText = lastSyncedMs != null
        ? DateTime.fromMillisecondsSinceEpoch(
            lastSyncedMs,
          ).toLocal().toString().substring(0, 16)
        : null;

    final statusSubtitle = connected
        ? '${'YouTube Data API v3 is connected.'.i18n} '
            '($cachedCount ${'liked timestamps cached'.i18n}'
            '${lastSyncedText != null ? ', ${'last synced'.i18n} $lastSyncedText' : ''}) '
            '${'Credentials stay local on this device and are never synced over Saturn Connect.'.i18n}'
        : 'Connect your own Google Cloud OAuth app (YouTube Data API v3, read-only) so Saturn can fetch exact "Date added" timestamps for your Liked Songs and playlists. Credentials stay local on this device and are never synced over Saturn Connect.'
            .i18n;

    return Scaffold(
      appBar: FreezerAppBar('Enhanced Login (YouTube Data API)'.i18n),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          ListTile(
            leading: Icon(
              connected
                  ? Icons.verified_user_rounded
                  : Icons.auto_awesome_outlined,
              color: connected ? Colors.green : theme.primaryColor,
            ),
            title: Text(
              connected
                  ? 'Enhanced Login Connected'.i18n
                  : 'Enhanced Login Not Connected'.i18n,
            ),
            subtitle: Text(statusSubtitle),
          ),
          if (connected) ...[
            ListTile(
              leading: const Icon(Icons.sync_rounded),
              title: Text(
                _syncing ? 'Syncing...'.i18n : 'Sync timestamps'.i18n,
              ),
              subtitle: Text(
                'Fetch the latest Liked Songs timestamps from YouTube Data API v3'
                    .i18n,
              ),
              trailing: _syncing
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.chevron_right),
              onTap: _syncing
                  ? null
                  : () => _syncTimestamps(forceFullSync: true),
            ),
            ListTile(
              leading: Icon(Icons.link_off_rounded, color: cs.error),
              title: Text(
                'Disconnect'.i18n,
                style: TextStyle(color: cs.error),
              ),
              subtitle: Text(
                'Remove saved OAuth tokens and cached timestamps'.i18n,
              ),
              onTap: _syncing ? null : _disconnect,
            ),
          ],
          const FreezerDivider(),
          ExpansionTile(
            initiallyExpanded: !connected,
            shape: const Border(),
            collapsedShape: const Border(),
            textColor: theme.primaryColor,
            iconColor: theme.primaryColor,
            leading: const Icon(Icons.menu_book_rounded),
            title: Text('Setup Guide (Google Cloud Console)'.i18n),
            subtitle: Text(
              'Free personal OAuth app (~2 minutes, 10,000 req/day quota)'.i18n,
            ),
            children: [
              _buildGuideStep(
                theme,
                '1',
                'Create a Google Cloud project'.i18n,
                'Open Google Cloud Console, click the project dropdown at the top, and create a new project (e.g. "Saturn YouTube").'
                    .i18n,
              ),
              _buildGuideStep(
                theme,
                '2',
                'Enable YouTube Data API v3'.i18n,
                'Go to APIs & Services → Library, search for "YouTube Data API v3", and click Enable.'
                    .i18n,
              ),
              _buildGuideStep(
                theme,
                '3',
                'Configure OAuth consent & add yourself as a Test User'.i18n,
                'Go to Google Auth Platform → Branding / Audience (or OAuth consent screen), choose External, enter an app name (e.g. "Saturn"), and under Test users add your Google email address. You do NOT need to publish or verify the app.'
                    .i18n,
              ),
              _buildGuideStep(
                theme,
                '4',
                'Create a "TVs and Limited Input devices" OAuth Client ID'.i18n,
                'Go to Clients (or Credentials → Create Credentials → OAuth client ID) and choose Application type: "TVs and Limited Input devices". No redirect URIs are needed.'
                    .i18n,
              ),
              _buildGuideStep(
                theme,
                '5',
                'Paste credentials below & connect'.i18n,
                'Copy the Client ID and Client Secret into the fields below (or click Download JSON and use "Paste OAuth JSON"), then tap Connect Google Account.'
                    .i18n,
              ),
              ListTile(
                leading: const Icon(Icons.open_in_new_rounded),
                title: Text('Open Google Cloud Console'.i18n),
                subtitle: Text('console.cloud.google.com'.i18n),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _openUrl(
                  'https://console.cloud.google.com/apis/library/youtube.googleapis.com',
                ),
              ),
            ],
          ),
          const FreezerDivider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    'OAuth App Credentials'.i18n,
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: theme.primaryColor,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                TextButton.icon(
                  onPressed: busy ? null : _pasteClientJson,
                  icon: const Icon(Icons.content_paste_rounded, size: 18),
                  label: Text('Paste OAuth JSON'.i18n),
                ),
              ],
            ),
          ),
          ListTile(
            leading: const Icon(Icons.badge_outlined),
            title: TextField(
              controller: _clientIdController,
              enabled: !busy,
              autocorrect: false,
              enableSuggestions: false,
              cursorColor: theme.primaryColor,
              decoration: InputDecoration(
                labelText: 'OAuth Client ID'.i18n,
                hintText: '123456789-xxxx.apps.googleusercontent.com',
              ),
            ),
          ),
          ListTile(
            leading: const Icon(Icons.key_outlined),
            title: TextField(
              controller: _clientSecretController,
              enabled: !busy,
              obscureText: _obscureSecret,
              autocorrect: false,
              enableSuggestions: false,
              cursorColor: theme.primaryColor,
              decoration: InputDecoration(
                labelText: 'OAuth Client Secret'.i18n,
                hintText: 'GOCSPX-...',
                suffixIcon: IconButton(
                  icon: Icon(
                    _obscureSecret
                        ? Icons.visibility_rounded
                        : Icons.visibility_off_rounded,
                  ),
                  onPressed: () =>
                      setState(() => _obscureSecret = !_obscureSecret),
                ),
              ),
            ),
          ),
          if (_errorMessage != null)
            ListTile(
              leading: Icon(Icons.error_outline, color: cs.error),
              title: Text(
                _errorMessage!,
                style: TextStyle(color: cs.error),
              ),
            ),
          const FreezerDivider(),
          if (_deviceAuth != null) ...[
            ListTile(
              leading: const Icon(Icons.password_rounded),
              title: SelectableText(
                _deviceAuth!.userCode,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontFamily: 'monospace',
                  letterSpacing: 4,
                  fontWeight: FontWeight.bold,
                  color: cs.primary,
                ),
              ),
              subtitle: Text('Waiting for authorization...'.i18n),
              trailing: IconButton(
                tooltip: 'Copy code'.i18n,
                icon: const Icon(Icons.copy),
                onPressed: () async {
                  await Clipboard.setData(
                    ClipboardData(text: _deviceAuth!.userCode),
                  );
                  await Fluttertoast.showToast(
                    msg: 'Code copied! Paste it at google.com/device.'.i18n,
                  );
                },
              ),
            ),
            ListTile(
              leading: const Icon(Icons.open_in_new_rounded),
              title: Text('Copy Code & Open google.com/device'.i18n),
              subtitle: Text(_deviceAuth!.verificationUrl),
              trailing: const Icon(Icons.chevron_right),
              onTap: _copyCodeAndOpenDevicePage,
            ),
            ListTile(
              leading: const Icon(Icons.close_rounded),
              title: Text('Cancel'.i18n),
              onTap: () => setState(_cancelPolling),
            ),
          ] else
            ListTile(
              leading: Icon(Icons.login_rounded, color: theme.primaryColor),
              title: Text(
                connected
                    ? 'Reconnect Google Account'.i18n
                    : 'Connect Google Account'.i18n,
              ),
              subtitle: Text(
                'Authorize in your browser using a device code'.i18n,
              ),
              trailing: _startingAuth
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.chevron_right),
              onTap: _startingAuth ? null : _startDeviceAuth,
            ),
        ],
      ),
    );
  }
}
