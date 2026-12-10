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

  // Active 6-char pairing flow state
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
      appBar: FreezerAppBar('Saturn Connect'),
      body: ListView(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        children: [
          if (!_connect.isSignedIn) ...[
            Card(
              color: cs.surfaceContainerHigh,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
              ),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: cs.primaryContainer,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(
                            Icons.hub_rounded,
                            color: cs.onPrimaryContainer,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'Self-Hosted Saturn Connect',
                                style: theme.textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Text(
                                'Sync playback, queue, history, and portable settings across your devices. Completely optional.',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: _serverController,
                      decoration: const InputDecoration(
                        labelText: 'Connect Server URL',
                        hintText: 'https://connect.example.com',
                        border: OutlineInputBorder(),
                        prefixIcon: Icon(Icons.dns_outlined),
                      ),
                      keyboardType: TextInputType.url,
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _deviceNameController,
                      decoration: const InputDecoration(
                        labelText: 'This Device Name',
                        border: OutlineInputBorder(),
                        prefixIcon: Icon(Icons.devices_outlined),
                      ),
                    ),
                    const SizedBox(height: 16),
                    SegmentedButton<bool>(
                      segments: const [
                        ButtonSegment<bool>(
                          value: true,
                          icon: Icon(Icons.qr_code_2_rounded),
                          label: Text('Pair with Code'),
                        ),
                        ButtonSegment<bool>(
                          value: false,
                          icon: Icon(Icons.login_rounded),
                          label: Text('Sign In'),
                        ),
                      ],
                      selected: {_useCodePairing},
                      onSelectionChanged: (s) {
                        _pollTimer?.cancel();
                        setState(() {
                          _useCodePairing = s.first;
                          _pendingCode = null;
                          _error = null;
                          _statusMessage = null;
                        });
                      },
                    ),
                    const SizedBox(height: 16),
                    if (_useCodePairing) ...[
                      if (_pendingCode != null) ...[
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            vertical: 20,
                            horizontal: 16,
                          ),
                          decoration: BoxDecoration(
                            color: cs.secondaryContainer,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          child: Column(
                            children: [
                              Text(
                                _pendingCode!,
                                style: theme.textTheme.headlineLarge?.copyWith(
                                  letterSpacing: 8,
                                  fontWeight: FontWeight.bold,
                                  color: cs.onSecondaryContainer,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                'Waiting for approval...',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: cs.onSecondaryContainer,
                                ),
                              ),
                              const SizedBox(height: 8),
                              TextButton.icon(
                                onPressed: () {
                                  Clipboard.setData(
                                    ClipboardData(text: _pendingCode!),
                                  );
                                },
                                icon: const Icon(Icons.copy, size: 16),
                                label: const Text('Copy Code'),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: _busy ? null : _handleStartCodePairing,
                          icon: const Icon(Icons.link_rounded),
                          label: Text(
                            _pendingCode == null
                                ? 'Generate 6-Character Pairing Code'
                                : 'Generate New Code',
                          ),
                        ),
                      ),
                    ] else ...[
                      TextField(
                        controller: _usernameController,
                        decoration: const InputDecoration(
                          labelText: 'Username',
                          border: OutlineInputBorder(),
                        ),
                      ),
                      const SizedBox(height: 12),
                      TextField(
                        controller: _passwordController,
                        obscureText: true,
                        decoration: const InputDecoration(
                          labelText: 'Password',
                          border: OutlineInputBorder(),
                        ),
                        onSubmitted: (_) => _handlePasswordLogin(),
                      ),
                      const SizedBox(height: 14),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton.icon(
                          onPressed: _busy ? null : _handlePasswordLogin,
                          icon: const Icon(Icons.login_rounded),
                          label: const Text('Sign In & Pair Device'),
                        ),
                      ),
                    ],
                    if (_error != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        _error!,
                        style: TextStyle(color: cs.error),
                      ),
                    ],
                    if (_statusMessage != null) ...[
                      const SizedBox(height: 12),
                      Text(
                        _statusMessage!,
                        style: TextStyle(color: cs.primary),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ] else ...[
            // Signed-in status card
            Card(
              color: cs.surfaceContainerHigh,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
              ),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 42,
                          height: 42,
                          decoration: BoxDecoration(
                            color: _connect.isConnected
                                ? Colors.green.withValues(alpha: 0.18)
                                : cs.errorContainer,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Icon(
                            _connect.isConnected
                                ? Icons.sensors_rounded
                                : Icons.sensors_off_rounded,
                            color: _connect.isConnected
                                ? Colors.greenAccent
                                : cs.onErrorContainer,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                _connect.isConnected
                                    ? 'Connected as @${_connect.username ?? 'user'}'
                                    : 'Reconnecting to Connect Hub...',
                                style: theme.textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Text(
                                '${_connect.serverUrl ?? ''} · ${_connect.deviceName ?? ''}',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: cs.onSurfaceVariant,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        Chip(
                          avatar: const Icon(Icons.speed_rounded, size: 16),
                          label: Text(
                            'RTT ${_connect.clockRttMs}ms · Δ${_connect.clockOffsetMs >= 0 ? '+${_connect.clockOffsetMs}' : _connect.clockOffsetMs}ms',
                          ),
                        ),
                        ActionChip(
                          avatar: _connect.isSyncing
                              ? const SizedBox(
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(strokeWidth: 2),
                                )
                              : const Icon(Icons.sync_rounded, size: 16),
                          label: Text(_connect.isSyncing ? 'Syncing...' : 'Sync Now'),
                          onPressed: _connect.isSyncing ? null : () => _connect.syncNow(),
                        ),
                        ActionChip(
                          avatar: const Icon(Icons.logout_rounded, size: 16),
                          label: const Text('Disconnect'),
                          onPressed: () => _connect.signOut(),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),

            const SizedBox(height: 16),

            // Approve another device right inside Saturn
            Card(
              color: cs.surfaceContainerHigh,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
              ),
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Approve Another Device',
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Enter a 6-character pairing code shown on another Saturn device.',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _approveCodeController,
                            textCapitalization: TextCapitalization.characters,
                            maxLength: 6,
                            decoration: const InputDecoration(
                              labelText: 'Pairing Code',
                              hintText: 'A7K9M2',
                              counterText: '',
                              border: OutlineInputBorder(),
                            ),
                            onSubmitted: (_) => _handleApproveOtherDevice(),
                          ),
                        ),
                        const SizedBox(width: 10),
                        FilledButton(
                          onPressed: _busy ? null : _handleApproveOtherDevice,
                          child: const Text('Approve'),
                        ),
                      ],
                    ),
                    if (_error != null) ...[
                      const SizedBox(height: 8),
                      Text(_error!, style: TextStyle(color: cs.error)),
                    ],
                    if (_statusMessage != null) ...[
                      const SizedBox(height: 8),
                      Text(_statusMessage!, style: TextStyle(color: cs.primary)),
                    ],
                  ],
                ),
              ),
            ),

            const SizedBox(height: 16),

            // Sync toggles
            Card(
              color: cs.surfaceContainerHigh,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
              ),
              child: Column(
                children: [
                  SwitchListTile(
                    title: const Text('Sync Portable Settings'),
                    subtitle: const Text(
                      'Theme, visualizer, EQ & crossfade. Platform logins are never synced.',
                    ),
                    value: settings.connectSyncSettings,
                    onChanged: (v) async {
                      setState(() => settings.connectSyncSettings = v);
                      await settings.save();
                    },
                  ),
                  const Divider(height: 1),
                  SwitchListTile(
                    title: const Text('Sync Listening History'),
                    subtitle: const Text(
                      'Merge recently played tracks across paired devices.',
                    ),
                    value: settings.connectSyncHistory,
                    onChanged: (v) async {
                      setState(() => settings.connectSyncHistory = v);
                      await settings.save();
                    },
                  ),
                  const Divider(height: 1),
                  SwitchListTile(
                    title: const Text('Sync Offline Playlists'),
                    subtitle: const Text(
                      'Keep your offline playlist definitions in sync across devices.',
                    ),
                    value: settings.connectSyncPlaylists,
                    onChanged: (v) async {
                      setState(() => settings.connectSyncPlaylists = v);
                      await settings.save();
                    },
                  ),
                ],
              ),
            ),

            const SizedBox(height: 16),

            // Paired devices
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text(
                    'Paired Devices (${_connect.devices.length})',
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  TextButton.icon(
                    onPressed: () => _connect.refreshDevices(),
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: const Text('Refresh'),
                  ),
                ],
              ),
            ),
            Card(
              color: cs.surfaceContainerHigh,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(18),
              ),
              child: _connect.devices.isEmpty
                  ? const Padding(
                      padding: EdgeInsets.all(20),
                      child: Center(child: Text('No paired devices yet')),
                    )
                  : Column(
                      children: [
                        for (int i = 0; i < _connect.devices.length; i++) ...[
                          if (i > 0) const Divider(height: 1),
                          Builder(
                            builder: (_) {
                              final dev = _connect.devices[i];
                              final isThis = dev.id == _connect.deviceId;
                              return ListTile(
                                leading: Icon(
                                  _platformIcon(dev.platform),
                                  color: dev.online
                                      ? cs.primary
                                      : cs.onSurfaceVariant,
                                ),
                                title: Text(
                                  isThis ? '${dev.name} (This device)' : dev.name,
                                ),
                                subtitle: Text(
                                  '${dev.platform} · ${dev.online ? 'Online' : 'Offline'}${dev.isActive ? ' · Active' : ''}',
                                ),
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (dev.online &&
                                        dev.canPlayAudio &&
                                        !dev.isActive)
                                      TextButton(
                                        onPressed: () =>
                                            _connect.transferPlaybackTo(dev.id),
                                        child: const Text('Play here'),
                                      ),
                                    IconButton(
                                      tooltip: 'Revoke device',
                                      icon: const Icon(Icons.delete_outline),
                                      onPressed: () =>
                                          _connect.revokeDevice(dev.id),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        ],
                      ],
                    ),
            ),
          ],
        ],
      ),
    );
  }
}
