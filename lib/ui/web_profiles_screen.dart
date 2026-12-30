import '../translations.i18n.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../utils/web_backend.dart';

const List<String> _kProfilePalette = [
  '#D0BCFF',
  '#F2B8B5',
  '#80CBC4',
  '#FFCC80',
  '#90CAF9',
  '#CE93D8',
  '#A5D6A7',
  '#EF9A9A',
];

Color parseProfileColor(String hex) {
  final cleaned = hex.replaceFirst('#', '').trim();
  if (cleaned.length == 6) {
    final val = int.tryParse('FF$cleaned', radix: 16);
    if (val != null) return Color(val);
  }
  return const Color(0xFFD0BCFF);
}

String _profileInitials(String name) {
  final parts = name.trim().split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
  if (parts.isEmpty) return '?';
  if (parts.length == 1) return parts.first.substring(0, 1).toUpperCase();
  return '${parts.first.substring(0, 1)}${parts.last.substring(0, 1)}'.toUpperCase();
}

/// Netflix-style full-screen profile selector & first-run setup for Saturn Web.
class WebProfilesScreen extends StatefulWidget {
  final VoidCallback onAuthenticated;

  const WebProfilesScreen({super.key, required this.onAuthenticated});

  @override
  State<WebProfilesScreen> createState() => _WebProfilesScreenState();
}

class _WebProfilesScreenState extends State<WebProfilesScreen> {
  List<WebProfile> _profiles = const [];
  bool _loading = true;
  bool _submitting = false;
  String? _error;

  // First-run admin setup fields
  final TextEditingController _setupNameCtrl = TextEditingController();
  final TextEditingController _setupSecretCtrl = TextEditingController();
  String _setupColor = _kProfilePalette.first;
  String _setupLockType = 'none';

  @override
  void initState() {
    super.initState();
    _loadProfiles();
  }

  @override
  void dispose() {
    _setupNameCtrl.dispose();
    _setupSecretCtrl.dispose();
    super.dispose();
  }

