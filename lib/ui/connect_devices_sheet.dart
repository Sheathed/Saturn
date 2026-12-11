import 'package:material_ui/material_ui.dart';

import '../service/saturn_connect_service.dart';
import 'elements.dart';

/// Self-hiding Saturn Connect output device switcher button.
/// Renders nothing ([SizedBox.shrink]) whenever the user is not signed in to
/// Saturn Connect, keeping the UI completely clean for users who don't use it.
class ConnectDevicesButton extends StatelessWidget {
  final double iconSize;
  final EdgeInsetsGeometry? padding;

  const ConnectDevicesButton({
    super.key,
    this.iconSize = 21,
    this.padding,
  });

  @override
  Widget build(BuildContext context) {
    final connect = SaturnConnectService.instance;
    return ListenableBuilder(
      listenable: connect,
      builder: (context, _) {
        if (!connect.isSignedIn) return const SizedBox.shrink();

        final cs = Theme.of(context).colorScheme;
        final isRemoteActive = connect.isPlayingOnAnotherDevice;
        final activeName = connect.activeDevice?.name;

        return IconButton(
          tooltip: isRemoteActive && activeName != null
              ? 'Playing on $activeName (Saturn Connect)'
              : 'Output Devices',
          visualDensity: VisualDensity.compact,
          padding: padding ?? EdgeInsets.zero,
          icon: Icon(
            isRemoteActive ? Icons.speaker_group_rounded : Icons.devices_rounded,
            size: iconSize,
            color: connect.isConnected
                ? (isRemoteActive ? cs.primary : null)
                : cs.onSurfaceVariant.withValues(alpha: 0.5),
          ),
          onPressed: () => showConnectDevicesSheet(context),
        );
      },
    );
  }
}

Future<void> showConnectDevicesSheet(BuildContext context) {
  final connect = SaturnConnectService.instance;
  connect.refreshDevices();
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: const BoxConstraints(maxWidth: 460),
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
    ),
    builder: (sheetContext) => const _ConnectDevicesSheetContent(),
  );
}

class _ConnectDevicesSheetContent extends StatelessWidget {
  const _ConnectDevicesSheetContent();

  IconData _platformIcon(String platform) => switch (platform) {
    'android' || 'ios' => Icons.smartphone_rounded,
    'web' || 'controller' => Icons.public_rounded,
    _ => Icons.computer_rounded,
  };

  String _platformLabel(String platform) => switch (platform.toLowerCase()) {
    'android' => 'Android',
    'ios' => 'iOS',
    'linux' => 'Linux',
    'windows' => 'Windows',
    'macos' => 'macOS',
    'web' => 'Web',
    'controller' => 'Controller',
    _ => platform,
  };

  @override
  Widget build(BuildContext context) {
    final connect = SaturnConnectService.instance;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.72;

    return ListenableBuilder(
      listenable: connect,
      builder: (context, _) {
        final onlineDevices = connect.onlineAudioDevices;

        return ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxHeight),
          child: SafeArea(
            top: false,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 12, 8),
                  child: Row(
                    children: [
                      Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: cs.primary.withValues(alpha: 0.14),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          Icons.speaker_group_rounded,
                          size: 20,
                          color: cs.primary,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Output Devices',
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Row(
                              children: [
                                Container(
                                  width: 7,
                                  height: 7,
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    color: connect.isConnected
                                        ? Colors.greenAccent
                                        : Colors.amberAccent,
                                  ),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  connect.isConnected
                                      ? 'Saturn Connect · ${connect.clockRttMs}ms'
                                      : 'Reconnecting...',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Refresh devices',
                        icon: const Icon(Icons.refresh_rounded, size: 20),
                        onPressed: () => connect.refreshDevices(),
                      ),
                    ],
                  ),
                ),
                const FreezerDivider(),
                Flexible(
                  child: onlineDevices.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 20,
                            vertical: 28,
                          ),
                          child: Text(
                            'No online Saturn audio devices found.',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        )
                      : ListView.separated(
                          shrinkWrap: true,
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 16),
                          itemCount: onlineDevices.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 6),
                          itemBuilder: (context, index) {
                            final dev = onlineDevices[index];
                            final isThis = dev.id == connect.deviceId;
                            final subtitle = dev.isActive
                                ? '${_platformLabel(dev.platform)} · Playing here'
                                : '${_platformLabel(dev.platform)} · Tap to switch';

                            return Material(
                              color: dev.isActive
                                  ? cs.primary.withValues(alpha: 0.12)
                                  : Colors.transparent,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(12),
                                side: dev.isActive
                                    ? BorderSide(
                                        color: cs.primary.withValues(
                                          alpha: 0.30,
                                        ),
                                      )
                                    : BorderSide.none,
                              ),
                              clipBehavior: Clip.antiAlias,
                              child: ListTile(
                                dense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 2,
                                ),
                                leading: Icon(
                                  _platformIcon(dev.platform),
                                  color: dev.isActive
                                      ? cs.primary
                                      : cs.onSurfaceVariant,
                                ),
                                title: Text(
                                  isThis
                                      ? '${dev.name} (This device)'
                                      : dev.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: dev.isActive
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                    color: dev.isActive ? cs.primary : null,
                                  ),
                                ),
                                subtitle: Text(
                                  subtitle,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                                trailing: dev.isActive
                                    ? Icon(
                                        Icons.graphic_eq_rounded,
                                        color: cs.primary,
                                        size: 20,
                                      )
                                    : Icon(
                                        Icons.cast_rounded,
                                        color: cs.onSurfaceVariant,
                                        size: 20,
                                      ),
                                onTap: dev.isActive
                                    ? null
                                    : () {
                                        if (isThis) {
                                          connect.claimPlaybackHere(
                                            startPlaying: true,
                                          );
                                        } else {
                                          connect.transferPlaybackTo(
                                            dev.id,
                                            startPlaying: true,
                                          );
                                        }
                                        Navigator.of(context).pop();
                                      },
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
