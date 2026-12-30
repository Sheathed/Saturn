import 'package:material_ui/material_ui.dart';
import 'package:i18n_extension/i18n_extension.dart';

import '../languages/crowdin.dart';
import 'languages/en_us.dart';

List<Language> languages = [
  Language('en', 'US', 'English'),
  Language('en', 'GB', 'English (UK)'),
  Language('ar', 'AR', 'Arabic'),
  Language('pt', 'BR', 'Brazil'),
  Language('it', 'IT', 'Italian'),
  Language('de', 'DE', 'German'),
  Language('ru', 'RU', 'Russian'),
  Language('es', 'ES', 'Spanish'),
  Language('hr', 'HR', 'Croatian'),
  Language('el', 'GR', 'Greek'),
  Language('ko', 'KO', 'Korean'),
  Language('fr', 'FR', 'Baguette'),
  Language('he', 'IL', 'Hebrew'),
  Language('tr', 'TR', 'Turkish'),
  Language('ro', 'RO', 'Romanian'),
  Language('id', 'ID', 'Indonesian'),
  Language('fa', 'IR', 'Persian'),
  Language('pl', 'PL', 'Polish'),
  Language('uk', 'UA', 'Ukrainian'),
  Language('hu', 'HU', 'Hungarian'),
  Language('ur', 'PK', 'Urdu'),
  Language('hi', 'IN', 'Hindi'),
  Language('sk', 'SK', 'Slovak'),
  Language('cs', 'CZ', 'Czech'),
  Language('vi', 'VI', 'Vietnamese'),
  Language('nl', 'NL', 'Dutch'),
  Language('sl', 'SL', 'Slovenian'),
  Language('zh', 'CN', 'Chinese'),
  Language('fil', 'PH', 'Filipino'),
  Language('ast', 'ES', 'Asturian'),
  Language('bul', 'BG', 'Bulgarian'),
  Language('lt', 'LT', 'Lithuanian'),
];
List<Locale> get supportedLocales => languages.map((l) => l.getLocale).toList();

extension Localization on String {
  static String? _cachedLocaleKey;
  static Translations? _cachedTranslations;

  static Translations _translationsForActiveLocale() {
    final activeTag = I18n.languageTag.toLowerCase().replaceAll('_', '-');
    if (_cachedTranslations != null && _cachedLocaleKey == activeTag) {
      return _cachedTranslations!;
    }
    var t = Translations.byLocale('en-US') + language_en_US;
    // Load ONLY the active Crowdin locale instead of merging all 30 languages
    // (saves ~10-15 MB of unused UTF-16 translation strings in RAM).
    if (activeTag.isNotEmpty && activeTag != 'en-us' && activeTag != 'en') {
      final exact = crowdin[activeTag];
      if (exact != null) {
        t = t + {activeTag: exact};
      } else {
        final langPrefix = activeTag.split('-').first;
        for (final entry in crowdin.entries) {
          if (entry.key == langPrefix ||
              entry.key.startsWith('$langPrefix-')) {
            t = t + {entry.key: entry.value};
            break;
          }
        }
      }
    }
    _cachedLocaleKey = activeTag;
    _cachedTranslations = t;
    return t;
  }

  String get i18n => localize(this, _translationsForActiveLocale());
}

class Language {
  String name;
  String locale;
  String country;
  Language(this.locale, this.country, this.name);

  Locale get getLocale => Locale(locale, country);
}
