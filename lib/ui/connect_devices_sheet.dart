import 'package:material_ui/material_ui.dart';

import '../service/club_service.dart';
import '../service/saturn_connect_service.dart';
import '../translations.i18n.dart';
import 'club_screen.dart';
import 'elements.dart';

/// Banner shown when another tab/window using the same device ID took over the
/// Saturn Connect session (WebSocket close code 4000). Auto-reconnect stays
/// paused until the user explicitly taps Reconnect.
class ConnectReplacedBanner extends StatelessWidget {
  final bool includeTopSafeArea;

  const ConnectReplacedBanner({
    super.key,
    this.includeTopSafeArea = false,
  });

  @override
  Widget build(BuildContext context) {
    final connect = SaturnConnectService.instance;
    return ListenableBuilder(
      listenable: connect,
      builder: (context, _) {
        if (!connect.showReplacedBanner) return const SizedBox.shrink();
        final cs = Theme.of(context).colorScheme;
        final banner = Material(
          color: cs.secondaryContainer,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              children: [
                Icon(
                  Icons.devices_rounded,
                  size: 18,
                  color: cs.onSecondaryContainer,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Saturn Connect was opened in another tab or window. Auto-reconnect is paused.'
                        .i18n,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: cs.onSecondaryContainer,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                TextButton(
                  onPressed: connect.reconnect,
                  style: TextButton.styleFrom(
                    foregroundColor: cs.onSecondaryContainer,
                    visualDensity: VisualDensity.compact,
                  ),
                  child: Text('Reconnect'.i18n),
                ),
                IconButton(
                  tooltip: 'Dismiss'.i18n,
                  visualDensity: VisualDensity.compact,
                  iconSize: 18,
                  color: cs.onSecondaryContainer,
                  icon: const Icon(Icons.close),
                  onPressed: connect.dismissReplacedBanner,
                ),
              ],
            ),
          ),
        );
        if (!includeTopSafeArea) return banner;
        return SafeArea(bottom: false, child: banner);
      },
    );
  }
}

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
        final isRemoteActive = connect.isRemoteOutputSelected;

        return IconButton(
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
    isScrollControlled: true,
    builder: (sheetContext) => const _ConnectDevicesSheetContent(),
  );
}

class _ConnectDevicesSheetContent extends StatelessWidget {
  const _ConnectDevicesSheetContent();

  IconData _platformIcon(String platform) => switch (platform) {
    'android' || 'ios' => Icons.smartphone,
    'web' || 'controller' => Icons.public,
    _ => Icons.computer,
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
    final primaryColor = theme.primaryColor;

    return ListenableBuilder(
      listenable: connect,
      builder: (context, _) {
        final onlineDevices = connect.onlineAudioDevices;
        final maxHeight =
            MediaQuery.of(context).orientation == Orientation.landscape
                ? 240.0
                : 360.0;

        return SafeArea(
          top: false,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: maxHeight),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ListTile(
                    leading: const Icon(Icons.speaker_group),
                    title: Text('Output Devices'.i18n),
                    subtitle: Text(
                      connect.isConnected
                          ? '${'Saturn Connect'.i18n} · ${connect.clockRttMs}ms'
                          : connect.isReplacedByNewerConnection
                          ? 'Paused · Opened in another tab or window'.i18n
                          : 'Reconnecting...'.i18n,
                    ),
                    trailing: connect.isReplacedByNewerConnection
                        ? FilledButton.tonal(
                            onPressed: connect.reconnect,
                            child: Text('Reconnect'.i18n),
                          )
                        : IconButton(
                            tooltip: 'Refresh devices'.i18n,
                            icon: const Icon(Icons.refresh),
                            onPressed: () => connect.refreshDevices(),
                          ),
                  ),
                  const FreezerDivider(),
                  if (onlineDevices.isEmpty)
                    ListTile(
                      leading: const Icon(Icons.devices_other),
                      title: Text('No online Saturn devices found'.i18n),
                    )
                  else
                    for (final dev in onlineDevices)
                      Builder(
                        builder: (context) {
                          final isThis = dev.id == connect.deviceId;
                          return ListTile(
                            leading: Icon(
                              _platformIcon(dev.platform),
                              color: dev.isActive ? primaryColor : null,
                            ),
                            title: Text(
                              isThis
                                  ? '${dev.name} (${'This device'.i18n})'
                                  : dev.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: dev.isActive
                                  ? TextStyle(
                                      color: primaryColor,
                                      fontWeight: FontWeight.w600,
                                    )
                                  : null,
                            ),
                            subtitle: Text(
                              dev.isActive
                                  ? '${_platformLabel(dev.platform)} · ${'Active'.i18n}'
                                  : _platformLabel(dev.platform),
                            ),
                            trailing: dev.isActive
                                ? Icon(Icons.volume_up, color: primaryColor)
                                : null,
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
                          );
                        },
                      ),
                  const FreezerDivider(),
                  ListenableBuilder(
                    listenable: ClubService.instance,
                    builder: (context, _) {
                      final club = ClubService.instance;
                      return ListTile(
                        leading: Icon(
                          Icons.groups_rounded,
                          color: club.isInClub ? primaryColor : null,
                        ),
                        title: Text(
                          club.isInClub
                              ? (club.clubName ?? 'Listen Together')
                              : 'Listen Together',
                          style: club.isInClub
                              ? TextStyle(
                                  color: primaryColor,
                                  fontWeight: FontWeight.w600,
                                )
                              : null,
                        ),
                        subtitle: Text(
                          club.isInClub
                              ? '${club.members.length} listening • ${club.clubCode}'
                              : 'Host or join a synced listening club',
                        ),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: () {
                          final nav = Navigator.of(context);
                          nav.pop();
                          openClubScreen(nav.context);
                        },
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}
