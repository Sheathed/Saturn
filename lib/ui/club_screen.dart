import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../api/definitions.dart';
import '../api/download.dart';
import '../platform/music_platform.dart';
import '../platform/platform_registry.dart';
import '../service/club_service.dart';
import '../service/saturn_connect_service.dart';
import '../settings.dart';
import '../translations.i18n.dart';
import 'cached_image.dart';
import 'elements.dart';
import 'tiles.dart';
import 'toast.dart';

/// Opens the Listen Together / Clubs screen, optionally pre-populated with an
/// incoming invite target (from a deep link, pasted URL, or Discord invite) or
/// focused directly on the Host / Create Club section.
Future<void> openClubScreen(
  BuildContext context, {
  ClubInviteTarget? initialInvite,
  bool focusCreate = false,
}) async {
  if (initialInvite != null && initialInvite.code.isNotEmpty) {
    final srv = initialInvite.serverUrl;
    final query = (srv != null && srv.isNotEmpty)
        ? '?server=${Uri.encodeComponent(srv)}'
        : '';
    GoRouter.of(context).go('/club/${initialInvite.code}$query');
  } else if (focusCreate) {
    GoRouter.of(context).go('/club?create=1');
  } else {
    GoRouter.of(context).go('/club');
  }
}

class ClubScreen extends StatefulWidget {
  final ClubInviteTarget? initialInvite;
  final bool focusCreate;
  final bool focusJoin;
  final String? createNonce;
  final String? joinNonce;

  const ClubScreen({
    super.key,
    this.initialInvite,
    this.focusCreate = false,
    this.focusJoin = false,
    this.createNonce,
    this.joinNonce,
  });

  @override
  State<ClubScreen> createState() => _ClubScreenState();
}

