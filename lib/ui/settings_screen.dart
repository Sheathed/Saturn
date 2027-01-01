import 'dart:async';
import 'package:universal_io/io.dart';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:universal_disk_space/universal_disk_space.dart';
import 'package:disk_space_2/disk_space_2.dart' as disk_space_2;
import 'package:filesize/filesize.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart' as material;
import 'package:flutter_displaymode/flutter_displaymode.dart';
import 'package:fluttericon/font_awesome5_icons.dart';
import 'package:fluttericon/web_symbols_icons.dart';
import 'package:get_it/get_it.dart';
import 'package:i18n_extension/i18n_extension.dart';
import 'package:logging/logging.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:saturn/ui/log_screen.dart';
import 'package:saturn/ui/player_bar.dart';
import 'package:scrobblenaut/scrobblenaut.dart';
import 'package:url_launcher/url_launcher_string.dart';
import 'package:saturn/ui/toast.dart';
import 'package:external_path/external_path.dart';
import 'package:silky_scroll/silky_scroll.dart';
import 'package:saturn/ui/smooth_scroll_config.dart';
import 'primary_color_picker_dialog.dart';
import '../utils/logging.dart';

import '../api/cache.dart';
import '../main.dart';
import '../service/audio_service.dart';
import '../service/new_year_service.dart';
import '../ui/web_profiles_screen.dart';
import '../utils/web_backend.dart';
import '../settings.dart';
import '../platform/platform_registry.dart';
import '../platform/platform_settings.dart';
import '../lyrics/lyrics_registry.dart';
import '../ui/audio_engine_settings.dart';
import '../ui/connect_settings_screen.dart';
import '../ui/login_screen.dart';
import '../translations.i18n.dart';
import '../ui/downloads_screen.dart';
import '../ui/elements.dart';
import '../ui/error.dart';
import '../ui/home_screen.dart';
import '../ui/updater.dart';
import '../utils/file_utils.dart';
import '../utils/rpc_service.dart';
import '../utils/app_http_proxy.dart';
import '../utils/app_config.dart';
import 'private_soundcloud_relay_screen.dart';
import '../utils/app_webview_proxy.dart';
import '../utils/update_service.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  _SettingsScreenState createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  int _selectedCategory = 0;

  @override
  void initState() {
    super.initState();
    UpdateService.instance.addListener(_onUpdateStatusChanged);
  }

  void _onUpdateStatusChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    UpdateService.instance.removeListener(_onUpdateStatusChanged);
    super.dispose();
  }

  String _categoryTitle(int index) => switch (index) {
    0 => 'General'.i18n,
    9 => 'Player'.i18n,
    1 => 'Download Settings'.i18n,
    2 => 'Appearance'.i18n,
    3 => 'Quality'.i18n,
    4 => 'Platforms'.i18n,
    5 => 'Language'.i18n,
    6 => 'Updates'.i18n,
    8 => 'Saturn Connect',
    _ => 'About'.i18n,
  };

  IconData _categoryIcon(int index) => switch (index) {
    0 => Icons.settings,
    9 => Icons.equalizer,
    1 => Icons.cloud_download,
    2 => Icons.color_lens,
    3 => Icons.high_quality,
    4 => Icons.extension,
    5 => Icons.language,
    6 =>
      UpdateService.instance.updateAvailable
          ? Icons.system_update_alt
          : UpdateService.instance.latestVersion != null
          ? Icons.check_circle_outline
          : UpdateService.instance.errorMessage != null
          ? Icons.cloud_off_outlined
          : Icons.update,
    8 => Icons.hub_rounded,
    _ => Icons.info,
  };

  Color _categoryColor(int index) => switch (index) {
    0 => const Color(0xffeca704),
    9 => const Color(0xff1e88e5),
    1 => const Color(0xffbe3266),
    2 => const Color(0xff4b2e7e),
    3 => const Color(0xff384697),
    4 => const Color(0xff8e44ad),
    5 => const Color(0xff009a85),
    6 => const Color(0xff2ba766),
    8 => const Color(0xff7c4dff),
    _ => Colors.grey,
  };

  Widget _settingsPage(int index) => switch (index) {
    0 => const GeneralSettings(),
    9 => const AudioEngineDspSheet(asPage: true),
    1 => const DownloadsSettings(),
    2 => const AppearanceSettings(),
    3 => const QualitySettings(),
    4 => const PlatformSettingsScreen(),
    5 => _LanguageSettingsPage(onChanged: () => setState(() {})),
    6 => const UpdaterScreen(),
    8 => const SaturnConnectSettingsScreen(),
    _ => const CreditsScreen(),
  };

  void _openCategory(int index) {
    final page = _settingsPage(index);
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));
  }

  Widget _categoryTile(int index, {required bool selected}) => ListTile(
    selected: selected,
    selectedTileColor: Colors.transparent,
    title: AnimatedDefaultTextStyle(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeInOut,
      style: (Theme.of(context).textTheme.titleMedium ?? const TextStyle())
          .copyWith(
            color: selected
                ? Theme.of(context).colorScheme.primary
                : Theme.of(context).textTheme.titleMedium?.color,
            fontWeight: selected ? FontWeight.bold : FontWeight.normal,
          ),
      child: Text(
        _categoryTitle(index),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    ),
    leading: LeadingIcon(_categoryIcon(index), color: _categoryColor(index)),
    onTap: () {
      ScrollUnderScope.reset(context);
      setState(() => _selectedCategory = index);
    },
  );

  List<int> get _visibleCategories =>
      kIsWeb ? const [0, 9, 2, 3, 4, 8, 5, 7] : const [0, 9, 1, 2, 3, 4, 8, 5, 6, 7];

  @override
  Widget build(BuildContext context) {
    final visible = _visibleCategories;
    final activeCategory =
        visible.contains(_selectedCategory) ? _selectedCategory : visible.first;
    if (MediaQuery.sizeOf(context).width >= 1000) {
      final isScrolledUnder = ScrollUnderScope.maybeOf(context) ?? false;
      return Scaffold(
        body: Row(
          children: [
            SizedBox(
              width: 280,
              child: SafeArea(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 180),
                      curve: Curves.linear,
                      height: kToolbarHeight,
                      color: isScrolledUnder
                          ? Theme.of(context).colorScheme.surfaceContainerLow
                          : Theme.of(context).scaffoldBackgroundColor,
                      padding: const EdgeInsets.symmetric(horizontal: 20),
                      alignment: AlignmentDirectional.centerStart,
                      child: Text(
                        'Settings'.i18n,
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    if (kIsWeb &&
                        WebBackend.profilesEnabled &&
                        WebBackend.activeProfile != null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                        child: ListTile(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(12),
                          ),
                          title: Text(
                            WebBackend.activeProfile!.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            'Switch or manage profile'.i18n,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12),
                          ),
                          leading: LeadingIcon(
                            Icons.switch_account_rounded,
                            color: parseProfileColor(
                              WebBackend.activeProfile!.avatarColor,
                            ),
                          ),
                          onTap: () async {
                            await showWebProfilesManagerDialog(context);
                            if (mounted) setState(() {});
                          },
                        ),
                      ),
                    Expanded(
                      child: SilkyListView.builder(
                        silkyConfig: silkyScrollConfig,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        itemCount: visible.length,
                        itemBuilder: (context, i) {
                          final catIndex = visible[i];
                          return _categoryTile(
                            catIndex,
                            selected: catIndex == activeCategory,
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const VerticalDivider(width: 1, thickness: 1),
            Expanded(child: _settingsPage(activeCategory)),
          ],
        ),
      );
    }

    return Scaffold(
      appBar: FreezerAppBar('Settings'.i18n),
      body: SilkyListView(
        silkyConfig: silkyScrollConfig,
        children: [
          if (kIsWeb &&
              WebBackend.profilesEnabled &&
              WebBackend.activeProfile != null)
            ListTile(
              title: Text(WebBackend.activeProfile!.name),
              subtitle: Text('Manage or switch web profile'.i18n),
              leading: LeadingIcon(
                Icons.switch_account_rounded,
                color: parseProfileColor(WebBackend.activeProfile!.avatarColor),
              ),
              onTap: () async {
                await showWebProfilesManagerDialog(context);
                if (mounted) setState(() {});
              },
            ),
          for (final catIndex in visible)
            ListTile(
              title: Text(_categoryTitle(catIndex)),
              leading: LeadingIcon(
                _categoryIcon(catIndex),
                color: _categoryColor(catIndex),
              ),
              onTap: () => _openCategory(catIndex),
            ),
        ],
      ),
    );
  }
}

class _LanguageSettingsPage extends StatefulWidget {
  final VoidCallback onChanged;

  const _LanguageSettingsPage({required this.onChanged});

  @override
  State<_LanguageSettingsPage> createState() => _LanguageSettingsPageState();
}

class _LanguageSettingsPageState extends State<_LanguageSettingsPage> {
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: FreezerAppBar('Language'.i18n),
    body: SilkyListView.builder(
      silkyConfig: silkyScrollConfig,
      itemCount: languages.length + 3,
      itemBuilder: (context, index) {
        if (index == 0) {
          return SwitchListTile(
            title: Text('Auto-flip UI for RTL languages'.i18n),
            subtitle: Text(
              'Automatically flip layout for right-to-left languages'.i18n,
            ),
            value: settings.autoFlipRtl,
            onChanged: (value) async {
              setState(() => settings.autoFlipRtl = value);
              await settings.save();
              updateTheme();
              widget.onChanged();
            },
          );
        }
        if (index == 1) {
          return SwitchListTile(
            title: Text('Flip UI (RTL)'.i18n),
            subtitle: Text(
              'Mirror the interface right-to-left regardless of language'.i18n,
            ),
            value: settings.flipUi,
            onChanged: (value) async {
              setState(() => settings.flipUi = value);
              await settings.save();
              updateTheme();
              widget.onChanged();
            },
          );
        }
        if (index == 2) {
          return const Divider(height: 1);
        }
        final language = languages[index - 3];
        final value = '${language.locale}-${language.country}';
        return ListTile(
          title: Text(language.name),
          subtitle: Text(value),
          trailing: settings.language == value ? const Icon(Icons.check) : null,
          onTap: () async {
            I18n.of(context).locale = Locale(language.locale, language.country);
            setState(() => settings.language = value);
            await settings.save();
            updateTheme();
            widget.onChanged();
          },
        );
      },
    ),
  );
}

class LicenseDetail extends StatelessWidget {
  final String title;
  final String content;

  const LicenseDetail({required this.title, required this.content, super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar(title),
      body: SilkySingleChildScrollView(
        silkyConfig: silkyScrollConfig,
        padding: const EdgeInsets.all(16.0),
        child: SelectableText(
          content.isNotEmpty ? content : 'No license text available'.i18n,
          style: const TextStyle(fontSize: 14.0),
        ),
      ),
    );
  }
}

class AppearanceSettings extends StatefulWidget {
  const AppearanceSettings({super.key});

  @override
  _AppearanceSettingsState createState() => _AppearanceSettingsState();
}

class _AppearanceSettingsState extends State<AppearanceSettings> {
  @override
  Widget build(BuildContext context) {
    final isOrientationLockedPhone =
        !kIsWeb &&
        (Platform.isAndroid || Platform.isIOS) &&
        MediaQuery.sizeOf(context).shortestSide < 600;
    return Scaffold(
      appBar: FreezerAppBar('Appearance'.i18n),
      body: SilkyListView(
        silkyConfig: silkyScrollConfig,
        children: <Widget>[
          ListTile(
            title: Text('Theme'.i18n),
            subtitle: Text(switch (settings.theme) {
              Themes.Light => 'Classic'.i18n,
              Themes.Dark => 'Classic'.i18n,
              Themes.Black => 'Black (AMOLED)'.i18n,
              Themes.Deezer => 'Deezer (Dark)'.i18n,
              Themes.MaterialYou => 'Material You'.i18n,
              Themes.MaterialYouPrimary => 'Material You (Primary color)'.i18n,
            }),
            leading: const Icon(Icons.color_lens),
            onTap: () {
              showDialog(
                context: context,
                builder: (context) {
                  final canPickDarkOnly = settings.isDark;
                  return SimpleDialog(
                    title: Text('Select theme'.i18n),
                    children: <Widget>[
                      SimpleDialogOption(
                        child: Text('Classic'.i18n),
                        onPressed: () {
                          setState(() => settings.theme = Themes.Dark);
                          settings.save();
                          updateTheme();
                          Navigator.of(context).pop();
                        },
                      ),
                      SimpleDialogOption(
                        onPressed: canPickDarkOnly
                            ? () {
                                setState(() => settings.theme = Themes.Black);
                                settings.save();
                                updateTheme();
                                Navigator.of(context).pop();
                              }
                            : null,
                        child: Text(
                          'Black (AMOLED)'.i18n +
                              (canPickDarkOnly
                                  ? ''
                                  : ' (' + 'Dark only'.i18n + ')'),
                          style: canPickDarkOnly
                              ? null
                              : TextStyle(
                                  color: Theme.of(context).disabledColor,
                                ),
                        ),
                      ),
                      SimpleDialogOption(
                        onPressed: canPickDarkOnly
                            ? () {
                                setState(() => settings.theme = Themes.Deezer);
                                settings.save();
                                updateTheme();
                                Navigator.of(context).pop();
                              }
                            : null,
                        child: Text(
                          'Deezer (Dark)'.i18n +
                              (canPickDarkOnly
                                  ? ''
                                  : ' (' + 'Dark only'.i18n + ')'),
                          style: canPickDarkOnly
                              ? null
                              : TextStyle(
                                  color: Theme.of(context).disabledColor,
                                ),
                        ),
                      ),
                      SimpleDialogOption(
                        child: Text('Material You'.i18n),
                        onPressed: () {
                          setState(() => settings.theme = Themes.MaterialYou);
                          settings.save();
                          updateTheme();
                          Navigator.of(context).pop();
                        },
                      ),
                      SimpleDialogOption(
                        child: Text('Material You (Primary color)'.i18n),
                        onPressed: () {
                          setState(
                            () => settings.theme = Themes.MaterialYouPrimary,
                          );
                          settings.save();
                          updateTheme();
                          Navigator.of(context).pop();
                        },
                      ),
                    ],
                  );
                },
              );
            },
          ),
          ListTile(
            title: Text('Dark mode'.i18n),
            subtitle: !themeHasLightVersion(settings.theme)
                ? Text('Dark mode only'.i18n)
                : (settings.useSystemTheme
                      ? Text('Controlled by system theme'.i18n)
                      : null),
            enabled:
                themeHasLightVersion(settings.theme) &&
                !settings.useSystemTheme,
            leading: const Icon(Icons.brightness_4),
            trailing: Switch(
              value: settings.isDark,
              onChanged:
                  (themeHasLightVersion(settings.theme) &&
                      !settings.useSystemTheme)
                  ? (bool v) async {
                      setState(() {
                        settings.darkMode = v;
                      });
                      updateTheme();
                      await settings.save();
                    }
                  : null,
            ),
          ),
          ListTile(
            title: Text('Use system theme'.i18n),
            subtitle: !themeHasLightVersion(settings.theme)
                ? Text('Dark mode only'.i18n)
                : null,
            enabled: themeHasLightVersion(settings.theme),
            trailing: Switch(
              value: themeHasLightVersion(settings.theme)
                  ? settings.useSystemTheme
                  : false,
              onChanged: themeHasLightVersion(settings.theme)
                  ? (bool v) async {
                      setState(() {
                        settings.useSystemTheme = v;
                      });
                      updateTheme();
                      await settings.save();
                    }
                  : null,
            ),
            leading: Platform.isAndroid
                ? const Icon(Icons.android)
                : Platform.isIOS
                ? const Icon(Icons.apple)
                : const Icon(Icons.computer),
          ),
          ListTile(
            title: Text('Font'.i18n),
            leading: const Icon(Icons.font_download),
            subtitle: Text(settings.font),
            onTap: () {
              showDialog(
                context: context,
                builder: (context) =>
                    FontSelector(() => Navigator.of(context).pop()),
              );
            },
          ),
          ListTile(
            title: Text('Player gradient background'.i18n),
            leading: const Icon(Icons.colorize),
            trailing: Switch(
              value: settings.colorGradientBackground,
              onChanged: (bool v) async {
                setState(() => settings.colorGradientBackground = v);
                await settings.save();
                GetIt.I<PlayerBarState>().updateBackground();
              },
            ),
          ),
          ListTile(
            title: Text('Blur player background'.i18n),
            subtitle: Text('Might have impact on performance'.i18n),
            leading: const Icon(Icons.blur_on),
            trailing: Switch(
              value: settings.blurPlayerBackground,
              onChanged: (bool v) async {
                setState(() => settings.blurPlayerBackground = v);
                await settings.save();
                GetIt.I<PlayerBarState>().updateBackground();
              },
            ),
          ),
          ListTile(
            title: Text('Selectable player text'.i18n),
            subtitle: Text(
              'Allow selecting the song title and artist on the fullscreen player.'
                  .i18n,
            ),
            leading: const Icon(Icons.text_fields),
            trailing: Switch(
              value: settings.selectablePlayerText,
              onChanged: (bool v) async {
                setState(() => settings.selectablePlayerText = v);
                await settings.save();
              },
            ),
          ),
          ListTile(
            title: Text('Theme Additonal Items'.i18n),
            subtitle: Text(
              'Themes additional items like mini player and lyrics'.i18n,
            ),
            leading: const Icon(Icons.library_add),
            trailing: Switch(
              value: settings.themeAdditonalItems,
              onChanged: (bool v) async {
                setState(() => settings.themeAdditonalItems = v);
                await settings.save();
                GetIt.I<PlayerBarState>().updateBackground();
              },
            ),
          ),
          ListTile(
            enabled: settings.theme != Themes.MaterialYou,
            title: Text('Primary color'.i18n),
            leading: const Icon(Icons.format_paint),
            subtitle: Text(
              settings.theme == Themes.MaterialYou
                  ? 'Material You active'.i18n
                  : '#${settings.primaryColor.toARGB32().toRadixString(16).padLeft(8, '0').substring(2).toUpperCase()}',
              style: TextStyle(
                color: settings.theme == Themes.MaterialYou
                    ? null
                    : settings.primaryColor,
                fontWeight: FontWeight.w600,
              ),
            ),
            trailing: Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: settings.theme == Themes.MaterialYou
                    ? Colors.grey
                    : settings.primaryColor,
                shape: BoxShape.circle,
                border: Border.all(
                  color: Theme.of(context).colorScheme.outlineVariant,
                  width: 2,
                ),
              ),
            ),
            onTap: () {
              showDialog(
                context: context,
                builder: (context) {
                  return PrimaryColorPickerDialog(
                    initialColor: settings.primaryColor,
                    onColorSelected: (color) {
                      setState(() {
                        settings.primaryColor = color;
                      });
                      settings.save();
                      updateTheme();
                    },
                  );
                },
              );
            },
          ),
          ListTile(
            title: Text('Use album art primary color'.i18n),
            leading: const Icon(Icons.invert_colors),
            trailing: Switch(
              value: settings.useArtColor,
              onChanged: (v) => setState(() => settings.updateUseArtColor(v)),
            ),
          ),
          if (!isOrientationLockedPhone) ...[
            ListTile(
              title: Text('Keep Sidebar Open'.i18n),
              leading: const Icon(Icons.view_sidebar),
              trailing: Switch(
                value: settings.keepSidebarOpen,
                onChanged: (v) =>
                    setState(() => settings.updateKeepSidebar(v, true)),
              ),
            ),
            ListTile(
              title: Text('Keep Sidebar Closed'.i18n),
              leading: const Icon(Icons.view_sidebar),
              trailing: Switch(
                value: settings.keepSidebarClosed,
                onChanged: (v) =>
                    setState(() => settings.updateKeepSidebar(v, false)),
              ),
            ),
          ],
          //Display mode
          if (Platform.isAndroid)
            ListTile(
              leading: const Icon(Icons.screen_lock_portrait),
              title: Text('Change display mode'.i18n),
              subtitle: Text('Enable high refresh rates'.i18n),
              onTap: () async {
                List modes = await FlutterDisplayMode.supported;
                if (!context.mounted) return;
                showDialog(
                  context: context,
                  builder: (context) {
                    return SimpleDialog(
                      title: Text('Display mode'.i18n),
                      children: List.generate(
                        modes.length,
                        (i) => SimpleDialogOption(
                          child: Text(modes[i].toString()),
                          onPressed: () async {
                            settings.displayMode = i;
                            await settings.save();
                            await FlutterDisplayMode.setPreferredMode(modes[i]);
                            if (context.mounted) {
                              Navigator.of(context).pop();
                            }
                          },
                        ),
                      ),
                    );
                  },
                );
              },
            ),
        ],
      ),
    );
  }
}

class FontSelector extends StatefulWidget {
  final Function callback;

  const FontSelector(this.callback, {super.key});

  @override
  _FontSelectorState createState() => _FontSelectorState();
}

class _FontSelectorState extends State<FontSelector> {
  String query = '';
  List<String> get fonts {
    return settings.fonts
        .where((f) => f.toLowerCase().contains(query))
        .toList();
  }

  //Font selected
  void onTap(String font) {
    showDialog(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Warning'.i18n),
        content: Text(
          "This app isn't made for supporting many fonts, it can break layouts and overflow. Use at your own risk!"
              .i18n,
        ),
        actions: [
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 4,
            children: [
              TextButton(
                style: ButtonStyle(
                  overlayColor: material.WidgetStateProperty.resolveWith<Color?>((
                    Set<material.WidgetState> states,
                  ) {
                    if (states.contains(material.WidgetState.pressed)) {
                      return Theme.of(context).primaryColor.withValues(alpha: 0.3);
                    }
                    return null;
                  }),
                ),
                onPressed: () async {
                  setState(() => settings.font = font);
                  await settings.save();
                  if (context.mounted) Navigator.of(context).pop();
                  widget.callback();
                  //Global setState
                  updateTheme();
                },
                child: Text('Apply'.i18n),
              ),
              TextButton(
                style: const ButtonStyle(),
                onPressed: () {
                  Navigator.of(context).pop();
                  widget.callback();
                },
                child: Text('Cancel'.i18n),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SimpleDialog(
      title: Text('Select font'.i18n),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 8.0),
          child: TextField(
            cursorColor: Theme.of(context).primaryColor,
            decoration: InputDecoration(hintText: 'Search'.i18n),
            onChanged: (q) => setState(() => query = q),
          ),
        ),
        ...List.generate(
          fonts.length,
          (i) => SimpleDialogOption(
            child: Text(fonts[i]),
            onPressed: () => onTap(fonts[i]),
          ),
        ),
      ],
    );
  }
}

class QualitySettings extends StatefulWidget {
  const QualitySettings({super.key});

  @override
  _QualitySettingsState createState() => _QualitySettingsState();
}

class _QualitySettingsState extends State<QualitySettings> {
  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar('Quality'.i18n),
      body: SilkyListView(
        silkyConfig: silkyScrollConfig,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: 16.0,
              vertical: 16.0,
            ),
            child: Text(
              'Note: Not all platforms support different audio qualities.'.i18n,
              style: TextStyle(
                color: Theme.of(context).textTheme.bodySmall?.color,
                fontStyle: FontStyle.italic,
              ),
            ),
          ),
          ListTile(
            title: Text('Mobile streaming'.i18n),
            leading: const LeadingIcon(
              Icons.network_cell,
              color: Color(0xff384697),
            ),
          ),
          const QualityPicker('mobile'),
          const FreezerDivider(),
          ListTile(
            title: Text('Wifi streaming'.i18n),
            leading: const LeadingIcon(
              Icons.network_wifi,
              color: Color(0xff0880b5),
            ),
          ),
          const QualityPicker('wifi'),
          const FreezerDivider(),
          ListTile(
            title: Text('Offline'.i18n),
            leading: const LeadingIcon(
              Icons.offline_pin,
              color: Color(0xff009a85),
            ),
          ),
          const QualityPicker('offline'),
          const FreezerDivider(),
          ListTile(
            title: Text('External downloads'.i18n),
            leading: const LeadingIcon(
              Icons.file_download,
              color: Color(0xff2ba766),
            ),
          ),
          const QualityPicker('download'),
        ],
      ),
    );
  }
}

