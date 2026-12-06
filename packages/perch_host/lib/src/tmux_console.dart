// macOS and Linux: operates terminal Claude Code sessions that run inside tmux. The owner's
// `claude` shell function (`perch_host shell install`) starts each interactive session in
// its own invisible tmux server, in whatever terminal they use (Warp, Terminal.app, …);
// Perch finds the pane holding a session's `claude` process, types with `send-keys` and
// reads the screen with `capture-pane`. A session outside tmux cannot be typed into: the
// calls return false or null and the app offers the take-over instead.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'console_typer.dart';
import 'dialog_screen.dart';

/// Result of one tmux (or ps) call.
typedef TmuxResult = ({int exitCode, String stdout});

/// Runs [executable] with [args] and returns its exit code and stdout.
typedef TmuxRunner = Future<TmuxResult> Function(String executable, List<String> args);

/// Runs [executable] with [args], writing [input] to its standard input.
typedef TmuxInputRunner = Future<TmuxResult> Function(String executable, List<String> args, String input);

class TmuxTerminalConsole implements TerminalConsole, MessageTyper, DraftReader, ProcessMemory {
  /// The tmux program (a full path, or found on PATH).
  final String tmux;

  /// Folders holding tmux server sockets (`$TMUX_TMPDIR/tmux-<uid>`, `/tmp/tmux-<uid>`).
  final List<String> socketDirs;

  final TmuxRunner _run;
  final TmuxInputRunner _runIn;
  final bool _available;

  TmuxTerminalConsole(
      {required this.tmux,
      required this.socketDirs,
      TmuxRunner? run,
      TmuxInputRunner? runWithInput,
      bool? available,
      this.keyGap = const Duration(milliseconds: 60)})
      : _run = run ?? _runProcess,
        _runIn = runWithInput ?? _runProcessWithInput,
        _available = available ?? !Platform.isWindows;

