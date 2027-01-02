import 'dart:async';
import 'dart:convert';
import 'package:universal_io/io.dart';

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
import 'package:logging/logging.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import 'app_config.dart';
import 'rpc_service.dart';

class UpdateService extends ChangeNotifier {
  UpdateService._();

  static final UpdateService instance = UpdateService._();
  static const _releaseUrl =
      'https://api.github.com/repos/Sheathed/Saturn/releases/latest';
  static const _releasesUrl =
      'https://api.github.com/repos/Sheathed/Saturn/releases?per_page=100';
  static const _notificationChannelId = 'saturn_updates';
  static const _notificationChannelName = 'Updates';
  static const _notificationId = 7401;
  static const _androidUpdaterChannel = MethodChannel('s.s.saturn/updater');

  final FlutterLocalNotificationsPlugin _notifications =
      FlutterLocalNotificationsPlugin();
  Future<void>? _checkInProgress;
  bool _notificationSetup = false;
  bool _notifyWhenReady = false;

  bool isChecking = false;
  String? currentVersion;
  String? latestVersion;
  String? changelog;
  String? releasePageUrl;
  String? downloadAssetUrl;
  String? downloadAssetName;
  String? errorMessage;

  bool isDownloading = false;
  bool isInstalling = false;
  double? downloadProgress;
  String? downloadError;
  String? downloadedFilePath;
  String? _downloadedVersion;
  Timer? _installCooldownTimer;

  bool get updateAvailable =>
      latestVersion != null &&
      currentVersion != null &&
      compareVersions(latestVersion!, currentVersion!) > 0;

  bool get canDirectInstall =>
      !kIsWeb &&
      (Platform.isWindows || Platform.isAndroid) &&
      downloadAssetUrl != null &&
      downloadAssetName != null;

  bool get hasDownloadedCurrentUpdate =>
      downloadedFilePath != null &&
      _downloadedVersion != null &&
      _downloadedVersion == latestVersion &&
      File(downloadedFilePath!).existsSync();

  Future<void> checkForUpdates({bool notifyIfAvailable = false}) {
    _notifyWhenReady = _notifyWhenReady || notifyIfAvailable;
    final existing = _checkInProgress;
    if (existing != null) return existing;
    isChecking = true;
    errorMessage = null;
    notifyListeners();
    final check = _performCheck();
    _checkInProgress = check.whenComplete(() {
      isChecking = false;
      _checkInProgress = null;
      notifyListeners();
    });
    return _checkInProgress!;
  }

  Future<void> _performCheck() async {
    try {
      final info = await PackageInfo.fromPlatform();
      final isPrereleaseBuild =
          appBuildFlavor == 'canary' || appBuildFlavor == 'dev';
      final response = await http
          .get(
            Uri.parse(isPrereleaseBuild ? _releasesUrl : _releaseUrl),
            headers: const {'Accept': 'application/vnd.github+json'},
          )
          .timeout(const Duration(seconds: 12));
      if (response.statusCode != 200) {
        throw HttpException('GitHub returned HTTP ${response.statusCode}');
      }
      final decoded = jsonDecode(response.body);
      final Map<String, dynamic> data;
      if (isPrereleaseBuild) {
        final releases = decoded as List<dynamic>;
        final prereleases = releases
            .cast<Map<String, dynamic>>()
            .where(
              (release) =>
                  release['prerelease'] == true && release['draft'] != true,
            )
            .toList();
        final flavorTag = '-$appBuildFlavor';
        final matchingFlavor = prereleases.where((release) {
          final tagName = (release['tag_name'] as String? ?? '').toLowerCase();
          return tagName.contains(flavorTag);
        }).toList();
        final candidates = matchingFlavor.isNotEmpty
            ? matchingFlavor
            : prereleases;
        if (candidates.isEmpty) {
          throw const FormatException('No prerelease was found.');
        }
        data = candidates.first;
      } else {
        data = decoded as Map<String, dynamic>;
      }
      final tag = data['tag_name'] as String?;
      if (tag == null || tag.trim().isEmpty) {
        throw const FormatException('Release response had no version tag.');
      }
      final installedVersion = info.version.split('+').first;
      final existingFlavorSuffix = RegExp(
        r'-(?:canary|dev)\.\d+$',
        caseSensitive: false,
      );
      currentVersion = isPrereleaseBuild &&
              !existingFlavorSuffix.hasMatch(installedVersion)
          ? '$installedVersion-$appBuildFlavor.${info.buildNumber}'
          : installedVersion;
      latestVersion = tag.replaceFirst(RegExp(r'^v'), '');
      changelog = data['body'] as String?;
      releasePageUrl = data['html_url'] as String?;
      final asset = await _selectDownloadAsset(data['assets']);
      downloadAssetUrl = asset?.url;
      downloadAssetName = asset?.name;
      if (_downloadedVersion != latestVersion) {
        downloadedFilePath = null;
        _downloadedVersion = null;
      }
      errorMessage = null;

      if (_notifyWhenReady && updateAvailable) {
        await _notifyNewVersion(latestVersion!);
      }
    } catch (error, stackTrace) {
      errorMessage = error.toString();
      Logger.root.warning(
        'Could not check for updates: $error',
        error,
        stackTrace,
      );
    } finally {
      _notifyWhenReady = false;
    }
  }

