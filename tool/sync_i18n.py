#!/usr/bin/env python3
"""
Saturn i18n checker, auditor, and en_us.dart sync tool.

Usage:
  python3 tool/sync_i18n.py --check          # Exit 1 if any .i18n keys are missing from en_us.dart
  python3 tool/sync_i18n.py --sync           # Append missing .i18n keys into lib/languages/en_us.dart
  python3 tool/sync_i18n.py --audit [path]   # Report likely user-facing UI strings missing .i18n
"""

from __future__ import annotations

import argparse
import os
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LIB_DIR = ROOT / "lib"
EN_US_FILE = LIB_DIR / "languages" / "en_us.dart"

# Tokenizer for Dart string literals (single/double quoted, raw or regular, triple or single)
STRING_RE = re.compile(
    r"""(?P<raw>r?)(?P<quote>'''|\"\"\"|'|\")(?P<body>(?:\\.|(?!\2).)*?)\2""",
    re.DOTALL,
)


def unescape_dart_string(raw: str, body: str) -> str:
    if raw == "r":
        return body
    out: list[str] = []
    i = 0
    n = len(body)
    while i < n:
        ch = body[i]
        if ch == "\\" and i + 1 < n:
            nxt = body[i + 1]
            if nxt == "n":
                out.append("\n")
                i += 2
            elif nxt == "r":
                out.append("\r")
                i += 2
            elif nxt == "t":
                out.append("\t")
                i += 2
            elif nxt in ("'", '"', "\\", "$"):
                out.append(nxt)
                i += 2
            else:
                out.append(ch)
                out.append(nxt)
                i += 2
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def format_dart_literal(value: str) -> str:
    escaped = (
        value.replace("\\", "\\\\")
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\t", "\\t")
        .replace("$", "\\$")
    )
    if "'" in escaped and '"' not in escaped:
        return f'"{escaped}"'
    escaped = escaped.replace("'", "\\'")
    return f"'{escaped}'"


def strip_comments(src: str) -> str:
    """Replace // and /* */ comments with spaces (preserving string literals and line count)."""
    out: list[str] = []
    i = 0
    n = len(src)
    while i < n:
        ch = src[i]
        # String literal
        if ch in ("'", '"') or (ch == "r" and i + 1 < n and src[i + 1] in ("'", '"')):
            m = STRING_RE.match(src, i)
            if m:
                out.append(m.group(0))
                i = m.end()
                continue
        # Line comment
        if ch == "/" and i + 1 < n and src[i + 1] == "/":
            while i < n and src[i] != "\n":
                out.append(" ")
                i += 1
            continue
        # Block comment
        if ch == "/" and i + 1 < n and src[i + 1] == "*":
            out.append("  ")
            i += 2
            while i < n and not (src[i] == "*" and i + 1 < n and src[i + 1] == "/"):
                out.append("\n" if src[i] == "\n" else " ")
                i += 1
            if i + 1 < n:
                out.append("  ")
                i += 2
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def extract_i18n_keys_from_source(src: str) -> list[str]:
    """Extract all static string literals immediately followed by `.i18n` (supports adjacent concatenation)."""
    cleaned = strip_comments(src)
    keys: list[str] = []
    # Find every `.i18n` token not part of a longer identifier
    for m in re.finditer(r"\.i18n\b", cleaned):
        end = m.start()
        # Walk backwards over whitespace and adjacent string literals
        # First skip whitespace before `.i18n`
        pos = end
        while pos > 0 and cleaned[pos - 1].isspace():
            pos -= 1
        # Handle optional closing paren around adjacent literals: ('a ' 'b').i18n
        wrapped_in_parens = False
        if pos > 0 and cleaned[pos - 1] == ")":
            wrapped_in_parens = True
            pos -= 1
            while pos > 0 and cleaned[pos - 1].isspace():
                pos -= 1

        # Collect adjacent string literals ending at `pos`
        # Scan a window before `pos` for string tokens
        window_start = max(0, pos - 4000)
        window = cleaned[window_start:pos]
        tokens = list(STRING_RE.finditer(window))
        if not tokens or tokens[-1].end() != len(window):
            continue

        # Walk backwards through adjacent string literals (separated only by whitespace)
        group = [tokens[-1]]
        idx = len(tokens) - 2
        while idx >= 0:
            gap = window[tokens[idx].end() : group[-1].start()]
            if gap.strip() == "":
                group.append(tokens[idx])
                idx -= 1
            else:
                break

        if wrapped_in_parens:
            before = window[: group[-1].start()].rstrip()
            if not before.endswith("("):
                continue

        group.reverse()
        combined = ""
        has_interpolation = False
        for tok in group:
            raw = tok.group("raw")
            body = tok.group("body")
            if raw != "r" and re.search(r"(?<!\\)\$", body):
                has_interpolation = True
                break
            combined += unescape_dart_string(raw, body)

        if not has_interpolation and combined:
            keys.append(combined)

    return keys


def parse_en_us_keys(path: Path) -> set[str]:
    src = strip_comments(path.read_text(encoding="utf-8"))
    # Match keys before `:` inside the en-US map
    keys: set[str] = set()
    for m in STRING_RE.finditer(src):
        after = src[m.end() :].lstrip()
        if after.startswith(":"):
            val = unescape_dart_string(m.group("raw"), m.group("body"))
            if val != "en-US":
                keys.add(val)
    return keys


def collect_all_i18n_keys() -> dict[str, list[str]]:
    """Return mapping of key -> list of relative file paths using it."""
    found: dict[str, list[str]] = {}
    for dart_file in sorted(LIB_DIR.rglob("*.dart")):
        rel = dart_file.relative_to(ROOT).as_posix()
        if rel.startswith("lib/languages/") or rel.endswith(".g.dart"):
            continue
        src = dart_file.read_text(encoding="utf-8")
        for key in extract_i18n_keys_from_source(src):
            found.setdefault(key, [])
            if rel not in found[key]:
                found[key].append(rel)
    return found


