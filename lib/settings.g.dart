// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'settings.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

Settings _$SettingsFromJson(Map<String, dynamic> json) =>
    Settings(
        downloadPath: json['downloadPath'] as String?,
        arl: json['arl'] as String?,
      )
      ..language = json['language'] as String?
      ..autoFlipRtl = json['autoFlipRtl'] as bool? ?? true
      ..flipUi = json['flipUi'] as bool? ?? false
      ..ignoreInterruptions = json['ignoreInterruptions'] as bool? ?? false
      ..pauseOnTaskRemoved = json['pauseOnTaskRemoved'] as bool? ?? false
      ..enableEqualizer = json['enableEqualizer'] as bool? ?? false
      ..equalizerBands =
          (json['equalizerBands'] as List<dynamic>?)
              ?.map((e) => (e as num).toDouble())
              .toList() ??
          [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0]
      ..crossfadeSeconds = (json['crossfadeSeconds'] as num?)?.toDouble() ?? 0.0
      ..enableNormalization = json['enableNormalization'] as bool? ?? true
      ..normalizationTargetLufs =
          (json['normalizationTargetLufs'] as num?)?.toDouble() ?? -14.0
      ..enableExclusiveMode = json['enableExclusiveMode'] as bool? ?? false
      ..audioOutputDevice = json['audioOutputDevice'] as String?
      ..songRecognitionDeviceId = json['songRecognitionDeviceId'] as String?
      ..songRecognitionDeviceIsOutput =
          json['songRecognitionDeviceIsOutput'] as bool?
      ..clubDisplayName = json['clubDisplayName'] as String?
      ..clubAvatarUrl = json['clubAvatarUrl'] as String?
      ..clubServerUrl = json['clubServerUrl'] as String?
      ..enableBitPerfectMode = json['enableBitPerfectMode'] as bool? ?? false
      ..enableVisualizer = json['enableVisualizer'] as bool? ?? true
      ..visualizerStyle = json['visualizerStyle'] as String? ?? 'bars'
      ..eastereggsDisabled = json['eastereggsDisabled'] as bool? ?? false
      ..newYearBannerSyncedYear =
          (json['newYearBannerSyncedYear'] as num?)?.toInt() ?? 0
      ..spacebarPlaybackToggle = json['spacebarPlaybackToggle'] as bool? ?? true
      ..playerVolume = (json['playerVolume'] as num?)?.toDouble() ?? 1.0
      ..mobileVolumeBoost =
          (json['mobileVolumeBoost'] as num?)?.toDouble() ?? 0.0
      ..privateSoundCloudRelayEnabled =
          json['privateSoundCloudRelayEnabled'] as bool? ?? false
      ..privateSoundCloudRelayUrl = json['privateSoundCloudRelayUrl'] as String?
      ..privateSoundCloudRelayToken =
          json['privateSoundCloudRelayToken'] as String?
      ..wifiQuality =
          $enumDecodeNullable(_$AudioQualityEnumMap, json['wifiQuality']) ??
          AudioQuality.MP3_320
      ..mobileQuality =
          $enumDecodeNullable(_$AudioQualityEnumMap, json['mobileQuality']) ??
          AudioQuality.MP3_128
      ..offlineQuality =
          $enumDecodeNullable(_$AudioQualityEnumMap, json['offlineQuality']) ??
          AudioQuality.FLAC
      ..downloadQuality =
          $enumDecodeNullable(_$AudioQualityEnumMap, json['downloadQuality']) ??
          AudioQuality.FLAC
      ..downloadFilename =
          json['downloadFilename'] as String? ?? '%artist% - %title%'
      ..albumFolder = json['albumFolder'] as bool? ?? true
      ..artistFolder = json['artistFolder'] as bool? ?? true
      ..albumDiscFolder = json['albumDiscFolder'] as bool? ?? false
      ..overwriteDownload = json['overwriteDownload'] as bool? ?? false
      ..downloadThreads = (json['downloadThreads'] as num?)?.toInt() ?? 2
      ..playlistFolder = json['playlistFolder'] as bool? ?? false
      ..downloadLyrics = json['downloadLyrics'] as bool? ?? true
      ..downloadEnhancedLrc = json['downloadEnhancedLrc'] as bool? ?? false
      ..downloadLyricsTranslationMode =
          json['downloadLyricsTranslationMode'] as String? ?? 'none'
      ..saveOfflineTrackLyrics =
          json['saveOfflineTrackLyrics'] as bool? ?? false
      ..downloadLyricsProviders =
          (json['downloadLyricsProviders'] as List<dynamic>?)
              ?.map((e) => e as String)
              .toList() ??
          [
            'platform:origin',
            'lrclib',
            'musixmatch',
            'netease',
            'kugou',
            'qq',
            'genius',
          ]
      ..trackCover = json['trackCover'] as bool? ?? false
      ..albumCover = json['albumCover'] as bool? ?? true
      ..nomediaFiles = json['nomediaFiles'] as bool? ?? false
      ..artistSeparator = json['artistSeparator'] as String? ?? ', '
      ..singletonFilename =
          json['singletonFilename'] as String? ?? '%artist% - %title%'
      ..albumArtResolution =
          (json['albumArtResolution'] as num?)?.toInt() ?? 1400
      ..tags =
          (json['tags'] as List<dynamic>?)?.map((e) => e as String).toList() ??
          [
            'title',
            'album',
            'artist',
            'track',
            'disc',
            'albumArtist',
            'date',
            'label',
            'isrc',
            'upc',
            'trackTotal',
            'bpm',
            'lyrics',
            'genre',
            'contributors',
            'art',
          ]
      ..theme =
          $enumDecodeNullable(_$ThemesEnumMap, json['theme']) ??
          Themes.MaterialYouPrimary
      ..darkMode = json['darkMode'] as bool? ?? true
      ..useSystemTheme = json['useSystemTheme'] as bool? ?? false
      ..colorGradientBackground =
          json['colorGradientBackground'] as bool? ?? false
      ..blurPlayerBackground = json['blurPlayerBackground'] as bool? ?? true
      ..selectablePlayerText = json['selectablePlayerText'] as bool? ?? false
      ..themeAdditonalItems = json['themeAdditonalItems'] as bool? ?? true
      ..font = json['font'] as String? ?? 'Deezer'
      ..keepSidebarOpen = json['keepSidebarOpen'] as bool? ?? false
      ..keepSidebarClosed = json['keepSidebarClosed'] as bool? ?? false
      ..sidebarExpandedWidth =
          (json['sidebarExpandedWidth'] as num?)?.toDouble() ?? 256.0
      ..displayMode = (json['displayMode'] as num?)?.toInt()
      ..primaryColor = Settings._colorFromJson(
        (json['primaryColor'] as num?)?.toInt(),
      )
      ..useArtColor = json['useArtColor'] as bool? ?? true
      ..cropMediaArtwork = json['cropMediaArtwork'] as bool? ?? true
      ..cropDownloadArtwork = json['cropDownloadArtwork'] as bool? ?? false
      ..deezerLanguage = json['deezerLanguage'] as String? ?? 'en'
      ..deezerCountry = json['deezerCountry'] as String? ?? 'US'
      ..logListen = json['logListen'] as bool? ?? true
      ..platformLogListen =
          (json['platformLogListen'] as Map<String, dynamic>?)?.map(
            (k, e) => MapEntry(k, e as bool),
          ) ??
          <String, bool>{}
      ..proxyAddress = json['proxyAddress'] as String?
      ..proxyUsername = json['proxyUsername'] as String?
      ..proxyPassword = json['proxyPassword'] as String?
      ..lastFMUsername = json['lastFMUsername'] as String?
      ..lastFMPassword = json['lastFMPassword'] as String?
      ..lastFMAPIKey = json['lastFMAPIKey'] as String?
      ..lastFMAPISecret = json['lastFMAPISecret'] as String?
      ..lastFMScrobbleThresholdPercent =
          (json['lastFMScrobbleThresholdPercent'] as num?)?.toInt() ?? 50
      ..enableDiscordRPC = json['enableDiscordRPC'] as bool? ?? false
      ..discordRpcDisplayMode =
          json['discordRpcDisplayMode'] as String? ?? 'details'
      ..discordRpcCustomTemplate =
          json['discordRpcCustomTemplate'] as String? ?? '%title% — %artist%'
      ..discordRpcShowArtistPic =
          json['discordRpcShowArtistPic'] as bool? ?? false
      ..discordOAuthAccessToken = json['discordOAuthAccessToken'] as String?
      ..discordOAuthRefreshToken = json['discordOAuthRefreshToken'] as String?
      ..discordOAuthExpiresAtMs =
          (json['discordOAuthExpiresAtMs'] as num?)?.toInt()
      ..discordOAuthUsername = json['discordOAuthUsername'] as String?
      ..noPremium = json['noPremium'] as bool? ?? false
      ..tier = json['tier'] as String?
      ..activePlatformId = json['activePlatformId'] as String? ?? 'deezer'
      ..allPlatformsSelected = json['allPlatformsSelected'] as bool? ?? false
      ..historyTabPlatformId = json['historyTabPlatformId'] as String? ?? ''
      ..platformConfigs = json['platformConfigs'] as Map<String, dynamic>? ?? {}
      ..lyricsChoices =
          (json['lyricsChoices'] as Map<String, dynamic>?)?.map(
            (k, e) => MapEntry(k, e as String),
          ) ??
          {}
      ..lyricsSearchTerms =
          (json['lyricsSearchTerms'] as Map<String, dynamic>?)?.map(
            (k, e) => MapEntry(k, e as String),
          ) ??
          {}
      ..lyricsTranslationVisibility =
          (json['lyricsTranslationVisibility'] as Map<String, dynamic>?)?.map(
            (k, e) => MapEntry(k, e as bool),
          ) ??
          {}
      ..lyricsRomanizationVisibility =
          (json['lyricsRomanizationVisibility'] as Map<String, dynamic>?)?.map(
            (k, e) => MapEntry(k, e as bool),
          ) ??
          {}
      ..connectServerUrl = json['connectServerUrl'] as String?
      ..connectDeviceToken = json['connectDeviceToken'] as String?
      ..connectDeviceId = json['connectDeviceId'] as String?
      ..connectDeviceName = json['connectDeviceName'] as String?
      ..connectUsername = json['connectUsername'] as String?
      ..connectSyncSettings = json['connectSyncSettings'] as bool? ?? true
      ..connectSettingsNotSynced =
          (json['connectSettingsNotSynced'] as List<dynamic>?)
              ?.map((e) => e as String)
              .toList() ??
          ['language']
      ..connectSyncHistory = json['connectSyncHistory'] as bool? ?? true
      ..connectSyncPlaylists = json['connectSyncPlaylists'] as bool? ?? true
      ..connectSyncAccounts = json['connectSyncAccounts'] as bool? ?? false;

