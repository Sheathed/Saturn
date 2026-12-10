import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../service/saturn_connect_service.dart';
import '../settings.dart';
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
        setState(() => _statusMessage = 'Connected to Saturn Connect');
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
            'Approve this code in the Connect web dashboard or another paired Saturn app.';
      });

      _pollTimer = Timer.periodic(const Duration(seconds: 2), (timer) async {
        final code = _pendingCode;
        if (code == null || !mounted) {
          timer.cancel();
          return;
        }
        try {
          final status = await _connect.pollDevicePairing(
            serverUrl: serverUrl,
            code: code,
            deviceName: deviceName,
          );
          if (!mounted) return;
          if (status == 'approved') {
            timer.cancel();
            setState(() {
              _pendingCode = null;
              _statusMessage = 'Device paired successfully!';
            });
          } else if (status == 'expired') {
            timer.cancel();
            setState(() {
              _pendingCode = null;
              _error = 'Pairing code expired. Generate a new code to try again.';
            });
          }
        } catch (_) {}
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
        title: const Text('Approve another device'),
        content: TextField(
          controller: _approveCodeController,
          autofocus: true,
          textCapitalization: TextCapitalization.characters,
          maxLength: 6,
          decoration: const InputDecoration(
            labelText: '6-character pairing code',
            hintText: 'A7K9M2',
          ),
          onSubmitted: (_) {
            Navigator.of(dialogContext).pop();
            unawaited(_handleApproveOtherDevice());
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () {
              Navigator.of(dialogContext).pop();
              unawaited(_handleApproveOtherDevice());
            },
            child: const Text('Approve'),
          ),
        ],
      ),
    );
  }

  IconData _platformIcon(String platform) => switch (platform) {
    'android' || 'ios' => Icons.smartphone_rounded,
    'web' || 'controller' => Icons.public_rounded,
    _ => Icons.computer_rounded,
  };

  Widget _sectionHeader(BuildContext context, String title, {Widget? trailing}) {
    final cs = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            title,
            style: Theme.of(context).textTheme.titleSmall?.copyWith(
              color: cs.primary,
              fontWeight: FontWeight.w600,
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return Scaffold(
      appBar: FreezerAppBar('Saturn Connect'),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 32),
        children: [
          if (!_connect.isSignedIn) ...[
            const ListTile(
              leading: Icon(Icons.hub_rounded),
              title: Text('Self-Hosted Saturn Connect'),
              subtitle: Text(
                'Optional sync for playback, queue, history, lyric preferences, and offline playlists. Platform logins are never synced.',
              ),
            ),
            const Divider(),
            _sectionHeader(context, 'Server'),
            ListTile(
              leading: const Icon(Icons.dns_outlined),
              title: TextField(
                controller: _serverController,
                keyboardType: TextInputType.url,
                decoration: const InputDecoration(
                  labelText: 'Server URL',
                  hintText: 'https://connect.example.com',
                ),
              ),
            ),
            ListTile(
              leading: const Icon(Icons.devices_outlined),
              title: TextField(
                controller: _deviceNameController,
                decoration: const InputDecoration(labelText: 'Device name'),
              ),
            ),
            const Divider(),
            _sectionHeader(context, 'Authentication'),
            ListTile(
              leading: const Icon(Icons.qr_code_2_rounded),
              title: const Text('Pair with 6-character code'),
              subtitle: const Text('Recommended for Authentik SSO or quick linking'),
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
                  subtitle: const Text('Waiting for approval...'),
                  trailing: IconButton(
                    tooltip: 'Copy code',
                    icon: const Icon(Icons.copy),
                    onPressed: () =>
                        Clipboard.setData(ClipboardData(text: _pendingCode!)),
                  ),
                ),
              ListTile(
                leading: const Icon(Icons.link_rounded),
                title: Text(
                  _pendingCode == null
                      ? 'Generate pairing code'
                      : 'Generate new pairing code',
                ),
                subtitle: const Text(
                  'Approve in the Connect web UI or another paired Saturn app',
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
                  decoration: const InputDecoration(labelText: 'Username'),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.lock_outline),
                title: TextField(
                  controller: _passwordController,
                  obscureText: true,
                  decoration: const InputDecoration(labelText: 'Password'),
                  onSubmitted: (_) => _handlePasswordLogin(),
                ),
              ),
              ListTile(
                leading: const Icon(Icons.login_rounded),
                title: const Text('Sign in & pair device'),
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
                    ? 'Connected as @${_connect.username ?? 'user'}'
                    : 'Reconnecting to Connect Hub...',
              ),
              subtitle: Text(
                '${_connect.serverUrl ?? ''} · ${_connect.deviceName ?? ''}\n'
                'RTT ${_connect.clockRttMs}ms · Δ${_connect.clockOffsetMs >= 0 ? '+${_connect.clockOffsetMs}' : _connect.clockOffsetMs}ms',
              ),
              isThreeLine: true,
            ),
            ListTile(
              leading: _connect.isSyncing
                  ? const SizedBox(
                      width: 22,
                      height: 22,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.sync_rounded),
              title: Text(_connect.isSyncing ? 'Syncing...' : 'Sync now'),
              subtitle: _connect.lastSyncAt != null
                  ? Text('Last synced ${_connect.lastSyncAt!.toLocal().toString().substring(11, 19)}')
                  : const Text('Push and pull portable settings, history & playlists'),
              onTap: _connect.isSyncing ? null : () => _connect.syncNow(),
            ),
            ListTile(
              leading: const Icon(Icons.add_link_rounded),
              title: const Text('Approve another device'),
              subtitle: const Text('Enter a 6-character code from another Saturn app'),
              trailing: const Icon(Icons.chevron_right),
              onTap: _showApproveDeviceDialog,
            ),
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
            const Divider(),
            _sectionHeader(context, 'Sync'),
            SwitchListTile(
              secondary: const Icon(Icons.tune_rounded),
              title: const Text('Portable settings & lyric preferences'),
              subtitle: const Text(
                'EQ, crossfade, visualizer, theme, and per-song lyric provider choices. Platform accounts are never synced.',
              ),
              value: settings.connectSyncSettings,
              onChanged: (v) async {
                setState(() => settings.connectSyncSettings = v);
                await settings.save();
              },
            ),
            SwitchListTile(
              secondary: const Icon(Icons.history_rounded),
              title: const Text('Listening history'),
              subtitle: const Text('Merge recently played tracks across devices'),
              value: settings.connectSyncHistory,
              onChanged: (v) async {
                setState(() => settings.connectSyncHistory = v);
                await settings.save();
              },
            ),
            SwitchListTile(
              secondary: const Icon(Icons.library_music_outlined),
              title: const Text('Local & offline playlists'),
              subtitle: const Text('Keep local and offline playlists in sync'),
              value: settings.connectSyncPlaylists,
              onChanged: (v) async {
                setState(() => settings.connectSyncPlaylists = v);
                await settings.save();
              },
            ),
            const Divider(),
            _sectionHeader(
              context,
              'Paired Devices (${_connect.devices.length})',
              trailing: IconButton(
                tooltip: 'Refresh devices',
                icon: const Icon(Icons.refresh_rounded, size: 20),
                onPressed: () => _connect.refreshDevices(),
              ),
            ),
            if (_connect.devices.isEmpty)
              const ListTile(
                title: Text('No paired devices found'),
              )
            else
              for (final dev in _connect.devices)
                ListTile(
                  leading: Icon(
                    _platformIcon(dev.platform),
                    color: dev.online ? cs.primary : cs.onSurfaceVariant,
                  ),
                  title: Text(
                    dev.id == _connect.deviceId
                        ? '${dev.name} (This device)'
                        : dev.name,
                  ),
                  subtitle: Text(
                    '${dev.platform} · ${dev.online ? 'Online' : 'Offline'}${dev.isActive ? ' · Active' : ''}',
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (dev.online && dev.canPlayAudio && !dev.isActive)
                        TextButton(
                          onPressed: () =>
                              _connect.transferPlaybackTo(dev.id),
                          child: const Text('Play here'),
                        ),
                      IconButton(
                        tooltip: 'Revoke device',
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () => _connect.revokeDevice(dev.id),
                      ),
                    ],
                  ),
                ),
            const Divider(),
            ListTile(
              leading: Icon(Icons.logout_rounded, color: cs.error),
              title: Text(
                'Disconnect from Saturn Connect',
                style: TextStyle(color: cs.error),
              ),
              onTap: () => _connect.signOut(),
            ),
          ],
        ],
      ),
    );
  }
}