class _ClubScreenState extends State<ClubScreen>
    with SingleTickerProviderStateMixin {
  final ClubService _club = ClubService.instance;
  late final TabController _tabController;

  // Profile state
  late final TextEditingController _displayNameCtrl;
  Map<String, String> _platformAvatars = const {};
  String? _selectedAvatarUrl;

  // Create club state
  final TextEditingController _clubNameCtrl = TextEditingController();
  final TextEditingController _createPasswordCtrl = TextEditingController();
  final FocusNode _clubNameFocusNode = FocusNode();
  final Set<String> _selectedPlatforms = {};
  List<MusicPlatform> _eligibleHostPlatforms = const [];
  bool _allowGuests = true;
  bool _allowSongRequests = true;
  bool _sharedPlayback = false;
  ClubInvitePermission _invitePermission = ClubInvitePermission.everyone;
  bool _isPublic = true;
  bool _includePasswordInDiscordInvite = false;
  bool _obscureCreatePassword = true;
  bool _unlimitedMembers = true;
  int _maxMembers = 8;
  bool _serverSupportsClubs = false;
  bool _checkingServer = true;
  List<ClubSummary> _publicClubs = const [];
  bool _loadingPublicClubs = false;
  bool _initialScanDone = false;
  Timer? _lobbyRefreshTimer;

  // Join club state
  final TextEditingController _joinInputCtrl = TextEditingController();
  final TextEditingController _joinPasswordCtrl = TextEditingController();
  bool _obscureJoinPassword = true;
  ClubSummary? _joinPreview;
  String? _joinPreviewServer;
  List<String> _joinMissingPlatforms = const [];
  bool _loadingPreview = false;
  bool _busy = false;
  bool _joinDialogOpen = false;
  String? _error;

  // Chat state
  final TextEditingController _chatCtrl = TextEditingController();
  final ScrollController _chatScrollCtrl = ScrollController();
  bool _chatAutoScroll = true;
  int _lastChatCount = 0;
  final Set<String> _expandedRequestGroups = <String>{};

  @override
  void initState() {
    super.initState();
    _serverSupportsClubs = _club.ownServerSupportsClubs;
    _publicClubs = _club.cachedPublicClubs;
    _checkingServer = !_serverSupportsClubs;
    // Pre-seed guest-streaming platforms AND platforms with saved credentials
    // synchronously so tapping Host right away never sees an empty platform
    // list or waits for slow mobile login checks.
    final initialEligible = PlatformRegistry.instance.allPlatforms.where((p) {
      if (p.capabilities.supportsGuestStreaming) return true;
      final cfg = settings.platformConfigs[p.platformId];
      return cfg is Map &&
          cfg.values.any((v) => v != null && v != false && v != '');
    }).toList();
    _eligibleHostPlatforms = initialEligible;
    for (final p in initialEligible) {
      _selectedPlatforms.add(p.platformId);
    }
    _tabController = TabController(length: 3, vsync: this);
    final defaultName =
        settings.clubDisplayName?.trim().isNotEmpty == true
            ? settings.clubDisplayName!.trim()
            : (settings.connectUsername?.trim().isNotEmpty == true
                ? settings.connectUsername!.trim()
                : 'Listener');
    _displayNameCtrl = TextEditingController(text: defaultName);
    _selectedAvatarUrl = settings.clubAvatarUrl;

    if (widget.initialInvite != null) {
      final inv = widget.initialInvite!;
      _joinInputCtrl.text = inv.serverUrl != null
          ? '${inv.serverUrl}/club/${inv.code}'
          : inv.code;
      if (inv.password != null && inv.password!.isNotEmpty) {
        _joinPasswordCtrl.text = inv.password!;
      }
    }

    _club.addListener(_onClubChanged);
    SaturnConnectService.instance.addListener(_onClubChanged);
    _chatScrollCtrl.addListener(_onChatScroll);
    _lastChatCount = _club.chat.length;
    if (_club.isInClub && _lastChatCount > 0) {
      _scrollChatToBottom(animate: false);
    }
    _initLobbyData();
    _lobbyRefreshTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (!mounted || _club.isInClub || _loadingPublicClubs) return;
      unawaited(_refreshPublicClubs(silent: true));
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _consumePendingInviteIfAny();
    });
  }

  @override
  void didUpdateWidget(covariant ClubScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    final triggerCreate =
        widget.focusCreate &&
        (!oldWidget.focusCreate ||
            widget.createNonce != oldWidget.createNonce);
    if (triggerCreate && !_club.isInClub) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_club.isInClub) _showHostDialog();
      });
    }

    final inv = widget.initialInvite;
    final inviteChanged =
        inv != null &&
        (oldWidget.initialInvite?.code != inv.code ||
            oldWidget.initialInvite?.serverUrl != inv.serverUrl ||
            oldWidget.initialInvite?.password != inv.password ||
            oldWidget.joinNonce != widget.joinNonce);
    if (inviteChanged) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          // Prefer pendingInvite if already queued so we don't trigger twice.
          final queued = _club.takePendingInvite() ?? inv;
          unawaited(_handleIncomingInvite(queued));
        }
      });
    }
  }

  void _consumePendingInviteIfAny() {
    final pending = _club.takePendingInvite();
    if (pending != null) {
      unawaited(_handleIncomingInvite(pending));
    }
  }

  Future<void> _handleIncomingInvite(ClubInviteTarget inv) async {
    if (!mounted) return;
    final alreadyInThisClub =
        _club.isInClub &&
        _club.clubCode?.toUpperCase() == inv.code.toUpperCase();
    if (alreadyInThisClub) return;

    _joinInputCtrl.text = inv.serverUrl != null
        ? '${inv.serverUrl}/club/${inv.code}'
        : inv.code;
    _joinPasswordCtrl.text = inv.password ?? '';

    final server = inv.serverUrl ?? _club.effectiveClubsServerUrl;
    if (server != null && server.isNotEmpty) {
      if (!await _confirmExternalServer(server)) return;
    }
    if (!mounted) return;
    await _previewJoin();
    if (!mounted) return;
    if (!_joinDialogOpen) {
      _showJoinDialog();
    }
  }

  @override
  void dispose() {
    _lobbyRefreshTimer?.cancel();
    _lobbyRefreshTimer = null;
    _club.removeListener(_onClubChanged);
    SaturnConnectService.instance.removeListener(_onClubChanged);
    _tabController.dispose();
    _displayNameCtrl.dispose();
    _clubNameCtrl.dispose();
    _createPasswordCtrl.dispose();
    _clubNameFocusNode.dispose();
    _joinInputCtrl.dispose();
    _joinPasswordCtrl.dispose();
    _chatCtrl.dispose();
    _chatScrollCtrl.removeListener(_onChatScroll);
    _chatScrollCtrl.dispose();
    super.dispose();
  }

  void _onChatScroll() {
    if (!_chatScrollCtrl.hasClients) return;
    final pos = _chatScrollCtrl.position;
    final atBottom = (pos.maxScrollExtent - pos.pixels) <= 40.0;
    if (atBottom != _chatAutoScroll) {
      setState(() => _chatAutoScroll = atBottom);
    }
  }

  void _scrollChatToBottom({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_chatScrollCtrl.hasClients) return;
      final target = _chatScrollCtrl.position.maxScrollExtent;
      if (animate) {
        _chatScrollCtrl.animateTo(
          target,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      } else {
        _chatScrollCtrl.jumpTo(target);
      }
    });
  }

  void _onClubChanged() {
    if (!mounted) return;
    final count = _club.chat.length;
    if (count != _lastChatCount) {
      final wasEmpty = _lastChatCount == 0;
      _lastChatCount = count;
      if (_chatAutoScroll && count > 0) {
        _scrollChatToBottom(animate: !wasEmpty);
      }
    }
    setState(() {});
    if (_club.pendingInvite != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _consumePendingInviteIfAny();
      });
    }
  }

  Future<void> _initLobbyData() async {
    final connect = SaturnConnectService.instance;
    final clubsServer = _club.effectiveClubsServerUrl;
    final hasCustomClubServer =
        (settings.clubServerUrl?.trim().isNotEmpty ?? false);
    final canQueryServer =
        clubsServer != null && (hasCustomClubServer || connect.isSignedIn);

    // Single non-blocking HTTP round-trip (`GET /api/clubs`) simultaneously
    // confirms server Clubs support AND fetches the live public clubs list.
    if (canQueryServer) {
      unawaited(_refreshPublicClubs());
    } else if (mounted) {
      setState(() {
        _serverSupportsClubs = false;
        _checkingServer = false;
        _initialScanDone = true;
      });
    }

    // Load cached platform avatars & login status in the background AFTER
    // the Clubs server check so mobile platform APIs never contend with
    // Clubs discovery.
    unawaited(
      ClubService.collectPlatformAvatars().then((avatars) {
        if (!mounted) return;
        setState(() {
          _platformAvatars = avatars;
          if (_selectedAvatarUrl == null && avatars.isNotEmpty) {
            _selectedAvatarUrl = avatars.values.first;
          }
        });
      }).catchError((_) {}),
    );

    if (!mounted || _club.isInClub) return;
    final serverEnabled = _serverSupportsClubs;
    if (widget.initialInvite != null && !_joinDialogOpen) {
      final pending = _club.takePendingInvite();
      if (pending != null) {
        await _handleIncomingInvite(pending);
      } else if (_joinPreview == null) {
        await _handleIncomingInvite(widget.initialInvite!);
      }
    } else if (widget.focusJoin) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_club.isInClub) _showJoinDialog();
      });
    } else if (widget.focusCreate && serverEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_club.isInClub) _showHostDialog();
      });
    }
  }

  Future<void> _refreshPublicClubs({bool silent = false}) async {
    final server = _club.effectiveClubsServerUrl;
    if (server == null || server.isEmpty) return;
    if (!silent && mounted) setState(() => _loadingPublicClubs = true);
    try {
      final res = await _club.fetchPublicClubsWithStatus(server);
      if (!mounted) return;
      setState(() {
        _publicClubs = res.clubs;
        if (res.clubsEnabled != null) {
          _serverSupportsClubs = res.clubsEnabled!;
        }
        _checkingServer = false;
        _loadingPublicClubs = false;
        _initialScanDone = true;
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _checkingServer = false;
          _loadingPublicClubs = false;
          _initialScanDone = true;
        });
      }
    }
  }

  final Set<String> _confirmedExternalServers = <String>{};

  Future<bool> _confirmExternalServer(String serverUrl) async {
    final normalized = serverUrl
        .trim()
        .replaceAll(RegExp(r'/+$'), '')
        .toLowerCase();
    if (!_isExternalServer(serverUrl) ||
        _confirmedExternalServers.contains(normalized)) {
      return true;
    }
    if (!mounted) return false;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
          ),
          icon: Icon(
            Icons.warning_amber_rounded,
            size: 32,
            color: cs.tertiary,
          ),
          title: Text('External Connect Server'.i18n),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 380),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'This club is hosted on a Connect server that is not your configured server:'.i18n,
                  style: TextStyle(fontSize: 13.5, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerHighest.withValues(alpha: 0.65),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: cs.outlineVariant.withValues(alpha: 0.5),
                    ),
                  ),
                  child: SelectableText(
                    serverUrl,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: cs.onSurface,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  'Continuing will contact this server to preview and join the club for this session only. Your Connect account and sync settings will not be changed.'.i18n,
                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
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
              child: Text('Continue'.i18n),
            ),
          ],
        );
      },
    );
    if (confirmed == true) {
      _confirmedExternalServers.add(normalized);
      return true;
    }
    return false;
  }

  Future<bool> _previewJoin() async {
    final target = ClubInviteTarget.parse(_joinInputCtrl.text);
    if (target == null) {
      setState(() => _error = 'Enter a valid club code or invite link.');
      return false;
    }
    final server = target.serverUrl ?? _club.effectiveClubsServerUrl;
    if (server == null || server.isEmpty) {
      setState(
        () => _error =
            'Paste the full invite link (https://.../club/CODE) or connect to a Saturn Connect server first.',
      );
      return false;
    }
    if (!await _confirmExternalServer(server)) {
      return false;
    }
    if (target.password != null &&
        target.password!.isNotEmpty &&
        _joinPasswordCtrl.text.isEmpty) {
      _joinPasswordCtrl.text = target.password!;
    }
    setState(() {
      _loadingPreview = true;
      _error = null;
      _joinPreview = null;
      _joinMissingPlatforms = const [];
    });
    try {
      final summary = await _club.fetchClubSummary(
        serverUrl: server,
        code: target.code,
      );
      final missing = await ClubService.checkMissingPlatforms(
        summary.allowedPlatforms,
      );
      if (!mounted) return false;
      setState(() {
        _joinPreview = summary;
        _joinPreviewServer = server;
        _joinMissingPlatforms = missing;
        _loadingPreview = false;
      });
      return true;
    } catch (e) {
      if (!mounted) return false;
      setState(() {
        _loadingPreview = false;
        _error = e.toString().replaceFirst('Exception: ', '');
      });
      return false;
    }
  }

  bool _isExternalServer(String? serverUrl) {
    final target = serverUrl
        ?.trim()
        .replaceAll(RegExp(r'/+$'), '')
        .toLowerCase();
    if (target == null || target.isEmpty) return false;
    final trusted = <String>[
      if (settings.connectServerUrl?.trim().isNotEmpty == true)
        settings.connectServerUrl!
            .trim()
            .replaceAll(RegExp(r'/+$'), '')
            .toLowerCase(),
      if (settings.clubServerUrl?.trim().isNotEmpty == true)
        settings.clubServerUrl!
            .trim()
            .replaceAll(RegExp(r'/+$'), '')
            .toLowerCase(),
    ];
    if (trusted.isEmpty) return true;
    return !trusted.contains(target);
  }

  Future<void> _handleJoin() async {
    if (_busy) return;
    final preview = _joinPreview;
    final server = _joinPreviewServer;
    if (preview == null || server == null) {
      await _previewJoin();
      return;
    }
    if (_joinMissingPlatforms.isNotEmpty) return;

    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _club.joinClub(
        serverUrl: server,
        code: preview.code,
        displayName: _displayNameCtrl.text.trim().isEmpty
            ? 'Guest'
            : _displayNameCtrl.text.trim(),
        avatarUrl: _selectedAvatarUrl,
        password: _joinPasswordCtrl.text.trim().isNotEmpty
            ? _joinPasswordCtrl.text.trim()
            : null,
        skipPlatformCheck: true,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _handleCreate() async {
    if (_busy) return;
    if (_selectedPlatforms.isEmpty) {
      setState(() => _error = 'Select at least one platform for the club.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final displayName = _displayNameCtrl.text.trim().isEmpty
          ? 'Host'
          : _displayNameCtrl.text.trim();
      await _club.createAndJoinClub(
        name: _clubNameCtrl.text.trim().isEmpty
            ? "$displayName's Club"
            : _clubNameCtrl.text.trim(),
        allowedPlatforms: _selectedPlatforms.toList(),
        allowGuests: _allowGuests,
        allowSongRequests: _allowSongRequests,
        sharedPlayback: _sharedPlayback,
        invitePermission: _invitePermission,
        isPublic: _isPublic,
        password: _createPasswordCtrl.text.trim().isNotEmpty
            ? _createPasswordCtrl.text.trim()
            : null,
        includePasswordInDiscordInvite: _includePasswordInDiscordInvite,
        maxMembers: _unlimitedMembers ? 0 : _maxMembers,
        displayName: displayName,
        avatarUrl: _selectedAvatarUrl,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString().replaceFirst('Exception: ', '');
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openSongRequestSearch() async {
    final canQueueDirectly = _club.canControlPlayback;
    final selection = await showDialog<_ClubSearchSelection>(
      context: context,
      builder: (_) => _ClubSongSearchDialog(
        allowedPlatforms: _club.allowedPlatforms,
        canQueueDirectly: canQueueDirectly,
      ),
    );
    if (selection == null || selection.tracks.isEmpty) return;
    if (canQueueDirectly) {
      final err = await _club.queueTracksAsDj(
        selection.tracks,
        collectionTitle: selection.collectionTitle,
      );
      if (err != null) {
        Fluttertoast.showToast(msg: err);
      } else {
        final label = selection.collectionTitle != null
            ? 'Queued "${selection.collectionTitle}" (${selection.tracks.length} tracks)'
            : 'Queued "${selection.tracks.first.title}"';
        Fluttertoast.showToast(msg: label);
      }
    } else {
      final err = _club.requestTracks(
        selection.tracks,
        collectionTitle: selection.collectionTitle,
      );
      if (err != null) {
        Fluttertoast.showToast(msg: err);
      } else {
        final label = selection.collectionTitle != null
            ? 'Requested "${selection.collectionTitle}" (${selection.tracks.length} tracks)'
            : 'Requested "${selection.tracks.first.title}"';
        Fluttertoast.showToast(msg: label);
      }
    }
  }

  Future<void> _copyToClipboard(String text, String label) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      Fluttertoast.showToast(msg: '$label copied');
    } catch (_) {
      Fluttertoast.showToast(msg: 'Select and copy the link manually'.i18n);
    }
  }

  Future<void> _showSaveQueueAsPlaylistDialog() async {
    final items = _club.queueItems;
    final refs = <String>[];
    for (final w in items) {
      final id = w['id']?.toString().trim() ?? '';
      if (id.isEmpty) continue;
      final pid = w['platformId']?.toString().trim();
      final effectivePid = (pid != null && pid.isNotEmpty) ? pid : 'deezer';
      refs.add('$effectivePid:$id');
    }
    if (refs.isEmpty) {
      Fluttertoast.showToast(msg: 'Club queue is empty'.i18n);
      return;
    }

    final defaultName = '${_club.clubName?.trim().isNotEmpty == true ? _club.clubName!.trim() : 'Club'} Queue';
    final nameCtrl = TextEditingController(text: defaultName);
    var saving = false;

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Text('Save queue as playlist'.i18n),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                (refs.length == 1
                        ? 'Save %d track from this club as a local playlist.'.i18n
                        : 'Save %d tracks from this club as a local playlist.'.i18n)
                    .replaceFirst('%d', '${refs.length}'),
                style: TextStyle(
                  fontSize: 13,
                  color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: nameCtrl,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: 'Playlist name'.i18n,
                  border: OutlineInputBorder(),
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: saving ? null : () => Navigator.of(ctx).pop(),
              child: Text('Cancel'.i18n),
            ),
            FilledButton(
              onPressed: saving
                  ? null
                  : () async {
                      final title = nameCtrl.text.trim();
                      if (title.isEmpty) return;
                      setDialogState(() => saving = true);
                      try {
                        await downloadManager.localPlaylistManager
                            .createPlaylist(
                              title: title,
                              description:
                                  'Saved from club ${_club.clubName ?? _club.clubCode ?? ''}'
                                      .trim(),
                              trackIds: refs,
                            );
                        if (ctx.mounted) Navigator.of(ctx).pop();
                        Fluttertoast.showToast(
                          msg:
                              'Saved "$title" (${refs.length} ${refs.length == 1 ? 'track' : 'tracks'})',
                        );
                      } catch (e) {
                        if (ctx.mounted) setDialogState(() => saving = false);
                        Fluttertoast.showToast(
                          msg: 'Failed to save playlist: $e',
                        );
                      }
                    },
              child: Text(saving ? 'Saving...'.i18n : 'Save'.i18n),
            ),
          ],
        ),
      ),
    );
    nameCtrl.dispose();
  }

  void _showInviteDialog() {
    final code = _club.clubCode ?? '';
    final link = _club.inviteUrl ?? '';
    final deep = _club.deepLinkUrl ?? '';
    final webLink = (kIsWeb && code.isNotEmpty)
        ? '${Uri.base.origin}/club/$code${_club.serverUrl != null ? '?server=${Uri.encodeComponent(_club.serverUrl!)}' : ''}'
        : '';
    showDialog<void>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return AlertDialog(
          title: Text('Invite to Club'.i18n),
          content: SizedBox(
            width: 420,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    'Share this code or link. Friends on other Connect servers can join for this session too.'.i18n,
                    style: TextStyle(
                      fontSize: 13,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 10,
                    ),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainerHighest.withValues(alpha: 0.5),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        SelectableText(
                          code,
                          style: const TextStyle(
                            fontSize: 26,
                            fontWeight: FontWeight.bold,
                            letterSpacing: 4,
                          ),
                        ),
                        const SizedBox(width: 8),
                        IconButton(
                          icon: const Icon(Icons.copy_rounded, size: 20),
                          onPressed: () =>
                              _copyToClipboard(code, 'Club code'.i18n),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (webLink.isNotEmpty)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.public_rounded),
                      title: Text('Copy Saturn Web link'.i18n),
                      subtitle: SelectableText(
                        webLink,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      trailing: const Icon(Icons.copy_rounded, size: 18),
                      onTap: () {
                        unawaited(
                          _copyToClipboard(webLink, 'Web invite link'.i18n),
                        );
                        Navigator.of(ctx).pop();
                      },
                    ),
                  if (link.isNotEmpty)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.link_rounded),
                      title: Text('Copy invite link'.i18n),
                      subtitle: SelectableText(
                        link,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      trailing: const Icon(Icons.copy_rounded, size: 18),
                      onTap: () {
                        unawaited(_copyToClipboard(link, 'Invite link'.i18n));
                        Navigator.of(ctx).pop();
                      },
                    ),
                  if (deep.isNotEmpty)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.open_in_new_rounded),
                      title: Text('Copy saturn:// deep link'.i18n),
                      subtitle: SelectableText(
                        deep,
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      trailing: const Icon(Icons.copy_rounded, size: 18),
                      onTap: () {
                        unawaited(_copyToClipboard(deep, 'Deep link'.i18n));
                        Navigator.of(ctx).pop();
                      },
                    ),
                  if (!kIsWeb) ...[
                    const SizedBox(height: 8),
                    Text(
                      'Discord Rich Presence is also advertising this club so friends can click Join directly in Discord.'.i18n,
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('Done'.i18n),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_club.isInClub) {
      return _buildActiveClubRoom(context);
    }
    return _buildLobby(context);
  }

  Widget _buildAvatar(String? url, String name, {double size = 40}) {
    final initial = name.trim().isNotEmpty
        ? name.trim().substring(0, 1).toUpperCase()
        : '?';
    if (url != null && url.isNotEmpty) {
      return ClipOval(
        child: CachedImage(url: url, width: size, height: size),
      );
    }
    return CircleAvatar(
      radius: size / 2,
      child: Text(
        initial,
        style: TextStyle(fontSize: size * 0.42, fontWeight: FontWeight.bold),
      ),
    );
  }

  void _showProfileDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) {
        final colorScheme = Theme.of(ctx).colorScheme;
        return StatefulBuilder(
          builder: (ctx, setDialogState) => AlertDialog(
            title: Text('Your Club Profile'.i18n),
            content: SizedBox(
              width: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      _buildAvatar(
                        _selectedAvatarUrl,
                        _displayNameCtrl.text,
                        size: 48,
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: TextField(
                          controller: _displayNameCtrl,
                          decoration: InputDecoration(
                            labelText: 'Display name'.i18n,
                            border: OutlineInputBorder(),
                            isDense: true,
                          ),
                          onChanged: (_) {
                            setDialogState(() {});
                            setState(() {});
                          },
                        ),
                      ),
                    ],
                  ),
                  if (_platformAvatars.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    Text(
                      'Profile picture from your logged-in platforms'.i18n,
                      style: TextStyle(
                        fontSize: 12,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 10,
                      runSpacing: 8,
                      children: [
                        InkWell(
                          borderRadius: BorderRadius.circular(999),
                          onTap: () {
                            setDialogState(() => _selectedAvatarUrl = null);
                            setState(() {});
                          },
                          child: Container(
                            padding: const EdgeInsets.all(2),
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: _selectedAvatarUrl == null
                                    ? colorScheme.primary
                                    : Colors.transparent,
                                width: 2.5,
                              ),
                            ),
                            child: _buildAvatar(
                              null,
                              _displayNameCtrl.text,
                              size: 38,
                            ),
                          ),
                        ),
                        for (final entry in _platformAvatars.entries)
                          Builder(
                            builder: (_) {
                              final platform = PlatformRegistry.instance.get(
                                entry.key,
                              );
                              return InkWell(
                                borderRadius: BorderRadius.circular(999),
                                onTap: () {
                                  setDialogState(
                                    () => _selectedAvatarUrl = entry.value,
                                  );
                                  setState(() {});
                                },
                                child: Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    Container(
                                      padding: const EdgeInsets.all(2),
                                      decoration: BoxDecoration(
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                          color:
                                              _selectedAvatarUrl == entry.value
                                              ? colorScheme.primary
                                              : Colors.transparent,
                                          width: 2.5,
                                        ),
                                      ),
                                      child: _buildAvatar(
                                        entry.value,
                                        entry.key,
                                        size: 38,
                                      ),
                                    ),
                                    if (platform != null)
                                      Positioned(
                                        right: -2,
                                        bottom: -2,
                                        child: Container(
                                          padding: const EdgeInsets.all(2.5),
                                          decoration: BoxDecoration(
                                            color: colorScheme.surface,
                                            shape: BoxShape.circle,
                                          ),
                                          child: platform.buildPlatformIcon(
                                            size: 12,
                                            color: colorScheme.onSurface,
                                          ),
                                        ),
                                      ),
                                  ],
                                ),
                              );
                            },
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              FilledButton(
                onPressed: () {
                  settings.clubDisplayName = _displayNameCtrl.text.trim();
                  settings.clubAvatarUrl = _selectedAvatarUrl;
                  unawaited(settings.save());
                  Navigator.of(ctx).pop();
                },
                child: Text('Done'.i18n),
              ),
            ],
          ),
        );
      },
    );
  }

  void _showJoinDialog({ClubSummary? presetClub, String? presetServer}) {
    if (presetClub != null && presetServer != null) {
      _joinInputCtrl.text = '$presetServer/club/${presetClub.code}';
      _joinPreview = presetClub;
      _joinPreviewServer = presetServer;
      _joinMissingPlatforms = const [];
      _joinPasswordCtrl.clear();
      unawaited(
        ClubService.checkMissingPlatforms(presetClub.allowedPlatforms).then((
          missing,
        ) {
          if (mounted) setState(() => _joinMissingPlatforms = missing);
        }),
      );
    }

    _joinDialogOpen = true;
    showDialog<void>(
      context: context,
      builder: (ctx) {
        final colorScheme = Theme.of(ctx).colorScheme;
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            Future<void> runPreview() async {
              if (_loadingPreview) return;
              final fut = _previewJoin();
              if (ctx.mounted) setDialogState(() {});
              await fut;
              if (ctx.mounted) setDialogState(() {});
            }

            Future<void> runJoin() async {
              if (_busy) return;
              final fut = _handleJoin();
              if (ctx.mounted) setDialogState(() {});
              await fut;
              if (!ctx.mounted) return;
              if (_club.isInClub) {
                Navigator.of(ctx).pop();
              } else {
                setDialogState(() {});
              }
            }

            return AlertDialog(
              title: Text('Join a Club'.i18n),
              content: SizedBox(
                width: 440,
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_error != null) ...[
                        Container(
                          padding: const EdgeInsets.all(10),
                          margin: const EdgeInsets.only(bottom: 12),
                          decoration: BoxDecoration(
                            color: colorScheme.errorContainer.withValues(
                              alpha: 0.5,
                            ),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            _error!,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: colorScheme.onErrorContainer,
                            ),
                          ),
                        ),
                      ],
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _joinInputCtrl,
                              autofocus: presetClub == null,
                              decoration: InputDecoration(
                                labelText: 'Club code or invite link'.i18n,
                                hintText: 'K7M9P2 or https://.../club/K7M9P2',
                                border: OutlineInputBorder(),
                                isDense: true,
                              ),
                              onSubmitted: (_) => runPreview(),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton.tonal(
                            onPressed: _loadingPreview ? null : runPreview,
                            child: _loadingPreview
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : Text('Check'.i18n),
                          ),
                        ],
                      ),
                      if (_joinPreview != null) ...[
                        const SizedBox(height: 14),
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: colorScheme.surfaceContainerHighest
                                .withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      _joinPreview!.name,
                                      style: const TextStyle(
                                        fontSize: 16,
                                        fontWeight: FontWeight.bold,
                                      ),
                                    ),
                                  ),
                                  if (_joinPreview!.hasPassword)
                                    Icon(
                                      Icons.lock_outline_rounded,
                                      size: 16,
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text(
                                "${'Hosted by %s'.i18n.replaceFirst('%s', _joinPreview!.hostName)} • ${'%d listening'.i18n.replaceFirst('%d', '${_joinPreview!.memberCount}')}",
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: colorScheme.onSurfaceVariant,
                                ),
                              ),
                              if (_isExternalServer(_joinPreviewServer)) ...[
                                const SizedBox(height: 10),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 8,
                                  ),
                                  decoration: BoxDecoration(
                                    color: colorScheme.tertiaryContainer
                                        .withValues(alpha: 0.45),
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: colorScheme.tertiary.withValues(
                                        alpha: 0.35,
                                      ),
                                    ),
                                  ),
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Icon(
                                        Icons.warning_amber_rounded,
                                        size: 17,
                                        color: colorScheme.tertiary,
                                      ),
                                      const SizedBox(width: 8),
                                      Expanded(
                                        child: Text(
                                          'External Connect server ($_joinPreviewServer). This is not your configured Connect server; you will join for this session only.',
                                          style: TextStyle(
                                            fontSize: 12,
                                            color:
                                                colorScheme.onTertiaryContainer,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: _joinPreview!.allowedPlatforms.map((
                                  pid,
                                ) {
                                  final missing = _joinMissingPlatforms
                                      .contains(pid);
                                  final p = PlatformRegistry.instance.get(pid);
                                  return Chip(
                                    visualDensity: VisualDensity.compact,
                                    avatar: missing
                                        ? Icon(
                                            Icons.lock_outline_rounded,
                                            size: 15,
                                            color: colorScheme.error,
                                          )
                                        : p?.buildPlatformIcon(
                                            size: 15,
                                            color: colorScheme.onSurface,
                                          ),
                                    label: Text(
                                      p?.platformName ?? pid,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: missing
                                            ? colorScheme.error
                                            : null,
                                      ),
                                    ),
                                  );
                                }).toList(),
                              ),
                              if (_joinMissingPlatforms.isNotEmpty) ...[
                                const SizedBox(height: 8),
                                Text(
                                  'Sign into the locked platform(s) above to join this club.'.i18n,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: colorScheme.error,
                                  ),
                                ),
                              ],
                              if (_joinPreview!.hasPassword) ...[
                                const SizedBox(height: 12),
                                TextField(
                                  controller: _joinPasswordCtrl,
                                  autofocus: presetClub != null,
                                  obscureText: _obscureJoinPassword,
                                  decoration: InputDecoration(
                                    labelText: 'Club password'.i18n,
                                    prefixIcon: const Icon(
                                      Icons.lock_outline_rounded,
                                      size: 18,
                                    ),
                                    suffixIcon: IconButton(
                                      icon: Icon(
                                        _obscureJoinPassword
                                            ? Icons.visibility_outlined
                                            : Icons.visibility_off_outlined,
                                        size: 18,
                                      ),
                                      onPressed: () => setDialogState(
                                        () => _obscureJoinPassword =
                                            !_obscureJoinPassword,
                                      ),
                                    ),
                                    border: const OutlineInputBorder(),
                                    isDense: true,
                                  ),
                                  onSubmitted: (_) => runJoin(),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(ctx).pop(),
                  child: Text('Cancel'.i18n),
                ),
                FilledButton.icon(
                  onPressed:
                      (_busy ||
                          _joinPreview == null ||
                          _joinMissingPlatforms.isNotEmpty)
                      ? null
                      : runJoin,
                  icon: _busy
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.headphones_rounded, size: 18),
                  label: Text(_busy ? 'Joining...'.i18n : 'Join Club'.i18n),
                ),
              ],
            );
          },
        );
      },
    ).whenComplete(() => _joinDialogOpen = false);
  }

  Widget _buildDialogSection(
    ColorScheme colorScheme, {
    required String title,
    required List<Widget> children,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text(
            title,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: colorScheme.primary,
            ),
          ),
        ),
        ...children,
      ],
    );
  }

  Widget _buildDialogSwitchRow(
    ColorScheme colorScheme, {
    required String title,
    String? subtitle,
    required bool value,
    required ValueChanged<bool> onChanged,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () => onChanged(!value),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  if (subtitle != null) ...[
                    const SizedBox(height: 1.5),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 10),
            Transform.scale(
              scale: 0.86,
              alignment: AlignmentDirectional.centerEnd,
              child: Switch(value: value, onChanged: onChanged),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildDialogDivider(ColorScheme colorScheme) =>
      const SizedBox(height: 2);

  InputDecoration _filledInputDecoration(
    ColorScheme colorScheme, {
    required String hintText,
    IconData? prefixIcon,
    Widget? suffixIcon,
  }) {
    return InputDecoration(
      hintText: hintText,
      filled: true,
      fillColor: colorScheme.surfaceContainerHighest.withValues(alpha: 0.35),
      prefixIcon: prefixIcon != null ? Icon(prefixIcon, size: 18) : null,
      suffixIcon: suffixIcon,
      isDense: true,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide.none,
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(12),
        borderSide: BorderSide(color: colorScheme.primary, width: 1.5),
      ),
    );
  }

  void _showHostDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) {
        final colorScheme = Theme.of(ctx).colorScheme;
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            return Dialog(
              insetPadding: const EdgeInsets.symmetric(
                horizontal: 20,
                vertical: 24,
              ),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              child: ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 480,
                  maxHeight: 680,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 16, 12, 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              'Host a Club'.i18n,
                              style: const TextStyle(
                                fontSize: 19,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                          IconButton(
                            icon: const Icon(Icons.close_rounded, size: 20),
                            onPressed: () => Navigator.of(ctx).pop(),
                          ),
                        ],
                      ),
                    ),
                    Flexible(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            TextField(
                              controller: _clubNameCtrl,
                              focusNode: _clubNameFocusNode,
                              autofocus: true,
                              decoration: _filledInputDecoration(
                                colorScheme,
                                hintText: 'Club name (e.g. Late Night Listening)'.i18n,
                                prefixIcon: Icons.edit_outlined,
                              ),
                            ),
                            const SizedBox(height: 16),
                            _buildDialogSection(
                              colorScheme,
                              title: 'Platforms'.i18n,
                              children: [
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: _eligibleHostPlatforms.map((p) {
                                    final selected = _selectedPlatforms
                                        .contains(p.platformId);
                                    final needsLogin = !p
                                        .capabilities
                                        .supportsGuestStreaming;
                                    return FilterChip(
                                      selected: selected,
                                      showCheckmark: false,
                                      avatar: p.buildPlatformIcon(
                                        size: 15,
                                        color: selected
                                            ? colorScheme.onSecondaryContainer
                                            : colorScheme.onSurfaceVariant,
                                      ),
                                      label: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Text(
                                            p.platformName,
                                            style: const TextStyle(
                                              fontSize: 12.5,
                                            ),
                                          ),
                                          if (needsLogin) ...[
                                            const SizedBox(width: 4),
                                            Icon(
                                              Icons.person_outline_rounded,
                                              size: 13,
                                              color:
                                                  colorScheme.onSurfaceVariant,
                                            ),
                                          ],
                                        ],
                                      ),
                                      onSelected: (v) {
                                        setDialogState(() {
                                          if (v) {
                                            _selectedPlatforms.add(
                                              p.platformId,
                                            );
                                          } else {
                                            _selectedPlatforms.remove(
                                              p.platformId,
                                            );
                                          }
                                        });
                                      },
                                    );
                                  }).toList(),
                                ),
                              ],
                            ),
                            const SizedBox(height: 16),
                            _buildDialogSection(
                              colorScheme,
                              title: 'Access & Privacy'.i18n,
                              children: [
                                _buildDialogSwitchRow(
                                  colorScheme,
                                  title: 'Public party'.i18n,
                                  subtitle: _isPublic
                                      ? 'Listed in Clubs & shows direct Join on Discord'.i18n
                                      : 'Private: Ask to Join or invite link only'.i18n,
                                  value: _isPublic,
                                  onChanged: (v) =>
                                      setDialogState(() => _isPublic = v),
                                ),
                                _buildDialogDivider(colorScheme),
                                _buildDialogSwitchRow(
                                  colorScheme,
                                  title: 'Allow guest links'.i18n,
                                  subtitle:
                                      'Friends without a Connect account can join'.i18n,
                                  value: _allowGuests,
                                  onChanged: (v) =>
                                      setDialogState(() => _allowGuests = v),
                                ),
                                _buildDialogDivider(colorScheme),
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    4,
                                    8,
                                    4,
                                    8,
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      Text(
                                        'Who can invite others'.i18n,
                                        style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                      const SizedBox(height: 8),
                                      SegmentedButton<ClubInvitePermission>(
                                        showSelectedIcon: false,
                                        style: SegmentedButton.styleFrom(
                                          visualDensity: VisualDensity.compact,
                                          textStyle: const TextStyle(
                                            fontSize: 12.5,
                                          ),
                                        ),
                                        segments: [
                                          ButtonSegment(
                                            value:
                                                ClubInvitePermission.everyone,
                                            label: Text('Everyone'.i18n),
                                          ),
                                          ButtonSegment(
                                            value: ClubInvitePermission.djs,
                                            label: Text('Host & DJs'.i18n),
                                          ),
                                          ButtonSegment(
                                            value: ClubInvitePermission.host,
                                            label: Text('Host only'.i18n),
                                          ),
                                        ],
                                        selected: {_invitePermission},
                                        onSelectionChanged: (sel) =>
                                            setDialogState(
                                              () =>
                                                  _invitePermission = sel.first,
                                            ),
                                      ),
                                    ],
                                  ),
                                ),
                                _buildDialogDivider(colorScheme),
                                _buildDialogSwitchRow(
                                  colorScheme,
                                  title: 'Unlimited members'.i18n,
                                  subtitle: _unlimitedMembers
                                      ? 'No listener cap'.i18n
                                      : 'Capped at %d listeners'.i18n
                                          .replaceFirst('%d', '$_maxMembers'),
                                  value: _unlimitedMembers,
                                  onChanged: (v) => setDialogState(
                                    () => _unlimitedMembers = v,
                                  ),
                                ),
                                if (!_unlimitedMembers)
                                  Padding(
                                    padding: const EdgeInsets.fromLTRB(
                                      14,
                                      0,
                                      14,
                                      8,
                                    ),
                                    child: Slider(
                                      value: _maxMembers.toDouble(),
                                      min: 2,
                                      max: 100,
                                      divisions: 98,
                                      label: '$_maxMembers',
                                      onChanged: (v) => setDialogState(
                                        () => _maxMembers = v.round(),
                                      ),
                                    ),
                                  ),
                                _buildDialogDivider(colorScheme),
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 6,
                                  ),
                                  child: TextField(
                                    controller: _createPasswordCtrl,
                                    obscureText: _obscureCreatePassword,
                                    decoration: _filledInputDecoration(
                                      colorScheme,
                                      hintText: 'Password (optional)'.i18n,
                                      prefixIcon: Icons.lock_outline_rounded,
                                      suffixIcon: IconButton(
                                        icon: Icon(
                                          _obscureCreatePassword
                                              ? Icons.visibility_outlined
                                              : Icons.visibility_off_outlined,
                                          size: 18,
                                        ),
                                        onPressed: () => setDialogState(
                                          () => _obscureCreatePassword =
                                              !_obscureCreatePassword,
                                        ),
                                      ),
                                    ),
                                    onChanged: (_) => setDialogState(() {}),
                                  ),
                                ),
                                if (_createPasswordCtrl.text
                                    .trim()
                                    .isNotEmpty) ...[
                                  _buildDialogDivider(colorScheme),
                                  _buildDialogSwitchRow(
                                    colorScheme,
                                    title:
                                        'Include password in Discord invites'.i18n,
                                    subtitle:
                                        'Discord invitees bypass typing the password'.i18n,
                                    value: _includePasswordInDiscordInvite,
                                    onChanged: (v) => setDialogState(
                                      () =>
                                          _includePasswordInDiscordInvite = v,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 16),
                            _buildDialogSection(
                              colorScheme,
                              title: 'Playback & Queue'.i18n,
                              children: [
                                _buildDialogSwitchRow(
                                  colorScheme,
                                  title: 'Allow song requests'.i18n,
                                  value: _allowSongRequests,
                                  onChanged: (v) => setDialogState(
                                    () => _allowSongRequests = v,
                                  ),
                                ),
                                _buildDialogDivider(colorScheme),
                                _buildDialogSwitchRow(
                                  colorScheme,
                                  title: 'Shared playback controls'.i18n,
                                  value: _sharedPlayback,
                                  onChanged: (v) =>
                                      setDialogState(() => _sharedPlayback = v),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          TextButton(
                            onPressed: () => Navigator.of(ctx).pop(),
                            child: Text('Cancel'.i18n),
                          ),
                          const SizedBox(width: 8),
                          FilledButton.icon(
                            onPressed: (_busy || _selectedPlatforms.isEmpty)
                                ? null
                                : () async {
                                    if (_busy) return;
                                    final fut = _handleCreate();
                                    if (ctx.mounted) setDialogState(() {});
                                    await fut;
                                    if (ctx.mounted && _club.isInClub) {
                                      Navigator.of(ctx).pop();
                                    } else if (ctx.mounted) {
                                      setDialogState(() {});
                                    }
                                  },
                            icon: _busy
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.group_add_rounded, size: 18),
                            label: Text(
                              _busy ? 'Starting...'.i18n : 'Start Club'.i18n,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _quickJoinPublicClub(ClubSummary club) async {
    final server = _club.effectiveClubsServerUrl;
    if (server == null || server.isEmpty) return;
    final missing = await ClubService.checkMissingPlatforms(
      club.allowedPlatforms,
    );
    if (!mounted) return;
    if (club.hasPassword || missing.isNotEmpty) {
      _showJoinDialog(presetClub: club, presetServer: server);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _club.joinClub(
        serverUrl: server,
        code: club.code,
        displayName: _displayNameCtrl.text.trim().isEmpty
            ? 'Guest'
            : _displayNameCtrl.text.trim(),
        avatarUrl: _selectedAvatarUrl,
        skipPlatformCheck: true,
      );
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString().replaceFirst('Exception: ', '');
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _buildLobby(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final canHost =
        !_checkingServer &&
        SaturnConnectService.instance.isSignedIn &&
        _serverSupportsClubs;

    return Scaffold(
      appBar: FreezerAppBar('Clubs'.i18n),
      body: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 10,
              runSpacing: 10,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Clubs'.i18n,
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    Text(
                      _serverSupportsClubs
                          ? 'Public listening sessions on your Connect server'.i18n
                          : 'Join a club with an invite code or link'.i18n,
                      style: TextStyle(
                        fontSize: 13,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    InkWell(
                      borderRadius: BorderRadius.circular(999),
                      onTap: _showProfileDialog,
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(6, 5, 12, 5),
                        decoration: BoxDecoration(
                          color: colorScheme.surfaceContainerHigh,
                          borderRadius: BorderRadius.circular(999),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _buildAvatar(
                              _selectedAvatarUrl,
                              _displayNameCtrl.text,
                              size: 26,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              _displayNameCtrl.text.trim().isEmpty
                                  ? 'Profile'.i18n
                                  : _displayNameCtrl.text.trim(),
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    OutlinedButton.icon(
                      onPressed: _initialScanDone
                          ? () => _showJoinDialog()
                          : null,
                      icon: const Icon(Icons.login_rounded, size: 18),
                      label: Text('Join'.i18n),
                    ),
                    if (canHost)
                      FilledButton.icon(
                        onPressed: _initialScanDone ? _showHostDialog : null,
                        icon: const Icon(Icons.add_rounded, size: 18),
                        label: Text('Host'.i18n),
                      ),
                    if (_serverSupportsClubs)
                      IconButton(
                        icon: const Icon(Icons.refresh_rounded, size: 20),
                        onPressed: _loadingPublicClubs
                            ? null
                            : _refreshPublicClubs,
                      ),
                  ],
                ),
              ],
            ),
            if (_error != null || _club.lastError != null) ...[
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colorScheme.errorContainer.withValues(alpha: 0.5),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  _error ?? _club.lastError ?? '',
                  style: TextStyle(color: colorScheme.onErrorContainer),
                ),
              ),
            ],
            const SizedBox(height: 16),
            Expanded(
              child: (_checkingServer || _loadingPublicClubs) &&
                      _publicClubs.isEmpty
                  ? const Center(child: CircularProgressIndicator())
                  : _publicClubs.isEmpty
                  ? Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.groups_outlined,
                            size: 48,
                            color: colorScheme.onSurfaceVariant.withValues(
                              alpha: 0.45,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Text(
                            'No public clubs active right now'.i18n,
                            style: theme.textTheme.titleMedium?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 6),
                          Text(
                            canHost
                                ? 'Start a club or join one using an invite code.'.i18n
                                : 'Join a club using an invite code or link.'.i18n,
                            style: TextStyle(
                              fontSize: 13,
                              color: colorScheme.onSurfaceVariant.withValues(
                                alpha: 0.75,
                              ),
                            ),
                          ),
                          const SizedBox(height: 16),
                          Wrap(
                            spacing: 10,
                            children: [
                              if (canHost)
                                FilledButton.icon(
                                  onPressed: _showHostDialog,
                                  icon: const Icon(Icons.add_rounded, size: 18),
                                  label: Text('Host a Club'.i18n),
                                ),
                              OutlinedButton.icon(
                                onPressed: () => _showJoinDialog(),
                                icon: const Icon(Icons.login_rounded, size: 18),
                                label: Text('Join with Code'.i18n),
                              ),
                            ],
                          ),
                        ],
                      ),
                    )
                  : ListView.separated(
                      itemCount: _publicClubs.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 10),
                      itemBuilder: (context, index) {
                        final club = _publicClubs[index];
                        final track = club.currentTrack;
                        final artUrl = track?['artUrl']?.toString();
                        final countLabel = club.maxMembers > 0
                            ? '%s listening'.i18n.replaceFirst(
                                '%s',
                                '${club.memberCount}/${club.maxMembers}',
                              )
                            : '%d listening'.i18n.replaceFirst(
                                '%d',
                                '${club.memberCount}',
                              );
                        final platformIcons = Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          children: [
                            for (final pid in club.allowedPlatforms)
                              if (PlatformRegistry.instance.get(pid) != null)
                                PlatformRegistry.instance
                                    .get(pid)!
                                    .buildPlatformIcon(
                                      size: 16,
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                          ],
                        );
                        final joinButton = FilledButton.tonal(
                          onPressed: _busy
                              ? null
                              : () => _quickJoinPublicClub(club),
                          child: Text('Join'.i18n),
                        );
                        final artwork = (artUrl != null && artUrl.isNotEmpty)
                            ? ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: CachedImage(
                                  url: artUrl,
                                  width: 52,
                                  height: 52,
                                ),
                              )
                            : Container(
                                width: 52,
                                height: 52,
                                decoration: BoxDecoration(
                                  color: colorScheme.surfaceContainerHighest,
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Icon(
                                  Icons.groups_rounded,
                                  color: colorScheme.onSurfaceVariant,
                                ),
                              );
                        final infoColumn = Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    club.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                                if (club.hasPassword) ...[
                                  const SizedBox(width: 6),
                                  Icon(
                                    Icons.lock_outline_rounded,
                                    size: 15,
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                                ],
                              ],
                            ),
                            const SizedBox(height: 3),
                            Text(
                              "${'Hosted by %s'.i18n.replaceFirst('%s', club.hostName)} • $countLabel",
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                            if (track != null) ...[
                              const SizedBox(height: 3),
                              Text(
                                '${track['title'] ?? 'Unknown'}${track['artist'] != null && track['artist'].toString().isNotEmpty ? ' • ${track['artist']}' : ''}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: colorScheme.primary,
                                ),
                              ),
                            ],
                          ],
                        );
                        return Card(
                          margin: EdgeInsets.zero,
                          child: InkWell(
                            borderRadius: BorderRadius.circular(12),
                            onTap: _busy
                                ? null
                                : () => _quickJoinPublicClub(club),
                            child: Padding(
                              padding: const EdgeInsets.all(14),
                              child: LayoutBuilder(
                                builder: (context, constraints) {
                                  final compact = constraints.maxWidth < 460;
                                  if (compact) {
                                    return Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      children: [
                                        Row(
                                          children: [
                                            artwork,
                                            const SizedBox(width: 12),
                                            Expanded(child: infoColumn),
                                          ],
                                        ),
                                        const SizedBox(height: 12),
                                        Row(
                                          children: [
                                            joinButton,
                                            const Spacer(),
                                            platformIcons,
                                          ],
                                        ),
                                      ],
                                    );
                                  }
                                  return Row(
                                    children: [
                                      artwork,
                                      const SizedBox(width: 14),
                                      Expanded(child: infoColumn),
                                      const SizedBox(width: 12),
                                      platformIcons,
                                      const SizedBox(width: 14),
                                      joinButton,
                                    ],
                                  );
                                },
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }

  void _showClubSettingsDialog() {
    if (!_club.isDjOrHost) return;
    final nameCtrl = TextEditingController(text: _club.clubName ?? '');
    final passwordCtrl = TextEditingController(text: _club.clubPassword ?? '');
    var isPublic = _club.isPublic;
    var allowGuests = _club.allowGuests;
    var allowSongRequests = _club.allowSongRequests;
    var sharedPlayback = _club.sharedPlayback;
    var invitePermission = _club.invitePermission;
    var unlimited = _club.maxMembers <= 0;
    var maxMembers = _club.maxMembers > 0 ? _club.maxMembers : 8;
    var includePwInDiscord = _club.includePasswordInDiscordInvite;
    var obscurePw = true;

    showDialog<void>(
      context: context,
      builder: (ctx) {
        final colorScheme = Theme.of(ctx).colorScheme;
        return StatefulBuilder(
          builder: (ctx, setDialogState) => Dialog(
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 20,
              vertical: 24,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
            ),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 460, maxHeight: 660),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 12, 8),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            'Club Settings'.i18n,
                            style: const TextStyle(
                              fontSize: 19,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close_rounded, size: 20),
                          onPressed: () => Navigator.of(ctx).pop(),
                        ),
                      ],
                    ),
                  ),
                  Flexible(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          TextField(
                            controller: nameCtrl,
                            decoration: _filledInputDecoration(
                              colorScheme,
                              hintText: 'Club name'.i18n,
                              prefixIcon: Icons.edit_outlined,
                            ),
                          ),
                          const SizedBox(height: 16),
                          _buildDialogSection(
                            colorScheme,
                            title: 'Access & Privacy'.i18n,
                            children: [
                              _buildDialogSwitchRow(
                                colorScheme,
                                title: 'Public party'.i18n,
                                subtitle: isPublic
                                    ? 'Listed in Clubs & shows direct Join on Discord'.i18n
                                    : 'Private: Ask to Join or invite link only'.i18n,
                                value: isPublic,
                                onChanged: (v) =>
                                    setDialogState(() => isPublic = v),
                              ),
                              _buildDialogDivider(colorScheme),
                              _buildDialogSwitchRow(
                                colorScheme,
                                title: 'Allow guest links'.i18n,
                                value: allowGuests,
                                onChanged: (v) =>
                                    setDialogState(() => allowGuests = v),
                              ),
                              _buildDialogDivider(colorScheme),
                              Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  4,
                                  8,
                                  4,
                                  8,
                                ),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
                                  children: [
                                    Text(
                                      'Who can invite others'.i18n,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    SegmentedButton<ClubInvitePermission>(
                                      showSelectedIcon: false,
                                      style: SegmentedButton.styleFrom(
                                        visualDensity: VisualDensity.compact,
                                        textStyle: const TextStyle(
                                          fontSize: 12.5,
                                        ),
                                      ),
                                      segments: [
                                        ButtonSegment(
                                          value: ClubInvitePermission.everyone,
                                          label: Text('Everyone'.i18n),
                                        ),
                                        ButtonSegment(
                                          value: ClubInvitePermission.djs,
                                          label: Text('Host & DJs'.i18n),
                                        ),
                                        ButtonSegment(
                                          value: ClubInvitePermission.host,
                                          label: Text('Host only'.i18n),
                                        ),
                                      ],
                                      selected: {invitePermission},
                                      onSelectionChanged: (sel) =>
                                          setDialogState(
                                            () => invitePermission = sel.first,
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                              _buildDialogDivider(colorScheme),
                              _buildDialogSwitchRow(
                                colorScheme,
                                title: 'Unlimited members'.i18n,
                                subtitle: unlimited
                                    ? 'No listener cap'.i18n
                                    : 'Capped at %d listeners'.i18n
                                        .replaceFirst('%d', '$maxMembers'),
                                value: unlimited,
                                onChanged: (v) =>
                                    setDialogState(() => unlimited = v),
                              ),
                              if (!unlimited)
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    14,
                                    0,
                                    14,
                                    8,
                                  ),
                                  child: Slider(
                                    value: maxMembers.toDouble().clamp(2, 100),
                                    min: 2,
                                    max: 100,
                                    divisions: 98,
                                    label: '$maxMembers',
                                    onChanged: (v) => setDialogState(
                                      () => maxMembers = v.round(),
                                    ),
                                  ),
                                ),
                              _buildDialogDivider(colorScheme),
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 6,
                                ),
                                child: TextField(
                                  controller: passwordCtrl,
                                  obscureText: obscurePw,
                                  decoration: _filledInputDecoration(
                                    colorScheme,
                                    hintText:
                                        'Club password (leave blank to clear)'.i18n,
                                    prefixIcon: Icons.lock_outline_rounded,
                                    suffixIcon: IconButton(
                                      icon: Icon(
                                        obscurePw
                                            ? Icons.visibility_outlined
                                            : Icons.visibility_off_outlined,
                                        size: 18,
                                      ),
                                      onPressed: () => setDialogState(
                                        () => obscurePw = !obscurePw,
                                      ),
                                    ),
                                  ),
                                  onChanged: (_) => setDialogState(() {}),
                                ),
                              ),
                              if (passwordCtrl.text.trim().isNotEmpty) ...[
                                _buildDialogDivider(colorScheme),
                                _buildDialogSwitchRow(
                                  colorScheme,
                                  title: 'Include password in Discord invites'.i18n,
                                  subtitle:
                                      'Embeds password in Discord Join secrets'.i18n,
                                  value: includePwInDiscord,
                                  onChanged: (v) => setDialogState(
                                    () => includePwInDiscord = v,
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 16),
                          _buildDialogSection(
                            colorScheme,
                            title: 'Playback & Queue'.i18n,
                            children: [
                              _buildDialogSwitchRow(
                                colorScheme,
                                title: 'Allow song requests'.i18n,
                                value: allowSongRequests,
                                onChanged: (v) =>
                                    setDialogState(() => allowSongRequests = v),
                              ),
                              _buildDialogDivider(colorScheme),
                              _buildDialogSwitchRow(
                                colorScheme,
                                title: 'Shared playback controls'.i18n,
                                value: sharedPlayback,
                                onChanged: (v) =>
                                    setDialogState(() => sharedPlayback = v),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        TextButton(
                          onPressed: () => Navigator.of(ctx).pop(),
                          child: Text('Cancel'.i18n),
                        ),
                        const SizedBox(width: 8),
                        FilledButton(
                          onPressed: () {
                            _club.updateClubSettings(
                              name: nameCtrl.text.trim(),
                              isPublic: isPublic,
                              allowGuests: allowGuests,
                              allowSongRequests: allowSongRequests,
                              sharedPlayback: sharedPlayback,
                              invitePermission: invitePermission,
                              maxMembers: unlimited ? 0 : maxMembers,
                              password: passwordCtrl.text.trim(),
                              includePasswordInDiscordInvite:
                                  passwordCtrl.text.trim().isNotEmpty &&
                                  includePwInDiscord,
                            );
                            Navigator.of(ctx).pop();
                            Fluttertoast.showToast(msg: 'Club settings updated'.i18n);
                          },
                          child: Text('Save'.i18n),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ).whenComplete(() {
      nameCtrl.dispose();
      passwordCtrl.dispose();
    });
  }

  Widget _buildWideColumnCard(
    ColorScheme colorScheme, {
    required IconData icon,
    required String title,
    int? badgeCount,
    required Widget child,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: colorScheme.outlineVariant.withValues(alpha: 0.22),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          _buildPanelHeader(
            colorScheme,
            icon: icon,
            title: title,
            badgeCount: badgeCount,
          ),
          Expanded(child: child),
        ],
      ),
    );
  }

  Widget _buildPanelHeader(
    ColorScheme colorScheme, {
    required IconData icon,
    required String title,
    int? badgeCount,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: colorScheme.outlineVariant.withValues(alpha: 0.35),
          ),
        ),
      ),
      child: Row(
        children: [
          Icon(icon, size: 18, color: colorScheme.onSurfaceVariant),
          const SizedBox(width: 8),
          Text(
            title,
            style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
          ),
          if (badgeCount != null && badgeCount > 0) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1.5),
              decoration: BoxDecoration(
                color: colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                '$badgeCount',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: colorScheme.onPrimaryContainer,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildActiveClubRoom(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final track = _club.playback.currentTrack;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= 720;

        final headerBar = Container(
          padding: EdgeInsets.symmetric(
            horizontal: isWide ? 20 : 8,
            vertical: isWide ? 12 : 10,
          ),
          decoration: isWide
              ? null
              : BoxDecoration(
                  border: Border(
                    bottom: BorderSide(
                      color: colorScheme.outlineVariant.withValues(alpha: 0.35),
                    ),
                  ),
                ),
          child: Row(
            children: [
              if (!isWide && Navigator.of(context).canPop())
                IconButton(
                  icon: const Icon(Icons.arrow_back_rounded),
                  onPressed: () => Navigator.of(context).maybePop(),
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      _club.clubName ?? 'Listen Together',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    Text(
                      "${'%d listening'.i18n.replaceFirst('%d', '${_club.members.length}')} • ${(_club.selfRole == ClubRole.host ? 'Host'.i18n : _club.selfRole == ClubRole.dj ? 'DJ' : 'Listener'.i18n).toUpperCase()}",
                      style: TextStyle(
                        fontSize: 12,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
              if (isWide && track != null) ...[
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 320),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: colorScheme.surfaceContainer,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (track['artUrl'] != null) ...[
                          ClipRRect(
                            borderRadius: BorderRadius.circular(6),
                            child: CachedImage(
                              url: track['artUrl'].toString(),
                              width: 32,
                              height: 32,
                            ),
                          ),
                          const SizedBox(width: 8),
                        ],
                        Flexible(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                track['title']?.toString() ?? 'Unknown',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              Text(
                                track['artist']?.toString() ?? '',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                        if (track['platformId'] != null) ...[
                          const SizedBox(width: 8),
                          PlatformBadge(track['platformId'].toString()),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 10),
              ],
              if (!kIsWeb && _club.queueItems.isNotEmpty)
                IconButton(
                  icon: const Icon(Icons.library_add_rounded, size: 20),
                  onPressed: _showSaveQueueAsPlaylistDialog,
                ),
              if (_club.isDjOrHost)
                IconButton(
                  icon: const Icon(Icons.tune_rounded, size: 20),
                  onPressed: _showClubSettingsDialog,
                ),
              if (_club.canInvite)
                IconButton(
                  icon: const Icon(Icons.share_rounded, size: 20),
                  onPressed: _showInviteDialog,
                ),
              if (_club.isHost && _club.members.length > 1)
                PopupMenuButton<String>(
                  tooltip: '',
                  icon: Icon(
                    Icons.logout_rounded,
                    size: 20,
                    color: colorScheme.error,
                  ),
                  onSelected: (action) {
                    if (action == 'leave') {
                      _club.leaveClub();
                    } else if (action == 'end') {
                      _club.closeClub();
                    }
                  },
                  itemBuilder: (ctx) => [
                    PopupMenuItem(
                      value: 'leave',
                      child: Row(
                        children: [
                          Icon(Icons.exit_to_app_rounded, size: 18),
                          SizedBox(width: 10),
                          Text('Leave & pass host'.i18n),
                        ],
                      ),
                    ),
                    PopupMenuItem(
                      value: 'end',
                      child: Row(
                        children: [
                          Icon(
                            Icons.delete_outline_rounded,
                            size: 18,
                            color: colorScheme.error,
                          ),
                          const SizedBox(width: 10),
                          Text(
                            'End club for everyone'.i18n,
                            style: TextStyle(color: colorScheme.error),
                          ),
                        ],
                      ),
                    ),
                  ],
                )
              else
                IconButton(
                  icon: Icon(
                    _club.isHost
                        ? Icons.delete_outline_rounded
                        : Icons.logout_rounded,
                    size: 20,
                    color: colorScheme.error,
                  ),
                  onPressed: () {
                    if (_club.isHost) {
                      _club.closeClub();
                    } else {
                      _club.leaveClub();
                    }
                  },
                ),
            ],
          ),
        );

        final noScrollEffectsBehavior = ScrollConfiguration.of(
          context,
        ).copyWith(overscroll: false);

        if (isWide) {
          return Scaffold(
            body: NotificationListener<ScrollMetricsNotification>(
              onNotification: (_) => true,
              child: NotificationListener<ScrollNotification>(
                onNotification: (_) => true,
                child: ScrollConfiguration(
                  behavior: noScrollEffectsBehavior,
                  child: Column(
                  children: [
                    headerBar,
                    Expanded(
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Expanded(
                              child: _buildWideColumnCard(
                                colorScheme,
                                icon: Icons.chat_bubble_outline_rounded,
                                title: 'Chat'.i18n,
                                child: _buildChatTab(colorScheme),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: _buildWideColumnCard(
                                colorScheme,
                                icon: Icons.playlist_add_rounded,
                                title: 'Requests'.i18n,
                                badgeCount: _club.requests.length,
                                child: _buildRequestsTab(colorScheme),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: _buildWideColumnCard(
                                colorScheme,
                                icon: Icons.people_outline_rounded,
                                title: 'Members'.i18n,
                                badgeCount: _club.members.length,
                                child: _buildMembersTab(colorScheme),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        }

        // Narrow / mobile layout: icon tabs
        return Scaffold(
          body: NotificationListener<ScrollMetricsNotification>(
            onNotification: (_) => true,
            child: NotificationListener<ScrollNotification>(
              onNotification: (_) => true,
              child: ScrollConfiguration(
                behavior: noScrollEffectsBehavior,
                child: SafeArea(
                bottom: false,
                child: Column(
              children: [
                headerBar,
                TabBar(
                  controller: _tabController,
                  tabs: [
                    Tab(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.chat_bubble_outline_rounded, size: 18),
                          SizedBox(width: 6),
                          Text('Chat'.i18n),
                        ],
                      ),
                    ),
                    Tab(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Badge(
                            isLabelVisible: _club.requests.isNotEmpty,
                            label: Text('${_club.requests.length}'),
                            child: const Icon(
                              Icons.playlist_add_rounded,
                              size: 18,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text('Requests'.i18n),
                        ],
                      ),
                    ),
                    Tab(
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(Icons.people_outline_rounded, size: 18),
                          const SizedBox(width: 6),
                          Text('${_club.members.length}'),
                        ],
                      ),
                    ),
                  ],
                ),
                Expanded(
                  child: TabBarView(
                    controller: _tabController,
                    children: [
                      _buildChatTab(colorScheme),
                      _buildRequestsTab(colorScheme),
                      _buildMembersTab(colorScheme),
                    ],
                  ),
                ),
              ],
            ),
              ),
            ),
          ),
        ),
      );
      },
    );
  }

  Widget _buildChatTab(ColorScheme colorScheme) {
    final messages = _club.chat;
    return Column(
      children: [
        Expanded(
          child: Stack(
            children: [
              ListView.builder(
                controller: _chatScrollCtrl,
                padding: const EdgeInsets.all(12),
                itemCount: messages.length,
            itemBuilder: (_, i) {
              final m = messages[i];
              if (m.system) {
                return Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Center(
                    child: Text(
                      m.text,
                      style: TextStyle(
                        fontSize: 12,
                        color: colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                );
              }
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _buildAvatar(m.senderAvatarUrl, m.senderName, size: 32),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                m.senderName,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13,
                                ),
                              ),
                              if (m.senderRole != ClubRole.guest) ...[
                                const SizedBox(width: 6),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: colorScheme.primaryContainer,
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    m.senderRole == ClubRole.host
                                        ? 'Host'.i18n.toUpperCase()
                                        : 'DJ',
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.bold,
                                      color: colorScheme.onPrimaryContainer,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(m.text),
                        ],
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
              if (!_chatAutoScroll && messages.isNotEmpty)
                Positioned(
                  right: 12,
                  bottom: 8,
                  child: SizedBox(
                    width: 34,
                    height: 34,
                    child: IconButton.filledTonal(
                      padding: EdgeInsets.zero,
                      icon: const Icon(
                        Icons.keyboard_arrow_down_rounded,
                        size: 20,
                      ),
                      onPressed: () {
                        setState(() => _chatAutoScroll = true);
                        _scrollChatToBottom();
                      },
                    ),
                  ),
                ),
            ],
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
            child: Container(
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(24),
              ),
              padding: const EdgeInsets.only(left: 16, right: 4),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _chatCtrl,
                      decoration: InputDecoration(
                        hintText: 'Message the club...'.i18n,
                        border: InputBorder.none,
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(vertical: 11),
                      ),
                      onSubmitted: (v) {
                        if (v.trim().isEmpty) return;
                        _chatAutoScroll = true;
                        _club.sendChat(v);
                        _chatCtrl.clear();
                        _scrollChatToBottom();
                      },
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: IconButton.filled(
                      icon: const Icon(Icons.send_rounded, size: 17),
                      style: IconButton.styleFrom(
                        minimumSize: const Size(34, 34),
                        padding: EdgeInsets.zero,
                      ),
                      onPressed: () {
                        if (_chatCtrl.text.trim().isEmpty) return;
                        _chatAutoScroll = true;
                        _club.sendChat(_chatCtrl.text);
                        _chatCtrl.clear();
                        _scrollChatToBottom();
                      },
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  List<_RequestGroup> _groupRequests(List<ClubSongRequest> requests) {
    // Count how many non-batch requests share (requestedById, album) so we
    // only group albums when 2+ tracks from that album were requested.
    final albumCounts = <String, int>{};
    for (final r in requests) {
      if ((r.batchId == null || r.batchId!.isEmpty) && r.album.isNotEmpty) {
        final key = '${r.requestedById}::${r.album.toLowerCase()}';
        albumCounts[key] = (albumCounts[key] ?? 0) + 1;
      }
    }

    final groups = <_RequestGroup>[];
    final byKey = <String, _RequestGroup>{};

    for (final r in requests) {
      String? groupKey;
      String? groupTitle;
      bool isPlaylistBatch = false;

      if (r.batchId != null && r.batchId!.isNotEmpty) {
        groupKey = 'batch:${r.batchId}';
        groupTitle = (r.batchTitle != null && r.batchTitle!.isNotEmpty)
            ? r.batchTitle
            : (r.album.isNotEmpty ? r.album : 'Requested collection');
        isPlaylistBatch = true;
      } else if (r.album.isNotEmpty) {
        final aKey = '${r.requestedById}::${r.album.toLowerCase()}';
        if ((albumCounts[aKey] ?? 0) >= 2) {
          groupKey = 'album:$aKey';
          groupTitle = r.album;
        }
      }

      if (groupKey != null) {
        final existing = byKey[groupKey];
        if (existing != null) {
          existing.requests.add(r);
        } else {
          final g = _RequestGroup(
            key: groupKey,
            title: groupTitle ?? r.title,
            requestedByName: r.requestedByName,
            isPlaylistBatch: isPlaylistBatch,
            requests: [r],
          );
          byKey[groupKey] = g;
          groups.add(g);
        }
      } else {
        groups.add(
          _RequestGroup(
            key: 'single:${r.id}',
            title: r.title,
            requestedByName: r.requestedByName,
            isPlaylistBatch: false,
            requests: [r],
          ),
        );
      }
    }
    return groups;
  }

  Widget _buildRequestActionButton({
    required IconData icon,
    required Color foreground,
    required Color background,
    required VoidCallback onTap,
    String? tooltip,
    double size = 28,
    double iconSize = 16,
  }) {
    final btn = SizedBox(
      width: size,
      height: size,
      child: Material(
        color: background,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Center(child: Icon(icon, size: iconSize, color: foreground)),
        ),
      ),
    );
    if (tooltip != null && tooltip.isNotEmpty) {
      return Tooltip(message: tooltip, child: btn);
    }
    return btn;
  }

  Widget _buildRequestActionRow(
    ColorScheme colorScheme, {
    required VoidCallback onPlayNext,
    required VoidCallback onApprove,
    required VoidCallback onReject,
    String? playNextTooltip,
    String? approveTooltip,
    String? rejectTooltip,
    double size = 28,
    double iconSize = 16,
  }) {
    playNextTooltip ??= 'Play next'.i18n;
    approveTooltip ??= 'Add to queue'.i18n;
    rejectTooltip ??= 'Reject'.i18n;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildRequestActionButton(
          icon: Icons.playlist_play_rounded,
          foreground: colorScheme.onSurfaceVariant,
          background: colorScheme.surfaceContainerHighest,
          tooltip: playNextTooltip,
          size: size,
          iconSize: iconSize,
          onTap: onPlayNext,
        ),
        const SizedBox(width: 5),
        _buildRequestActionButton(
          icon: Icons.check_rounded,
          foreground: colorScheme.onPrimaryContainer,
          background: colorScheme.primaryContainer.withValues(alpha: 0.85),
          tooltip: approveTooltip,
          size: size,
          iconSize: iconSize,
          onTap: onApprove,
        ),
        const SizedBox(width: 5),
        _buildRequestActionButton(
          icon: Icons.close_rounded,
          foreground: colorScheme.error,
          background: colorScheme.errorContainer.withValues(alpha: 0.45),
          tooltip: rejectTooltip,
          size: size,
          iconSize: iconSize,
          onTap: onReject,
        ),
      ],
    );
  }

  Widget _buildRequestArt(
    ColorScheme colorScheme,
    String? artUrl, {
    double size = 40,
    int? countBadge,
  }) {
    final artWidget = artUrl != null
        ? ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: CachedImage(url: artUrl, width: size, height: size),
          )
        : Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(
              countBadge != null
                  ? Icons.album_rounded
                  : Icons.music_note_rounded,
              size: size * 0.5,
              color: colorScheme.onSurfaceVariant,
            ),
          );
    if (countBadge == null) return artWidget;
    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        children: [
          artWidget,
          Positioned(
            right: 2,
            bottom: 2,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: colorScheme.surface.withValues(alpha: 0.88),
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: colorScheme.outlineVariant.withValues(alpha: 0.5),
                ),
              ),
              child: Text(
                '$countBadge',
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  color: colorScheme.onSurface,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSingleRequestCard(ColorScheme colorScheme, ClubSongRequest req) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: colorScheme.outlineVariant.withValues(alpha: 0.25),
        ),
      ),
      child: Row(
        children: [
          _buildRequestArt(colorScheme, req.artUrl),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  req.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 13.5,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '${req.artist} • ${req.requestedByName}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          if (_club.canControlPlayback) ...[
            const SizedBox(width: 8),
            _buildRequestActionRow(
              colorScheme,
              onPlayNext: () =>
                  _club.resolveSongRequest(req.id, 'approve_next'),
              onApprove: () =>
                  _club.resolveSongRequest(req.id, 'approve_append'),
              onReject: () => _club.resolveSongRequest(req.id, 'reject'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildGroupedRequestCard(
    ColorScheme colorScheme,
    _RequestGroup group,
  ) {
    final expanded = _expandedRequestGroups.contains(group.key);
    final ids = group.requests.map((r) => r.id).toList();
    final firstArt = group.requests
        .map((r) => r.artUrl)
        .firstWhere((u) => u != null && u.isNotEmpty, orElse: () => null);
    final uniqueArtists = group.requests
        .map((r) => r.artist.trim())
        .where((a) => a.isNotEmpty)
        .toSet();
    final artistSummary = uniqueArtists.length == 1
        ? '${uniqueArtists.first} • '
        : '';
    final count = group.requests.length;

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: colorScheme.outlineVariant.withValues(alpha: 0.35),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            onTap: () {
              setState(() {
                if (expanded) {
                  _expandedRequestGroups.remove(group.key);
                } else {
                  _expandedRequestGroups.add(group.key);
                }
              });
            },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Row(
                children: [
                  _buildRequestArt(colorScheme, firstArt, countBadge: count),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                group.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13.5,
                                ),
                              ),
                            ),
                            const SizedBox(width: 4),
                            Icon(
                              expanded
                                  ? Icons.expand_less_rounded
                                  : Icons.expand_more_rounded,
                              size: 16,
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '$artistSummary$count tracks • ${group.requestedByName}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_club.canControlPlayback) ...[
                    const SizedBox(width: 8),
                    _buildRequestActionRow(
                      colorScheme,
                      playNextTooltip: 'Play all next'.i18n,
                      approveTooltip: 'Approve all (%d)'.i18n.replaceFirst(
                        '%d',
                        '$count',
                      ),
                      rejectTooltip: 'Reject all'.i18n,
                      onPlayNext: () =>
                          _club.resolveSongRequestBatch(ids, 'approve_next'),
                      onApprove: () =>
                          _club.resolveSongRequestBatch(ids, 'approve_append'),
                      onReject: () =>
                          _club.resolveSongRequestBatch(ids, 'reject'),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (expanded) ...[
            Divider(
              height: 1,
              color: colorScheme.outlineVariant.withValues(alpha: 0.25),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < group.requests.length; i++)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      child: Row(
                        children: [
                          if (group.isPlaylistBatch)
                            _buildRequestArt(
                              colorScheme,
                              group.requests[i].artUrl,
                              size: 30,
                            )
                          else
                            SizedBox(
                              width: 24,
                              child: Text(
                                '${i + 1}',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w500,
                                  color: colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  group.requests[i].title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                                if (group.isPlaylistBatch ||
                                    uniqueArtists.length > 1)
                                  Text(
                                    group.requests[i].artist,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (_club.canControlPlayback) ...[
                            const SizedBox(width: 6),
                            _buildRequestActionRow(
                              colorScheme,
                              size: 24,
                              iconSize: 14,
                              onPlayNext: () => _club.resolveSongRequest(
                                group.requests[i].id,
                                'approve_next',
                              ),
                              onApprove: () => _club.resolveSongRequest(
                                group.requests[i].id,
                                'approve_append',
                              ),
                              onReject: () => _club.resolveSongRequest(
                                group.requests[i].id,
                                'reject',
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildRequestsTab(ColorScheme colorScheme) {
    final canRequest = _club.allowSongRequests || _club.canControlPlayback;
    final groups = _groupRequests(_club.requests);
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        if (canRequest)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: FilledButton.tonalIcon(
              onPressed: _openSongRequestSearch,
              icon: const Icon(Icons.playlist_add_rounded),
              label: Text(
                _club.canControlPlayback
                    ? 'Add to queue'.i18n
                    : 'Request a song'.i18n,
              ),
            ),
          ),
        if (groups.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 16),
            child: Column(
              children: [
                Icon(
                  Icons.playlist_add_rounded,
                  size: 36,
                  color: colorScheme.onSurfaceVariant.withValues(alpha: 0.45),
                ),
                const SizedBox(height: 8),
                Text(
                  'No song requests yet'.i18n,
                  style: TextStyle(
                    fontWeight: FontWeight.w500,
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  _club.allowSongRequests
                      ? 'Use "Request a song" or tap any track to suggest it.'.i18n
                      : 'Song requests are currently disabled in this club.'.i18n,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12.5,
                    color: colorScheme.onSurfaceVariant.withValues(alpha: 0.75),
                  ),
                ),
              ],
            ),
          )
        else
          for (final g in groups)
            if (g.requests.length == 1)
              _buildSingleRequestCard(colorScheme, g.requests.first)
            else
              _buildGroupedRequestCard(colorScheme, g),
      ],
    );
  }

  Widget _buildMembersTab(ColorScheme colorScheme) {
    return ListView.builder(
      padding: const EdgeInsets.all(12),
      itemCount: _club.members.length,
      itemBuilder: (_, i) {
        final m = _club.members[i];
        final isSelf = m.id == _club.selfMemberId;
        return ListTile(
          leading: _buildAvatar(m.avatarUrl, m.displayName, size: 40),
          title: Text(
            isSelf
                ? '%s (You)'.i18n.replaceFirst('%s', m.displayName)
                : m.displayName,
          ),
          subtitle: Text(
            m.role == ClubRole.host
                ? 'Host'.i18n
                : m.role == ClubRole.dj
                    ? 'DJ'
                    : (m.isGuestAccount
                        ? 'Guest (Invite)'.i18n
                        : 'Listener'.i18n),
          ),
          trailing: _club.isHost && !isSelf
              ? PopupMenuButton<String>(
                  onSelected: (action) {
                    if (action == 'dj') {
                      _club.setMemberRole(m.id, ClubRole.dj);
                    } else if (action == 'guest') {
                      _club.setMemberRole(m.id, ClubRole.guest);
                    } else if (action == 'kick') {
                      _club.kickMember(m.id);
                    }
                  },
                  itemBuilder: (_) => [
                    if (m.role != ClubRole.dj)
                      PopupMenuItem(value: 'dj', child: Text('Make DJ'.i18n))
                    else
                      PopupMenuItem(
                        value: 'guest',
                        child: Text('Remove DJ'.i18n),
                      ),
                    PopupMenuItem(value: 'kick', child: Text('Remove'.i18n)),
                  ],
                )
              : null,
        );
      },
    );
  }
}

class _RequestGroup {
  final String key;
  final String title;
  final String requestedByName;
  final bool isPlaylistBatch;
  final List<ClubSongRequest> requests;

  _RequestGroup({
    required this.key,
    required this.title,
    required this.requestedByName,
    required this.isPlaylistBatch,
    required this.requests,
  });
}

class _ClubSearchSelection {
  final List<Track> tracks;
  final String? collectionTitle;

  const _ClubSearchSelection({required this.tracks, this.collectionTitle});
}

enum _ClubSearchCategory { tracks, albums, playlists }

class _ClubSongSearchDialog extends StatefulWidget {
  final List<String> allowedPlatforms;
  final bool canQueueDirectly;

  const _ClubSongSearchDialog({
    required this.allowedPlatforms,
    this.canQueueDirectly = false,
  });

  @override
  State<_ClubSongSearchDialog> createState() => _ClubSongSearchDialogState();
}

class _ClubSongSearchDialogState extends State<_ClubSongSearchDialog> {
  final TextEditingController _ctrl = TextEditingController();
  late String _platformId;
  _ClubSearchCategory _category = _ClubSearchCategory.tracks;
  List<Track> _tracks = const [];
  List<Album> _albums = const [];
  List<Playlist> _playlists = const [];
  bool _searching = false;
  bool _loadingCollection = false;
  bool _hasSearched = false;

  @override
  void initState() {
    super.initState();
    _platformId = widget.allowedPlatforms.isNotEmpty
        ? widget.allowedPlatforms.first
        : PlatformRegistry.instance.allPlatforms.first.platformId;
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _search() async {
    final q = _ctrl.text.trim();
    if (q.isEmpty) return;
    final platform = PlatformRegistry.instance.get(_platformId);
    if (platform == null) return;
    setState(() {
      _searching = true;
      _hasSearched = true;
    });
    try {
      final res = await platform.search(q);
      if (!mounted) return;
      setState(() {
        _tracks = res.tracks ?? const [];
        _albums = res.albums ?? const [];
        _playlists = res.playlists ?? const [];
        _searching = false;
      });
    } catch (_) {
      if (mounted) setState(() => _searching = false);
    }
  }

  Future<void> _selectAlbum(Album album) async {
    if (_loadingCollection) return;
    final pid = album.platformId.isNotEmpty ? album.platformId : _platformId;
    final platform = PlatformRegistry.instance.get(pid);
    if (platform == null || album.id == null) return;
    setState(() => _loadingCollection = true);
    try {
      final full = await platform.getAlbum(album.id!);
      final tracks = (full.tracks ?? const <Track>[])
          .map((t) {
            if (t.platformId.isEmpty) t.platformId = pid;
            return t;
          })
          .toList();
      if (!mounted) return;
      if (tracks.isEmpty) {
        Fluttertoast.showToast(msg: 'No tracks found in album'.i18n);
        setState(() => _loadingCollection = false);
        return;
      }
      Navigator.of(context).pop(
        _ClubSearchSelection(
          tracks: tracks,
          collectionTitle: full.title ?? album.title ?? 'Album',
        ),
      );
    } catch (e) {
      if (mounted) {
        Fluttertoast.showToast(msg: 'Failed to load album: $e');
        setState(() => _loadingCollection = false);
      }
    }
  }

  Future<void> _selectPlaylist(Playlist playlist) async {
    if (_loadingCollection) return;
    final pid = playlist.platformId.isNotEmpty
        ? playlist.platformId
        : _platformId;
    final platform = PlatformRegistry.instance.get(pid);
    if (platform == null || playlist.id == null) return;
    setState(() => _loadingCollection = true);
    try {
      final full = await platform.getFullPlaylist(playlist.id!);
      final tracks = (full.tracks ?? const <Track>[])
          .map((t) {
            if (t.platformId.isEmpty) t.platformId = pid;
            return t;
          })
          .toList();
      if (!mounted) return;
      if (tracks.isEmpty) {
        Fluttertoast.showToast(msg: 'No tracks found in playlist'.i18n);
        setState(() => _loadingCollection = false);
        return;
      }
      Navigator.of(context).pop(
        _ClubSearchSelection(
          tracks: tracks,
          collectionTitle: full.title ?? playlist.title ?? 'Playlist',
        ),
      );
    } catch (e) {
      if (mounted) {
        Fluttertoast.showToast(msg: 'Failed to load playlist: $e');
        setState(() => _loadingCollection = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final activeCount = switch (_category) {
      _ClubSearchCategory.tracks => _tracks.length,
      _ClubSearchCategory.albums => _albums.length,
      _ClubSearchCategory.playlists => _playlists.length,
    };
    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 600),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Text(
                    widget.canQueueDirectly
                        ? 'Add to club queue'.i18n
                        : 'Request for club'.i18n,
                    style: const TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close_rounded, size: 20),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
              if (widget.allowedPlatforms.length > 1) ...[
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: widget.allowedPlatforms.map((pid) {
                    final platform = PlatformRegistry.instance.get(pid);
                    final name = platform?.platformName ?? pid;
                    final selected = pid == _platformId;
                    return ChoiceChip(
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      avatar: platform?.buildPlatformIcon(
                        size: 16,
                        color: selected
                            ? cs.onSecondaryContainer
                            : cs.onSurfaceVariant,
                      ),
                      label: Text(
                        name,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w500,
                        ),
                      ),
                      selected: selected,
                      selectedColor: cs.secondaryContainer,
                      backgroundColor: cs.surfaceContainerHigh,
                      side: BorderSide.none,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                      onSelected: (_) {
                        if (_platformId == pid) return;
                        setState(() => _platformId = pid);
                        if (_ctrl.text.trim().isNotEmpty) {
                          _search();
                        }
                      },
                    );
                  }).toList(),
                ),
              ],
              const SizedBox(height: 12),
              SegmentedButton<_ClubSearchCategory>(
                showSelectedIcon: false,
                style: ButtonStyle(
                  visualDensity: VisualDensity.compact,
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                segments: [
                  ButtonSegment(
                    value: _ClubSearchCategory.tracks,
                    label: Text('Tracks'.i18n),
                  ),
                  ButtonSegment(
                    value: _ClubSearchCategory.albums,
                    label: Text('Albums'.i18n),
                  ),
                  ButtonSegment(
                    value: _ClubSearchCategory.playlists,
                    label: Text('Playlists'.i18n),
                  ),
                ],
                selected: {_category},
                onSelectionChanged: (sel) {
                  setState(() => _category = sel.first);
                },
              ),
              const SizedBox(height: 12),
              Container(
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(24),
                ),
                padding: const EdgeInsets.only(left: 16, right: 6),
                child: Row(
                  children: [
                    Icon(
                      Icons.search_rounded,
                      size: 20,
                      color: cs.onSurfaceVariant,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: TextField(
                        controller: _ctrl,
                        autofocus: true,
                        decoration: InputDecoration(
                          hintText: switch (_category) {
                            _ClubSearchCategory.tracks => 'Search tracks...'.i18n,
                            _ClubSearchCategory.albums => 'Search albums...'.i18n,
                            _ClubSearchCategory.playlists =>
                              'Search playlists...'.i18n,
                          },
                          border: InputBorder.none,
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            vertical: 12,
                          ),
                        ),
                        textInputAction: TextInputAction.search,
                        onSubmitted: (_) => _search(),
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 34,
                      height: 34,
                      child: IconButton.filled(
                        onPressed: _searching ? null : _search,
                        padding: EdgeInsets.zero,
                        icon: _searching
                            ? SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: cs.onPrimary,
                                ),
                              )
                            : const Icon(Icons.arrow_forward_rounded, size: 18),
                      ),
                    ),
                  ],
                ),
              ),
              if (_loadingCollection) ...[
                const SizedBox(height: 16),
                const Center(child: CircularProgressIndicator()),
              ] else if (activeCount > 0) ...[
                const SizedBox(height: 12),
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: activeCount,
                    separatorBuilder: (_, _) => const SizedBox(height: 2),
                    itemBuilder: (_, i) {
                      if (_category == _ClubSearchCategory.tracks) {
                        final t = _tracks[i];
                        final art = t.albumArt?.thumb ?? t.albumArt?.full;
                        return _buildSearchTile(
                          cs: cs,
                          artUrl: art,
                          fallbackIcon: Icons.music_note_rounded,
                          title: t.title ?? 'Unknown'.i18n,
                          subtitle: t.artistString ?? '',
                          onTap: () {
                            if (t.platformId.isEmpty) {
                              t.platformId = _platformId;
                            }
                            Navigator.of(context).pop(
                              _ClubSearchSelection(tracks: [t]),
                            );
                          },
                        );
                      } else if (_category == _ClubSearchCategory.albums) {
                        final a = _albums[i];
                        final art = a.art?.thumb ?? a.art?.full;
                        return _buildSearchTile(
                          cs: cs,
                          artUrl: art,
                          fallbackIcon: Icons.album_rounded,
                          title: a.title ?? 'Unknown album'.i18n,
                          subtitle: a.artistString ?? '',
                          onTap: () => _selectAlbum(a),
                        );
                      } else {
                        final p = _playlists[i];
                        final art = p.image?.thumb ?? p.image?.full;
                        final countLabel = p.trackCount != null
                            ? '${p.trackCount} tracks'
                            : (p.user?.name ?? '');
                        return _buildSearchTile(
                          cs: cs,
                          artUrl: art,
                          fallbackIcon: Icons.queue_music_rounded,
                          title: p.title ?? 'Unknown playlist'.i18n,
                          subtitle: countLabel,
                          onTap: () => _selectPlaylist(p),
                        );
                      }
                    },
                  ),
                ),
              ] else if (_hasSearched && !_searching) ...[
                const SizedBox(height: 18),
                Center(
                  child: Text(
                    switch (_category) {
                      _ClubSearchCategory.tracks => 'No tracks found'.i18n,
                      _ClubSearchCategory.albums => 'No albums found'.i18n,
                      _ClubSearchCategory.playlists => 'No playlists found'.i18n,
                    },
                    style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                  ),
                ),
                const SizedBox(height: 4),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSearchTile({
    required ColorScheme cs,
    required String? artUrl,
    required IconData fallbackIcon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.transparent,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: ListTile(
        dense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        leading: artUrl != null
            ? ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: CachedImage(url: artUrl, width: 42, height: 42),
              )
            : Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(fallbackIcon, color: cs.onSurfaceVariant),
              ),
        title: Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontWeight: FontWeight.w500),
        ),
        subtitle: Text(
          subtitle,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
        trailing: Icon(Icons.add_rounded, size: 20, color: cs.primary),
        onTap: onTap,
      ),
    );
  }
}
