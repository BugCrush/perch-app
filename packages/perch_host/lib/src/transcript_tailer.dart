// Follows a terminal session's transcript and its subagent files.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:perch_protocol/perch_protocol.dart';

import 'transcript.dart';

/// How much of a transcript is read at once (transcripts with pictures reach hundreds of MB).
const defaultTranscriptReadChunk = 8 * 1024 * 1024;

/// Reads appended bytes from one file and hands out complete lines. Reads at most
/// [chunkSize] bytes at a time and keeps only the unfinished last line between reads.
class _FileFollower {
  final File file;
  final int chunkSize;
  int offset;

  /// The bytes of the unfinished last line, or null.
  Uint8List? _pending;

  /// The largest single read so far (for tests).
  int largestRead = 0;

  /// The `uuid` of every line read from this file (and the copy it took over from).
  final Set<String> seen;

  /// Whether the lines of the next read may repeat lines already handed out (a newer copy of
  /// the transcript, or the file was replaced): those with a [seen] uuid are dropped.
  bool replay;

  _FileFollower(this.file, {this.chunkSize = defaultTranscriptReadChunk, Set<String>? seen, this.replay = false})
      : offset = 0,
        seen = seen ?? {};

  /// The file's first bytes as last read (up to [_headSize]): when they change, the file
  /// was replaced.
  Uint8List? _head;
  static const _headSize = 1024;

  static bool _samePrefix(Uint8List known, Uint8List now) {
    for (var i = 0; i < known.length; i++) {
      if (known[i] != now[i]) return false;
    }
    return true;
  }

  List<String> readNewLines() {
    final out = <String>[];
    RandomAccessFile? raf;
    try {
      if (!file.existsSync()) return out;
      raf = file.openSync();
      final len = raf.lengthSync();
      var at = offset;
      var pending = _pending;
      var restart = len < at; // truncated or replaced
      var head = _head;
      if (len != at) {
        // A file written anew can already be longer than what was read: its first bytes
        // tell (a transcript is only ever appended to).
        head = raf.readSync(len < _headSize ? len : _headSize);
        final known = _head;
        if (known != null && !restart) {
          restart = head.length < known.length || !_samePrefix(known, head);
        }
      }
      if (restart) {
        at = 0;
        pending = null;
      }
      if (len == at) {
        offset = at;
        _pending = pending;
        _head = head;
        if (restart) replay = true;
        return out;
      }
      raf.setPositionSync(at);
      final carry = BytesBuilder(copy: false);
      if (pending != null) carry.add(pending);
      var remaining = len - at;
      while (remaining > 0) {
        final data = raf.readSync(remaining < chunkSize ? remaining : chunkSize);
        if (data.isEmpty) break;
        if (data.length > largestRead) largestRead = data.length;
        at += data.length;
        remaining -= data.length;
        var start = 0;
        while (true) {
          final nl = data.indexOf(10, start);
          if (nl < 0) {
            if (start < data.length) carry.add(Uint8List.sublistView(data, start));
            break;
          }
          Uint8List line;
          if (carry.isEmpty) {
            line = Uint8List.sublistView(data, start, nl);
          } else {
            carry.add(Uint8List.sublistView(data, start, nl));
            line = carry.takeBytes();
          }
          var end = line.length;
          if (end > 0 && line[end - 1] == 13) end--;
          out.add(utf8.decode(Uint8List.sublistView(line, 0, end), allowMalformed: true));
          start = nl + 1;
        }
      }
      // A copy, so the tail does not keep a whole read chunk alive.
      offset = at;
      _pending = carry.isEmpty ? null : Uint8List.fromList(carry.takeBytes());
      _head = head;
      if (restart) replay = true;
    } catch (_) {
      // The file may be locked or mid-write; try again next poll (from where this read began).
      out.clear();
    } finally {
      try {
        raf?.closeSync();
      } catch (_) {}
    }
    return out;
  }
}

class _Subagent {
  final String agentId;
  final String toolUseId;
  final _FileFollower follower;
  final File meta;
  bool finished = false;
  String description = 'Subagent';
  String agentType = 'agent';

  /// The time of its latest event (for lines without a timestamp).
  int lastMs = 0;
  _Subagent(this.agentId, this.toolUseId, this.follower, this.meta);
}

class TranscriptTailer {
  final Duration poll;

  /// When true, content already in the files is skipped (used on hand-back).
  final bool fromEnd;

  /// How much of a file is read at once.
  final int readChunk;

  /// Finds the conversation's transcript again (the most recently written copy): a
  /// conversation resumed from another project folder goes on in a new copy there. Asked
  /// when the followed file has not grown for [relocateAfter] (at most that often).
  final File? Function()? locate;
  final Duration relocateAfter;

  TranscriptTailer(File transcript,
      {this.poll = const Duration(milliseconds: 500),
      this.fromEnd = false,
      this.readChunk = defaultTranscriptReadChunk,
      this.locate,
      this.relocateAfter = const Duration(seconds: 5)})
      : _main = _FileFollower(transcript, chunkSize: readChunk) {
    _controller = StreamController<TranscriptLine>(sync: true, onListen: _begin, onCancel: close);
  }