  /// tmux on PATH or in Homebrew's folders; null when it is not installed.
  static String? findTmux({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    final dirs = [...(env['PATH'] ?? '').split(':'), '/opt/homebrew/bin', '/usr/local/bin', '/usr/bin'];
    for (final d in dirs) {
      if (d.isEmpty) continue;
      final f = File('$d/tmux');
      if (f.existsSync()) return f.path;
    }
    return null;
  }

  /// Where this user's tmux servers keep their sockets.
  static List<String> defaultSocketDirs({Map<String, String>? environment, int? uid}) {
    final env = environment ?? Platform.environment;
    final id = uid ?? _uid();
    final dirs = <String>{
      if ((env['TMUX_TMPDIR'] ?? '').isNotEmpty) '${env['TMUX_TMPDIR']}/tmux-$id',
      '/tmp/tmux-$id',
      '/private/tmp/tmux-$id',
    };
    return dirs.toList();
  }

  static int _uid() {
    try {
      final r = Process.runSync('id', ['-u']);
      return int.tryParse('${r.stdout}'.trim()) ?? 0;
    } catch (_) {
      return 0;
    }
  }

  @override
  bool get supported => _available;

  /// tmux key names for the special keys in [ConsoleKeys].
  static final Map<String, String> keyNames = {
    ConsoleKeys.up: 'Up',
    ConsoleKeys.down: 'Down',
    ConsoleKeys.left: 'Left',
    ConsoleKeys.right: 'Right',
    ConsoleKeys.escape: 'Escape',
    ConsoleKeys.tab: 'Tab',
    ConsoleKeys.enter: 'Enter',
  };

  /// The tmux calls that press [keys]: one per special key in [ConsoleKeys], one per run of
  /// other characters (`send-keys -l`, so tmux never reads them as key names). They are
  /// sent apart, as a person types: Claude Code takes a burst of input for a paste, in
  /// which Enter is a new line rather than a submit. Runs of text the owner wrote (any
  /// run that is not a short plain one) go through a buffer instead ([literalCalls]).
  static List<List<String>> sendKeysCalls(String socket, String pane, String keys) {
    final calls = <List<String>>[];
    final literal = StringBuffer();
    void flush() {
      if (literal.isEmpty) return;
      calls.add(['-S', socket, 'send-keys', '-t', pane, '-l', '--', literal.toString()]);
      literal.clear();
    }

    for (final rune in keys.runes) {
      final ch = String.fromCharCode(rune);
      final name = keyNames[ch];
      if (name != null) {
        flush();
        calls.add(['-S', socket, 'send-keys', '-t', pane, name]);
      } else {
        literal.write(ch);
      }
    }
    flush();
    return calls;
  }

  /// Text as tmux would read it on its command line could lose a final `;` (tmux's command
  /// separator) or `\`, and a very long one does not fit: text goes into a buffer from
  /// standard input (`load-buffer -`), then [pasteArgs] pastes and deletes it.
  static List<String> loadArgs(String socket, String buffer) => ['-S', socket, 'load-buffer', '-b', buffer, '-'];

  /// The tmux call that pastes buffer [buffer] into [pane] and deletes it: [bracketed] as a
  /// bracketed paste (a message: line breaks stay line breaks in Claude Code's prompt, as
  /// when the owner pastes), else as typed keys (a typed answer in a dialog).
  static List<String> pasteArgs(String socket, String pane, String buffer, {bool bracketed = true}) =>
      ['-S', socket, 'paste-buffer', if (bracketed) '-p', '-d', '-b', buffer, '-t', pane];

  static const bufferName = 'perch-message';
  var _buffers = 0;

  /// A buffer name of its own for each paste (two sessions in one tmux server, typed into
  /// at once, would share one name).
  String _buffer(int pid) => '$bufferName-$pid-${++_buffers}';

  /// Loads [text] into a new buffer and pastes it into [pane].
  Future<bool> _paste(int pid, ({String socket, String pane}) p, String text, {bool bracketed = true}) async {
    final buffer = _buffer(pid);
    TmuxResult? loaded;
    try {
      loaded = await _runIn(tmux, loadArgs(p.socket, buffer), text);
    } catch (_) {
      loaded = null;
    }
    if (loaded == null || loaded.exitCode != 0) return false;
    return _tmuxOk(pasteArgs(p.socket, p.pane, buffer, bracketed: bracketed));
  }

  /// The visible rows of a pane, trailing spaces trimmed and empty rows left out (the same
  /// shape as the Windows console reader).
  static String screenText(String captured) {
    final rows = const LineSplitter().convert(captured).map((l) => l.trimRight()).where((l) => l.isNotEmpty);
    return rows.isEmpty ? '' : '${rows.join('\n')}\n';
  }

  /// When each `claude` was first seen to start (a reused pid gets no keys).
  late final ProcessStarts _starts = ProcessStarts((pid) async {
    final r = await _safeRun('ps', ['-o', 'lstart=', '-p', '$pid']);
    return r == null || r.exitCode != 0 ? null : r.stdout;
  });

  @override
  void forgetProcess(int pid) => _starts.forget(pid);

  /// The tmux pane ([socket], pane id) whose process is [pid] or one of its ancestors.
  Future<({String socket, String pane})?> paneOf(int pid) async {
    if (!supported) return null;
    if (!await _starts.same(pid)) return null;
    final panes = <int, ({String socket, String pane})>{};
    for (final socket in _sockets()) {
      final r = await _call(['-S', socket, 'list-panes', '-a', '-F', '#{pane_pid} #{pane_id}']);
      if (r == null || r.exitCode != 0) continue;
      for (final line in const LineSplitter().convert(r.stdout)) {
        final parts = line.trim().split(' ');
        final p = parts.length == 2 ? int.tryParse(parts[0]) : null;
        if (p != null) panes[p] = (socket: socket, pane: parts[1]);
      }
    }
    if (panes.isEmpty) return null;
    if (panes[pid] case final hit?) return hit;
    // A `claude` started from the shell inside a pane: walk up its parents.
    final parents = await _parents();
    var cur = pid;
    for (var i = 0; i < 16; i++) {
      final up = parents[cur];
      if (up == null || up <= 1) return null;
      if (panes[up] case final hit?) return hit;
      cur = up;
    }
    return null;
  }

  Iterable<String> _sockets() sync* {
    final seen = <String>{};
    for (final d in socketDirs) {
      final dir = Directory(d);
      if (!dir.existsSync()) continue;
      for (final e in dir.listSync()) {
        final real = e.resolveSymbolicLinksSync();
        if (FileSystemEntity.typeSync(real) == FileSystemEntityType.unixDomainSock && seen.add(real)) yield e.path;
      }
    }
  }

  Future<Map<int, int>> _parents() async {
    final r = await _safeRun('ps', ['-Ao', 'pid=,ppid=']);
    final m = <int, int>{};
    if (r == null || r.exitCode != 0) return m;
    for (final line in const LineSplitter().convert(r.stdout)) {
      final parts = line.trim().split(RegExp(r'\s+'));
      if (parts.length != 2) continue;
      final a = int.tryParse(parts[0]), b = int.tryParse(parts[1]);
      if (a != null && b != null) m[a] = b;
    }
    return m;
  }

  Future<TmuxResult?> _call(List<String> args) => _safeRun(tmux, args);

  Future<TmuxResult?> _safeRun(String exe, List<String> args) async {
    try {
      return await _run(exe, args);
    } catch (_) {
      return null;
    }
  }

  /// Pause between separate key presses and before the Enter that submits a message.
  final Duration keyGap;

  Future<bool> _tmuxOk(List<String> args) async {
    final r = await _call(args);
    return r != null && r.exitCode == 0;
  }

  Future<bool> _send(int pid, String keys) async {
    if (keys.isEmpty) return true;
    final p = await paneOf(pid);
    if (p == null) return false;
    final calls = sendKeysCalls(p.socket, p.pane, keys);
    for (var i = 0; i < calls.length; i++) {
      if (i > 0) await Future<void>.delayed(keyGap);
      final c = calls[i];
      final literal = c.length == 8 && c[5] == '-l' ? c[7] : null;
      // Text that tmux's command line could change (a final ; or \) or that is long goes
      // through a buffer, pasted as typed keys.
      final ok = literal != null && !plainLiteral(literal)
          ? await _paste(pid, p, literal, bracketed: false)
          : await _tmuxOk(c);
      if (!ok) return false;
    }
    return true;
  }

  /// A run of text safe on tmux's command line: short, and no `;` or `\` at its end.
  static bool plainLiteral(String s) => s.length <= 64 && !s.endsWith(';') && !s.endsWith('\\');

  @override
  Future<bool> type(int pid, String text) async => await typeMessage(pid, text) == TypeOutcome.sent;

  /// The text as a bracketed paste, a look at the pane, then Enter.
  @override
  Future<TypeOutcome> typeMessage(int pid, String text) async {
    final p = await paneOf(pid);
    if (p == null) return TypeOutcome.notTyped;
    if (text.isNotEmpty) {
      if (!await _paste(pid, p, sanitizeTyped(text))) return TypeOutcome.notTyped;
      await Future<void>.delayed(keyGap * 5);
    }
    return submitPasted(text,
        screen: () => screen(pid),
        enter: () => _tmuxOk(sendKeysCalls(p.socket, p.pane, ConsoleKeys.enter).single),
        tries: 3,
        gap: keyGap * 5);
  }

  @override
  Future<bool> keys(int pid, String keys) => _send(pid, keys);

  @override
  Future<bool> pressEnter(int pid) => _send(pid, ConsoleKeys.enter);

  @override
  Future<bool> bringForward(int pid) async => await paneOf(pid) != null;

  @override
  Future<bool> canOperate(int pid) async => await paneOf(pid) != null;

  @override
  Future<String?> screen(int pid) async {
    final p = await paneOf(pid);
    if (p == null) return null;
    final r = await _call(['-S', p.socket, 'capture-pane', '-p', '-t', p.pane]);
    if (r == null || r.exitCode != 0) return null;
    return screenText(r.stdout);
  }

  /// Whether Claude Code's input box in the pane holds typed text: the pane captured with
  /// its colours (`capture-pane -e`); characters drawn dim or grey (the placeholder, a
  /// suggested next prompt) and the cursor do not count. Null when it cannot be read.
  @override
  Future<bool?> hasDraft(int pid) async {
    final p = await paneOf(pid);
    if (p == null) return null;
    final r = await _call(['-S', p.socket, 'capture-pane', '-p', '-e', '-t', p.pane]);
    if (r == null || r.exitCode != 0) return null;
    return draftInColours(r.stdout);
  }

  /// [captured] (`capture-pane -p -e`): null when no input box shows, else whether its rows
  /// hold any character not drawn dim, grey or inverse (the cursor).
  static bool? draftInColours(String captured) {
    final coloured = captured.replaceAll('\r', '').split('\n');
    final plain = [for (final l in coloured) l.replaceAll(_sgr, '')];
    final box = inputBoxRows(plain);
    if (box == null) return null;
    // `capture-pane -e` writes only colour changes, and carries them from one line to the
    // next: the state is followed from the first captured line.
    final state = _Sgr();
    for (var i = 0; i < box.end; i++) {
      final solid = _solidText(coloured[i], state, skipMarker: i == box.start);
      if (i >= box.start && solid) return true;
    }
    return false;
  }

  static final _sgr = RegExp(r'\x1b\[[0-9;:]*m');

  /// Whether [line] has a visible character drawn in neither dim nor grey nor inverse video
  /// ([skipMarker]: the box's `❯` and the space after it are not text), starting in the
  /// colours [st] says and leaving it as the line ends. The whole line is read either way.
  static bool _solidText(String line, _Sgr st, {required bool skipMarker}) {
    var solid = false;
    var markerLeft = skipMarker;
    var i = 0;
    while (i < line.length) {
      final m = _sgr.matchAsPrefix(line, i);
      if (m != null) {
        final codes = m[0]!.substring(2, m[0]!.length - 1).split(RegExp('[;:]')).map((c) => int.tryParse(c) ?? 0).toList();
        if (codes.isEmpty) codes.add(0);
        for (var k = 0; k < codes.length; k++) {
          final c = codes[k];
          if (c == 0) {
            st.dim = st.grey = st.inverse = false;
          } else if (c == 2) {
            st.dim = true;
          } else if (c == 22) {
            st.dim = false;
          } else if (c == 7) {
            st.inverse = true;
          } else if (c == 27) {
            st.inverse = false;
          } else if (c == 90 || c == 30) {
            st.grey = true;
          } else if ((c >= 31 && c <= 37) || (c >= 91 && c <= 97) || c == 39) {
            st.grey = false;
          } else if (c == 38 && k + 1 < codes.length) {
            if (codes[k + 1] == 5 && k + 2 < codes.length) {
              final n = codes[k + 2];
              st.grey = n == 8 || (n >= 237 && n <= 250);
              k += 2;
            } else if (codes[k + 1] == 2 && k + 4 < codes.length) {
              final r = codes[k + 2], g = codes[k + 3], b = codes[k + 4];
              final hi = [r, g, b].reduce((x, y) => x > y ? x : y), lo = [r, g, b].reduce((x, y) => x < y ? x : y);
              st.grey = hi - lo <= 24 && hi >= 80 && hi <= 180;
              k += 4;
            }
          }
        }
        i = m.end;
        continue;
      }
      final ch = line[i];
      i++;
      if (markerLeft) {
        if (ch == '❯' || ch == '>') {
          markerLeft = false;
          continue;
        }
        if (ch.trim().isEmpty) continue;
        markerLeft = false;
      }
      if (ch.trim().isEmpty) continue;
      if (!st.dim && !st.grey && !st.inverse) solid = true;
    }
    return solid;
  }

  static Future<TmuxResult> _runProcessWithInput(String executable, List<String> args, String input) async {
    final p = await Process.start(executable, args);
    unawaited(p.stderr.drain<void>().catchError((Object _) {}));
    final out = p.stdout.transform(const Utf8Decoder(allowMalformed: true)).join();
    try {
      p.stdin.add(utf8.encode(input));
      await p.stdin.close();
      final code = await p.exitCode.timeout(const Duration(seconds: 15));
      return (exitCode: code, stdout: await out);
    } on TimeoutException {
      p.kill(ProcessSignal.sigkill);
      return (exitCode: -1, stdout: '');
    }
  }

  static Future<TmuxResult> _runProcess(String executable, List<String> args) async {
    final r = await Process.run(executable, args, stdoutEncoding: const Utf8Codec(allowMalformed: true))
        .timeout(const Duration(seconds: 15));
    return (exitCode: r.exitCode, stdout: '${r.stdout}');
  }
}

/// The colour state of a captured pane, as far as telling typed text from grey matters.
class _Sgr {
  bool dim = false, grey = false, inverse = false;
}