class QualityPicker extends StatefulWidget {
  final String field;
  const QualityPicker(this.field, {super.key});

  @override
  _QualityPickerState createState() => _QualityPickerState();
}

class _QualityPickerState extends State<QualityPicker> {
  late AudioQuality _quality;

  @override
  void initState() {
    _getQuality();
    super.initState();
  }

  //Get current quality
  void _getQuality() {
    switch (widget.field) {
      case 'mobile':
        _quality = settings.mobileQuality;
        break;
      case 'wifi':
        _quality = settings.wifiQuality;
        break;
      case 'download':
        _quality = settings.downloadQuality;
        break;
      case 'offline':
        _quality = settings.offlineQuality;
        break;
    }
  }

  //Update quality in settings
  void _updateQuality(AudioQuality q) async {
    setState(() {
      _quality = q;
    });
    switch (widget.field) {
      case 'mobile':
        settings.mobileQuality = _quality;
        await GetIt.I<AudioPlayerHandler>().updateQueueQuality();
        break;
      case 'wifi':
        settings.wifiQuality = _quality;
        await GetIt.I<AudioPlayerHandler>().updateQueueQuality();
        break;
      case 'download':
        settings.downloadQuality = _quality;
        break;
      case 'offline':
        settings.offlineQuality = _quality;
        break;
    }
    await settings.save();
  }

