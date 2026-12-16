import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../translations.i18n.dart';
import '../../ui/cached_image.dart';
import 'deezer_api.dart';
import 'deezer_platform.dart';

String? _profileSubtitle(DeezerFamilyProfile profile) {
  if (profile.isKid) return 'Kids'.i18n;
  if (profile.isAdmin) return 'Admin'.i18n;
  if (profile.caption.isNotEmpty) return profile.caption;
  return null;
}

class _DeezerProfileAvatar extends StatelessWidget {
  final DeezerFamilyProfile profile;
  final double size;

  const _DeezerProfileAvatar({required this.profile, this.size = 36});

  @override
  Widget build(BuildContext context) {
    final avatarUrl = profile.avatarUrl;
    if (avatarUrl != null && avatarUrl.isNotEmpty) {
      return ClipOval(
        child: SizedBox(
          width: size,
          height: size,
          child: CachedImage(
            url: avatarUrl,
            width: size,
            height: size,
            fit: BoxFit.cover,
          ),
        ),
      );
    }

    final trimmed = profile.name.trim();
    final initial = trimmed.isNotEmpty ? trimmed[0].toUpperCase() : '?';
    return CircleAvatar(
      radius: size / 2,
      backgroundColor: Theme.of(
        context,
      ).colorScheme.primary.withValues(alpha: 0.16),
      child: Text(
        initial,
        style: TextStyle(
          fontSize: size * 0.44,
          fontWeight: FontWeight.w600,
          color: Theme.of(context).colorScheme.primary,
        ),
      ),
    );
  }
}

/// Prompts the user to choose a Deezer Family profile when multiple switchable
/// profiles exist on the signed-in account.
///
/// Returns the selected [DeezerFamilyProfile], or `null` if the user chose to
/// keep the currently active profile.
Future<DeezerFamilyProfile?> showDeezerFamilyProfilePickerDialog(
  BuildContext context, {
  required List<DeezerFamilyProfile> profiles,
  String? currentUserId,
}) {
  return showDialog<DeezerFamilyProfile>(
    context: context,
    barrierDismissible: true,
    builder: (dialogContext) {
      return AlertDialog(
        title: Text('Choose Deezer profile'.i18n),
        content: SizedBox(
          width: 360,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Select which Deezer Family profile to use.'.i18n,
                  style: Theme.of(dialogContext).textTheme.bodyMedium,
                ),
                const SizedBox(height: 12),
                ...profiles.map((profile) {
                  final isCurrent =
                      currentUserId != null && profile.id == currentUserId;
                  final subtitle = _profileSubtitle(profile);
                  return ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
                    leading: _DeezerProfileAvatar(profile: profile, size: 40),
                    title: Text(
                      profile.name,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: isCurrent
                            ? FontWeight.w600
                            : FontWeight.normal,
                      ),
                    ),
                    subtitle: subtitle != null ? Text(subtitle) : null,
                    trailing: isCurrent
                        ? Icon(
                            Icons.check,
                            color: Theme.of(dialogContext).colorScheme.primary,
                          )
                        : null,
                    onTap: () => Navigator.of(dialogContext).pop(profile),
                  );
                }),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(null),
            child: Text('Continue'.i18n),
          ),
        ],
      );
    },
  );
}

/// Settings tile showing a dropdown to switch between Deezer Family profiles.
///
/// Renders nothing when the account does not have at least two switchable
/// family profiles.
class DeezerFamilyProfileSettingsTile extends StatefulWidget {
  const DeezerFamilyProfileSettingsTile({super.key});

  @override
  State<DeezerFamilyProfileSettingsTile> createState() =>
      _DeezerFamilyProfileSettingsTileState();
}

class _DeezerFamilyProfileSettingsTileState
    extends State<DeezerFamilyProfileSettingsTile> {
  List<DeezerFamilyProfile> _profiles = const [];
  bool _switching = false;

  @override
  void initState() {
    super.initState();
    final cached = DeezerPlatform.instance.cachedFamilyProfiles;
    if (cached != null) {
      _profiles = cached;
    }
    unawaited(_loadProfiles());
  }

  Future<void> _loadProfiles() async {
    final profiles = await DeezerPlatform.instance.getFamilyProfiles(
      forceRefresh: true,
    );
    if (!mounted) return;
    setState(() {
      _profiles = profiles;
    });
  }

  Future<void> _onSelectProfile(String? profileId) async {
    if (profileId == null || _switching) return;
    final currentId = DeezerPlatform.instance.currentUserId;
    if (profileId == currentId) return;

    final selected = _profiles.where((p) => p.id == profileId).firstOrNull;
    setState(() => _switching = true);
    final success = await DeezerPlatform.instance.switchFamilyProfile(
      profileId,
    );
    if (!mounted) return;
    setState(() {
      _switching = false;
      _profiles = DeezerPlatform.instance.cachedFamilyProfiles ?? _profiles;
    });

    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger != null) {
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            success
                ? '${'Switched Deezer profile to'.i18n} ${selected?.name ?? profileId}'
                : 'Failed to switch Deezer profile'.i18n,
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_profiles.length < 2) {
      return const SizedBox.shrink();
    }

    final currentId = DeezerPlatform.instance.currentUserId;
    final selectedId = _profiles.any((p) => p.id == currentId)
        ? currentId
        : _profiles.first.id;

    return ListTile(
      leading: const Icon(Icons.switch_account),
      title: Text('Family profile'.i18n),
      subtitle: Text('Switch between Deezer Family profiles'.i18n),
      trailing: _switching
          ? const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : DropdownButton<String>(
              value: selectedId,
              underline: const SizedBox.shrink(),
              items: _profiles.map((profile) {
                final badge = _profileSubtitle(profile);
                return DropdownMenuItem<String>(
                  value: profile.id,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      _DeezerProfileAvatar(profile: profile, size: 24),
                      const SizedBox(width: 8),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 160),
                        child: Text(
                          badge != null
                              ? '${profile.name} ($badge)'
                              : profile.name,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                );
              }).toList(),
              onChanged: _onSelectProfile,
            ),
    );
  }
}
