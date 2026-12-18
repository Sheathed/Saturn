import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';

import 'music_platform.dart';
import 'platform_registry.dart';

/// Manages the currently active platform and provides a convenient global
/// access point that replaces the old `deezerAPI` singleton.
///
/// The active platform is set from [Settings.activePlatformId] on startup and
/// can be changed by the platform switcher UI.
class PlatformManager extends ChangeNotifier {
  PlatformManager._();
  static final PlatformManager instance = PlatformManager._();

  static final _log = Logger('PlatformManager');

  /// Special switcher value representing "All Platforms" mixed view.
  static const String allPlatformsId = 'all';

  MusicPlatform? _active;
  bool _allPlatformsSelected = false;

  /// Whether "All Platforms" mixed view is selected for pages that support it.
  /// Kept separate from [active] so single-platform pages always have a valid
  /// active [MusicPlatform].
  bool get isAllPlatformsSelected => _allPlatformsSelected;

  /// Returns [allPlatformsId] when [isAllPlatformsSelected] is true, otherwise
  /// [activePlatformId].
  String get effectiveViewPlatformId =>
      _allPlatformsSelected ? allPlatformsId : activePlatformId;

  /// The currently active platform. Throws if not yet initialized.
  MusicPlatform get active {
    assert(_active != null,
        'PlatformManager.initialize() must be called before accessing .active');
    return _active!;
  }

  /// Get a specific platform by ID, or fall back to active.
  MusicPlatform getPlatform(String platformId) {
    return PlatformRegistry.instance.get(platformId) ?? active;
  }

  String get activePlatformId => _active!.platformId;

  bool get isInitialized => _active != null;

  int _loggedInCount = 0;
  int get loggedInCount => _loggedInCount;
  bool get hasMultipleLoggedInPlatforms => _loggedInCount > 1;
  int _authenticationRevision = 0;
  int get authenticationRevision => _authenticationRevision;
  int _authenticationRequest = 0;

  Future<void> refreshLoggedInStatus({bool forceNotify = false}) async {
    final request = ++_authenticationRequest;
    var changed = forceNotify;
    try {
      final list = await PlatformRegistry.instance.loggedInPlatforms;
      if (request != _authenticationRequest) return;
      if (_loggedInCount != list.length) {
        _loggedInCount = list.length;
        changed = true;
      }
    } catch (_) {}
    if (request != _authenticationRequest) return;
    if (changed) {
      _authenticationRevision++;
      notifyListeners();
    }
  }

  /// Toggle "All Platforms" mixed view (without changing [active]).
  void setAllPlatformsSelected(bool selected) {
    if (_allPlatformsSelected == selected) return;
    _log.info('All-platforms view set to: $selected');
    _allPlatformsSelected = selected;
    notifyListeners();
  }

  /// Switch to [platformId] as the active platform.
  /// The platform must already be registered in [PlatformRegistry].
  ///
  /// Preserves [isAllPlatformsSelected] unless [clearAllPlatforms] is true,
  /// so switching platforms on single-platform pages (like Home or Search)
  /// does not reset the user's All Platforms selection on Library pages.
  void switchPlatform(String platformId, {bool clearAllPlatforms = false}) {
    final platform = PlatformRegistry.instance.get(platformId);
    if (platform == null) {
      _log.severe('Cannot switch to unknown platform: $platformId');
      throw ArgumentError('Platform "$platformId" is not registered.');
    }
    _log.info('Switching active platform to: $platformId');
    _active = platform;
    if (clearAllPlatforms) {
      _allPlatformsSelected = false;
    }
    refreshLoggedInStatus();
    notifyListeners();
  }

  /// Initialize from a saved [platformId].  Falls back to the first registered
  /// platform if [platformId] is null or unknown.
  void initialize({String? platformId, bool allPlatformsSelected = false}) {
    _allPlatformsSelected = allPlatformsSelected;
    final all = PlatformRegistry.instance.allPlatforms;
    if (all.isEmpty) {
      throw StateError('No platforms registered. Call PlatformRegistry.instance.register() first.');
    }

    if (platformId != null) {
      final p = PlatformRegistry.instance.get(platformId);
      if (p != null) {
        _active = p;
        _log.info('Active platform initialized to: $platformId');
        return;
      }
      _log.warning('Saved platform "$platformId" not found, falling back.');
    }

    _active = all.first;
    _log.info('Active platform defaulting to: ${_active!.platformId}');
    refreshLoggedInStatus();
  }
}