  @override
  Widget build(BuildContext context) {
    final available = const [
      AudioQuality.MP3_128,
      AudioQuality.MP3_320,
      AudioQuality.FLAC,
    ];
    return RadioGroup<AudioQuality>(
      groupValue: _quality,
      onChanged: (q) {
        if (q != null) _updateQuality(q);
      },
      child: Column(
        children: [
          if (available.contains(AudioQuality.MP3_128))
            RadioListTile<AudioQuality>(
              title: Text('Low Quality'.i18n),
              subtitle: const Text('MP3 128kbps'),
              value: AudioQuality.MP3_128,
            ),
          if (available.contains(AudioQuality.MP3_320))
            RadioListTile<AudioQuality>(
              title: Text('Medium Quality'.i18n),
              subtitle: const Text('MP3 320kbps'),
              value: AudioQuality.MP3_320,
            ),
          if (available.contains(AudioQuality.FLAC))
            RadioListTile<AudioQuality>(
              title: Text('Highest Quality'.i18n),
              subtitle: const Text('FLAC'),
              value: AudioQuality.FLAC,
            ),
          if (widget.field == 'download')
            RadioListTile<AudioQuality>(
              title: Text('Ask before downloading'.i18n),
              value: AudioQuality.ASK,
            ),
        ],
      ),
    );
  }
}

class ContentLanguage {
  String code;
  String name;
  ContentLanguage(this.code, this.name);

  static List<ContentLanguage> get all => [
    ContentLanguage('da', 'Dansk'),
    ContentLanguage('de', 'Deutsch'),
    ContentLanguage('en', 'English'),
    ContentLanguage('us', 'English (us)'),
    ContentLanguage('hr', 'Hrvatski'),
    ContentLanguage('id', 'Indonesia'),
    ContentLanguage('it', 'Italiano'),
    ContentLanguage('hu', 'Magyar'),
    ContentLanguage('ms', 'Melayu'),
    ContentLanguage('nl', 'Nederlands'),
    ContentLanguage('no', 'Norsk'),
    ContentLanguage('pl', 'Polski'),
    ContentLanguage('sq', 'Shqip'),
    ContentLanguage('sr', 'Srpski'),
    ContentLanguage('fi', 'Suomi'),
    ContentLanguage('sv', 'Svenska'),
  ];
}

class FilenameTemplateDialog extends StatefulWidget {
  final String initial;
  final Function onSave;
  const FilenameTemplateDialog(this.initial, this.onSave, {super.key});

  @override
  _FilenameTemplateDialogState createState() => _FilenameTemplateDialogState();
}

class _FilenameTemplateDialogState extends State<FilenameTemplateDialog> {
  late TextEditingController _controller;
  late String _new;

  @override
  void initState() {
    _controller = TextEditingController(text: widget.initial);
    _new = _controller.value.text;
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    //Dialog with filename format
    return AlertDialog(
      title: Text('Downloaded tracks filename'.i18n),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            decoration: InputDecoration(
              floatingLabelStyle: TextStyle(
                color: Theme.of(context).primaryColor,
              ),
              focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(
                  color: Theme.of(context).primaryColor,
                ), // Color of the underline when focused
              ),
            ),
            cursorColor: Theme.of(context).primaryColor,
            controller: _controller,
            onChanged: (String s) => _new = s,
          ),
          Container(height: 8.0),
          Text(
            'Valid variables are'.i18n +
                ': %artists%, %artist%, %title%, %album%, %trackNumber%, %0trackNumber%, %feats%, %playlistTrackNumber%, %0playlistTrackNumber%, %year%, %date%\n\n' +
                "If you want to use custom directory naming - use '/' as directory separator."
                    .i18n,
            style: const TextStyle(fontSize: 12.0),
          ),
        ],
      ),
      actions: [
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 4,
          children: [
            TextButton(
              style: ButtonStyle(
                overlayColor: WidgetStateProperty.resolveWith<Color?>((
                  Set<WidgetState> states,
                ) {
                  if (states.contains(WidgetState.pressed)) {
                    return Theme.of(context).primaryColor.withValues(alpha: 0.3);
                  }
                  return null;
                }),
              ),
              child: Text('Cancel'.i18n),
              onPressed: () => Navigator.of(context).pop(),
            ),
            TextButton(
              style: ButtonStyle(
                overlayColor: WidgetStateProperty.resolveWith<Color?>((
                  Set<WidgetState> states,
                ) {
                  if (states.contains(WidgetState.pressed)) {
                    return Theme.of(context).primaryColor.withValues(alpha: 0.3);
                  }
                  return null;
                }),
              ),
              child: Text('Reset'.i18n),
              onPressed: () {
                _controller.value = _controller.value.copyWith(
                  text: '%artist% - %title%',
                );
                _new = '%artist% - %title%';
              },
            ),
            TextButton(
              style: ButtonStyle(
                overlayColor: WidgetStateProperty.resolveWith<Color?>((
                  Set<WidgetState> states,
                ) {
                  if (states.contains(WidgetState.pressed)) {
                    return Theme.of(context).primaryColor.withValues(alpha: 0.3);
                  }
                  return null;
                }),
              ),
              child: Text('Clear'.i18n),
              onPressed: () => _controller.clear(),
            ),
            TextButton(
              style: ButtonStyle(
                overlayColor: material.WidgetStateProperty.resolveWith<Color?>((
                  Set<material.WidgetState> states,
                ) {
                  if (states.contains(material.WidgetState.pressed)) {
                    return Theme.of(context).primaryColor.withValues(alpha: 0.3);
                  }
                  return null;
                }),
              ),
              child: Text('Save'.i18n),
              onPressed: () {
                widget.onSave(_new);
                Navigator.of(context).pop();
              },
            ),
          ],
        ),
      ],
    );
  }
}

class DownloadsSettings extends StatefulWidget {
  const DownloadsSettings({super.key});

  @override
  _DownloadsSettingsState createState() => _DownloadsSettingsState();
}

class _DownloadsSettingsState extends State<DownloadsSettings> {
  double _downloadThreads = settings.downloadThreads.toDouble();
  final TextEditingController _artistSeparatorController =
      TextEditingController(text: settings.artistSeparator);

  String _downloadLyricsTranslationModeLabel(String mode) {
    switch (mode) {
      case DownloadLyricsTranslationMode.newline:
        return 'New line (original + translation)'.i18n;
      case DownloadLyricsTranslationMode.translationOnly:
        return 'Translation only'.i18n;
      case DownloadLyricsTranslationMode.none:
      default:
        return 'Off (original only)'.i18n;
    }
  }