Map<String, dynamic> _$SettingsToJson(Settings instance) => <String, dynamic>{
  'language': instance.language,
  'autoFlipRtl': instance.autoFlipRtl,
  'flipUi': instance.flipUi,
  'ignoreInterruptions': instance.ignoreInterruptions,
  'pauseOnTaskRemoved': instance.pauseOnTaskRemoved,
  'enableEqualizer': instance.enableEqualizer,
  'equalizerBands': instance.equalizerBands,
  'crossfadeSeconds': instance.crossfadeSeconds,
  'enableNormalization': instance.enableNormalization,
  'normalizationTargetLufs': instance.normalizationTargetLufs,
  'enableExclusiveMode': instance.enableExclusiveMode,
  'audioOutputDevice': instance.audioOutputDevice,
  'songRecognitionDeviceId': instance.songRecognitionDeviceId,
  'songRecognitionDeviceIsOutput': instance.songRecognitionDeviceIsOutput,
  'clubDisplayName': instance.clubDisplayName,
  'clubAvatarUrl': instance.clubAvatarUrl,
  'clubServerUrl': instance.clubServerUrl,
  'enableBitPerfectMode': instance.enableBitPerfectMode,
  'enableVisualizer': instance.enableVisualizer,
  'visualizerStyle': instance.visualizerStyle,
  'eastereggsDisabled': instance.eastereggsDisabled,
  'newYearBannerSyncedYear': instance.newYearBannerSyncedYear,
  'spacebarPlaybackToggle': instance.spacebarPlaybackToggle,
  'playerVolume': instance.playerVolume,
  'mobileVolumeBoost': instance.mobileVolumeBoost,
  'privateSoundCloudRelayEnabled': instance.privateSoundCloudRelayEnabled,
  'privateSoundCloudRelayUrl': instance.privateSoundCloudRelayUrl,
  'privateSoundCloudRelayToken': instance.privateSoundCloudRelayToken,
  'wifiQuality': _$AudioQualityEnumMap[instance.wifiQuality]!,
  'mobileQuality': _$AudioQualityEnumMap[instance.mobileQuality]!,
  'offlineQuality': _$AudioQualityEnumMap[instance.offlineQuality]!,
  'downloadQuality': _$AudioQualityEnumMap[instance.downloadQuality]!,
  'downloadPath': instance.downloadPath,
  'downloadFilename': instance.downloadFilename,
  'albumFolder': instance.albumFolder,
  'artistFolder': instance.artistFolder,
  'albumDiscFolder': instance.albumDiscFolder,
  'overwriteDownload': instance.overwriteDownload,
  'downloadThreads': instance.downloadThreads,
  'playlistFolder': instance.playlistFolder,
  'downloadLyrics': instance.downloadLyrics,
  'downloadEnhancedLrc': instance.downloadEnhancedLrc,
  'downloadLyricsTranslationMode': instance.downloadLyricsTranslationMode,
  'saveOfflineTrackLyrics': instance.saveOfflineTrackLyrics,
  'downloadLyricsProviders': instance.downloadLyricsProviders,
  'trackCover': instance.trackCover,
  'albumCover': instance.albumCover,
  'nomediaFiles': instance.nomediaFiles,
  'artistSeparator': instance.artistSeparator,
  'singletonFilename': instance.singletonFilename,
  'albumArtResolution': instance.albumArtResolution,
  'tags': instance.tags,
  'theme': _$ThemesEnumMap[instance.theme]!,
  'darkMode': instance.darkMode,
  'useSystemTheme': instance.useSystemTheme,
  'colorGradientBackground': instance.colorGradientBackground,
  'blurPlayerBackground': instance.blurPlayerBackground,
  'selectablePlayerText': instance.selectablePlayerText,
  'themeAdditonalItems': instance.themeAdditonalItems,
  'font': instance.font,
  'keepSidebarOpen': instance.keepSidebarOpen,
  'keepSidebarClosed': instance.keepSidebarClosed,
  'sidebarExpandedWidth': instance.sidebarExpandedWidth,
  'displayMode': instance.displayMode,
  'primaryColor': Settings._colorToJson(instance.primaryColor),
  'useArtColor': instance.useArtColor,
  'cropMediaArtwork': instance.cropMediaArtwork,
  'cropDownloadArtwork': instance.cropDownloadArtwork,
  'deezerLanguage': instance.deezerLanguage,
  'deezerCountry': instance.deezerCountry,
  'logListen': instance.logListen,
  'platformLogListen': instance.platformLogListen,
  'proxyAddress': instance.proxyAddress,
  'proxyUsername': instance.proxyUsername,
  'proxyPassword': instance.proxyPassword,
  'lastFMUsername': instance.lastFMUsername,
  'lastFMPassword': instance.lastFMPassword,
  'lastFMAPIKey': instance.lastFMAPIKey,
  'lastFMAPISecret': instance.lastFMAPISecret,
  'lastFMScrobbleThresholdPercent': instance.lastFMScrobbleThresholdPercent,
  'enableDiscordRPC': instance.enableDiscordRPC,
  'discordRpcDisplayMode': instance.discordRpcDisplayMode,
  'discordRpcCustomTemplate': instance.discordRpcCustomTemplate,
  'discordRpcShowArtistPic': instance.discordRpcShowArtistPic,
  'discordOAuthAccessToken': instance.discordOAuthAccessToken,
  'discordOAuthRefreshToken': instance.discordOAuthRefreshToken,
  'discordOAuthExpiresAtMs': instance.discordOAuthExpiresAtMs,
  'discordOAuthUsername': instance.discordOAuthUsername,
  'noPremium': instance.noPremium,
  'tier': instance.tier,
  'activePlatformId': instance.activePlatformId,
  'allPlatformsSelected': instance.allPlatformsSelected,
  'historyTabPlatformId': instance.historyTabPlatformId,
  'platformConfigs': instance.platformConfigs,
  'lyricsChoices': instance.lyricsChoices,
  'lyricsSearchTerms': instance.lyricsSearchTerms,
  'lyricsTranslationVisibility': instance.lyricsTranslationVisibility,
  'lyricsRomanizationVisibility': instance.lyricsRomanizationVisibility,
  'connectServerUrl': instance.connectServerUrl,
  'connectDeviceToken': instance.connectDeviceToken,
  'connectDeviceId': instance.connectDeviceId,
  'connectDeviceName': instance.connectDeviceName,
  'connectUsername': instance.connectUsername,
  'connectSyncSettings': instance.connectSyncSettings,
  'connectSettingsNotSynced': instance.connectSettingsNotSynced,
  'connectSyncHistory': instance.connectSyncHistory,
  'connectSyncPlaylists': instance.connectSyncPlaylists,
  'connectSyncAccounts': instance.connectSyncAccounts,
};

const _$AudioQualityEnumMap = {
  AudioQuality.MP3_128: 'MP3_128',
  AudioQuality.MP3_320: 'MP3_320',
  AudioQuality.FLAC: 'FLAC',
  AudioQuality.ASK: 'ASK',
};

const _$ThemesEnumMap = {
  Themes.Light: 'Light',
  Themes.Dark: 'Dark',
  Themes.Deezer: 'Deezer',
  Themes.Black: 'Black',
  Themes.MaterialYou: 'MaterialYou',
  Themes.MaterialYouPrimary: 'MaterialYouPrimary',
};