  Future<({String name, String url})?> _selectDownloadAsset(
    dynamic rawAssets,
  ) async {
    if (kIsWeb || rawAssets is! List) return null;
    final assets = <({String name, String url})>[];
    for (final entry in rawAssets) {
      if (entry is! Map) continue;
      final name = entry['name']?.toString();
      final url = entry['browser_download_url']?.toString();
      if (name != null &&
          name.isNotEmpty &&
          url != null &&
          url.isNotEmpty) {
        assets.add((name: name, url: url));
      }
    }
    if (assets.isEmpty) return null;

    if (Platform.isWindows) {
      for (final asset in assets) {
        final lower = asset.name.toLowerCase();
        if (lower.endsWith('.exe') &&
            lower.contains('windows') &&
            lower.contains('setup')) {
          return asset;
        }
      }
      for (final asset in assets) {
        final lower = asset.name.toLowerCase();
        if (lower.endsWith('.exe') && lower.contains('windows')) {
          return asset;
        }
      }
      return null;
    }

    if (Platform.isAndroid) {
      final apkAssets = assets
          .where((a) => a.name.toLowerCase().endsWith('.apk'))
          .toList();
      if (apkAssets.isEmpty) return null;
      try {
        final androidInfo = await DeviceInfoPlugin().androidInfo;
        for (final abi in androidInfo.supportedAbis) {
          final lowerAbi = abi.toLowerCase();
          for (final asset in apkAssets) {
            if (asset.name.toLowerCase().contains(lowerAbi)) {
              return asset;
            }
          }
        }
      } catch (e) {
        Logger.root.warning('Could not inspect Android ABIs for update: $e');
      }
      // Fallback: prefer arm64-v8a or universal apk if ABI detection failed.
      for (final asset in apkAssets) {
        if (asset.name.toLowerCase().contains('arm64-v8a')) return asset;
      }
      return apkAssets.first;
    }

    return null;
  }