  Future<void> _selectDownloadLyricsTranslationMode() async {
    final selected = await showDialog<String>(
      context: context,
      builder: (dialogContext) {
        Widget option({
          required String value,
          required String title,
          required String subtitle,
        }) {
          final isSelected = settings.downloadLyricsTranslationMode == value;
          return ListTile(
            title: Text(title),
            subtitle: Text(subtitle),
            trailing: isSelected
                ? Icon(Icons.check, color: Theme.of(dialogContext).primaryColor)
                : null,
            onTap: () => Navigator.of(dialogContext).pop(value),
          );
        }

        return SimpleDialog(
          title: Text('Lyrics translations'.i18n),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                'Respects each lyrics provider\'s translation toggle from the lyrics page. Translated .LRC files use line sync.'
                    .i18n,
                style: Theme.of(dialogContext).textTheme.bodySmall,
              ),
            ),
            option(
              value: DownloadLyricsTranslationMode.none,
              title: 'Off (original only)'.i18n,
              subtitle: 'Download original lyrics without translations.'.i18n,
            ),
            option(
              value: DownloadLyricsTranslationMode.newline,
              title: 'New line (original + translation)'.i18n,
              subtitle:
                  'Include each translation on a new line below the original.'
                      .i18n,
            ),
            option(
              value: DownloadLyricsTranslationMode.translationOnly,
              title: 'Translation only'.i18n,
              subtitle:
                  'Replace lines with their translation when available.'.i18n,
            ),
          ],
        );
      },
    );
    if (selected == null ||
        selected == settings.downloadLyricsTranslationMode) {
      return;
    }
    setState(() => settings.downloadLyricsTranslationMode = selected);
    await settings.save();
  }

  Future<void> _editDownloadLyricsProviders() async {
    final registered = LyricsRegistry.instance.getAll();
    final loggedIn = await PlatformRegistry.instance.loggedInPlatforms;
    if (!mounted) return;
    final labels = <String, String>{
      for (final provider in registered) provider.id: provider.name,
      'platform:origin': 'Origin platform'.i18n,
      for (final platform in loggedIn)
        'platform:${platform.platformId}': platform.platformName,
    };
    final knownIds = labels.keys.toSet();
    final ordered = settings.downloadLyricsProviders
        .where(knownIds.contains)
        .toList();
    if (!ordered.contains('platform:origin')) {
      ordered.insert(0, 'platform:origin');
    }
    final musixmatchIndex = ordered.indexOf('musixmatch');
    var platformInsertIndex = musixmatchIndex < 0
        ? ordered.length
        : musixmatchIndex + 1;
    for (final platform in loggedIn) {
      final id = 'platform:${platform.platformId}';
      if (!ordered.contains(id)) {
        ordered.insert(platformInsertIndex++, id);
      }
    }
    for (final provider in registered) {
      if (!ordered.contains(provider.id)) ordered.add(provider.id);
    }

    await showDialog<void>(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              title: Text('Lyrics provider priority'.i18n),
              content: SizedBox(
                width: 420,
                height: 360,
                child: ReorderableListView.builder(
                  itemCount: ordered.length,
                  onReorderItem: (oldIndex, newIndex) {
                    setDialogState(() {
                      final provider = ordered.removeAt(oldIndex);
                      ordered.insert(newIndex, provider);
                    });
                  },
                  itemBuilder: (context, index) {
                    final id = ordered[index];
                    return ListTile(
                      key: ValueKey(id),
                      title: Text(labels[id] ?? id),
                      subtitle: Text(id),
                    );
                  },
                ),
              ),
              actions: [
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    TextButton(
                      onPressed: () => Navigator.of(dialogContext).pop(),
                      child: Text('Cancel'.i18n),
                    ),
                    FilledButton(
                      onPressed: () async {
                        settings.downloadLyricsProviders = List<String>.from(
                          ordered,
                        );
                        await settings.save();
                        if (dialogContext.mounted) {
                          Navigator.of(dialogContext).pop();
                        }
                        if (mounted) setState(() {});
                      },
                      child: Text('Save'.i18n),
                    ),
                  ],
                ),
              ],
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar('Download Settings'.i18n),
      body: SilkyListView(
        silkyConfig: silkyScrollConfig,
        children: [
          ListTile(
            title: Text('Download path'.i18n),
            leading: const Icon(Icons.folder),
            subtitle: Text(settings.downloadPath ?? 'Not set'.i18n),
            onTap: () async {
              //Check permissions
              //if (!(await Permission.storage.request().isGranted)) return;
              if (await FileUtils.checkStoragePermission()) {
                //Navigate
                if (context.mounted) {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (context) => DirectoryPicker(
                        settings.downloadPath ?? '',
                        onSelect: (String p) async {
                          setState(() => settings.downloadPath = p);
                          await settings.save();
                        },
                      ),
                    ),
                  );
                }
              } else {
                Fluttertoast.showToast(
                  msg: 'Storage permission denied!'.i18n,
                  toastLength: Toast.LENGTH_SHORT,
                  gravity: ToastGravity.BOTTOM,
                );
                return;
              }
            },
          ),
          ListTile(
            title: Text('Downloads naming'.i18n),
            subtitle: Text('Currently'.i18n + ': ${settings.downloadFilename}'),
            leading: const Icon(Icons.text_format),
            onTap: () {
              showDialog(
                context: context,
                builder: (context) {
                  return FilenameTemplateDialog(settings.downloadFilename, (
                    f,
                  ) async {
                    setState(() => settings.downloadFilename = f);
                    await settings.save();
                  });
                },
              );
            },
          ),
          ListTile(
            title: Text('Singleton naming'.i18n),
            subtitle: Text(
              'Currently'.i18n + ': ${settings.singletonFilename}',
            ),
            leading: const Icon(Icons.text_format),
            onTap: () {
              showDialog(
                context: context,
                builder: (context) {
                  return FilenameTemplateDialog(settings.singletonFilename, (
                    f,
                  ) async {
                    setState(() => settings.singletonFilename = f);
                    await settings.save();
                  });
                },
              );
            },
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16.0),
            child: Text(
              'Download threads'.i18n +
                  ': ${_downloadThreads.round().toString()}',
              style: const TextStyle(fontSize: 16.0),
            ),
          ),
          Slider(
            min: 1,
            max: 16,
            divisions: 15,
            value: _downloadThreads,
            label: _downloadThreads.round().toString(),
            onChanged: (double v) => setState(() => _downloadThreads = v),
            onChangeEnd: (double val) async {
              _downloadThreads = val;
              setState(() {
                settings.downloadThreads = _downloadThreads.round();
                _downloadThreads = settings.downloadThreads.toDouble();
              });
              await settings.save();

              //Prevent null
              if (val > 8 && cache.threadsWarning != true && context.mounted) {
                showDialog(
                  context: context,
                  builder: (context) {
                    return AlertDialog(
                      title: Text('Warning'.i18n),
                      content: Text(
                        'Using too many concurrent downloads on older/weaker devices might cause crashes!'
                            .i18n,
                      ),
                      actions: [
                        Wrap(
                          alignment: WrapAlignment.end,
                          spacing: 8,
                          runSpacing: 4,
                          children: [
                            TextButton(
                              style: ButtonStyle(
                                overlayColor:
                                    WidgetStateProperty.resolveWith<Color?>((
                                      Set<WidgetState> states,
                                    ) {
                                      if (states.contains(WidgetState.pressed)) {
                                        return Theme.of(
                                          context,
                                        ).primaryColor.withValues(alpha: 0.3);
                                      }
                                      return null;
                                    }),
                              ),
                              child: Text('Dismiss'.i18n),
                              onPressed: () => Navigator.of(context).pop(),
                            ),
                          ],
                        ),
                      ],
                    );
                  },
                );

                cache.threadsWarning = true;
                await cache.save();
              }
            },
          ),
          const FreezerDivider(),
          ListTile(
            title: Text('Tags'.i18n),
            leading: const Icon(Icons.label),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (context) => const TagSelectionScreen(),
              ),
            ),
          ),
          ListTile(
            title: Text('Create folders for artist'.i18n),
            trailing: Switch(
              value: settings.artistFolder,
              onChanged: (v) {
                setState(() => settings.artistFolder = v);
                settings.save();
              },
            ),
            leading: const Icon(Icons.folder),
          ),
          ListTile(
            title: Text('Create folders for albums'.i18n),
            trailing: Switch(
              value: settings.albumFolder,
              onChanged: (v) {
                setState(() => settings.albumFolder = v);
                settings.save();
              },
            ),
            leading: const Icon(Icons.folder),
          ),
          ListTile(
            title: Text('Create folder for playlist'.i18n),
            trailing: Switch(
              value: settings.playlistFolder,
              onChanged: (v) {
                setState(() => settings.playlistFolder = v);
                settings.save();
              },
            ),
            leading: const Icon(Icons.folder),
          ),
          const FreezerDivider(),
          ListTile(
            title: Text('Separate albums by discs'.i18n),
            trailing: Switch(
              value: settings.albumDiscFolder,
              onChanged: (v) {
                setState(() => settings.albumDiscFolder = v);
                settings.save();
              },
            ),
            leading: const Icon(Icons.album),
          ),
          ListTile(
            title: Text('Overwrite already downloaded files'.i18n),
            trailing: Switch(
              value: settings.overwriteDownload,
              onChanged: (v) {
                setState(() => settings.overwriteDownload = v);
                settings.save();
              },
            ),
            leading: const Icon(Icons.delete),
          ),
          ListTile(
            title: Text('Download .LRC lyrics'.i18n),
            trailing: Switch(
              value: settings.downloadLyrics,
              onChanged: (v) {
                setState(() => settings.downloadLyrics = v);
                settings.save();
              },
            ),
            leading: const Icon(Icons.subtitles),
          ),
          ListTile(
            title: Text('Use Enhanced LRC word timing'.i18n),
            subtitle: Text(
              'Include word timestamps when the lyrics source provides them.'
                  .i18n,
            ),
            trailing: Switch(
              value: settings.downloadEnhancedLrc,
              onChanged: settings.downloadLyrics
                  ? (v) {
                      setState(() => settings.downloadEnhancedLrc = v);
                      settings.save();
                    }
                  : null,
            ),
            leading: const Icon(Icons.lyrics),
          ),
          ListTile(
            title: Text('Lyrics translations'.i18n),
            subtitle: Text(
              _downloadLyricsTranslationModeLabel(
                settings.downloadLyricsTranslationMode,
              ),
            ),
            leading: const Icon(Icons.translate),
            enabled: settings.downloadLyrics || settings.tags.contains('lyrics'),
            onTap: _selectDownloadLyricsTranslationMode,
          ),
          ListTile(
            title: Text('Save lyrics for offline tracks'.i18n),
            subtitle: Text(
              'Use the selected lyrics source and save lyrics with offline tracks.'
                  .i18n,
            ),
            trailing: Switch(
              value: settings.saveOfflineTrackLyrics,
              onChanged: (v) {
                setState(() => settings.saveOfflineTrackLyrics = v);
                settings.save();
              },
            ),
            leading: const Icon(Icons.library_music),
          ),
          ListTile(
            title: Text('Lyrics provider priority'.i18n),
            subtitle: Text(
              settings.downloadLyricsProviders
                  .map((id) => LyricsRegistry.instance.get(id)?.name ?? id)
                  .join(' → '),
            ),
            leading: const Icon(Icons.format_list_numbered),
            onTap: _editDownloadLyricsProviders,
          ),
          const FreezerDivider(),
          ListTile(
            title: Text('Save cover file for every track'.i18n),
            trailing: Switch(
              value: settings.trackCover,
              onChanged: (v) {
                setState(() => settings.trackCover = v);
                settings.save();
              },
            ),
            leading: const Icon(Icons.image),
          ),
          ListTile(
            title: Text('Save album cover'.i18n),
            trailing: Switch(
              value: settings.albumCover,
              onChanged: (v) {
                setState(() => settings.albumCover = v);
                settings.save();
              },
            ),
            leading: const Icon(Icons.image),
          ),
          ListTile(
            title: Text('Crop downloaded artwork'.i18n),
            subtitle: Text(
              'Crop artwork to a square before embedding or saving it.'.i18n,
            ),
            trailing: Switch(
              value: settings.cropDownloadArtwork,
              onChanged: (v) {
                setState(() => settings.cropDownloadArtwork = v);
                settings.save();
              },
            ),
            leading: const Icon(Icons.crop),
          ),
          ListTile(
            title: Text('Album cover resolution'.i18n),
            subtitle: Text(
              "WARNING: Resolutions above 1200 aren't officially supported"
                  .i18n,
            ),
            leading: const Icon(Icons.image),
            trailing: SizedBox(
              width: 75.0,
              child: DropdownButton<int>(
                value: settings.albumArtResolution,
                items: [400, 800, 1000, 1200, 1400, 1600, 1800]
                    .map<DropdownMenuItem<int>>(
                      (int i) => DropdownMenuItem<int>(
                        value: i,
                        child: Text(i.toString()),
                      ),
                    )
                    .toList(),
                onChanged: (int? n) async {
                  setState(() {
                    settings.albumArtResolution = n ?? 400;
                  });
                  await settings.save();
                },
              ),
            ),
          ),
          if (!kIsWeb && Platform.isAndroid)
            ListTile(
              title: Text('Create .nomedia files'.i18n),
              subtitle: Text(
                'To prevent gallery being filled with album art'.i18n,
              ),
              trailing: Switch(
                value: settings.nomediaFiles,
                onChanged: (v) {
                  setState(() => settings.nomediaFiles = v);
                  settings.save();
                },
              ),
              leading: const Icon(Icons.insert_drive_file),
            ),
          ListTile(
            title: Text('Artist separator'.i18n),
            leading: const Icon(WebSymbols.tag),
            trailing: SizedBox(
              width: 75.0,
              child: TextField(
                cursorColor: Theme.of(context).primaryColor,
                controller: _artistSeparatorController,
                onChanged: (s) async {
                  settings.artistSeparator = s;
                  await settings.save();
                },
                decoration: InputDecoration(
                  floatingLabelStyle: TextStyle(
                    color: Theme.of(context).primaryColor,
                  ),
                  focusedBorder: UnderlineInputBorder(
                    borderSide: BorderSide(
                      color: Theme.of(context).primaryColor,
                    ), // Color of the underline when focused
                  ),
                ),
              ),
            ),
          ),
          const FreezerDivider(),
          ListTile(
            title: Text('Download Log'.i18n),
            leading: const Icon(Icons.sticky_note_2),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(
                builder: (context) => const DownloadLogViewer(),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class TagOption {
  String title;
  String value;
  TagOption(this.title, this.value);
}

class TagSelectionScreen extends StatefulWidget {
  const TagSelectionScreen({super.key});

  @override
  _TagSelectionScreenState createState() => _TagSelectionScreenState();
}

class _TagSelectionScreenState extends State<TagSelectionScreen> {
  List<TagOption> tags = [
    TagOption('Title'.i18n, 'title'),
    TagOption('Album'.i18n, 'album'),
    TagOption('Artist'.i18n, 'artist'),
    TagOption('Track number'.i18n, 'track'),
    TagOption('Disc number'.i18n, 'disc'),
    TagOption('Album artist'.i18n, 'albumArtist'),
    TagOption('Date/Year'.i18n, 'date'),
    TagOption('Label'.i18n, 'label'),
    TagOption('ISRC'.i18n, 'isrc'),
    TagOption('UPC'.i18n, 'upc'),
    TagOption('Track total'.i18n, 'trackTotal'),
    TagOption('BPM'.i18n, 'bpm'),
    TagOption('Unsynchronized lyrics'.i18n, 'lyrics'),
    TagOption('Genre'.i18n, 'genre'),
    TagOption('Contributors'.i18n, 'contributors'),
    TagOption('ReplayGain track gain'.i18n, 'replayGain'),
    TagOption('Album art'.i18n, 'art'),
  ];

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar('Tags'.i18n),
      body: SilkyListView(
        silkyConfig: silkyScrollConfig,
        children: List.generate(
          tags.length,
          (i) => ListTile(
            title: Text(tags[i].title),
            leading: Switch(
              value: settings.tags.contains(tags[i].value),
              onChanged: (v) async {
                //Update
                if (v) {
                  settings.tags.add(tags[i].value);
                } else {
                  settings.tags.remove(tags[i].value);
                }
                setState(() {});
                await settings.save();
              },
            ),
          ),
        ),
      ),
    );
  }
}

int _newYearEggTapCount = 0;
DateTime? _lastNewYearEggTap;

void _handleNewYearTestEggTap() {
  final now = DateTime.now();
  if (_lastNewYearEggTap != null &&
      now.difference(_lastNewYearEggTap!) > const Duration(seconds: 3)) {
    _newYearEggTapCount = 0;
  }
  _lastNewYearEggTap = now;
  _newYearEggTapCount++;
  if (_newYearEggTapCount >= 5) {
    _newYearEggTapCount = 0;
    final next = !NewYearCountdownService.testModeEnabled;
    NewYearCountdownService.instance.setTestMode(next);
    Fluttertoast.showToast(
      msg: next ? 'New Year test mode ON' : 'New Year test mode OFF',
      toastLength: Toast.LENGTH_SHORT,
      gravity: ToastGravity.BOTTOM,
    );
  }
}

class GeneralSettings extends StatefulWidget {
  const GeneralSettings({super.key});

  @override
  _GeneralSettingsState createState() => _GeneralSettingsState();
}

class _GeneralSettingsState extends State<GeneralSettings> {
  bool _checkingProxy = false;

  @override
  void initState() {
    super.initState();
    _checkProxyStatusIfNeeded();
  }

  Future<void> _checkProxyStatusIfNeeded() async {
    if (kIsWeb) return;
    final address = settings.proxyAddress;
    if (address == null || address.isEmpty || AppHttpProxy.lastTestResult != null) {
      return;
    }
    if (mounted) setState(() => _checkingProxy = true);
    await AppHttpProxy.testConnection(
      address,
      username: settings.proxyUsername,
      password: settings.proxyPassword,
    );
    if (mounted) setState(() => _checkingProxy = false);
  }

