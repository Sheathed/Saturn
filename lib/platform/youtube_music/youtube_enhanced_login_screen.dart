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
        msg: 'Synced ${map.length} liked timestamps from YouTube.'.i18n,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMessage = 'Sync failed: $e';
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

  Widget _buildStatusCard(ThemeData theme) {
    final connected = _oauth.isConnected;
    final cachedCount = _oauth.cachedLikedTimestamps.length;
    final lastSyncedMs = _oauth.lastSyncedAtMs;
    final lastSyncedText = lastSyncedMs != null
        ? DateTime.fromMillisecondsSinceEpoch(
            lastSyncedMs,
          ).toLocal().toString().substring(0, 16)
        : null;

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  connected
                      ? Icons.verified_user_rounded
                      : Icons.auto_awesome_outlined,
                  color: connected
                      ? Colors.green
                      : theme.colorScheme.primary,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    connected
                        ? 'Enhanced Login Connected'.i18n
                        : 'Enhanced Login Not Connected'.i18n,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              connected
                  ? 'YouTube Data API v3 is connected ($cachedCount liked timestamps cached${lastSyncedText != null ? ', last synced $lastSyncedText' : ''}). Credentials stay local on this device and are never synced over Saturn Connect.'
                  : 'Connect your own Google Cloud OAuth app (YouTube Data API v3, read-only) so Saturn can fetch exact "Date added" timestamps for your Liked Songs and playlists. Credentials stay strictly local on this device.',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onSurface.withValues(alpha: 0.78),
              ),
            ),
            if (connected) ...[
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    onPressed: _syncing
                        ? null
                        : () => _syncTimestamps(forceFullSync: true),
                    icon: _syncing
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.sync_rounded),
                    label: Text(
                      _syncing ? 'Syncing...'.i18n : 'Sync timestamps'.i18n,
                    ),
                  ),
                  OutlinedButton.icon(
                    onPressed: _syncing ? null : _disconnect,
                    icon: const Icon(Icons.link_off_rounded),
                    label: Text('Disconnect'.i18n),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildSetupGuide(ThemeData theme) {
    Widget step(String num, String title, String detail) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            CircleAvatar(
              radius: 12,
              backgroundColor: theme.colorScheme.primary.withValues(
                alpha: 0.16,
              ),
              child: Text(
                num,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.bold,
                  color: theme.colorScheme.primary,
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    detail,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurface.withValues(alpha: 0.78),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return Card(
      margin: EdgeInsets.zero,
      child: ExpansionTile(
        initiallyExpanded: !_oauth.isConnected,
        leading: const Icon(Icons.menu_book_rounded),
        title: Text('Setup Guide (Google Cloud Console)'.i18n),
        subtitle: Text(
          'Free personal OAuth app (~2 minutes, 10,000 req/day quota)'.i18n,
        ),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        children: [
          step(
            '1',
            'Create a Google Cloud project',
            'Open Google Cloud Console, click the project dropdown at the top, and create a new project (e.g. "Saturn YouTube").',
          ),
          step(
            '2',
            'Enable YouTube Data API v3',
            'Go to APIs & Services → Library, search for "YouTube Data API v3", and click Enable.',
          ),
          step(
            '3',
            'Configure OAuth consent & add yourself as a Test User',
            'Go to Google Auth Platform → Branding / Audience (or OAuth consent screen), choose External, enter an app name (e.g. "Saturn"), and under Test users add your Google email address. You do NOT need to publish or verify the app.',
          ),
          step(
            '4',
            'Create a "TVs and Limited Input devices" OAuth Client ID',
            'Go to Clients (or Credentials → Create Credentials → OAuth client ID) and choose Application type: "TVs and Limited Input devices". No redirect URIs are needed.',
          ),
          step(
            '5',
            'Paste credentials below & connect',
            'Copy the Client ID and Client Secret into the fields below (or click Download JSON and use "Paste OAuth JSON"), then tap Connect Google Account.',
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed: () => _openUrl('https://console.cloud.google.com/apis/library/youtube.googleapis.com'),
              icon: const Icon(Icons.open_in_new_rounded, size: 18),
              label: Text('Open Google Cloud Console'.i18n),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDeviceAuthCard(ThemeData theme, YouTubeDeviceCodeResponse auth) {
    return Card(
      margin: EdgeInsets.zero,
      color: theme.colorScheme.primaryContainer.withValues(alpha: 0.35),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Authorize in your browser'.i18n,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Enter this code at ${auth.verificationUrl} and sign in with your Google account:',
              style: theme.textTheme.bodyMedium,
            ),
            const SizedBox(height: 14),
            Container(
              padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
              decoration: BoxDecoration(
                color: theme.colorScheme.surface,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: theme.colorScheme.primary.withValues(alpha: 0.4),
                ),
              ),
              child: SelectableText(
                auth.userCode,
                textAlign: TextAlign.center,
                style: theme.textTheme.headlineMedium?.copyWith(
                  fontFamily: 'monospace',
                  fontWeight: FontWeight.bold,
                  letterSpacing: 3,
                ),
              ),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(
              onPressed: _copyCodeAndOpenDevicePage,
              icon: const Icon(Icons.open_in_new_rounded),
              label: Text('Copy Code & Open google.com/device'.i18n),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Waiting for authorization...'.i18n,
                    style: theme.textTheme.bodySmall,
                  ),
                ),
                TextButton(
                  onPressed: () => setState(_cancelPolling),
                  child: Text('Cancel'.i18n),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final busy = _startingAuth || _deviceAuth != null;

    return Scaffold(
      appBar: FreezerAppBar('Enhanced Login (YouTube Data API)'.i18n),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _buildStatusCard(theme),
          const SizedBox(height: 12),
          _buildSetupGuide(theme),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                child: Text(
                  'OAuth App Credentials'.i18n,
                  style: theme.textTheme.titleSmall?.copyWith(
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
          const SizedBox(height: 8),
          TextField(
            controller: _clientIdController,
            enabled: !busy,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: 'OAuth Client ID'.i18n,
              hintText: '123456789-xxxx.apps.googleusercontent.com',
              border: const OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _clientSecretController,
            enabled: !busy,
            obscureText: _obscureSecret,
            autocorrect: false,
            enableSuggestions: false,
            decoration: InputDecoration(
              labelText: 'OAuth Client Secret'.i18n,
              hintText: 'GOCSPX-...',
              border: const OutlineInputBorder(),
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
          if (_errorMessage != null) ...[
            const SizedBox(height: 12),
            Text(
              _errorMessage!,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.error,
              ),
            ),
          ],
          const SizedBox(height: 16),
          if (_deviceAuth != null)
            _buildDeviceAuthCard(theme, _deviceAuth!)
          else
            FilledButton.icon(
              onPressed: _startingAuth ? null : _startDeviceAuth,
              icon: _startingAuth
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.login_rounded),
              label: Text(
                _oauth.isConnected
                    ? 'Reconnect Google Account'.i18n
                    : 'Connect Google Account'.i18n,
              ),
            ),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}
