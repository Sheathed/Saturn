"""Import a Crowdin or Weblate translations ZIP into the app's Dart translation map."""

import argparse
import json
import zipfile
from pathlib import Path


ROOT = Path(__file__).resolve().parent.parent
ARCHIVE_CANDIDATES = (
    ROOT / "translations" / "translations.zip",
    ROOT / "translations" / "Saturn (translations).zip",
)
DEFAULT_ARCHIVE = next(
    (candidate for candidate in ARCHIVE_CANDIDATES if candidate.exists()),
    ARCHIVE_CANDIDATES[0],
)
OUTPUT_DART = ROOT / "lib" / "languages" / "crowdin.dart"

# Crowdin ZIP folder names mapped to the locale IDs used by the app.
FOLDER_TO_CROWDIN_LOCALE = {
    "ar": "ar-ar",
    "ast": "ast-es",
    "bg": "bul-bg",
    "cs": "cs-cz",
    "de": "de-de",
    "el": "el-gr",
    "en-GB": "en-gb",
    "es-ES": "es-es",
    "fa": "fa-ir",
    "fil": "fil-ph",
    "fr": "fr-fr",
    "he": "he-il",
    "hi": "hi-in",
    "hr": "hr-hr",
    "hu": "hu-hu",
    "id": "id-id",
    "it": "it-it",
    "ko": "ko-ko",
    "lt": "lt-lt",
    "nl": "nl-nl",
    "pl": "pl-pl",
    "pt-BR": "pt-br",
    "ro": "ro-ro",
    "ru": "ru-ru",
    "sk": "sk-sk",
    "sl": "sl-sl",
    "tr": "tr-tr",
    "uk": "uk-ua",
    "ur-PK": "ur-pk",
    "vi": "vi-vi",
    "zh-CN": "zh-cn",
}
CROWDIN_LOCALE_TO_FOLDER = {
    locale: folder for folder, locale in FOLDER_TO_CROWDIN_LOCALE.items()
}

# Additional locale code aliases commonly exported by Weblate (normalized to lowercase hyphenated).
WEBLATE_LOCALE_ALIASES = {
    "es": "es-es",
    "ur": "ur-pk",
    "tl": "fil-ph",
    "iw": "he-il",
    "zh": "zh-cn",
    "zh-hans": "zh-cn",
    "zh-hans-cn": "zh-cn",
}

# Source locale codes to ignore (en_us.dart is the source of truth).
SOURCE_LOCALES = {"en", "en-us"}

_NORMALIZED_LOCALE_MAP = {
    **{folder.lower(): locale for folder, locale in FOLDER_TO_CROWDIN_LOCALE.items()},
    **{locale.lower(): locale for locale in CROWDIN_LOCALE_TO_FOLDER},
    **WEBLATE_LOCALE_ALIASES,
}


def _match_locale_token(token: str) -> str | None:
    raw = token.strip()
    if not raw:
        return None
    normalized = raw.replace("_", "-").lower()
    if normalized in SOURCE_LOCALES:
        return None
    if normalized in _NORMALIZED_LOCALE_MAP:
        return _NORMALIZED_LOCALE_MAP[normalized]
    # Handle Weblate "<project>-<component>-<locale>" or "saturn_<locale>" filenames
    # e.g. "saturn-saturnapp-pt_BR", "saturn-saturnapp-zh_Hans", "saturn-saturnapp-en"
    hyphen_parts = raw.split("-")
    if len(hyphen_parts) >= 2:
        for tail_len in (2, 1):
            if len(hyphen_parts) >= tail_len + 1:
                candidate = "-".join(hyphen_parts[-tail_len:]).replace("_", "-").lower()
                if candidate in SOURCE_LOCALES:
                    return None
                if candidate in _NORMALIZED_LOCALE_MAP:
                    return _NORMALIZED_LOCALE_MAP[candidate]
    for sep in ("-", "_"):
        if raw.lower().startswith(f"saturn{sep}"):
            suffix = raw[len("saturn") + 1 :].replace("_", "-").lower()
            if suffix in SOURCE_LOCALES:
                return None
            if suffix in _NORMALIZED_LOCALE_MAP:
                return _NORMALIZED_LOCALE_MAP[suffix]
    return None


def _is_source_english_token(token: str) -> bool:
    raw = token.strip()
    if raw.replace("_", "-").lower() in SOURCE_LOCALES:
        return True
    parts = raw.split("-")
    if len(parts) >= 2 and parts[-1].replace("_", "-").lower() in SOURCE_LOCALES:
        return True
    return False


def _locale_from_archive_path(name: str) -> str | None:
    path = Path(name)
    if path.suffix.lower() != ".json":
        return None

    # 1. Check filename stem first (e.g. "de.json", "pt_BR.json", "zh_Hans.json", "saturn-de.json")
    stem = path.stem
    if stem.lower() != "saturn":
        matched = _match_locale_token(stem)
        if matched is not None:
            return matched
        if stem.replace("_", "-").lower() in SOURCE_LOCALES:
            return None

    # 2. Check parent directory components from innermost to outermost
    #    (e.g. "pt_BR/saturn.json", "project/component/zh_Hans/saturn.json")
    for part in reversed(path.parts[:-1]):
        if part.replace("_", "-").lower() in SOURCE_LOCALES:
            return None
        matched = _match_locale_token(part)
        if matched is not None:
            return matched

    return None


def generate_dart(
    archive_path: Path = DEFAULT_ARCHIVE,
    output_path: Path = OUTPUT_DART,
) -> None:
    translations: dict[str, dict[str, str]] = {}
    with zipfile.ZipFile(archive_path) as archive:
        for name in sorted(archive.namelist()):
            if name.endswith("/") or Path(name).suffix.lower() != ".json":
                continue
            locale = _locale_from_archive_path(name)
            if locale is None:
                # Ignore source English file silently; report genuinely unrecognized files
                if not _is_source_english_token(Path(name).stem) and Path(name).name.lower() != "saturn.json":
                    print(f"Skipping unrecognized locale in archive: {name}")
                elif Path(name).name.lower() == "saturn.json" and len(Path(name).parts) > 1:
                    if not _is_source_english_token(Path(name).parts[-2]):
                        print(f"Skipping unrecognized locale in archive: {name}")
                continue
            with archive.open(name) as source:
                data = json.load(source)
            if not isinstance(data, dict):
                raise ValueError(f"Expected a JSON object in {name}")
            # Drop empty/untranslated strings (Weblate exports untranslated keys as "")
            cleaned = {
                k: v
                for k, v in data.items()
                if isinstance(k, str) and isinstance(v, str) and v != ""
            }
            if locale in translations:
                translations[locale].update(cleaned)
            else:
                translations[locale] = cleaned

    serialized = json.dumps(translations, ensure_ascii=False, indent=2)
    serialized = serialized.replace("$", r"\$")
    output_path.parent.mkdir(parents=True, exist_ok=True)
    output_path.write_text(f"const crowdin = {serialized};\n", encoding="utf-8")
    print(f"Imported {len(translations)} locales into {output_path}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "archive",
        nargs="?",
        type=Path,
        default=DEFAULT_ARCHIVE,
        help=f"Crowdin or Weblate translation archive (default: {DEFAULT_ARCHIVE})",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=OUTPUT_DART,
        help=f"Dart output file (default: {OUTPUT_DART})",
    )
    args = parser.parse_args()
    generate_dart(args.archive, args.output)


if __name__ == "__main__":
    main()