  Future<void> _editProxy() async {
    final controller = TextEditingController(text: settings.proxyAddress ?? '');
    final usernameController = TextEditingController(
      text: settings.proxyUsername ?? '',
    );
    final passwordController = TextEditingController(
      text: settings.proxyPassword ?? '',
    );
    String? error;
    String? authError;
    bool testing = false;
    ProxyTestResult? testResult = AppHttpProxy.lastTestResult;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          Future<void> runProxyTest() async {
            final address = AppHttpProxy.normalize(controller.text);
            if (address == null) {
              setDialogState(() => error = 'Enter a valid host:port');
              return;
            }
            if (usernameController.text.trim().isEmpty &&
                passwordController.text.isNotEmpty) {
              setDialogState(
                () => authError = 'Username required with a password',
              );
              return;
            }
            setDialogState(() {
              error = null;
              authError = null;
              testing = true;
              testResult = null;
            });
            final res = await AppHttpProxy.testConnection(
              address,
              username: usernameController.text.trim().isEmpty
                  ? null
                  : usernameController.text.trim(),
              password: passwordController.text,
            );
            if (dialogContext.mounted) {
              setDialogState(() {
                testing = false;
                testResult = res;
              });
            }
            if (mounted) setState(() {});
          }

          final cs = Theme.of(context).colorScheme;
          return AlertDialog(
          title: Text('Proxy'.i18n),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: controller,
                autofocus: true,
                autocorrect: false,
                enableSuggestions: false,
                keyboardType: TextInputType.url,
                decoration: InputDecoration(
                  labelText: 'HTTP proxy'.i18n,
                  hintText: 'host:port',
                  errorText: error,
                ),
                onChanged: (_) {
                  if (error != null || testResult != null) {
                    setDialogState(() {
                      error = null;
                      testResult = null;
                    });
                  }
                },
              ),
              TextField(
                controller: usernameController,
                autocorrect: false,
                decoration: InputDecoration(
                  labelText: 'Username (optional)'.i18n,
                  errorText: authError,
                ),
                onChanged: (_) {
                  if (authError != null || testResult != null) {
                    setDialogState(() {
                      authError = null;
                      testResult = null;
                    });
                  }
                },
              ),
              TextField(
                controller: passwordController,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: 'Password (optional)'.i18n,
                ),
                onChanged: (_) {
                  if (testResult != null) {
                    setDialogState(() => testResult = null);
                  }
                },
              ),
              const SizedBox(height: 12),
              if (testing)
                Row(
                  children: [
                    const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 10),
                    Text(
                      'Testing proxy connection...'.i18n,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                )
              else if (testResult != null)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: (testResult!.ok ? cs.primary : cs.error)
                        .withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        testResult!.ok
                            ? Icons.check_circle_outline
                            : Icons.error_outline,
                        size: 18,
                        color: testResult!.ok ? cs.primary : cs.error,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          testResult!.message,
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: testResult!.ok ? cs.onSurface : cs.error,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              const SizedBox(height: 10),
              Text(
                'WebView proxy: Android, Linux, Windows, iOS 17+, macOS 14+.'
                    .i18n,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
          actions: [
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 8,
              children: [
                TextButton(
                  onPressed: testing ? null : runProxyTest,
                  child: Text('Test'.i18n),
                ),
                TextButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: Text('Cancel'.i18n),
                ),
                TextButton(
                  onPressed: () async {
                    settings.proxyAddress = null;
                    settings.proxyUsername = null;
                    settings.proxyPassword = null;
                    AppHttpProxy.configure(null);
                    try {
                      await AppWebViewProxy.configure(null);
                    } on PlatformException catch (error) {
                      Logger.root.warning(
                        'WebView proxy reset failed: ${error.code}',
                      );
                    } on MissingPluginException {
                      Logger.root.warning('WebView proxy reset is unavailable');
                    }
                    await settings.save();
                    if (mounted) setState(() {});
                    if (dialogContext.mounted) Navigator.of(dialogContext).pop();
                  },
                  child: Text('Reset'.i18n),
                ),
                TextButton(
                  onPressed: () async {
                    final address = AppHttpProxy.normalize(controller.text);
                    if (address == null) {
                      setDialogState(() => error = 'Enter a valid host:port');
                      return;
                    }
                    if (usernameController.text.trim().isEmpty &&
                        passwordController.text.isNotEmpty) {
                      setDialogState(
                        () => authError = 'Username required with a password',
                      );
                      return;
                    }
                    settings.proxyAddress = address;
                    settings.proxyUsername = usernameController.text.trim().isEmpty
                        ? null
                        : usernameController.text.trim();
                    settings.proxyPassword = settings.proxyUsername == null
                        ? null
                        : passwordController.text;
                    AppHttpProxy.configure(
                      address,
                      username: settings.proxyUsername,
                      password: settings.proxyPassword,
                    );
                    var webViewProxyAvailable = true;
                    try {
                      await AppWebViewProxy.configure(
                        address,
                        username: settings.proxyUsername,
                        password: settings.proxyPassword,
                      );
                    } on PlatformException catch (error) {
                      Logger.root.warning(
                        'WebView proxy setup failed: ${error.code}',
                      );
                      webViewProxyAvailable = false;
                    } on MissingPluginException {
                      webViewProxyAvailable = false;
                    }
                    await settings.save();
                    // Verify connectivity in the background so General Settings
                    // shows a live Connected / Error status right on the tile.
                    if (mounted) setState(() => _checkingProxy = true);
                    unawaited(
                      AppHttpProxy.testConnection(
                        address,
                        username: settings.proxyUsername,
                        password: settings.proxyPassword,
                      ).whenComplete(() {
                        if (mounted) setState(() => _checkingProxy = false);
                      }),
                    );
                    if (mounted) setState(() {});
                    if (dialogContext.mounted) Navigator.of(dialogContext).pop();
                    if (Platform.isWindows) {
                      Fluttertoast.showToast(
                        msg: 'Restart Saturn to apply the proxy to WebViews.'.i18n,
                      );
                    } else if (!webViewProxyAvailable) {
                      Fluttertoast.showToast(
                        msg: 'Proxy saved, but this WebView cannot use it.'.i18n,
                      );
                    }
                  },
                  child: Text('Save'.i18n),
                ),
              ],
            ),
          ],
        );
        },
      ),
    );
    controller.dispose();
    usernameController.dispose();
    passwordController.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar('General'.i18n),
      body: SilkyListView(
        silkyConfig: silkyScrollConfig,
        children: <Widget>[
          if (!kIsWeb)
            ListTile(
              title: Text('Offline mode'.i18n),
              subtitle: Text('Will be overwritten on start.'.i18n),
              trailing: Switch(
                value: settings.offlineMode,
                onChanged: (bool v) {
                  if (v) {
                    setState(() => settings.offlineMode = true);
                    return;
                  }

                  // When disabling offline mode, check if we have any logged in platforms
                  PlatformRegistry.instance.loggedInPlatforms.then((loggedIn) {
                    if (loggedIn.isNotEmpty) {
                      setState(() => settings.offlineMode = false);
                      unawaited(
                        GetIt.I<AudioPlayerHandler>().retryPendingListenLogs(),
                      );
                    } else {
                      Fluttertoast.showToast(
                        msg:
                            'No platforms connected. Please connect an account first.'
                                .i18n,
                        gravity: ToastGravity.BOTTOM,
                        toastLength: Toast.LENGTH_SHORT,
                      );
                    }
                  });
                },
              ),
              leading: const Icon(Icons.lock),
            ),
          if (!kIsWeb)
            ListTile(
              title: Text('Proxy'.i18n),
              subtitle: Text(
                settings.proxyAddress == null
                    ? 'Not set'.i18n
                    : _checkingProxy
                        ? '${settings.proxyAddress!} • Checking connection...'
                        : AppHttpProxy.lastTestResult == null
                            ? settings.proxyAddress!
                            : '${settings.proxyAddress!} • ${AppHttpProxy.lastTestResult!.message}',
              ),
              leading: const Icon(Icons.language),
              trailing:
                  settings.proxyAddress == null
                      ? null
                      : _checkingProxy
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : AppHttpProxy.lastTestResult == null
                              ? null
                              : Icon(
                                  AppHttpProxy.lastTestResult!.ok
                                      ? Icons.check_circle_outline
                                      : Icons.error_outline,
                                  color: AppHttpProxy.lastTestResult!.ok
                                      ? Theme.of(context).colorScheme.primary
                                      : Theme.of(context).colorScheme.error,
                                ),
              onTap: _editProxy,
            ),
          if (!kIsWeb)
            ListTile(
              title: Text('Enable Discord RPC'.i18n),
              leading: const Icon(Icons.discord),
              trailing: Switch(
                value: settings.enableDiscordRPC,
                onChanged: (v) async {
                  setState(() => settings.enableDiscordRPC = v);
                  await settings.save();
                  if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
                    unawaited(GetIt.I<AudioPlayerHandler>().refreshDiscordRPC());
                  }
                },
              ),
            ),
          if (!kIsWeb && settings.enableDiscordRPC)
            ListTile(
              title: Text('Discord "Listening to" text'.i18n),
              subtitle: Text(
                'Choose what Discord shows in your status line'.i18n,
              ),
              leading: const Icon(Icons.subtitles_outlined),
              trailing: DropdownButton<String>(
                value: const {'details', 'state', 'name', 'custom'}.contains(
                      settings.discordRpcDisplayMode,
                    )
                    ? settings.discordRpcDisplayMode
                    : 'details',
                items: [
                  DropdownMenuItem(value: 'details', child: Text('Song title'.i18n)),
                  DropdownMenuItem(value: 'state', child: Text('Artist'.i18n)),
                  DropdownMenuItem(value: 'name', child: Text('Saturn'.i18n)),
                  DropdownMenuItem(value: 'custom', child: Text('Custom'.i18n)),
                ],
                onChanged: (v) async {
                  if (v == null) return;
                  setState(() => settings.discordRpcDisplayMode = v);
                  await settings.save();
                  if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
                    unawaited(GetIt.I<AudioPlayerHandler>().refreshDiscordRPC());
                  }
                },
              ),
            ),
          if (!kIsWeb &&
              settings.enableDiscordRPC &&
              settings.discordRpcDisplayMode == 'custom')
            const _DiscordCustomTemplateEditor(),
          if (!kIsWeb && settings.enableDiscordRPC)
            ListTile(
              title: Text('Show artist picture in Discord RPC'.i18n),
              leading: const Icon(Icons.account_circle_outlined),
              trailing: Switch(
                value: settings.discordRpcShowArtistPic,
                onChanged: (v) async {
                  setState(() => settings.discordRpcShowArtistPic = v);
                  await settings.save();
                  if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
                    unawaited(GetIt.I<AudioPlayerHandler>().refreshDiscordRPC());
                  }
                },
              ),
            ),
          if (!kIsWeb &&
              (Platform.isAndroid || Platform.isIOS) &&
              settings.enableDiscordRPC)
            const _DiscordAccountTile(),
          if (!kIsWeb)
            ListTile(
              title: Text('Crop artwork for media controls'.i18n),
              subtitle: Text(
                'Crops cover art to a square before sending it to platform media controls.'
                    .i18n,
              ),
              leading: const Icon(Icons.crop),
              trailing: Switch(
                value: settings.cropMediaArtwork,
                onChanged: (value) async {
                  setState(() => settings.cropMediaArtwork = value);
                  await settings.save();
                  if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
                    GetIt.I<AudioPlayerHandler>().refreshMediaMetadata();
                  }
                },
              ),
            ),
          if (kIsWeb || Platform.isLinux || Platform.isWindows || Platform.isMacOS)
            ListTile(
              title: Text('Spacebar playback control'.i18n),
              leading: const Icon(Icons.space_bar),
              trailing: Switch(
                value: settings.spacebarPlaybackToggle,
                onChanged: (value) async {
                  setState(() => settings.spacebarPlaybackToggle = value);
                  await settings.save();
                },
              ),
            ),
          ListTile(
            title: Text('LastFM'.i18n),
            subtitle: Text(
              (settings.lastFMUsername != null)
                  ? 'Log out'.i18n
                  : 'Login to enable scrobbling.'.i18n,
            ),
            leading: const Icon(FontAwesome5.lastfm),
            onTap: () async {
              if (settings.lastFMUsername != null) {
                //Log out
                settings.lastFMUsername = null;
                settings.lastFMPassword = null;
                await settings.save();
                await GetIt.I<AudioPlayerHandler>().disableLastFM();
                //await GetIt.I<AudioPlayerHandler>().customAction('disableLastFM', Map<String, dynamic>());
                setState(() {});
                Fluttertoast.showToast(msg: 'Logged out!'.i18n);
                return;
              } else {
                showDialog(
                  context: context,
                  builder: (context) => const LastFMLogin(),
                ).then((_) {
                  setState(() {});
                });
              }
            },
            //enabled: false,
          ),
          ListTile(
            title: Text('LastFM API Key'.i18n),
            leading: const Icon(Icons.key),
            trailing: SizedBox(
              width: 75.0,
              child: TextField(
                cursorColor: Theme.of(context).primaryColor,
                onChanged: (s) async {
                  settings.lastFMAPIKey = s;
                  await settings.save();
                },
                decoration: InputDecoration(
                  floatingLabelStyle: TextStyle(
                    color: Theme.of(context).primaryColor,
                  ),
                  focusedBorder: UnderlineInputBorder(
                    borderSide: BorderSide(
                      color: Theme.of(context).primaryColor,
                    ), // Color of the underline when focused
                  ),
                ),
              ),
            ),
          ),
          ListTile(
            title: Text('LastFM API Secret'.i18n),
            leading: const Icon(Icons.warning),
            trailing: SizedBox(
              width: 75.0,
              child: TextField(
                cursorColor: Theme.of(context).primaryColor,
                onChanged: (s) async {
                  settings.lastFMAPISecret = s;
                  await settings.save();
                },
                decoration: InputDecoration(
                  floatingLabelStyle: TextStyle(
                    color: Theme.of(context).primaryColor,
                  ),
                  focusedBorder: UnderlineInputBorder(
                    borderSide: BorderSide(
                      color: Theme.of(context).primaryColor,
                    ), // Color of the underline when focused
                  ),
                ),
              ),
            ),
          ),
          ListTile(
            title: Text('LastFM setup guide'.i18n),
            subtitle: Text('How to set up LastFM scrobbling.'.i18n),
            leading: const Icon(Icons.help_outline),
            onTap: () {
              showDialog<void>(
                context: context,
                builder: (context) => AlertDialog(
                  title: Text('LastFM setup guide'.i18n),
                  content: SingleChildScrollView(
                    child: Text(
                      '''
1. Open last.fm/api/account/create and sign in.
2. Create an application and copy its API Key and Shared Secret into the fields above.
3. Saturn does not use Last.fm web OAuth, so no callback URL is needed. You only need to enter app name nothing else.
4. Tap LastFM, then sign in with your Last.fm username and password.
'''
                          .i18n,
                    ),
                  ),
                  actions: [
                    Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        TextButton(
                          onPressed: () => launchUrlString(
                            'https://www.last.fm/api/account/create',
                          ),
                          child: Text('Open LastFM API account page'.i18n),
                        ),
                        TextButton(
                          onPressed: () => Navigator.of(context).pop(),
                          child: Text('Close'.i18n),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            },
          ),
          ListTile(
            title: Text('LastFM scrobble threshold'.i18n),
            subtitle: Text(
              '${settings.lastFMScrobbleThresholdPercent}% ${'listened'.i18n}',
            ),
            leading: const Icon(Icons.percent),
            trailing: DropdownButton<int>(
              value: settings.lastFMScrobbleThresholdPercent,
              items: [10, 25, 50, 75, 90, 100]
                  .map(
                    (percent) => DropdownMenuItem<int>(
                      value: percent,
                      child: Text('$percent%'),
                    ),
                  )
                  .toList(),
              onChanged: (percent) async {
                if (percent == null) return;
                setState(
                  () => settings.lastFMScrobbleThresholdPercent = percent,
                );
                await settings.save();
              },
            ),
          ),
          if (!kIsWeb && (Platform.isAndroid || Platform.isIOS))
            ListTile(
              title: Text('Ignore interruptions'.i18n),
              subtitle: Text(
                'Keep playing during notifications, navigation, or other apps'
                    .i18n,
              ),
              leading: const Icon(Icons.not_interested),
              trailing: Switch(
                value: settings.ignoreInterruptions,
                onChanged: (bool v) async {
                  setState(() => settings.ignoreInterruptions = v);
                  await settings.save();
                  if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
                    unawaited(
                      GetIt.I<AudioPlayerHandler>().player.engine
                          .setIgnoreInterruptions(v),
                    );
                  }
                },
              ),
            ),
          if (!kIsWeb && Platform.isAndroid)
            ListTile(
              title: Text('Close app when dismissed'.i18n),
              subtitle: Text(
                'Shut down Saturn when swiped away and keep Android Media Resumption active'
                    .i18n,
              ),
              leading: const Icon(Icons.power_settings_new),
              trailing: Switch(
                value: settings.pauseOnTaskRemoved,
                onChanged: (bool value) async {
                  setState(() => settings.pauseOnTaskRemoved = value);
                  await settings.save();
                  try {
                    await const MethodChannel('s.s.saturn/audio_bridge')
                        .invokeMethod('setPauseOnTaskRemoved', {
                          'enabled': value,
                        });
                  } on PlatformException catch (error) {
                    Logger.root.warning(
                      'Could not update pause-on-dismiss preference: ${error.code}',
                    );
                  }
                },
              ),
            ),
          ListTile(
            title: Text('Disable Eastereggs'.i18n),
            leading: GestureDetector(
              onTap: _handleNewYearTestEggTap,
              child: const Icon(Icons.egg),
            ),
            trailing: Switch(
              value: settings.eastereggsDisabled,
              onChanged: (bool v) async {
                setState(() => settings.eastereggsDisabled = v);
                await settings.save();
              },
            ),
          ),
          if (!kIsWeb)
            ListTile(
              title: Text('Application Log'.i18n),
              leading: const Icon(Icons.sticky_note_2),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (context) => const ApplicationLogViewer(),
                ),
              ),
            ),
          const FreezerDivider(),
          ListTile(
            title: Text(
              'Log out'.i18n,
              style: const TextStyle(color: Colors.red),
            ),
            leading: const Icon(Icons.exit_to_app),
            onTap: () {
              showDialog(
                context: context,
                builder: (context) {
                  return AlertDialog(
                    title: Text('Log out'.i18n),
                    content: Text('Are you sure you want to log out?'.i18n),
                    actions: <Widget>[
                      TextButton(
                        style: ButtonStyle(
                          overlayColor: WidgetStateProperty.resolveWith<Color?>(
                            (Set<WidgetState> states) {
                              if (states.contains(WidgetState.pressed)) {
                                return Theme.of(
                                  context,
                                ).primaryColor.withValues(alpha: 0.3);
                              }
                              return null;
                            },
                          ),
                        ),
                        child: Text('Cancel'.i18n),
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                      TextButton(
                        style: ButtonStyle(
                          overlayColor: WidgetStateProperty.resolveWith<Color?>(
                            (Set<WidgetState> states) {
                              if (states.contains(WidgetState.pressed)) {
                                return Theme.of(
                                  context,
                                ).primaryColor.withValues(alpha: 0.3);
                              }
                              return null;
                            },
                          ),
                        ),
                        //child: Text('(ARL ONLY) Continue'.i18n),
                        child: Text('Continue'.i18n),
                        onPressed: () async {
                          Navigator.of(context).pop();
                          try {
                            await logOut();
                          } catch (error, stackTrace) {
                            Logger.root.severe(
                              'Logout failed from General settings',
                              error,
                              stackTrace,
                            );
                            await Fluttertoast.showToast(
                              msg: 'Logout failed: $error',
                            );
                          }
                        },
                      ),
                    ],
                  );
                },
              );
            },
          ),
        ],
      ),
    );
  }
}