  Future<void> _loadProfiles() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await WebBackend.listProfiles();
      if (!mounted) return;
      setState(() {
        _profiles = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
        _loading = false;
      });
    }
  }

  Future<void> _handleFirstRunSetup() async {
    final name = _setupNameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Please enter a profile name.');
      return;
    }
    if (_setupLockType != 'none' && _setupSecretCtrl.text.trim().isEmpty) {
      setState(
        () => _error = _setupLockType == 'pin'
            ? 'Please enter a PIN.'
            : 'Please enter a password.',
      );
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await WebBackend.setupAdminProfile(
        name: name,
        avatarColor: _setupColor,
        lockType: _setupLockType,
        secret: _setupLockType == 'none' ? null : _setupSecretCtrl.text.trim(),
      );
      if (!mounted) return;
      widget.onAuthenticated();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  Future<void> _handleSelectProfile(WebProfile profile) async {
    if (_submitting) return;
    if (profile.isOidc && !profile.isLocked) {
      WebBackend.startOidcLogin();
      return;
    }
    if (!profile.isLocked) {
      setState(() {
        _submitting = true;
        _error = null;
      });
      try {
        await WebBackend.loginProfile(profileId: profile.id);
        if (!mounted) return;
        widget.onAuthenticated();
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _submitting = false;
          _error = e.toString().replaceFirst('Exception: ', '');
        });
      }
      return;
    }

    final unlocked = await showDialog<bool>(
      context: context,
      builder: (_) => _UnlockProfileDialog(profile: profile),
    );
    if (unlocked == true && mounted) {
      widget.onAuthenticated();
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Scaffold(
      backgroundColor: const Color(0xFF141218),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
            child: _loading
                ? const SizedBox(
                    width: 36,
                    height: 36,
                    child: CircularProgressIndicator(strokeWidth: 3),
                  )
                : _profiles.isEmpty
                ? _buildFirstRunSetup(theme, colorScheme)
                : _buildProfilePicker(theme, colorScheme),
          ),
        ),
      ),
    );
  }

  Widget _buildFirstRunSetup(ThemeData theme, ColorScheme colorScheme) {
    final avatarBg = parseProfileColor(_setupColor);
    final avatarFg = avatarBg.computeLuminance() > 0.5
        ? const Color(0xFF1C1B1F)
        : Colors.white;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: Container(
        padding: const EdgeInsets.all(28),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainer,
          borderRadius: BorderRadius.circular(24),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 72,
              height: 72,
              decoration: BoxDecoration(
                color: avatarBg,
                borderRadius: BorderRadius.circular(20),
              ),
              alignment: Alignment.center,
              child: Text(
                _setupNameCtrl.text.trim().isEmpty
                    ? 'A'
                    : _profileInitials(_setupNameCtrl.text),
                style: TextStyle(
                  fontSize: 28,
                  fontWeight: FontWeight.bold,
                  color: avatarFg,
                ),
              ),
            ),
            const SizedBox(height: 18),
            Text(
              'Welcome to Saturn'.i18n,
              style: theme.textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Create the first admin profile to protect this server.'.i18n,
              textAlign: TextAlign.center,
              style: TextStyle(color: colorScheme.onSurfaceVariant),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: _kProfilePalette.map((hex) {
                final c = parseProfileColor(hex);
                final selected = hex == _setupColor;
                return InkWell(
                  borderRadius: BorderRadius.circular(999),
                  onTap: () => setState(() => _setupColor = hex),
                  child: Container(
                    width: 28,
                    height: 28,
                    decoration: BoxDecoration(
                      color: c,
                      shape: BoxShape.circle,
                      border: selected
                          ? Border.all(color: Colors.white, width: 2.5)
                          : null,
                    ),
                  ),
                );
              }).toList(),
            ),
            const SizedBox(height: 20),
            TextField(
              controller: _setupNameCtrl,
              autofocus: true,
              decoration: InputDecoration(
                labelText: 'Profile name'.i18n,
                border: OutlineInputBorder(),
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) {
                if (_setupLockType == 'none') _handleFirstRunSetup();
              },
            ),
            const SizedBox(height: 16),
            SegmentedButton<String>(
              segments: [
                ButtonSegment(value: 'none', label: Text('No lock'.i18n)),
                ButtonSegment(value: 'pin', label: Text('PIN'.i18n)),
                ButtonSegment(value: 'password', label: Text('Password'.i18n)),
              ],
              selected: {_setupLockType},
              onSelectionChanged: (s) {
                setState(() {
                  _setupLockType = s.first;
                  _setupSecretCtrl.clear();
                });
              },
            ),
            if (_setupLockType != 'none') ...[
              const SizedBox(height: 14),
              TextField(
                controller: _setupSecretCtrl,
                obscureText: true,
                keyboardType: _setupLockType == 'pin'
                    ? TextInputType.number
                    : TextInputType.visiblePassword,
                inputFormatters: _setupLockType == 'pin'
                    ? [FilteringTextInputFormatter.digitsOnly]
                    : null,
                decoration: InputDecoration(
                  labelText: _setupLockType == 'pin' ? 'PIN' : 'Password',
                  border: const OutlineInputBorder(),
                ),
                onSubmitted: (_) => _handleFirstRunSetup(),
              ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: TextStyle(color: colorScheme.error, fontSize: 13),
              ),
            ],
            const SizedBox(height: 22),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _submitting ? null : _handleFirstRunSetup,
                child: _submitting
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text('Create admin profile'.i18n),
              ),
            ),
            if (WebBackend.oidcEnabled) ...[
              const SizedBox(height: 16),
              Row(
                children: [
                  Expanded(child: Divider(color: colorScheme.outlineVariant)),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Text(
                      'or',
                      style: TextStyle(color: colorScheme.onSurfaceVariant),
                    ),
                  ),
                  Expanded(child: Divider(color: colorScheme.outlineVariant)),
                ],
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: WebBackend.startOidcLogin,
                  icon: const Icon(Icons.login_rounded, size: 18),
                  label: Text(
                    'Sign in with ${WebBackend.oidcDisplayName ?? 'SSO'}',
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildProfilePicker(ThemeData theme, ColorScheme colorScheme) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 760),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            "Who's listening?".i18n,
            textAlign: TextAlign.center,
            style: theme.textTheme.headlineMedium?.copyWith(
              fontWeight: FontWeight.bold,
              letterSpacing: -0.3,
            ),
          ),
          const SizedBox(height: 36),
          Wrap(
            spacing: 28,
            runSpacing: 28,
            alignment: WrapAlignment.center,
            children: _profiles
                .map(
                  (profile) => _ProfileTileCard(
                    profile: profile,
                    onTap: () => _handleSelectProfile(profile),
                  ),
                )
                .toList(),
          ),
          if (_error != null) ...[
            const SizedBox(height: 24),
            Text(
              _error!,
              textAlign: TextAlign.center,
              style: TextStyle(color: colorScheme.error, fontSize: 13.5),
            ),
          ],
          if (WebBackend.oidcEnabled) ...[
            const SizedBox(height: 36),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 12,
                ),
              ),
              onPressed: _submitting ? null : WebBackend.startOidcLogin,
              icon: const Icon(Icons.login_rounded, size: 18),
              label: Text(
                'Sign in with ${WebBackend.oidcDisplayName ?? 'SSO'}',
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ProfileTileCard extends StatefulWidget {
  final WebProfile profile;
  final VoidCallback onTap;

  const _ProfileTileCard({required this.profile, required this.onTap});

  @override
  State<_ProfileTileCard> createState() => _ProfileTileCardState();
}

class _ProfileTileCardState extends State<_ProfileTileCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final profile = widget.profile;
    final bg = parseProfileColor(profile.avatarColor);
    final fg = bg.computeLuminance() > 0.5
        ? const Color(0xFF1C1B1F)
        : Colors.white;
    final colorScheme = Theme.of(context).colorScheme;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: SizedBox(
          width: 132,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AnimatedScale(
                scale: _hovered ? 1.05 : 1.0,
                duration: const Duration(milliseconds: 140),
                curve: Curves.easeOut,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 140),
                  width: 120,
                  height: 120,
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(
                      color: _hovered
                          ? Colors.white.withValues(alpha: 0.9)
                          : Colors.transparent,
                      width: 2.5,
                    ),
                    boxShadow: _hovered
                        ? [
                            BoxShadow(
                              color: bg.withValues(alpha: 0.35),
                              blurRadius: 20,
                              spreadRadius: 1,
                            ),
                          ]
                        : null,
                  ),
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      ClipRRect(
                        borderRadius: BorderRadius.circular(21.5),
                        child: profile.avatarUrl != null &&
                                profile.avatarUrl!.isNotEmpty
                            ? Image.network(
                                profile.avatarUrl!,
                                fit: BoxFit.cover,
                                errorBuilder: (_, _, _) => Center(
                                  child: Text(
                                    _profileInitials(profile.name),
                                    style: TextStyle(
                                      fontSize: 40,
                                      fontWeight: FontWeight.bold,
                                      color: fg,
                                    ),
                                  ),
                                ),
                              )
                            : Center(
                                child: Text(
                                  _profileInitials(profile.name),
                                  style: TextStyle(
                                    fontSize: 40,
                                    fontWeight: FontWeight.bold,
                                    color: fg,
                                  ),
                                ),
                              ),
                      ),
                      if (profile.isLocked || profile.isOidc)
                        Positioned(
                          right: 8,
                          bottom: 8,
                          child: Container(
                            padding: const EdgeInsets.all(5),
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.65),
                              shape: BoxShape.circle,
                            ),
                            child: Icon(
                              profile.isLocked
                                  ? Icons.lock_rounded
                                  : Icons.verified_user_rounded,
                              size: 14,
                              color: Colors.white,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                profile.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w600,
                  color: _hovered
                      ? colorScheme.onSurface
                      : colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _UnlockProfileDialog extends StatefulWidget {
  final WebProfile profile;

  const _UnlockProfileDialog({required this.profile});

  @override
  State<_UnlockProfileDialog> createState() => _UnlockProfileDialogState();
}

class _UnlockProfileDialogState extends State<_UnlockProfileDialog> {
  final TextEditingController _ctrl = TextEditingController();
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final secret = _ctrl.text.trim();
    if (secret.isEmpty) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await WebBackend.loginProfile(
        profileId: widget.profile.id,
        secret: secret,
      );
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isPin = widget.profile.lockType == 'pin';
    final bg = parseProfileColor(widget.profile.avatarColor);
    final fg = bg.computeLuminance() > 0.5
        ? const Color(0xFF1C1B1F)
        : Colors.white;
    final colorScheme = Theme.of(context).colorScheme;

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 60,
                height: 60,
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(16),
                ),
                alignment: Alignment.center,
                child: Text(
                  _profileInitials(widget.profile.name),
                  style: TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                    color: fg,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                widget.profile.name,
                style: Theme.of(
                  context,
                ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 4),
              Text(
                isPin ? 'Enter PIN to unlock' : 'Enter password to unlock',
                style: TextStyle(
                  fontSize: 13,
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 18),
              TextField(
                controller: _ctrl,
                autofocus: true,
                obscureText: true,
                textAlign: isPin ? TextAlign.center : TextAlign.start,
                keyboardType: isPin
                    ? TextInputType.number
                    : TextInputType.visiblePassword,
                inputFormatters: isPin
                    ? [FilteringTextInputFormatter.digitsOnly]
                    : null,
                decoration: InputDecoration(
                  labelText: isPin ? 'PIN' : 'Password',
                  border: const OutlineInputBorder(),
                ),
                onSubmitted: (_) => _submit(),
              ),
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: TextStyle(color: colorScheme.error, fontSize: 12.5),
                ),
              ],
              const SizedBox(height: 20),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  OutlinedButton(
                    onPressed: _submitting
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: Text('Cancel'.i18n),
                  ),
                  const SizedBox(width: 12),
                  FilledButton(
                    onPressed: _submitting ? null : _submit,
                    child: _submitting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text('Unlock'.i18n),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Dialog for managing the current web profile (and all profiles if admin),
/// plus switching profiles.
Future<void> showWebProfilesManagerDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (_) => const _WebProfilesManagerDialog(),
  );
}

class _WebProfilesManagerDialog extends StatefulWidget {
  const _WebProfilesManagerDialog();

  @override
  State<_WebProfilesManagerDialog> createState() =>
      _WebProfilesManagerDialogState();
}

class _WebProfilesManagerDialogState extends State<_WebProfilesManagerDialog> {
  List<WebProfile> _profiles = const [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await WebBackend.listProfiles();
      if (!mounted) return;
      setState(() {
        _profiles = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
        _loading = false;
      });
    }
  }

  Future<void> _openEditor({WebProfile? existing}) async {
    final active = WebBackend.activeProfile;
    final saved = await showDialog<bool>(
      context: context,
      builder: (_) => _EditProfileDialog(
        existing: existing,
        canEditAdmin: active?.isAdmin == true,
      ),
    );
    if (saved == true && mounted) {
      await _refresh();
    }
  }

  Future<void> _deleteProfile(WebProfile profile) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('Delete ${profile.name}?'),
        content: Text(
          'This permanently deletes this profile and all of its settings, platform logins, and playlists on this server.'.i18n,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('Cancel'.i18n),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('Delete'.i18n),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await WebBackend.deleteProfile(profile.id);
      if (!mounted) return;
      if (profile.id == WebBackend.activeProfile?.id) {
        WebBackend.reloadApp();
      } else {
        await _refresh();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
    }
  }

  @override
  Widget build(BuildContext context) {
    final active = WebBackend.activeProfile;
    final isAdmin = active?.isAdmin == true;
    final colorScheme = Theme.of(context).colorScheme;

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460, maxHeight: 580),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text(
                    'Profiles'.i18n,
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const Spacer(),
                  if (isAdmin)
                    FilledButton.tonalIcon(
                      onPressed: () => _openEditor(),
                      icon: const Icon(Icons.add_rounded, size: 18),
                      label: Text('Add'.i18n),
                    ),
                  const SizedBox(width: 4),
                  IconButton(
                    icon: const Icon(Icons.close_rounded),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: TextStyle(color: colorScheme.error, fontSize: 13),
                ),
              ],
              const SizedBox(height: 12),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.all(24),
                  child: Center(child: CircularProgressIndicator()),
                )
              else
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: _profiles.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 6),
                    itemBuilder: (_, index) {
                      final p = _profiles[index];
                      final isSelf = p.id == active?.id;
                      final canEdit = isAdmin || isSelf;
                      final bg = parseProfileColor(p.avatarColor);
                      final fg = bg.computeLuminance() > 0.5
                          ? const Color(0xFF1C1B1F)
                          : Colors.white;
                      return ListTile(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 2,
                        ),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        tileColor: isSelf
                            ? colorScheme.primaryContainer.withValues(
                                alpha: 0.3,
                              )
                            : null,
                        leading: Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: bg,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          alignment: Alignment.center,
                          child: Text(
                            _profileInitials(p.name),
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              color: fg,
                            ),
                          ),
                        ),
                        title: Row(
                          children: [
                            Flexible(
                              child: Text(
                                p.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            if (p.isAdmin) ...[
                              const SizedBox(width: 6),
                              Text(
                                'Admin'.i18n,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: colorScheme.primary,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ],
                        ),
                        subtitle: Text(
                          [
                            if (isSelf) 'Active',
                            if (p.isOidc) 'SSO',
                            if (p.lockType == 'pin')
                              'PIN locked'
                            else if (p.lockType == 'password')
                              'Password locked'
                            else if (!p.isOidc)
                              'Unlocked',
                          ].join(' • '),
                          style: const TextStyle(fontSize: 12),
                        ),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (canEdit)
                              IconButton(
                                icon: const Icon(Icons.edit_outlined, size: 18),
                                onPressed: () => _openEditor(existing: p),
                              ),
                            if (isAdmin && !isSelf)
                              IconButton(
                                icon: Icon(
                                  Icons.delete_outline_rounded,
                                  size: 18,
                                  color: colorScheme.error,
                                ),
                                onPressed: () => _deleteProfile(p),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.of(context).pop();
                      WebBackend.logoutProfile(reloadPage: true);
                    },
                    icon: const Icon(Icons.switch_account_rounded, size: 18),
                    label: Text('Switch profile'.i18n),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _EditProfileDialog extends StatefulWidget {
  final WebProfile? existing;
  final bool canEditAdmin;

  const _EditProfileDialog({this.existing, required this.canEditAdmin});

  @override
  State<_EditProfileDialog> createState() => _EditProfileDialogState();
}

class _EditProfileDialogState extends State<_EditProfileDialog> {
  late final TextEditingController _nameCtrl;
  final TextEditingController _secretCtrl = TextEditingController();
  late String _color;
  late String _lockType;
  late bool _isAdmin;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    _nameCtrl = TextEditingController(text: e?.name ?? '');
    _color = e?.avatarColor ?? _kProfilePalette.first;
    _lockType = e?.lockType ?? 'none';
    _isAdmin = e?.isAdmin ?? false;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _secretCtrl.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = 'Profile name is required.');
      return;
    }
    final isNew = widget.existing == null;
    if (_lockType != 'none' &&
        _secretCtrl.text.trim().isEmpty &&
        (isNew || widget.existing!.lockType == 'none')) {
      setState(
        () => _error = _lockType == 'pin'
            ? 'Please enter a PIN.'
            : 'Please enter a password.',
      );
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      if (isNew) {
        await WebBackend.createProfile(
          name: name,
          avatarColor: _color,
          lockType: _lockType,
          secret: _lockType == 'none' ? null : _secretCtrl.text.trim(),
          isAdmin: _isAdmin,
        );
      } else {
        await WebBackend.updateProfile(
          widget.existing!.id,
          name: name,
          avatarColor: _color,
          lockType: _lockType,
          secret: _secretCtrl.text.trim().isEmpty
              ? null
              : _secretCtrl.text.trim(),
          isAdmin: widget.canEditAdmin ? _isAdmin : null,
        );
      }
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final isNew = widget.existing == null;
    final colorScheme = Theme.of(context).colorScheme;

    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                isNew ? 'Add profile' : 'Edit profile',
                style: Theme.of(
                  context,
                ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 10,
                runSpacing: 10,
                children: _kProfilePalette.map((hex) {
                  final c = parseProfileColor(hex);
                  final selected = hex == _color;
                  return InkWell(
                    borderRadius: BorderRadius.circular(999),
                    onTap: () => setState(() => _color = hex),
                    child: Container(
                      width: 28,
                      height: 28,
                      decoration: BoxDecoration(
                        color: c,
                        shape: BoxShape.circle,
                        border: selected
                            ? Border.all(color: Colors.white, width: 2.5)
                            : null,
                      ),
                    ),
                  );
                }).toList(),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _nameCtrl,
                autofocus: isNew,
                decoration: InputDecoration(
                  labelText: 'Profile name'.i18n,
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<String>(
                  segments: [
                    ButtonSegment(value: 'none', label: Text('No lock'.i18n)),
                    ButtonSegment(value: 'pin', label: Text('PIN'.i18n)),
                    ButtonSegment(value: 'password', label: Text('Password'.i18n)),
                  ],
                  selected: {_lockType},
                  onSelectionChanged: (s) {
                    setState(() {
                      _lockType = s.first;
                      _secretCtrl.clear();
                    });
                  },
                ),
              ),
              if (_lockType != 'none') ...[
                const SizedBox(height: 14),
                TextField(
                  controller: _secretCtrl,
                  obscureText: true,
                  keyboardType: _lockType == 'pin'
                      ? TextInputType.number
                      : TextInputType.visiblePassword,
                  inputFormatters: _lockType == 'pin'
                      ? [FilteringTextInputFormatter.digitsOnly]
                      : null,
                  decoration: InputDecoration(
                    labelText: isNew || widget.existing?.lockType == 'none'
                        ? (_lockType == 'pin' ? 'PIN' : 'Password')
                        : (_lockType == 'pin'
                              ? 'New PIN (leave blank to keep)'
                              : 'New password (leave blank to keep)'),
                    border: const OutlineInputBorder(),
                  ),
                ),
              ],
              if (widget.canEditAdmin) ...[
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('Admin privileges'.i18n),
                  value: _isAdmin,
                  onChanged: (v) => setState(() => _isAdmin = v),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: TextStyle(color: colorScheme.error, fontSize: 13),
                ),
              ],
              const SizedBox(height: 20),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _saving
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: Text('Cancel'.i18n),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _saving ? null : _save,
                    child: _saving
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text('Save'.i18n),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
