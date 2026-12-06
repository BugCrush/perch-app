// Messages typed in a conversation and not sent yet, per machine and session, kept on the
// phone (like a messaging app's drafts): leaving the conversation, opening the board or
// closing the app keeps them; sending clears them. The files already uploaded for such a
// message stay with it (their names and where they are on the machine; not their bytes).
import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// A file uploaded for a message not sent yet: where it is in the session's folder.
typedef DraftFile = ({String name, String path, int size, String? mime});

abstract final class Drafts {
  static const prefsKey = 'perch.drafts';
  static const filesKey = 'perch.draftFiles';
  static const unsentKey = 'perch.unsent';

  static final Map<String, String> _all = {};
  static final Map<String, List<DraftFile>> _files = {};
  static final Map<String, String> _unsent = {};
  static Future<void>? _loading;
  static Timer? _save;

  static String _key(String machineId, String sessionId) => '$machineId/$sessionId';

  /// Reads the saved drafts (at start, with the other stores). Each part is read on its
  /// own: one missing or unreadable does not drop the others.
  static Future<void> load() => _loading ??= () async {
        for (final e in (await _readMap(prefsKey))?.entries ?? const <MapEntry<dynamic, dynamic>>[]) {
          if (e.key is String && e.value is String && (e.value as String).isNotEmpty) {
            _all.putIfAbsent(e.key as String, () => e.value as String);
          }
        }
        for (final e in (await _readMap(filesKey))?.entries ?? const <MapEntry<dynamic, dynamic>>[]) {
          final list = e.value;
          if (e.key is! String || list is! List) continue;
          final files = [
            for (final f in list)
              if (f is Map && f['name'] is String && f['path'] is String && f['size'] is int)
                (name: f['name'] as String, path: f['path'] as String, size: f['size'] as int, mime: f['mime'] as String?)
          ];
          if (files.isNotEmpty) _files.putIfAbsent(e.key as String, () => files);
        }
        for (final e in (await _readMap(unsentKey))?.entries ?? const <MapEntry<dynamic, dynamic>>[]) {
          if (e.key is String && e.value is String && (e.value as String).isNotEmpty) {
            _unsent.putIfAbsent(e.key as String, () => e.value as String);
          }
        }
      }();

  /// The JSON object saved under [key], or null (none, or unreadable: dropped).
  static Future<Map<dynamic, dynamic>?> _readMap(String key) async {
    try {
      final raw = (await SharedPreferences.getInstance()).getString(key);
      if (raw == null) return null;
      final j = jsonDecode(raw);
      return j is Map ? j : null;
    } catch (_) {
      return null;
    }
  }

  /// A message of [sessionId] on [machineId] that reached the terminal's input box but was
  /// not sent ('' when none): kept so the owner can see and reuse it, never put back into
  /// the composer (sending it again would type it twice).
  static String unsent(String machineId, String sessionId) => _unsent[_key(machineId, sessionId)] ?? '';

  /// Keeps [text] as [sessionId]'s unsent message (empty: none).
  static void setUnsent(String machineId, String sessionId, String text) {
    final k = _key(machineId, sessionId);
    if (text.isEmpty) {
      if (_unsent.remove(k) == null) return;
    } else {
      if (_unsent[k] == text) return;
      _unsent[k] = text;
    }
    _save?.cancel();
    _save = Timer(const Duration(milliseconds: 400), () => unawaited(flush()));
  }

  /// The draft of [sessionId] on [machineId] ('' when none).
  static String get(String machineId, String sessionId) => _all[_key(machineId, sessionId)] ?? '';

  /// Keeps [text] as the draft (empty: no draft). Saved shortly after the last change.
  static void set(String machineId, String sessionId, String text) {
    final k = _key(machineId, sessionId);
    if (text.isEmpty) {
      if (_all.remove(k) == null) return;
    } else {
      if (_all[k] == text) return;
      _all[k] = text;
    }
    _save?.cancel();
    _save = Timer(const Duration(milliseconds: 400), () => unawaited(flush()));
  }

  /// The files uploaded for the draft of [sessionId] on [machineId].
  static List<DraftFile> files(String machineId, String sessionId) => _files[_key(machineId, sessionId)] ?? const [];

  /// Keeps [files] with the draft (empty: none). Saved shortly after the last change.
  static void setFiles(String machineId, String sessionId, List<DraftFile> files) {
    final k = _key(machineId, sessionId);
    final before = _files[k] ?? const [];
    if (before.length == files.length && [for (var i = 0; i < files.length; i++) before[i] == files[i]].every((x) => x)) {
      return;
    }
    if (files.isEmpty) {
      _files.remove(k);
    } else {
      _files[k] = List.unmodifiable(files);
    }
    _save?.cancel();
    _save = Timer(const Duration(milliseconds: 400), () => unawaited(flush()));
  }

  /// Saves now.
  static Future<void> flush() async {
    _save?.cancel();
    _save = null;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefsKey, jsonEncode(_all));
      await prefs.setString(filesKey, jsonEncode({
        for (final e in _files.entries)
          e.key: [for (final f in e.value) {'name': f.name, 'path': f.path, 'size': f.size, 'mime': f.mime}]
      }));
      await prefs.setString(unsentKey, jsonEncode(_unsent));
    } catch (_) {}
  }

  /// Tests: forgets the drafts in memory (what is saved stays; a test resets the
  /// preferences itself).
  static void reset() {
    _save?.cancel();
    _save = null;
    _all.clear();
    _files.clear();
    _unsent.clear();
    _loading = null;
  }
}
