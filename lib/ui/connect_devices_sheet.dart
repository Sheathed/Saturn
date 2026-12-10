import 'package:material_ui/material_ui.dart';

import '../service/saturn_connect_service.dart';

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
              : 'Saturn Connect Devices',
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

  @override
  Widget build(BuildContext context) {
    final connect = SaturnConnectService.instance;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    return ListenableBuilder(
      listenable: connect,
      builder: (context, _) {
        final onlineDevices = connect.onlineAudioDevices;
        final active = connect.activeDevice;
        final pb = connect.remotePlayback;
        final remoteTrackTitle = pb.currentTrack?['title']?.toString();
        final remoteTrackArtist = pb.currentTrack?['artist']?.toString();

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.hub_rounded, color: cs.primary),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Saturn Connect',
                            style: theme.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            connect.isConnected
                                ? 'Live · RTT ${connect.clockRttMs}ms'
                                : 'Reconnecting...',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    IconButton(
                      tooltip: 'Refresh devices',
                      icon: const Icon(Icons.refresh_rounded),
                      onPressed: () => connect.refreshDevices(),
                    ),
                  ],
                ),

                if (connect.isPlayingOnAnotherDevice && active != null) ...[
                  const SizedBox(height: 12),
                  Card(
                    color: cs.primaryContainer.withValues(alpha: 0.45),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            _platformIcon(active.platform),
                            color: cs.primary,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  remoteTrackTitle ?? 'Playing on ${active.name}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodyMedium?.copyWith(
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                Text(
                                  remoteTrackArtist?.isNotEmpty == true
                                      ? '$remoteTrackArtist · ${active.name}'
                                      : active.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          IconButton(
                            tooltip: 'Previous',
                            icon: const Icon(Icons.skip_previous_rounded),
                            onPressed: () =>
                                connect.sendRemoteCommand({'kind': 'previous'}),
                          ),
                          IconButton(
                            tooltip: pb.playing ? 'Pause' : 'Play',
                            icon: Icon(
                              pb.playing
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                            ),
                            onPressed: () => connect.sendRemoteCommand(
                              {'kind': 'toggle_play_pause'},
                            ),
                          ),
                          IconButton(
                            tooltip: 'Next',
                            icon: const Icon(Icons.skip_next_rounded),
                            onPressed: () =>
                                connect.sendRemoteCommand({'kind': 'next'}),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],

                const SizedBox(height: 14),
                Text(
                  'Output Devices',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),

                if (onlineDevices.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    child: Center(
                      child: Text(
                        'No online Saturn audio devices found.',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  )
                else
                  ...onlineDevices.map((dev) {
                    final isThis = dev.id == connect.deviceId;
                    return ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      leading: Icon(
                        _platformIcon(dev.platform),
                        color: dev.isActive ? cs.primary : null,
                      ),
                      title: Text(
                        isThis ? '${dev.name} (This device)' : dev.name,
                        style: TextStyle(
                          fontWeight:
                              dev.isActive ? FontWeight.w600 : FontWeight.normal,
                          color: dev.isActive ? cs.primary : null,
                        ),
                      ),
                      subtitle: Text(
                        dev.isActive
                            ? '${dev.platform} · Active output'
                            : '${dev.platform} · Tap to play here',
                      ),
                      trailing: dev.isActive
                          ? Icon(Icons.graphic_eq_rounded, color: cs.primary)
                          : const Icon(Icons.cast_rounded),
                      onTap: dev.isActive
                          ? null
                          : () {
                              if (isThis) {
                                connect.claimPlaybackHere(startPlaying: true);
                              } else {
                                connect.transferPlaybackTo(
                                  dev.id,
                                  startPlaying: true,
                                );
                              }
                              Navigator.of(context).pop();
                            },
                    );
                  }),
              ],
            ),
          ),
        );
      },
    );
  }
}