def sync_en_us(missing: list[str]) -> int:
    if not missing:
        return 0
    text = EN_US_FILE.read_text(encoding="utf-8")
    # Insert right before the final `  },\n};`
    marker_re = re.compile(r"\n(\s*\},\s*\n\s*\};\s*)$")
    m = marker_re.search(text)
    if not m:
        raise RuntimeError(f"Could not find closing map braces in {EN_US_FILE}")

    entries: list[str] = []
    for key in missing:
        lit = format_dart_literal(key)
        line = f"    {lit}: {lit},"
        if len(line) > 80:
            entries.append(f"    {lit}:\n        {lit},")
        else:
            entries.append(line)

    insertion = "\n" + "\n".join(entries)
    new_text = text[: m.start()] + insertion + text[m.start() :]
    EN_US_FILE.write_text(new_text, encoding="utf-8")
    return len(missing)


# Audit patterns for likely user-facing strings missing `.i18n`
UI_STRING_CONTEXT_RE = re.compile(
    r"""(?:
        \bText\s*\(\s*
        |\bFreezerAppBar\s*\(\s*
        |\blabelText\s*:\s*
        |\bhintText\s*:\s*
        |\btooltip\s*:\s*
        |\bhelperText\s*:\s*
        |\bsemanticLabel\s*:\s*
        |\bFluttertoast\.showToast\s*\(\s*msg\s*:\s*
    )""",
    re.VERBOSE,
)


def is_likely_user_facing(s: str) -> bool:
    s = s.strip()
    if len(s) < 2:
        return False
    if not re.search(r"[A-Za-z]{2,}", s):
        return False
    # Ignore URLs, routes, asset paths, single technical tokens
    if s.startswith(("http://", "https://", "/", "assets/", "saturn://")):
        return False
    if re.fullmatch(r"[a-z0-9_.:/-]+", s):
        return False
    return True


def audit_missing_i18n(target_path: str | None = None) -> list[tuple[str, int, str]]:
    base = (ROOT / target_path) if target_path else (LIB_DIR / "ui")
    files = [base] if base.is_file() else sorted(base.rglob("*.dart"))
    hits: list[tuple[str, int, str]] = []

    for dart_file in files:
        rel = dart_file.relative_to(ROOT).as_posix()
        if rel.endswith(".g.dart"):
            continue
        raw_src = dart_file.read_text(encoding="utf-8")
        cleaned = strip_comments(raw_src)
        for ctx in UI_STRING_CONTEXT_RE.finditer(cleaned):
            m = STRING_RE.match(cleaned, ctx.end())
            if not m:
                continue
            # Check if followed by `.i18n` (allowing adjacent string concat)
            pos = m.end()
            parts = [m]
            while True:
                ws = pos
                while ws < len(cleaned) and cleaned[ws].isspace():
                    ws += 1
                nxt = STRING_RE.match(cleaned, ws)
                if nxt:
                    parts.append(nxt)
                    pos = nxt.end()
                else:
                    break
            after = cleaned[pos:].lstrip()
            if after.startswith(".i18n"):
                continue
            # Skip interpolated strings (need manual review or keep dynamic)
            if any(
                p.group("raw") != "r" and re.search(r"(?<!\\)\$", p.group("body"))
                for p in parts
            ):
                continue
            combined = "".join(
                unescape_dart_string(p.group("raw"), p.group("body")) for p in parts
            )
            if not is_likely_user_facing(combined):
                continue
            line_no = raw_src.count("\n", 0, ctx.start()) + 1
            hits.append((rel, line_no, combined))

    return hits


def main() -> int:
    parser = argparse.ArgumentParser(description="Saturn i18n checker and sync tool")
    parser.add_argument("--check", action="store_true", help="Check for missing en_us.dart keys")
    parser.add_argument("--sync", action="store_true", help="Add missing .i18n keys to en_us.dart")
    parser.add_argument(
        "--audit",
        nargs="?",
        const="lib/ui",
        default=None,
        help="Audit UI files for user-facing strings missing .i18n (default: lib/ui)",
    )
    args = parser.parse_args()

    if not (args.check or args.sync or args.audit is not None):
        args.check = True

    exit_code = 0

    if args.check or args.sync:
        used = collect_all_i18n_keys()
        existing = parse_en_us_keys(EN_US_FILE)
        missing = [k for k in used if k not in existing]
        print(
            f"Found {len(used)} unique .i18n keys in lib/ "
            f"({len(existing)} in en_us.dart, {len(missing)} missing)."
        )
        if args.sync and missing:
            added = sync_en_us(missing)
            print(f"Added {added} missing keys to {EN_US_FILE.relative_to(ROOT)}.")
        elif missing:
            for k in missing[:40]:
                print(f"  MISSING: {k!r}  ({used[k][0]})")
            if len(missing) > 40:
                print(f"  ... and {len(missing) - 40} more")
            exit_code = 1

    if args.audit is not None:
        hits = audit_missing_i18n(args.audit)
        by_file: dict[str, int] = {}
        for rel, _, _ in hits:
            by_file[rel] = by_file.get(rel, 0) + 1
        print(f"\nAudit ({args.audit}): {len(hits)} likely user-facing strings missing .i18n:")
        for rel, count in sorted(by_file.items(), key=lambda kv: -kv[1]):
            print(f"  {count:4d}  {rel}")

    return exit_code


if __name__ == "__main__":
    sys.exit(main())
