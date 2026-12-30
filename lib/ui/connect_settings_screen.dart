import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../service/club_service.dart';
import '../service/saturn_connect_service.dart';
import '../settings.dart';
import '../translations.i18n.dart';
import 'club_screen.dart';
import 'elements.dart';

class SaturnConnectSettingsScreen extends StatefulWidget {
  const SaturnConnectSettingsScreen({super.key});

  @override
  State<SaturnConnectSettingsScreen> createState() =>
      _SaturnConnectSettingsScreenState();
}

class _SaturnConnectSettingsScreenState
    extends State<SaturnConnectSettingsScreen> {
  final _connect = SaturnConnectService.instance;

  late final TextEditingController _serverController;
  late final TextEditingController _deviceNameController;
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  final _approveCodeController = TextEditingController();

  bool _useCodePairing = true;
  bool _busy = false;
  String? _error;
  String? _statusMessage;

  String? _pendingCode;
  Timer? _pollTimer;
  bool _pollInProgress = false;

  @override
  void initState() {
    super.initState();
    _serverController = TextEditingController(
      text: settings.connectServerUrl ?? '',
    );
    _deviceNameController = TextEditingController(
      text: settings.connectDeviceName ?? _connect.defaultDeviceName,
    );
    _connect.addListener(_onConnectChanged);
    if (_connect.isSignedIn) {
      unawaited(_connect.refreshDevices());
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _connect.removeListener(_onConnectChanged);
    _serverController.dispose();
    _deviceNameController.dispose();
    _usernameController.dispose();
    _passwordController.dispose();
    _approveCodeController.dispose();
    super.dispose();
  }

  void _onConnectChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _handlePasswordLogin() async {
    setState(() {
      _busy = true;
      _error = null;
      _statusMessage = null;
    });
    try {
      await _connect.loginWithPassword(
        serverUrl: _serverController.text,
        username: _usernameController.text,
        password: _passwordController.text,
        deviceName: _deviceNameController.text,
      );
      _passwordController.clear();
      if (mounted) {
        setState(() => _statusMessage = 'Connected to Saturn Connect'.i18n);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleStartCodePairing() async {
    _pollTimer?.cancel();
    _pollTimer = null;
    setState(() {
      _busy = true;
      _error = null;
      _statusMessage = null;
      _pendingCode = null;
    });
    try {
      final serverUrl = _serverController.text;
      final deviceName = _deviceNameController.text;
      final res = await _connect.startDevicePairing(
        serverUrl: serverUrl,
        deviceName: deviceName,
      );
      if (!mounted) return;
      setState(() {
        _pendingCode = res.code;
        _statusMessage =
            'Approve this code in the Connect web dashboard or another paired Saturn app.'.i18n;
      });

      _pollTimer = Timer.periodic(const Duration(seconds: 2), (timer) async {
        if (_pollInProgress) return;
        final code = _pendingCode;
        if (code == null || !mounted) {
          timer.cancel();
          return;
        }
        _pollInProgress = true;
        try {
          final status = await _connect.pollDevicePairing(
            serverUrl: serverUrl,
            code: code,
            deviceName: deviceName,
          );
          if (!mounted ||
              _pendingCode != code ||
              !identical(_pollTimer, timer)) {
            return;
          }
          if (status == 'approved') {
            timer.cancel();
            _pollTimer = null;
            setState(() {
              _pendingCode = null;
              _error = null;
              _statusMessage = 'Device paired successfully!'.i18n;
            });
          } else if (status == 'expired') {
            timer.cancel();
            _pollTimer = null;
            setState(() {
              _pendingCode = null;
              _statusMessage = null;
              _error = 'Pairing code expired. Generate a new code to try again.'.i18n;
            });
          }
        } on SaturnConnectServerException catch (error) {
          if (!mounted ||
              _pendingCode != code ||
              !identical(_pollTimer, timer)) {
            return;
          }
          timer.cancel();
          _pollTimer = null;
          setState(() {
            _pendingCode = null;
            _statusMessage = null;
            _error = error.message;
          });
        } catch (_) {
          // Keep polling after transient network failures.
        } finally {
          _pollInProgress = false;
        }
      });
    } catch (e) {
      if (mounted) {
        setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleApproveOtherDevice() async {
    final code = _approveCodeController.text.trim();
    if (code.length < 6) return;
    setState(() {
      _busy = true;
      _error = null;
      _statusMessage = null;
    });
    try {
      final res = await _connect.approvePairingCode(code);
      _approveCodeController.clear();
      if (mounted) {
        setState(() {
          _statusMessage = 'Paired "${res.deviceName}" (${res.platform})';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _showApproveDeviceDialog() async {
    _approveCodeController.clear();
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Approve another device'.i18n),
        content: TextField(
          controller: _approveCodeController,
          autofocus: true,
          textCapitalization: TextCapitalization.characters,
          maxLength: 6,
          decoration: InputDecoration(
            labelText: '6-character pairing code'.i18n,
            hintText: 'A7K9M2',
          ),
          onSubmitted: (_) {
            Navigator.of(dialogContext).pop();
            unawaited(_handleApproveOtherDevice());
          },
        ),
        actions: [
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 4,
            children: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text('Cancel'.i18n),
              ),
              TextButton(
                onPressed: () {
                  Navigator.of(dialogContext).pop();
                  unawaited(_handleApproveOtherDevice());
                },
                child: Text('Approve'.i18n),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String _settingSyncLabel(String key) {
    switch (key) {
      case 'cacheSorts':
        return 'Library sort orders'.i18n;
      case 'podcastPlaybackSpeed':
        return 'Podcast playback speed'.i18n;
    }
    final words = key
        .replaceAllMapped(
          RegExp(r'([A-Z]+)([A-Z][a-z])'),
          (m) => '${m[1]} ${m[2]}',
        )
        .replaceAllMapped(
          RegExp(r'([a-z0-9])([A-Z])'),
          (m) => '${m[1]} ${m[2]}',
        );
    return words.isEmpty
        ? words
        : '${words[0].toUpperCase()}${words.substring(1)}'.i18n;
  }

  Future<void> _showSettingsSyncOptions() async {
    final options = _connect.settingsSyncOptions;
    final selected = options
        .where((key) => !settings.connectSettingsNotSynced.contains(key))
        .toSet();
    final save = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text('Settings synced between devices'.i18n),
          content: SizedBox(
            width: 480,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 560),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Text(
                      'Choose which app settings this device sends to and receives from your other devices. Credentials and device-specific settings always stay local.'
                          .i18n,
                    ),
                  ),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: options.map((key) {
                        return CheckboxListTile(
                          dense: true,
                          title: Text(_settingSyncLabel(key)),
                          subtitle: key == 'language'
                              ? Text(
                                  'Off by default so each device can use its own language.'
                                      .i18n,
                                )
                              : null,
                          value: selected.contains(key),
                          onChanged: (value) => setDialogState(() {
                            if (value == true) {
                              selected.add(key);
                            } else {
                              selected.remove(key);
                            }
                          }),
                        );
                      }).toList(),
                    ),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: Text('Cancel'.i18n),
            ),
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: Text('Save'.i18n),
            ),
          ],
        ),
      ),
    );
    if (save != true) return;

    setState(() {
      settings.connectSettingsNotSynced = options
          .where((key) => !selected.contains(key))
          .toList();
    });
    await settings.save();
    await _connect.syncNow();
  }

  IconData _platformIcon(String platform) => switch (platform) {
    'android' || 'ios' => Icons.smartphone_rounded,
    'web' || 'controller' => Icons.public_rounded,
    _ => Icons.computer_rounded,
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Scaffold(
      appBar: FreezerAppBar('Saturn Connect'.i18n),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          if (!_connect.isSignedIn) ...[
            ListTile(
              leading: const Icon(Icons.hub_rounded),
              title: Text('Self-Hosted Saturn Connect'.i18n),
              subtitle: Text(
                'Optional sync for playback, queue, listening and search history, lyric preferences, and offline playlists. Platform logins are only synced if you explicitly opt in.'
                    .i18n,
              ),
            ),
            const FreezerDivider(),
            ListTile(
              leading: const Icon(Icons.dns_outlined),
              title: TextField(
                controller: _serverController,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: 'Server URL'.i18n,
                  hintText: 'https://connect.example.com',
                ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.devices_outlined),
              title: TextField(
                controller: _deviceNameController,
                decoration: InputDecoration(labelText: 'Device name'.i18n),
              ),
            ),
            const FreezerDivider(),
            ListTile(
              leading: const Icon(Icons.qr_code_2_rounded),
              title: Text('Pair with 6-character code'.i18n),
              subtitle: Text(
                'Recommended for Authentik SSO or quick linking'.i18n,
              ),
              trailing: Switch(
                value: _useCodePairing,
                onChanged: (v) {
                  _pollTimer?.cancel();
                  setState(() {
                    _useCodePairing = v;
                    _pendingCode = null;
                    _error = null;
                    _statusMessage = null;
                  });
                },
              ),
            ),
            if (_useCodePairing) ...[
              if (_pendingCode != null)
                ListTile(
                  leading: const Icon(Icons.password_rounded),
                  title: SelectableText(
                    _pendingCode!,
                    style: theme.textTheme.headlineSmall?.copyWith(
                      letterSpacing: 6,
                      fontWeight: FontWeight.bold,
                      color: cs.primary,
                    ),
                  ),
                  subtitle: Text('Waiting for approval...'.i18n),
                  trailing: IconButton(
                    tooltip: 'Copy code'.i18n,
                    icon: const Icon(Icons.copy),
                    onPressed: () =>
                        Clipboard.setData(ClipboardData(text: _pendingCode!)),
                  ),
                ),
              ListTile(
                leading: const Icon(Icons.link_rounded),
                title: Text(
                  _pendingCode == null
                      ? 'Generate pairing code'.i18n
                      : 'Generate new pairing code'.i18n,
                ),
                subtitle: Text(
                  'Approve in the Connect web UI or another paired Saturn app'
                      .i18n,
                ),
                trailing: _busy
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.chevron_right),
                onTap: _busy ? null : _handleStartCodePairing,
              ),
            ] else ...[
              ListTile(
                leading: const Icon(Icons.person_outline),
                title: TextField(
                  controller: _usernameController,
                  decoration: InputDecoration(labelText: 'Username'.i18n),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.lock_outline),
                title: TextField(
                  controller: _passwordController,
                  obscureText: true,
                  decoration: InputDecoration(labelText: 'Password'.i18n),
                  onSubmitted: (_) => _handlePasswordLogin(),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.login_rounded),
                title: Text('Sign in & pair device'.i18n),
                trailing: _busy
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.chevron_right),
                onTap: _busy ? null : _handlePasswordLogin,
              ),
            ],
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Text(_error!, style: TextStyle(color: cs.error)),
              ),
            if (_statusMessage != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Text(_statusMessage!, style: TextStyle(color: cs.primary)),
              ),
            const FreezerDivider(),
            _buildClubServerTile(),
            _buildJoinClubTile(),
          ] else ...[
            ListTile(
              leading: Icon(
                _connect.isConnected
                    ? Icons.sensors_rounded
                    : Icons.sensors_off_rounded,
                color: _connect.isConnected ? Colors.greenAccent : cs.error,
              ),
              title: Text(
                _connect.isConnected
                    ? '${'Connected as'.i18n} @${_connect.username ?? 'user'}'
                    : _connect.isReplacedByNewerConnection
                    ? 'Disconnected · Opened in another tab or window'.i18n
                    : 'Reconnecting to Connect Hub...'.i18n,
              ),
              subtitle: Text(
                _connect.isReplacedByNewerConnection
                    ? 'Auto-reconnect is paused because a newer connection took over.'
                        .i18n
                    : '${_connect.serverUrl ?? ''} · ${_connect.deviceName ?? ''}\n'
                        'RTT ${_connect.clockRttMs}ms · Δ${_connect.clockOffsetMs >= 0 ? '+${_connect.clockOffsetMs}' : _connect.clockOffsetMs}ms'
                        '${_connect.serverCapabilities.isKnown ? ' · Server ${_connect.serverCapabilities.serverVersion != null ? 'v${_connect.serverCapabilities.serverVersion}' : 'v1'}' : ''}',
              ),
              trailing: _connect.isReplacedByNewerConnection
                  ? FilledButton.tonal(
                      onPressed: _connect.reconnect,
                      child: Text('Reconnect'.i18n),
                    )
                  : null,
              isThreeLine: !_connect.isReplacedByNewerConnection,
            ),
            ListTile(
              leading: _connect.isSyncing
                  ? const SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.sync_rounded),
              title: Text(_connect.isSyncing ? 'Syncing...'.i18n : 'Sync now'.i18n),
              subtitle: _connect.lastSyncAt != null
                  ? Text('${'Last synced'.i18n} ${_connect.lastSyncAt!.toLocal().toString().substring(11, 19)}')
              : Text(
                  'Push and pull portable settings, listening and search history, and playlists'
                      .i18n,
                ),
              onTap: _connect.isSyncing ? null : () => _connect.syncNow(),
            ),
            ListTile(
              leading: const Icon(Icons.add_link_rounded),
              title: Text('Approve another device'.i18n),
              subtitle: Text('Enter a 6-character code from another Saturn app'.i18n),
              trailing: const Icon(Icons.chevron_right),
              onTap: _showApproveDeviceDialog,
            ),
            _buildClubServerTile(),
            _buildJoinClubTile(),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: Text(_error!, style: TextStyle(color: cs.error)),
              ),
            if (_statusMessage != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                child: Text(_statusMessage!, style: TextStyle(color: cs.primary)),
              ),
            const FreezerDivider(),
            SwitchListTile(
              secondary: const Icon(Icons.tune_rounded),
              title: Text('Portable settings & lyric preferences'.i18n),
              value: settings.connectSyncSettings,
              onChanged: (v) async {
                setState(() => settings.connectSyncSettings = v);
                await settings.save();
              },
            ),
            ListTile(
              leading: const Icon(Icons.checklist_rounded),
              title: Text('Choose synced settings'.i18n),
              subtitle: Text(
                'Select which settings update across your devices'.i18n,
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: _showSettingsSyncOptions,
            ),
            SwitchListTile(
              secondary: const Icon(Icons.history_rounded),
              title: Text('Listening & search history'.i18n),
              subtitle: Text(
                'Merge listening and search history across devices'.i18n,
              ),
              value: settings.connectSyncHistory,
              onChanged: (v) async {
                setState(() => settings.connectSyncHistory = v);
                await settings.save();
              },
            ),
            SwitchListTile(
              secondary: const Icon(Icons.library_music_outlined),
              title: Text('Local & offline playlists'.i18n),
              subtitle: Text('Keep local and offline playlists in sync'.i18n),
              value: settings.connectSyncPlaylists,
              onChanged: (v) async {
                setState(() => settings.connectSyncPlaylists = v);
                await settings.save();
              },
            ),
            SwitchListTile(
              secondary: const Icon(Icons.vpn_key_outlined),
              title: Text('Platform & Last.fm accounts'.i18n),
              subtitle: Text(
                (_connect.serverCapabilities.isKnown &&
                        !_connect.serverCapabilities.accountSync)
                    ? 'Requires a newer Saturn Connect server (v0.2.0+)'.i18n
                    : 'Opt-in: sync music platform & Last.fm logins across opted-in devices'
                          .i18n,
              ),
              value: settings.connectSyncAccounts,
              onChanged: (_connect.serverCapabilities.isKnown &&
                      !_connect.serverCapabilities.accountSync)
                  ? null
                  : (v) => _toggleAccountsSync(v),
            ),
            const FreezerDivider(),
            ListTile(
              leading: const Icon(Icons.devices_rounded),
              title: Text('${'Paired devices'.i18n} (${_connect.devices.length})'),
              trailing: IconButton(
                tooltip: 'Refresh devices'.i18n,
                icon: const Icon(Icons.refresh_rounded, size: 20),
                onPressed: () => _connect.refreshDevices(),
              ),
            ),
            if (_connect.devices.isEmpty)
              ListTile(
                title: Text('No paired devices found'.i18n),
              )
            else
              for (final dev in _connect.devices)
                ListTile(
                  leading: Icon(_platformIcon(dev.platform)),
                  title: Text(
                    dev.id == _connect.deviceId
                        ? '${dev.name} (${'This device'.i18n})'
                        : dev.name,
                  ),
                  subtitle: Text(_deviceSubtitle(dev)),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (dev.online && dev.canPlayAudio && !dev.isActive)
                        TextButton(
                          onPressed: () =>
                              _connect.transferPlaybackTo(dev.id),
                          child: Text('Play here'.i18n),
                        ),
                      if (dev.platform != 'controller')
                        IconButton(
                          tooltip: 'Revoke device'.i18n,
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () => _connect.revokeDevice(dev.id),
                        ),
                    ],
                  ),
                ),
            const FreezerDivider(),
            ListTile(
              leading: Icon(Icons.logout_rounded, color: cs.error),
              title: Text(
                'Disconnect from Saturn Connect'.i18n,
                style: TextStyle(color: cs.error),
              ),
              onTap: () => _connect.signOut(),
            ),
          ],
        ],
      ),
    );
  }

  Future<void> _toggleAccountsSync(bool enable) async {
    if (enable) {
      final server = settings.connectServerUrl?.trim() ?? 'your Connect server';
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (ctx) {
          final cs = Theme.of(ctx).colorScheme;
          return AlertDialog(
            icon: Icon(
              Icons.warning_amber_rounded,
              size: 32,
              color: cs.tertiary,
            ),
            title: Text('Enable Account Sync?'.i18n),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Enabling this will upload your music platform login tokens and cookies (Deezer, YouTube Music, SoundCloud, etc.) and Last.fm credentials to your Saturn Connect server:'
                        .i18n,
                  ),
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      server,
                      style: const TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    'Only enable this on a Connect server you fully trust and control. Anyone with access to the server database could use these tokens. Each device must opt in separately.'
                        .i18n,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(false),
                child: Text('Cancel'.i18n),
              ),
              FilledButton(
                onPressed: () => Navigator.of(ctx).pop(true),
                child: Text('I understand, enable'.i18n),
              ),
            ],
          );
        },
      );
      if (confirmed != true || !mounted) return;
      setState(() => settings.connectSyncAccounts = true);
      await settings.save();
      unawaited(_connect.syncNow());
      return;
    }

    setState(() => settings.connectSyncAccounts = false);
    await settings.save();
    if (!mounted) return;
    final deleteFromServer = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Remove synced accounts from server?'.i18n),
        content: Text(
          'Account sync is now disabled on this device. Do you also want to delete your stored platform and Last.fm credentials from the Connect server?'
              .i18n,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('Keep on server'.i18n),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('Delete from server'.i18n),
          ),
        ],
      ),
    );
    if (deleteFromServer == true) {
      await _connect.deleteSyncedAccountsFromServer();
    }
  }

  Widget _buildClubServerTile() {
    final custom = settings.clubServerUrl?.trim();
    final hasCustom = custom != null && custom.isNotEmpty;
    return ListTile(
      leading: const Icon(Icons.dns_outlined),
      title: Text('Clubs server'.i18n),
      subtitle: Text(
        hasCustom
            ? custom
            : 'Using Connect server (default)'.i18n,
      ),
      trailing: const Icon(Icons.edit_outlined, size: 20),
      onTap: _showClubServerDialog,
    );
  }

  Future<void> _showClubServerDialog() async {
    final ctrl = TextEditingController(text: settings.clubServerUrl ?? '');
    final saved = await showDialog<String?>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Clubs server'.i18n),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Optional separate Connect server URL used for Clubs. Leave empty to use your main Connect server.'
                  .i18n,
              style: Theme.of(ctx).textTheme.bodySmall,
            ),
            const SizedBox(height: 12),
            TextField(
              controller: ctrl,
              autofocus: true,
              decoration: InputDecoration(
                labelText: 'Server URL'.i18n,
                hintText: 'https://clubs.example.com',
                border: const OutlineInputBorder(),
                isDense: true,
              ),
              onSubmitted: (v) => Navigator.of(ctx).pop(v.trim()),
            ),
          ],
        ),
        actions: [
          if ((settings.clubServerUrl?.trim().isNotEmpty ?? false))
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(''),
              child: Text('Reset to default'.i18n),
            ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(null),
            child: Text('Cancel'.i18n),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(ctrl.text.trim()),
            child: Text('Save'.i18n),
          ),
        ],
      ),
    );
    ctrl.dispose();
    if (saved == null) return;
    final cleaned = saved.replaceAll(RegExp(r'/+$'), '');
    setState(() {
      settings.clubServerUrl = cleaned.isEmpty ? null : cleaned;
    });
    await settings.save();
    await ClubService.instance.refreshServerClubsSupport();
  }

  Widget _buildJoinClubTile() {
    final club = ClubService.instance;
    final inClub = club.isInClub;
    return ListTile(
      leading: const Icon(Icons.groups_rounded),
      title: Text(
        inClub
            ? (club.clubName ?? 'Open Club'.i18n)
            : 'Join a Club'.i18n,
      ),
      subtitle: Text(
        inClub
            ? 'Currently listening together'.i18n
            : 'Enter a Club code or invite link from any Connect server'.i18n,
      ),
      trailing: const Icon(Icons.chevron_right),
      onTap: () {
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => ClubScreen(focusJoin: !inClub),
          ),
        );
      },
    );
  }

  String _deviceSubtitle(ConnectDeviceInfo dev) {
    final parts = <String>[
      dev.platform,
      dev.online ? 'Online'.i18n : 'Offline'.i18n,
      if (dev.isActive) 'Active'.i18n,
    ];
    if (!dev.online && dev.lastSeenAtMs > 0) {
      parts.add('Last seen ${_formatLastSeen(dev.lastSeenAtMs)}');
    } else if (dev.online && dev.lastSeenAtMs > 0) {
      parts.add('Last seen ${_formatLastSeen(dev.lastSeenAtMs)}');
    }
    return parts.join(' · ');
  }

  String _formatLastSeen(int ms) {
    final dt = DateTime.fromMillisecondsSinceEpoch(ms).toLocal();
    final diff = DateTime.now().difference(dt);
    if (diff.inSeconds < 60) return 'just now';
    if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
    if (diff.inHours < 24) return '${diff.inHours}h ago';
    if (diff.inDays < 7) return '${diff.inDays}d ago';
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    return '$y-$m-$d';
  }
}