class LastFMLogin extends StatefulWidget {
  const LastFMLogin({super.key});

  @override
  _LastFMLoginState createState() => _LastFMLoginState();
}

class _LastFMLoginState extends State<LastFMLogin> {
  String _username = '';
  String _password = '';

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Login to LastFM'.i18n),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            cursorColor: Theme.of(context).primaryColor,
            decoration: InputDecoration(
              hintText: 'Username'.i18n,
              floatingLabelStyle: TextStyle(
                color: Theme.of(context).primaryColor,
              ),
              focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: Theme.of(context).primaryColor),
              ),
            ),
            onChanged: (v) => _username = v,
          ),
          Container(height: 8.0),
          TextField(
            cursorColor: Theme.of(context).primaryColor,
            obscureText: true,
            decoration: InputDecoration(
              hintText: 'Password'.i18n,
              floatingLabelStyle: TextStyle(
                color: Theme.of(context).primaryColor,
              ),
              focusedBorder: UnderlineInputBorder(
                borderSide: BorderSide(color: Theme.of(context).primaryColor),
              ),
            ),
            onChanged: (v) => _password = v,
          ),
        ],
      ),
      actions: [
        Wrap(
          alignment: WrapAlignment.end,
          spacing: 8,
          runSpacing: 4,
          children: [
            TextButton(
              style: ButtonStyle(
                overlayColor: WidgetStateProperty.resolveWith<Color?>((
                  Set<WidgetState> states,
                ) {
                  if (states.contains(WidgetState.pressed)) {
                    return Theme.of(context).primaryColor.withValues(alpha: 0.3);
                  }
                  return null;
                }),
              ),
              child: Text('Cancel'.i18n),
              onPressed: () => Navigator.of(context).pop(),
            ),
            TextButton(
              style: ButtonStyle(
                overlayColor: WidgetStateProperty.resolveWith<Color?>((
                  Set<WidgetState> states,
                ) {
                  if (states.contains(WidgetState.pressed)) {
                    return Theme.of(context).primaryColor.withValues(alpha: 0.3);
                  }
                  return null;
                }),
              ),
              child: Text('Login'.i18n),
              onPressed: () async {
                LastFM last;
                try {
                  last = await LastFM.authenticate(
                    apiKey: settings.lastFMAPIKey ?? '',
                    apiSecret: settings.lastFMAPISecret ?? '',
                    username: _username,
                    password: _password,
                  );
                } catch (e) {
                  Logger.root.severe('Error authorizing LastFM: $e');
                  Fluttertoast.showToast(msg: 'Authorization error!'.i18n);
                  return;
                }
                //Save
                settings.lastFMUsername = last.username;
                settings.lastFMPassword = last.passwordHash;
                await settings.save();
                await GetIt.I<AudioPlayerHandler>().authorizeLastFM();
                if (context.mounted) Navigator.of(context).pop();
              },
            ),
          ],
        ),
      ],
    );
  }
}

class StorageInfo {
  final String rootDir;
  final String appFilesDir;
  final int availableBytes;

  StorageInfo({
    required this.rootDir,
    required this.appFilesDir,
    required this.availableBytes,
  });
}

Future<List<StorageInfo>> getStorageInfo() async {
  if (!Platform.isAndroid && !Platform.isIOS) {
    // Initializes the DiskSpace class.
    final diskSpace = DiskSpace();

    // Scan for disks in the system.
    await diskSpace.scan();
    final externalDirectories = diskSpace.disks;

    List<StorageInfo> storageInfoList = [];

    if (externalDirectories.isNotEmpty) {
      for (final disk in externalDirectories) {
        var availableMegaBytes = disk.availableSpace / 1048576;

        storageInfoList.add(
          StorageInfo(
            rootDir: disk.devicePath,
            appFilesDir: disk.mountPath,
            availableBytes: availableMegaBytes > 0
                ? (availableMegaBytes * 1000000).floor()
                : 0,
          ),
        );
      }
    }

    return storageInfoList;
  } else {
    List<Directory?>? externalDirectories;
    if (Platform.isAndroid) {
      externalDirectories = await getExternalStorageDirectories();
      externalDirectories?.add(
        Directory(
          await ExternalPath.getExternalStoragePublicDirectory(
            ExternalPath.DIRECTORY_MUSIC,
          ),
        ),
      );
    } else {
      externalDirectories = [await getDownloadsDirectory()];
    }

    List<StorageInfo> storageInfoList = [];

    if (externalDirectories != null && externalDirectories.isNotEmpty) {
      for (var dir in externalDirectories) {
        var availableMegaBytes = 0.0;
        try {
          availableMegaBytes =
              (await disk_space_2.DiskSpace.getFreeDiskSpaceForPath(
                dir!.path,
              )) ??
              0.0;
        } catch (e) {
          appLogger.warning('Error getting disk space for path', e);
        }

        if (dir!.path.contains('s.s.saturn')) {
          //Skip app internal storage
          continue;
        }

        storageInfoList.add(
          StorageInfo(
            rootDir: dir.path,
            appFilesDir: dir.path,
            availableBytes: availableMegaBytes > 0
                ? (availableMegaBytes * 1000000).floor()
                : 0,
          ),
        );
      }
    }

    return storageInfoList;
  }
}

class DirectoryPicker extends StatefulWidget {
  final String initialPath;
  final Function onSelect;
  const DirectoryPicker(this.initialPath, {required this.onSelect, super.key});

  @override
  _DirectoryPickerState createState() => _DirectoryPickerState();
}

class _DirectoryPickerState extends State<DirectoryPicker> {
  late String _path;
  String? _previous;
  String? _root;

  // Alternative Native file picker, not skinned
  // DirectoryLocation? _pickedDirectory;
  // Future<bool> _isPickDirectorySupported = FlutterFileDialog.isPickDirectorySupported();

  @override
  void initState() {
    _path = widget.initialPath;
    super.initState();
  }

  Future _resetPath() async {
    final appFilesDir = await getApplicationDocumentsDirectory();
    setState(() => _path = appFilesDir.path);
  }