  _FileFollower _main;

  /// The transcript followed now.
  File get transcript => _main.file;

  final Stopwatch _sinceGrowth = Stopwatch()..start();
  Stopwatch? _sinceLocate;
  late final StreamController<TranscriptLine> _controller;
  final Map<String, _Subagent> _subagents = {};
  Timer? _timer;
  String? _lastPermissionMode;
  bool _closed = false;

  /// Everything already in the file, then appended lines as they are written.
  /// Lines that carry nothing ([TranscriptSkip]) are not emitted.
  Stream<TranscriptLine> get lines => _controller.stream;
  String? get lastPermissionMode => _lastPermissionMode;

  /// The largest single read from any of the files so far (for tests).
  int get largestRead => [_main.largestRead, for (final s in _subagents.values) s.follower.largestRead]
      .fold(0, (a, b) => a > b ? a : b);

  Directory get _subagentDir {
    final p = transcript.path;
    final base = p.toLowerCase().endsWith('.jsonl') ? p.substring(0, p.length - 6) : p;
    return Directory('$base${Platform.pathSeparator}subagents');
  }

  void _begin() {
    if (fromEnd) {
      // Skip what is there, but keep the permission mode up to date.
      for (final l in _main.readNewLines()) {
        final t = parseTranscriptLine(l);
        if (t is TranscriptPermissionMode) _lastPermissionMode = t.mode;
        if (t is TranscriptEvents && t.uuid != null) _main.seen.add(t.uuid!);
      }
      // Subagents already there may still be running (a hand-back while they work): they
      // are followed from their end, so their later lines and their finish come through.
      for (final f in _subagentFiles()) {
        final sub = _newSubagent(f);
        for (final l in sub.follower.readNewLines()) {
          final t = parseTranscriptLine(l, parentToolUseId: sub.toolUseId);
          if (t is TranscriptEvents) {
            if (t.uuid != null) sub.follower.seen.add(t.uuid!);
            for (final e in t.events) {
              if (e.atMs != 0) sub.lastMs = e.atMs;
            }
          }
        }
        if (_readMeta(sub.meta)['finished'] == true) sub.finished = true;
      }
    }
    // The first read runs right after listen() returns (a caller may also call pollNow()
    // itself straight away to get the existing lines synchronously).
    Timer.run(pollNow);
    _timer = Timer.periodic(poll, (_) => pollNow());
  }

  List<File> _subagentFiles() {
    final dir = _subagentDir;
    try {
      if (!dir.existsSync()) return const [];
      final files = dir
          .listSync(followLinks: false)
          .whereType<File>()
          .where((f) {
            final name = f.uri.pathSegments.last;
            return name.startsWith('agent-') && name.endsWith('.jsonl');
          })
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      return files;
    } catch (_) {
      return const [];
    }
  }

  void _emit(TranscriptLine l) {
    if (l is TranscriptPermissionMode) _lastPermissionMode = l.mode;
    if (l is TranscriptSkip || _closed) return;
    _controller.add(l);
  }

  /// Whether the first read (everything already on disk) has been done.
  bool _backlogDone = false;

  /// The time of each Agent tool call seen in the main file (tool_use id -> ms).
  final Map<String, int> _callTimes = {};

  /// Parses [raw] lines of one file, giving events without a timestamp the time of the
  /// event before them in that file. Returns the lines and the last known time.
  /// Lines a [_FileFollower.replay] read repeats (by uuid) are dropped.
  (List<TranscriptLine>, int) _parse(_FileFollower f, int lastMs, {String? parent}) {
    final raw = f.readNewLines();
    final replay = f.replay;
    if (raw.isNotEmpty) f.replay = false;
    final out = <TranscriptLine>[];
    for (final l in raw) {
      final t = parseTranscriptLine(l, parentToolUseId: parent);
      if (t is TranscriptEvents && t.uuid != null && !f.seen.add(t.uuid!) && replay) continue;
      if (t is TranscriptEvents) {
        for (final e in t.events) {
          if (e.atMs == 0) {
            e.atMs = lastMs;
          } else {
            lastMs = e.atMs;
          }
          if (parent == null && e is ToolCall) _callTimes[e.toolUseId] = e.atMs;
        }
      }
      if (t is TranscriptPermissionMode) _lastPermissionMode = t.mode;
      if (t is! TranscriptSkip) out.add(t);
    }
    return (out, lastMs);
  }

  int _mainMs = 0;

  _Subagent _newSubagent(File f) {
    final name = f.uri.pathSegments.last;
    final agentId = name.substring('agent-'.length, name.length - '.jsonl'.length);
    final meta = File(f.path.replaceRange(f.path.length - '.jsonl'.length, null, '.meta.json'));
    final m = _readMeta(meta);
    final toolUseId = _s(m['toolUseId']) ?? 'agent:$agentId';
    final sub = _Subagent(agentId, toolUseId, _FileFollower(f, chunkSize: readChunk), meta)
      ..description = _s(m['description']) ?? 'Subagent'
      ..agentType = _s(m['agentType']) ?? 'agent';
    _subagents[f.path] = sub;
    return sub;
  }

