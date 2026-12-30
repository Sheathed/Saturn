import 'dart:convert';
import 'package:web/web.dart' as web;

const _storageKey = 'saturn_nav_history';
const _maxEntries = 30;

List<String> _read() {
  try {
    final raw = web.window.sessionStorage.getItem(_storageKey);
    if (raw == null || raw.isEmpty) return [];
    final decoded = jsonDecode(raw);
    if (decoded is List) {
      return decoded.whereType<String>().toList();
    }
  } catch (_) {}
  return [];
}

void _write(List<String> entries) {
  try {
    final trimmed = entries.length > _maxEntries
        ? entries.sublist(entries.length - _maxEntries)
        : entries;
    web.window.sessionStorage.setItem(_storageKey, jsonEncode(trimmed));
  } catch (_) {}
}

void record(String location) {
  if (location.isEmpty) return;
  final entries = _read();
  if (entries.isNotEmpty && entries.last == location) return;
  entries.add(location);
  _write(entries);
}

String? peekPrevious(String currentLocation) {
  final entries = _read();
  if (entries.isEmpty) return null;
  if (entries.last == currentLocation) {
    return entries.length >= 2 ? entries[entries.length - 2] : null;
  }
  return entries.last;
}

String? popPrevious(String currentLocation) {
  final entries = _read();
  if (entries.isEmpty) return null;
  if (entries.last == currentLocation) {
    entries.removeLast();
  }
  if (entries.isEmpty) {
    _write(entries);
    return null;
  }
  final previous = entries.last;
  _write(entries);
  return previous;
}