  /*Future<void> _pickDirectory() async {
    _pickedDirectory = (await FlutterFileDialog.pickDirectory());
    setState(() {});
  }*/

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar(
        'Pick-a-Path'.i18n,
        actions: <Widget>[
          IconButton(
            icon: Icon(Icons.sd_card, semanticLabel: 'Select storage'.i18n),
            onPressed: () {
              //_pickDirectory();
              //Chose storage
              showDialog(
                context: context,
                builder: (context) {
                  return AlertDialog(
                    title: Text('Select storage'.i18n),
                    content: FutureBuilder(
                      future: getStorageInfo(),
                      builder: (context, snapshot) {
                        if (snapshot.hasError) return const ErrorScreen();
                        if (!snapshot.hasData) {
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8.0),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: <Widget>[
                                CircularProgressIndicator(
                                  color: Theme.of(context).primaryColor,
                                ),
                              ],
                            ),
                          );
                        }
                        final storages = snapshot.data ?? <StorageInfo>[];
                        final maxListHeight =
                            MediaQuery.sizeOf(context).height * 0.65;
                        final listHeight = (storages.length * 56.0)
                            .clamp(56.0, maxListHeight)
                            .toDouble();
                        return SizedBox(
                          height: listHeight,
                          child: SingleChildScrollView(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: List.generate(storages.length, (i) {
                                final si = storages[i];
                                return ListTile(
                                  title: Text(si.rootDir),
                                  leading: const Icon(Icons.sd_card),
                                  trailing: Text(filesize(si.availableBytes)),
                                  onTap: () {
                                    setState(() {
                                      _path = si.appFilesDir;
                                      _root = si.rootDir;
                                      if (i != 0) _root = si.appFilesDir;
                                    });
                                    Navigator.of(context).pop();
                                  },
                                );
                              }),
                            ),
                          ),
                        );
                      },
                    ),
                  );
                },
              );
            },
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        child: const Icon(Icons.done),
        onPressed: () {
          //When folder confirmed
          widget.onSelect(_path);
          Navigator.of(context).pop();
        },
      ),
      body: FutureBuilder(
        future: Directory(_path).list().toList(),
        builder: (BuildContext context, AsyncSnapshot snapshot) {
          //On error go to last good path
          if (snapshot.hasError) {
            Future.delayed(const Duration(milliseconds: 50), () {
              if (_previous == null) {
                _resetPath();
                return;
              }
              setState(() => _path = _previous!);
            });
          }
          if (!snapshot.hasData) {
            return Center(
              child: CircularProgressIndicator(
                color: Theme.of(context).primaryColor,
              ),
            );
          }

          List<FileSystemEntity> data = snapshot.data;
          return SilkyListView(
            silkyConfig: silkyScrollConfig,
            children: <Widget>[
              ListTile(title: Text(_path)),
              ListTile(
                title: Text('Go up'.i18n),
                leading: const Icon(Icons.arrow_upward),
                onTap: () {
                  setState(() {
                    if (_root == _path) {
                      Fluttertoast.showToast(
                        msg: 'Permission denied'.i18n,
                        gravity: ToastGravity.BOTTOM,
                      );
                      return;
                    }
                    _previous = _path;
                    _path = Directory(_path).parent.path;
                  });
                },
              ),
              ...List.generate(data.length, (i) {
                FileSystemEntity f = data[i];
                if (f is Directory) {
                  return ListTile(
                    title: Text(f.path.split('/').last),
                    leading: const Icon(Icons.folder),
                    onTap: () {
                      setState(() {
                        _previous = _path;
                        _path = f.path;
                      });
                    },
                  );
                }
                return const SizedBox(height: 0, width: 0);
              }),
            ],
          );
        },
      ),
    );
  }
}

class CreditsScreen extends StatefulWidget {
  const CreditsScreen({super.key});

  @override
  _CreditsScreenState createState() => _CreditsScreenState();
}

class _CreditsScreenState extends State<CreditsScreen> {
  String _version = '';

  Future<void> _openPrivateRelay() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const PrivateSoundCloudRelayScreen()),
    );
  }


  // static final List<List<String>> translators = [
  //   ['Xandar Null', 'Arabic'],
  //   ['Markus', 'German'],
  //   ['Andrea', 'Italian'],
  //   ['Diego Hiro', 'Portuguese'],
  //   ['Orfej', 'Russian'],
  //   ['Chino Pacia', 'Filipino'],
  //   ['ArcherDelta & PetFix', 'Spanish'],
  //   ['Shazzaam', 'Croatian'],
  //   ['VIRGIN_KLM', 'Greek'],
  //   ['koreezzz', 'Korean'],
  //   ['Fwwwwwwwwwweze', 'French'],
  //   ['kobyrevah', 'Hebrew'],
  //   ['HoScHaKaL', 'Turkish'],
  //   ['MicroMihai', 'Romanian'],
  //   ['LenteraMalam', 'Indonesian'],
  //   ['RTWO2', 'Persian']
  // ];

  @override
  void initState() {
    PackageInfo.fromPlatform().then((info) {
      final flavorSuffix =
          appBuildFlavor != 'stable' && appBuildFlavor.isNotEmpty
          ? ' ($appBuildFlavor)'
          : '';
      setState(() {
        _version = 'v${info.version}$flavorSuffix';
      });
    });
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar('About'.i18n),
      body: SilkyListView(
        silkyConfig: silkyScrollConfig,
        children: [
          const FreezerTitle(),
          GestureDetector(
            onLongPress: _openPrivateRelay,
            child:Text(_version,textAlign:TextAlign.center,
              style:const TextStyle(fontStyle:FontStyle.italic)),
          ),
          const FreezerDivider(),
          ListTile(
            title: Text('Telegram Channel'.i18n),
            subtitle: Text('To get latest releases'.i18n),
            leading: const Icon(
              FontAwesome5.telegram,
              color: Color(0xFF27A2DF),
              size: 36.0,
            ),
            onTap: () {
              launchUrlString('https://t.me/SaturnReleases');
            },
          ),
          ListTile(
            title: Text('Telegram Group'.i18n),
            subtitle: Text('Official chat'.i18n),
            leading: const Icon(
              FontAwesome5.telegram,
              color: Colors.cyan,
              size: 36.0,
            ),
            onTap: () {
              launchUrlString('https://t.me/SaturnDiscuss');
            },
          ),
          ListTile(
            title: Text('Discord'.i18n),
            subtitle: Text('Official Discord server'.i18n),
            leading: const Icon(
              FontAwesome5.discord,
              color: Color(0xff7289da),
              size: 36.0,
            ),
            onTap: () {
              launchUrlString('https://saturn.kim/discord');
            },
          ),
          ListTile(
            title: Text('Repository'.i18n),
            subtitle: Text('Source code, report issues there.'.i18n),
            leading: const Icon(Icons.code, color: Colors.green, size: 36.0),
            onTap: () {
              launchUrlString('https://github.com/Sheathed/Saturn');
            },
          ),
          ListTile(
            title: Text('Donate'.i18n),
            subtitle: Text(
              'Send crypto to the Saturn fund to support the development.'.i18n,
            ),
            leading: const Icon(
              FontAwesome5.bitcoin,
              color: Color.fromRGBO(247, 147, 26, 58),
              size: 36.0,
            ),
            onTap: () {
              launchUrlString('https://fund.saturn.kim/');
            },
          ),
          const FreezerDivider(),
          ListTile(
            title: const Text('bw86'),
            subtitle: Text('Logo Designer, Developer'.i18n),
            onTap: () {
              showDialog(
                context: context,
                builder: (context) {
                  return AlertDialog(
                    title: Text('Visit my site!'.i18n),
                    content: Text('www.autow.in'.i18n),
                    actions: <Widget>[
                      TextButton(
                        style: ButtonStyle(
                          foregroundColor: WidgetStateProperty.all<Color>(
                            Theme.of(context).primaryColor,
                          ),
                        ),
                        onPressed: () => Navigator.of(context).pop(),
                        child: Text('AGREE'.i18n),
                      ),
                    ],
                  );
                },
              );
            },
          ),
          ListTile(
            title: const Text('Matt'),
            subtitle: Text('Developer'.i18n),
            onTap: () {
              showDialog(
                context: context,
                builder: (context) {
                  return AlertDialog(
                    title: Text('hiya!! please star the repo'.i18n),
                    content: Text('github.com/Sheathed'.i18n),
                    actions: <Widget>[
                      TextButton(
                        style: ButtonStyle(
                          foregroundColor: WidgetStateProperty.all<Color>(
                            Theme.of(context).primaryColor,
                          ),
                        ),
                        onPressed: () => Navigator.of(context).pop(),
                        child: Text('AGREE'.i18n),
                      ),
                    ],
                  );
                },
              );
            },
          ),
          ListTile(
            title: const Text('ettex, Xander Null, Francesco, Tobs'),
            subtitle: Text('Original Freezer App'.i18n),
          ),
          ListTile(
            title: Text('Open-Source Licenses & Libraries'.i18n),
            onTap: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (context) => const LicensesScreen()),
            ),
          ),
          const FreezerDivider(),
          Padding(
            padding: const EdgeInsets.fromLTRB(0, 4, 0, 8),
            child: Text(
              'Huge thanks to all the contributors! <3'.i18n,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 16.0),
            ),
          ),
          const FreezerDivider(),
        ],
      ),
    );
  }
}

class LicensesScreen extends StatefulWidget {
  const LicensesScreen({super.key});

  @override
  _LicensesScreenState createState() => _LicensesScreenState();
}

class _LicensesScreenState extends State<LicensesScreen> {
  // Each entry: [packages, shortSubtitle, fullLicenseText]
  static final List<List<String>> licenses = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _loadLicenses();
  }

  // Load licenses from Flutter's LicenseRegistry and populate `licenses`.
  // We collect package names (comma-separated), a short subtitle (first line)
  // and the full license text for the detail view.
  Future<void> _loadLicenses() async {
    // Don't reload if already loaded
    if (licenses.isNotEmpty) return;

    final List<List<String>> loaded = [];

    try {
      // Group by package name (normalized) -> collect distinct license texts and
      // original package name variants for display.
      final Map<String, Set<String>> pkgToTexts = {};
      final Map<String, Set<String>> pkgToDisplayNames = {};

      String normalizePkg(String pkg) {
        var n = pkg.trim();
        if (n.contains('/')) n = n.split('/').last;
        if (n.contains(':')) n = n.split(':').last;
        return n.toLowerCase();
      }

      await LicenseRegistry.licenses.forEach((LicenseEntry entry) {
        // Build full text from paragraphs and normalize whitespace
        final List<String> parts = entry.paragraphs
            .map((p) => p.text.trim())
            .where((t) => t.isNotEmpty)
            .toList();
        if (parts.isEmpty) return;
        final String fullText = parts.join('\n\n').trim();

        for (final pkg in entry.packages) {
          final String key = normalizePkg(pkg);
          pkgToTexts.putIfAbsent(key, () => <String>{});
          pkgToDisplayNames.putIfAbsent(key, () => <String>{});
          pkgToTexts[key]!.add(fullText);
          pkgToDisplayNames[key]!.add(pkg.trim());
        }
      });

      // Heuristic grouping: compute token frequencies from all display names
      // (split on non-alphanumerics) and prefer tokens that appear across
      // multiple packages (eg. 'accessibility'). This lets us group related
      // packages by a common name fragment.
      final Map<String, int> tokenFreq = {};
      final RegExp splitter = RegExp(r'[^A-Za-z0-9]+');

      for (final names in pkgToDisplayNames.values) {
        for (final name in names) {
          final tokens = name
              .split(splitter)
              .map((t) => t.toLowerCase())
              .where((t) => t.length >= 4)
              .toSet();
          for (final t in tokens) {
            tokenFreq[t] = (tokenFreq[t] ?? 0) + 1;
          }
        }
      }

      // For each package key, pick the best grouping token (highest global freq)
      // from its display names. If none found, fall back to the normalized key.
      final Map<String, Set<String>> groupKeyToPkgs = {};
      final Map<String, Set<String>> groupKeyToTexts = {};

      for (final key in pkgToDisplayNames.keys) {
        final names = pkgToDisplayNames[key]!.toList();
        String? bestToken;
        int bestScore = 0;
        for (final name in names) {
          final tokens = name
              .split(splitter)
              .map((t) => t.toLowerCase())
              .where((t) => t.length >= 4);
          for (final t in tokens) {
            final score = tokenFreq[t] ?? 0;
            if (score > bestScore ||
                (score == bestScore &&
                    (bestToken == null || t.length > bestToken.length))) {
              bestToken = t;
              bestScore = score;
            }
          }
        }

        // Determine group key
        final String groupKey = (bestToken != null && bestScore > 1)
            ? bestToken
            : key;

        groupKeyToPkgs.putIfAbsent(groupKey, () => <String>{});
        groupKeyToPkgs[groupKey]!.addAll(pkgToDisplayNames[key]!);

        groupKeyToTexts.putIfAbsent(groupKey, () => <String>{});
        groupKeyToTexts[groupKey]!.addAll(pkgToTexts[key]!);
      }

      // Build loaded entries from groups
      for (final groupKey in groupKeyToPkgs.keys) {
        final displayNames = groupKeyToPkgs[groupKey]!.toList()..sort();
        final title = displayNames.join(', ');

        final texts = groupKeyToTexts[groupKey]!.toList();
        String subtitle;
        String content;
        if (texts.isEmpty) {
          subtitle = 'License'.i18n;
          content = '';
        } else if (texts.length == 1) {
          content = texts.first;
          subtitle = content.split('\n').first.trim();
        } else {
          final sb = StringBuffer();
          for (var i = 0; i < texts.length; i++) {
            sb.writeln('----- License ${i + 1} -----');
            sb.writeln(texts[i]);
            sb.writeln();
          }
          content = sb.toString().trim();
          subtitle = 'Multiple licenses (${texts.length})';
        }

        loaded.add([title, subtitle, content]);
      }
    } catch (e) {
      // If something goes wrong, add a small fallback entry
      loaded.add(['unknown', 'Failed to load licenses', 'Error: $e']);
    }

    if (mounted) {
      setState(() {
        licenses.clear();
        licenses.addAll(loaded);
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar('Open-Source Licenses & Libs'.i18n),
      body: _loading && licenses.isEmpty
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  CircularProgressIndicator(
                    color: Theme.of(context).primaryColor,
                  ),
                  const SizedBox(height: 12.0),
                  Text('Loading licenses...'.i18n),
                ],
              ),
            )
          : SilkyListView(
              silkyConfig: silkyScrollConfig,
              children: [
                ...List.generate(
                  licenses.length,
                  (i) => ListTile(
                    title: Text(licenses[i][0]),
                    subtitle: Text(licenses[i][1]),
                    onTap: () {
                      // Show the full license text on tap
                      if (context.mounted) {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (context) => LicenseDetail(
                              title: licenses[i][0],
                              content: licenses[i][2],
                            ),
                          ),
                        );
                      }
                    },
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(0, 4, 0, 8),
                  child: Text(
                    'Huge thanks to all contributors! <3'.i18n,
                    textAlign: TextAlign.center,
                    style: const TextStyle(fontSize: 16.0),
                  ),
                ),
              ],
            ),
    );
  }
}