  SubagentStarted _started(_Subagent sub, int atMs) =>
      SubagentStarted(sub.agentId, sub.toolUseId, sub.description, sub.agentType, atMs: atMs);

  /// Whether the subagent has just finished (its meta file says so).
  bool _justFinished(_Subagent sub) {
    if (sub.finished || _readMeta(sub.meta)['finished'] != true) return false;
    sub.finished = true;
    return true;
  }

  /// Reads everything already on disk (main file and every subagent file) and emits it
  /// merged by time, so the session manager numbers it in the order it happened.
  void _readBacklog() {
    final streams = <List<(int, TranscriptLine)>>[];
    final (mainLines, mainMs) = _parse(_main, 0);
    _mainMs = mainMs;
    streams.add(_timed(mainLines, 0));
    for (final f in _subagentFiles()) {
      if (_subagents.containsKey(f.path)) continue;
      final sub = _newSubagent(f);
      final (lines, lastMs) = _parse(sub.follower, 0, parent: sub.toolUseId);
      sub.lastMs = lastMs;
      var first = 0;
      for (final l in lines) {
        if (l is TranscriptEvents && l.events.any((e) => e.atMs != 0)) {
          first = l.events.firstWhere((e) => e.atMs != 0).atMs;
          break;
        }
      }
      final call = _callTimes[sub.toolUseId];
      if (call != null && (first == 0 || call < first)) first = call;
      final timed = [(first, TranscriptEvents([_started(sub, first)]) as TranscriptLine), ..._timed(lines, first)];
      if (_justFinished(sub)) {
        timed.add((lastMs, TranscriptEvents([SubagentFinished(sub.agentId, 'completed', atMs: lastMs)])));
      }
      streams.add(timed);
    }
    // Merge, keeping each file's own order; on equal times the earlier file (main first) wins.
    final heads = List.filled(streams.length, 0);
    while (true) {
      var best = -1;
      for (var i = 0; i < streams.length; i++) {
        if (heads[i] >= streams[i].length) continue;
        if (best < 0 || streams[i][heads[i]].$1 < streams[best][heads[best]].$1) best = i;
      }
      if (best < 0) break;
      _emit(streams[best][heads[best]++].$2);
    }
  }

  /// Pairs each line with a sort time: its first event's time, else the time before it.
  static List<(int, TranscriptLine)> _timed(List<TranscriptLine> lines, int startMs) {
    var last = startMs;
    return [
      for (final l in lines)
        if (l is TranscriptEvents && l.events.isNotEmpty) (last = l.events.first.atMs, l) else (last, l)
    ];
  }

  /// Reads whatever is new right now (also called by the timer).
  void pollNow() {
    if (_closed) return;
    if (!_backlogDone) {
      _backlogDone = true;
      _readBacklog();
      return;
    }
    // Later lines arrive in the order they are read (they are live).
    final before = _main.offset;
    final (mainLines, mainMs) = _parse(_main, _mainMs);
    _mainMs = mainMs;
    mainLines.forEach(_emit);
    if (_main.offset != before) {
      _sinceGrowth.reset();
    } else {
      _relocate();
    }
    for (final f in _subagentFiles()) {
      if (_subagents.containsKey(f.path)) continue;
      final sub = _newSubagent(f);
      _emit(TranscriptEvents([_started(sub, _callTimes[sub.toolUseId] ?? 0)]));
    }
    for (final sub in _subagents.values) {
      final (lines, lastMs) = _parse(sub.follower, sub.lastMs, parent: sub.toolUseId);
      sub.lastMs = lastMs;
      lines.forEach(_emit);
      if (_justFinished(sub)) _emit(TranscriptEvents([SubagentFinished(sub.agentId, 'completed')]));
    }
  }

  /// When the followed file has been quiet for a while: is there a newer copy of the
  /// conversation (resumed from another project folder)? Then it is followed from its
  /// start, without the lines already handed out.
  void _relocate() {
    final find = locate;
    if (find == null || _sinceGrowth.elapsed < relocateAfter) return;
    final last = _sinceLocate;
    if (last != null && last.elapsed < relocateAfter) return;
    _sinceLocate = Stopwatch()..start();
    File? found;
    try {
      found = find();
    } catch (_) {
      return;
    }
    if (found == null || found.path == _main.file.path) return;
    _main = _FileFollower(found, chunkSize: readChunk, seen: _main.seen, replay: true);
    _sinceGrowth.reset();
    final (lines, mainMs) = _parse(_main, _mainMs);
    _mainMs = mainMs;
    lines.forEach(_emit);
  }

  static String? _s(Object? v) => v is String && v.isNotEmpty ? v : null;

  static Map<String, dynamic> _readMeta(File f) {
    try {
      if (!f.existsSync()) return const {};
      final v = jsonDecode(f.readAsStringSync());
      return v is Map ? v.cast<String, dynamic>() : const {};
    } catch (_) {
      return const {};
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    // Not awaited: when the listener has already cancelled, the done future may never fire.
    unawaited(_controller.close());
  }
}