  /// Downloads the platform installer (Windows Inno Setup `.exe` or Android
  /// ABI-matched `.apk`) and launches it.
  Future<void> downloadAndInstallUpdate() async {
    if (isDownloading || isInstalling || !canDirectInstall) return;

    final url = downloadAssetUrl!;
    final assetName = downloadAssetName!;
    final version = latestVersion;

    downloadError = null;
    if (hasDownloadedCurrentUpdate) {
      await _launchInstaller(File(downloadedFilePath!));
      return;
    }

    isDownloading = true;
    downloadProgress = 0.0;
    notifyListeners();

    final client = http.Client();
    File? partFile;
    try {
      final Directory updatesDir;
      if (Platform.isAndroid) {
        final cacheDir = await getTemporaryDirectory();
        updatesDir = Directory(
          '${cacheDir.path}${Platform.pathSeparator}updates',
        );
      } else {
        updatesDir = Directory(
          '${Directory.systemTemp.path}${Platform.pathSeparator}saturn_updates',
        );
      }
      if (!await updatesDir.exists()) {
        await updatesDir.create(recursive: true);
      }

      final safeName = assetName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      final targetFile = File(
        '${updatesDir.path}${Platform.pathSeparator}$safeName',
      );
      partFile = File('${targetFile.path}.part');
      if (await partFile.exists()) {
        await partFile.delete();
      }

      final request = http.Request('GET', Uri.parse(url))
        ..headers['Accept'] = 'application/octet-stream';
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) {
        throw HttpException('Download failed (HTTP ${response.statusCode})');
      }

      final totalBytes = response.contentLength ?? -1;
      var receivedBytes = 0;
      var lastNotifiedAt = DateTime.now();
      final sink = partFile.openWrite();
      try {
        await for (final chunk in response.stream) {
          sink.add(chunk);
          receivedBytes += chunk.length;
          final now = DateTime.now();
          if (now.difference(lastNotifiedAt).inMilliseconds >= 100) {
            lastNotifiedAt = now;
            downloadProgress = totalBytes > 0
                ? (receivedBytes / totalBytes).clamp(0.0, 1.0)
                : null;
            notifyListeners();
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      if (await targetFile.exists()) {
        await targetFile.delete();
      }
      await partFile.rename(targetFile.path);
      partFile = null;

      downloadedFilePath = targetFile.path;
      _downloadedVersion = version;
      downloadProgress = 1.0;
      isDownloading = false;
      notifyListeners();

      await _launchInstaller(targetFile);
    } catch (error, stackTrace) {
      Logger.root.warning(
        'Failed to download update: $error',
        error,
        stackTrace,
      );
      if (partFile != null && await partFile.exists()) {
        try {
          await partFile.delete();
        } catch (_) {}
      }
      downloadError = error.toString();
      isDownloading = false;
      downloadProgress = null;
      notifyListeners();
    } finally {
      client.close();
    }
  }

  Future<void> _launchInstaller(File installerFile) async {
    _installCooldownTimer?.cancel();
    isInstalling = true;
    downloadError = null;
    notifyListeners();
    try {
      if (Platform.isWindows) {
        // Inno Setup zero-click silent update:
        // /SILENT shows progress only, /SP- skips confirmation,
        // /SUPPRESSMSGBOXES suppresses prompts, /NORESTART avoids reboot,
        // /CLOSEAPPLICATIONS + /FORCECLOSEAPPLICATIONS closes Saturn cleanly,
        // /RESTARTAPPLICATIONS relaunches Saturn once updated.
        // Launch via PowerShell Start-Process (ShellExecuteEx) with
        // -EncodedCommand (UTF-16LE base64) so quoting/spaces never break and
        // UAC elevation works cleanly for Program Files installs.
        final escapedPath = installerFile.path.replaceAll("'", "''");
        final script =
            "\$ErrorActionPreference = 'Stop'\n"
            "Start-Process -FilePath '$escapedPath' -ArgumentList @("
            "'/SILENT','/SP-','/SUPPRESSMSGBOXES','/NORESTART',"
            "'/CLOSEAPPLICATIONS','/FORCECLOSEAPPLICATIONS','/RESTARTAPPLICATIONS'"
            ')';
        final encoded = _encodePowerShellCommand(script);
        final res = await Process.run(
          'powershell.exe',
          [
            '-NoProfile',
            '-NonInteractive',
            '-WindowStyle',
            'Hidden',
            '-EncodedCommand',
            encoded,
          ],
        );
        if (res.exitCode != 0) {
          final stderrText = res.stderr.toString().trim();
          throw ProcessException(
            'powershell.exe',
            const ['-EncodedCommand'],
            stderrText.isNotEmpty
                ? stderrText
                : 'Installer failed to launch (exit ${res.exitCode})',
            res.exitCode,
          );
        }
        // Keep the button disabled while Inno Setup closes and updates Saturn.
        // Re-enable after a cooldown in case the user is running from a zip or
        // cancels the installer.
        _installCooldownTimer = Timer(const Duration(seconds: 15), () {
          if (isInstalling) {
            isInstalling = false;
            notifyListeners();
          }
        });
        return;
      }

      if (Platform.isAndroid) {
        final status = await _androidUpdaterChannel.invokeMethod<String>(
          'installApk',
          {'path': installerFile.path},
        );
        if (status == 'permission_required') {
          isInstalling = false;
          downloadError =
              'Allow "Install unknown apps" for Saturn, then tap Install update again.';
          notifyListeners();
          return;
        }
        _installCooldownTimer = Timer(const Duration(seconds: 3), () {
          if (isInstalling) {
            isInstalling = false;
            notifyListeners();
          }
        });
        return;
      }
      isInstalling = false;
      notifyListeners();
    } catch (error, stackTrace) {
      Logger.root.warning(
        'Failed to launch update installer: $error',
        error,
        stackTrace,
      );
      _installCooldownTimer?.cancel();
      isInstalling = false;
      downloadError = error.toString();
      notifyListeners();
    }
  }

  static String _encodePowerShellCommand(String script) {
    final units = script.codeUnits;
    final bytes = Uint8List(units.length * 2);
    for (var i = 0; i < units.length; i++) {
      bytes[i * 2] = units[i] & 0xFF;
      bytes[i * 2 + 1] = (units[i] >> 8) & 0xFF;
    }
    return base64Encode(bytes);
  }

  int compareVersions(String left, String right) {
    final leftParts = RegExp(
      r'\d+',
    ).allMatches(left.split('+').first).map((match) => int.parse(match[0]!));
    final rightParts = RegExp(
      r'\d+',
    ).allMatches(right.split('+').first).map((match) => int.parse(match[0]!));
    final a = leftParts.toList();
    final b = rightParts.toList();
    final length = a.length > b.length ? a.length : b.length;
    for (var index = 0; index < length; index++) {
      final comparison = (index < a.length ? a[index] : 0).compareTo(
        index < b.length ? b[index] : 0,
      );
      if (comparison != 0) return comparison;
    }
    return 0;
  }

  Future<void> _initializeNotifications() async {
    if (_notificationSetup) return;
    final initialization = InitializationSettings(
      android: const AndroidInitializationSettings('@mipmap/ic_launcher'),
      iOS: DarwinInitializationSettings(
        notificationCategories: DiscordRPCService.darwinNotificationCategories,
      ),
      macOS: DarwinInitializationSettings(
        notificationCategories: DiscordRPCService.darwinNotificationCategories,
      ),
      linux: const LinuxInitializationSettings(defaultActionName: 'Open'),
      windows: const WindowsInitializationSettings(
        appName: 'Saturn',
        appUserModelId: 's.s.saturn.SaturnApp',
        guid: 'a4c71c7a-7785-4f87-a9b6-46c817fd2d12',
      ),
    );
    await _notifications.initialize(
      settings: initialization,
      onDidReceiveNotificationResponse: (response) {
        if (DiscordRPCService.handleNotificationResponse(response)) return;
        final url = response.payload ?? releasePageUrl;
        if (url == null) return;
        final uri = Uri.tryParse(url);
        if (uri != null) {
          unawaited(launchUrl(uri, mode: LaunchMode.externalApplication));
        }
      },
      onDidReceiveBackgroundNotificationResponse:
          saturnJoinNotificationBackgroundHandler,
    );
    if (Platform.isAndroid) {
      await _notifications
          .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin
          >()
          ?.createNotificationChannel(
            const AndroidNotificationChannel(
              _notificationChannelId,
              _notificationChannelName,
              description: 'Notifications about Saturn updates',
              importance: Importance.high,
            ),
          );
    } else if (Platform.isIOS) {
      await _notifications
          .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin
          >()
          ?.requestPermissions(alert: true, badge: false, sound: false);
    } else if (Platform.isMacOS) {
      await _notifications
          .resolvePlatformSpecificImplementation<
            MacOSFlutterLocalNotificationsPlugin
          >()
          ?.requestPermissions(alert: true, badge: false, sound: false);
    }
    _notificationSetup = true;
  }

  Future<void> _notifyNewVersion(String version) async {
    try {
      final supportDirectory = await getFlavorSupportDirectory();
      final marker = File(
        '${supportDirectory.path}${Platform.pathSeparator}update-notified-version.txt',
      );
      if (await marker.exists() &&
          (await marker.readAsString()).trim() == version) {
        return;
      }
      await _initializeNotifications();
      await _notifications.show(
        id: _notificationId,
        title: 'Saturn update available',
        body: 'Version $version is ready. Tap to view the release notes.',
        payload: releasePageUrl,
        notificationDetails: const NotificationDetails(
          android: AndroidNotificationDetails(
            _notificationChannelId,
            _notificationChannelName,
            channelDescription: 'Notifications about Saturn updates',
            importance: Importance.high,
            priority: Priority.high,
            icon: 'ic_logo',
          ),
          iOS: DarwinNotificationDetails(),
          macOS: DarwinNotificationDetails(),
          linux: LinuxNotificationDetails(defaultActionName: 'Open'),
          windows: WindowsNotificationDetails(),
        ),
      );
      await marker.writeAsString(version, flush: true);
    } catch (error, stackTrace) {
      Logger.root.warning(
        'Could not show update notification: $error',
        error,
        stackTrace,
      );
    }
  }
}