class PlatformSettingsScreen extends StatefulWidget {
  const PlatformSettingsScreen({super.key});

  @override
  State<PlatformSettingsScreen> createState() => _PlatformSettingsScreenState();
}

class _PlatformSettingsScreenState extends State<PlatformSettingsScreen> {
  Set<String> _loggedInPlatformIds = {};

  @override
  void initState() {
    super.initState();
    _refreshLoggedInPlatforms();
  }

  Future<void> _refreshLoggedInPlatforms() async {
    final loggedInIds = <String>{};
    for (final platform in PlatformRegistry.instance.allPlatforms) {
      try {
        if (await platform.isLoggedIn()) {
          loggedInIds.add(platform.platformId);
        }
      } catch (e) {
        Logger.root.fine(
          'Could not check ${platform.platformId} login status: $e',
        );
      }
    }
    if (mounted) setState(() => _loggedInPlatformIds = loggedInIds);
    final loggedInPlatforms = PlatformRegistry.instance.allPlatforms
        .where((p) => loggedInIds.contains(p.platformId))
        .toList();
    if (loggedInPlatforms.isNotEmpty) {
      await Future.wait(
        loggedInPlatforms.map((platform) async {
          try {
            await platform.refreshSettings();
          } catch (e) {
            Logger.root.fine(
              'Could not refresh ${platform.platformId} settings: $e',
            );
          }
        }),
      );
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: FreezerAppBar('Platforms'.i18n),
      body: SilkyListView(
        silkyConfig: silkyScrollConfig,
        children: [
          ListTile(
            title: Text('Accounts & Platforms'.i18n),
            subtitle: Text('Manage your streaming platform connections.'.i18n),
            leading: const Icon(Icons.account_circle),
            onTap: () async {
              await Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (context) => PlatformLoginScreen(callback: null),
                ),
              );
              await _refreshLoggedInPlatforms();
            },
          ),
          ListTile(
            title: Text('Log tracks'.i18n),
            subtitle: Text(
              'Send track listen logs to platforms, enable it for features like Flow to work properly'
                  .i18n,
            ),
            trailing: Switch(
              value: settings.logListen,
              onChanged: (bool v) {
                setState(() => settings.logListen = v);
                settings.save();
              },
            ),
            leading: const Icon(Icons.history_toggle_off),
          ),
          const FreezerDivider(),
          ...PlatformRegistry.instance.allPlatforms
              .where(
                (platform) =>
                    _loggedInPlatformIds.contains(platform.platformId),
              )
              .expand((platform) {
                final settingsList = platform.settings;
                final supportsLogging =
                    platform.capabilities.supportsListenLogging;
                if (settingsList.isEmpty && !supportsLogging) return <Widget>[];

                return [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 24, 16, 8),
                    child: Row(
                      children: [
                        platform.buildPlatformIcon(
                          color: Theme.of(context).primaryColor,
                          size: 20,
                        ),
                        const SizedBox(width: 12),
                        Text(
                          platform.platformName.toUpperCase(),
                          style: TextStyle(
                            color: Theme.of(context).primaryColor,
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                            letterSpacing: 1.5,
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (supportsLogging)
                    SwitchListTile(
                      title: Text('Log tracks'.i18n),
                      subtitle: Text(
                        settings.logListen
                            ? 'Send track listen logs to ${platform.platformName}'
                            : 'Enable global "Log tracks" above to use per-platform logging'
                                .i18n,
                      ),
                      secondary: const Icon(Icons.history_toggle_off),
                      value:
                          settings.logListen &&
                          settings.getPlatformLogListen(platform.platformId),
                      onChanged: settings.logListen
                          ? (bool v) {
                              setState(() {
                                settings.setPlatformLogListen(
                                  platform.platformId,
                                  v,
                                );
                              });
                              settings.save();
                            }
                          : null,
                    ),
                  ...settingsList.map((setting) {
                    if (setting is BooleanPlatformSetting) {
                      return SwitchListTile(
                        title: Text(setting.title),
                        subtitle: Text(setting.description),
                        secondary: Icon(setting.icon),
                        value: setting.currentValue,
                        onChanged: (val) async {
                          await setting.onChanged(val);
                          setState(() {});
                        },
                      );
                    } else if (setting is ChoicePlatformSetting) {
                      return ListTile(
                        title: Text(setting.title),
                        subtitle: Text(setting.description),
                        leading: Icon(setting.icon),
                        onTap: () {
                          showDialog(
                            context: context,
                            builder: (context) => SimpleDialog(
                              title: Text(setting.title),
                              children: setting.options.map((opt) {
                                return ListTile(
                                  title: Text(opt.label),
                                  subtitle: opt.subtitle != null
                                      ? Text(opt.subtitle!)
                                      : null,
                                  onTap: () async {
                                    await setting.onChanged(opt.value);
                                    if (context.mounted) {
                                      Navigator.of(context).pop();
                                    }
                                    setState(() {});
                                  },
                                );
                              }).toList(),
                            ),
                          );
                        },
                      );
                    } else if (setting is ActionPlatformSetting) {
                      return ListTile(
                        title: Text(setting.title),
                        subtitle: Text(setting.description),
                        leading: Icon(setting.icon),
                        onTap: () async {
                          await setting.onAction(context);
                          setState(() {});
                        },
                      );
                    } else if (setting is WidgetPlatformSetting) {
                      return setting.builder(context);
                    }
                    return const SizedBox.shrink();
                  }),
                ];
              }),
        ],
      ),
    );
  }
}

class _DiscordCustomTemplateEditor extends StatefulWidget {
  const _DiscordCustomTemplateEditor();

  @override
  State<_DiscordCustomTemplateEditor> createState() =>
      _DiscordCustomTemplateEditorState();
}

class _DiscordCustomTemplateEditorState
    extends State<_DiscordCustomTemplateEditor> {
  late final TextEditingController _controller;
  final ScrollController _placeholderScrollController = ScrollController();
  Timer? _debounce;

  bool get _isDesktop =>
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux ||
      defaultTargetPlatform == TargetPlatform.macOS;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(
      text: settings.discordRpcCustomTemplate,
    );
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _controller.dispose();
    _placeholderScrollController.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    setState(() {});
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 400), () {
      _saveAndRefresh(value);
    });
  }

  Future<void> _saveAndRefresh(String value) async {
    settings.discordRpcCustomTemplate = value;
    await settings.save();
    if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
      unawaited(GetIt.I<AudioPlayerHandler>().refreshDiscordRPC());
    }
  }

  void _insertPlaceholder(String token) {
    final text = _controller.text;
    final sel = _controller.selection;
    final start = sel.isValid && sel.start >= 0 ? sel.start : text.length;
    final end = sel.isValid && sel.end >= 0 ? sel.end : text.length;
    final updated = text.replaceRange(start, end, token);
    _controller.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: start + token.length),
    );
    _onChanged(updated);
  }

  String _previewText() {
    String title = 'Song Title';
    String artist = 'Artist Name';
    String album = 'Album Name';
    String? platform = 'Deezer';
    if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
      final item = GetIt.I<AudioPlayerHandler>().mediaItem.value;
      if (item != null) {
        title = item.title;
        artist = item.artist ?? artist;
        album = item.album ?? '';
        platform = item.extras?['platformName'] as String?;
      }
    }
    return DiscordRPCService.formatCustomTemplate(
      _controller.text,
      songName: title,
      artist: artist,
      album: album,
      platformName: platform,
      appName: 'Saturn',
      appVersion: '1.0',
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(56, 0, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _controller,
            decoration: InputDecoration(
              labelText: 'Custom "Listening to" template'.i18n,
              hintText: '%title% — %artist%',
              isDense: true,
              border: const OutlineInputBorder(),
              counter: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${'Preview: Listening to'.i18n} ${_previewText()}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  Text(
                    '${_controller.text.length}/128',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            maxLength: 128,
            onChanged: _onChanged,
            onSubmitted: (v) {
              _debounce?.cancel();
              _saveAndRefresh(v);
            },
          ),
          const SizedBox(height: 8),
          _isDesktop
              ? Scrollbar(
                  controller: _placeholderScrollController,
                  thumbVisibility: true,
                  interactive: true,
                  child: _buildPlaceholderList(),
                )
              : _buildPlaceholderList(),
        ],
      ),
    );
  }

  Widget _buildPlaceholderList() => SilkySingleChildScrollView(
    silkyConfig: silkyHorizontalScrollConfig.copyWith(
      mouseWheelVerticalDeltaBehavior: MouseWheelVerticalDeltaBehavior.always,
    ),
    controller: _placeholderScrollController,
    scrollDirection: Axis.horizontal,
    padding: EdgeInsets.only(bottom: _isDesktop ? 12 : 0),
    physics: const AlwaysScrollableScrollPhysics(),
    child: Row(
      children: [
        for (final p in DiscordRPCService.customPlaceholders)
          Padding(
            padding: const EdgeInsets.only(right: 6),
            child: ActionChip(
              label: Text('${p.token}  ${p.label.i18n}'),
              visualDensity: VisualDensity.compact,
              onPressed: () => _insertPlaceholder(p.token),
            ),
          ),
      ],
    ),
  );
}

class _DiscordAccountTile extends StatefulWidget {
  const _DiscordAccountTile();

  @override
  State<_DiscordAccountTile> createState() => _DiscordAccountTileState();
}

class _DiscordAccountTileState extends State<_DiscordAccountTile> {
  bool _busy = false;
  bool _signedIn = false;
  String? _username;

  @override
  void initState() {
    super.initState();
    _syncState();
  }

  Future<void> _syncState() async {
    final rpc = await DiscordRPCService.getInstance();
    if (!mounted) return;
    setState(() {
      _signedIn = rpc.isDiscordOAuthSignedIn;
      _username = rpc.discordOAuthUsername ?? settings.discordOAuthUsername;
    });
  }

  Future<void> _signIn() async {
    setState(() => _busy = true);
    try {
      final rpc = await DiscordRPCService.getInstance();
      final err = await rpc.signInWithDiscord();
      if (!mounted) return;
      if (err != null) {
        Fluttertoast.showToast(
          msg: err,
          toastLength: Toast.LENGTH_LONG,
          gravity: ToastGravity.BOTTOM,
        );
      } else {
        if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
          unawaited(GetIt.I<AudioPlayerHandler>().refreshDiscordRPC());
        }
        Fluttertoast.showToast(
          msg: 'Connected to Discord'.i18n,
          toastLength: Toast.LENGTH_SHORT,
          gravity: ToastGravity.BOTTOM,
        );
      }
      await _syncState();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _signOut() async {
    setState(() => _busy = true);
    try {
      final rpc = await DiscordRPCService.getInstance();
      await rpc.signOutOfDiscord();
      if (GetIt.I.isRegistered<AudioPlayerHandler>()) {
        unawaited(GetIt.I<AudioPlayerHandler>().refreshDiscordRPC());
      }
      await _syncState();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final title = _signedIn
        ? (_username != null && _username!.isNotEmpty
              ? 'Discord: $_username'
              : 'Discord account connected'.i18n)
        : 'Connect Discord account'.i18n;
    final subtitle = _signedIn
        ? 'Join & Ask-to-Join notifications enabled'.i18n
        : (Platform.isIOS
              ? 'Sign in with Discord to enable Rich Presence and Club invites'
                    .i18n
              : 'Optional: enables in-app Join & Ask-to-Join notifications'
                    .i18n);
    return ListTile(
      leading: const Icon(Icons.link),
      title: Text(title),
      subtitle: Text(subtitle),
      trailing: _busy
          ? const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : (_signedIn
                ? TextButton(
                    onPressed: _signOut,
                    child: Text('Sign out'.i18n),
                  )
                : FilledButton.tonal(
                    onPressed: _signIn,
                    child: Text('Sign in'.i18n),
                  )),
    );
  }
}
