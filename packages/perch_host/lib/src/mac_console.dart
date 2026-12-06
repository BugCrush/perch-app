// macOS: operates terminal Claude Code sessions that are already open, in the terminal
// app that holds them, without closing them or bringing that app to the front.
//
// - Terminal.app: the tab is found by the session's tty (AppleScript); its screen is the
//   tab's `contents`; keys and text are posted to Terminal (MacHelper) after the tab is
//   made the selected tab of Terminal's front window.
// - Warp: no scripting interface. The session's tab is found by writing a marker title to
//   its tty (an OSC 0 sequence, invisible on screen) and looking for a Warp window showing
//   that title; a tab that is not in front is reached by switching tabs (Cmd-Shift-]).
//   Only the front tab of a window can be read, through Accessibility. Reading the screen
//   never switches tabs; typing and answering do.
// - tmux (in any terminal): through TmuxTerminalConsole.
// Anything else (iTerm2, VS Code, a session with no terminal) cannot be operated: the
// calls return false or null and the app offers the take-over.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'console_typer.dart';
import 'dialog_screen.dart';
import 'mac_helper.dart';
import 'tmux_console.dart';
import 'typing_lock.dart';

enum MacTerminalApp { terminal, warp, tmux }

/// Where a session's `claude` runs: the app, its process id, and the session's tty.
class MacTarget {
  final MacTerminalApp app;
  final int appPid;
  final String? tty;
  const MacTarget(this.app, this.appPid, this.tty);
  @override
  String toString() => 'MacTarget($app, $appPid, $tty)';
}

/// One row of `ps -Ao pid=,ppid=,tty=,comm=`.
typedef PsRow = ({int pid, int ppid, String tty, String command});

/// Writes [data] to the terminal device [tty] (as output: it shows on that terminal).
typedef TtyWriter = Future<void> Function(String tty, String data);

Future<void> writeTty(String tty, String data) async {
  final f = await File(tty).open(mode: FileMode.writeOnly);
  try {
    await f.writeFrom(utf8.encode(data));
  } finally {
    await f.close();
  }
}

class MacTerminalConsole implements TerminalConsole, MessageTyper, ProvableConsole, DraftReader, ProcessMemory {
  final MacHelper helper;
  final MacRunner _run;
  final TtyWriter _writeTty;
  final TmuxTerminalConsole? tmux;
  final bool _available;

  /// Pause after a Warp tab switch or a title change before reading titles again.
  final Duration settle;

  /// Pause before the Enter that submits a typed message (Claude Code takes quick input
  /// for a paste, in which Enter is a new line).
  final Duration beforeSubmit;

  /// How many tabs of one Warp window are tried before giving up.
  final int maxTabs;

  /// Told why a message could not be typed (the host's console).
  final void Function(String line)? log;

  /// Warp's own database (window, tab order and each tab's folder, for session restore).
  final String warpDb;

  MacTerminalConsole({
    required this.helper,
    this.tmux,
    MacRunner? run,
    TtyWriter? writeTty,
    bool? available,
    this.settle = const Duration(milliseconds: 250),
    this.beforeSubmit = const Duration(milliseconds: 400),
    this.maxTabs = 12,
    this.log,
    String? warpDb,
    this.ownerQuiet = const Duration(milliseconds: 1500),
    this.ownerWait = const Duration(milliseconds: 700),
    this.ownerTries = 5,
    this.enterTries = 3,
  })  : warpDb = warpDb ??
            '${Platform.environment['HOME']}/Library/Group Containers/2BBY89MBSN.dev.warp/Library/Application Support/dev.warp.Warp-Stable/warp.sqlite',
        _run = run ?? runProcess,
        _writeTty = writeTty ?? _defaultWriteTty,
        _available = available ?? Platform.isMacOS;

  static Future<void> _defaultWriteTty(String tty, String data) => writeTty(tty, data);

  /// When each `claude` was first seen to start (a reused pid gets no keys).
  late final ProcessStarts _starts = ProcessStarts((pid) async {
    final r = await _run('/bin/ps', ['-o', 'lstart=', '-p', '$pid']);
    return r.exitCode == 0 ? r.stdout : null;
  });

  @override
  void forgetProcess(int pid) {
    _starts.forget(pid);
    tmux?.forgetProcess(pid);
  }

  @override
  bool get supported => _available;

  /// One bring-forward-and-post at a time for every Terminal.app and Warp session: both
  /// apps deliver posted keys to their front window and tab, so two operations on two
  /// sessions (the limit tracker continues every paused session at once) would otherwise
  /// select tab A, select tab B, then paste A's text into B. One lock for both apps: Perch's
  /// own keys in one also look like the owner's input to the other's idle check. Re-entrant
  /// within one operation (a message's paste, screen check and Enter hold it throughout);
  /// tmux sessions are typed per pane and do not take it.
  final TypingLocks _gui = TypingLocks();
  Future<R> _withKeys<R>(Future<R> Function() body) => _gui.run(0, body);

  // ---------------------------------------------------------------- locating

  static List<PsRow> parsePs(String out) {
    final rows = <PsRow>[];
    for (final line in const LineSplitter().convert(out)) {
      final m = RegExp(r'^\s*(\d+)\s+(\d+)\s+(\S+)\s+(.+?)\s*$').firstMatch(line);
      if (m == null) continue;
      rows.add((pid: int.parse(m[1]!), ppid: int.parse(m[2]!), tty: m[3]!, command: m[4]!));
    }
    return rows;
  }

  /// Which terminal app holds [pid], from its ancestors in [rows] (null: none Perch knows).
  static MacTarget? targetFrom(List<PsRow> rows, int pid) {
    final byPid = {for (final r in rows) r.pid: r};
    final self = byPid[pid];
    if (self == null) return null;
    final tty = self.tty.startsWith('ttys') ? '/dev/${self.tty}' : null;
    var cur = self;
    for (var i = 0; i < 24; i++) {
      final up = byPid[cur.ppid];
      if (up == null) return null;
      if (up.command.contains('/Terminal.app/')) return MacTarget(MacTerminalApp.terminal, up.pid, tty);
      if (up.command.contains('/Warp.app/') || up.command.contains('/WarpPreview.app/')) {
        // Warp runs each tab's shell under a helper process of its own app; the app is
        // the topmost Warp process.
        var app = up;
        while (true) {
          final next = byPid[app.ppid];
          if (next == null || !(next.command.contains('/Warp.app/') || next.command.contains('/WarpPreview.app/'))) break;
          app = next;
        }
        return MacTarget(MacTerminalApp.warp, app.pid, tty);
      }
      cur = up;
    }
    return null;
  }

  Future<MacTarget?> locate(int pid) async {
    if (!supported) return null;
    // Inside tmux (whatever terminal shows it): tmux is the way in.
    final t = tmux;
    if (t != null && await t.paneOf(pid) != null) return MacTarget(MacTerminalApp.tmux, 0, null);
    try {
      final r = await _run('/bin/ps', ['-Ao', 'pid=,ppid=,tty=,comm=']);
      if (r.exitCode != 0) return null;
      final target = targetFrom(parsePs(r.stdout), pid);
      if (target != null && !await _starts.same(pid)) {
        log?.call('Not operating pid $pid: another process has that number now.');
        return null;
      }
      if (target?.tty case final tty?) _claudeByTty[tty] = pid;
      return target?.tty == null && target?.app != MacTerminalApp.tmux ? null : target;
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------- Terminal.app

  /// AppleScript: finds Terminal's tab with tty `item 1`; `screen` prints `ok` then the
  /// tab's visible text; `front` makes it the selected tab of the front window (without
  /// activating Terminal) and prints `ok` when it is.
  static const terminalScript = r'''
on run argv
  set want to item 1 of argv
  set act to item 2 of argv
  tell application "Terminal"
    repeat with i from 1 to count of windows
      repeat with j from 1 to count of tabs of window i
        if tty of tab j of window i is want then
          if act is "screen" then return "ok" & linefeed & (contents of tab j of window i)
          set selected of tab j of window i to true
          set index of window i to 1
          if tty of selected tab of front window is want then return "ok"
          return "error not-front"
        end if
      end repeat
    end repeat
  end tell
  return "error not-found"
end run
''';

  Future<String?> _terminal(String tty, String action) async {
    try {
      final r = await _run('/usr/bin/osascript', ['-e', terminalScript, tty, action]);
      if (r.exitCode != 0) return null;
      final out = r.stdout;
      if (!out.startsWith('ok')) return null;
      final nl = out.indexOf('\n');
      return nl < 0 ? '' : out.substring(nl + 1);
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------- Warp

  final _random = Random();

  /// A title no real tab has.
  String _marker() => 'Perch ${_random.nextInt(1 << 32).toRadixString(16).padLeft(8, '0')}';

  /// OSC 0 (icon name and title), ended with ST: Warp shows it as the tab's title.
  static String titleSequence(String title) => '\x1b]0;$title\x1b\\';

  /// What proves a Warp tab shows a session: its recent text (the manager's last messages
  /// of the session whose `claude` has that pid), as [proofText] snippets.
  @override
  List<String> Function(int pid)? recentText;

  /// Input from the owner this recently keeps Perch from switching Warp's tabs or typing
  /// into them (keys go to Warp's key window: the owner's hands are on it).
  final Duration ownerQuiet;

  /// How long to wait for the owner to stop, and how often to look again.
  final Duration ownerWait;
  final int ownerTries;

  /// When Perch's own keys last went out: the system counts them as input too.
  DateTime? _ownKeys;

  /// When each tty's Warp tabs were last cycled through: at most once per operation.
  final Map<String, DateTime> _cycled = {};

  /// How long one operation (a message, a card answer) is taken to last.
  static const operation = Duration(seconds: 20);

  /// Writes the marker to [t]'s tty and returns the index of the Warp window whose front
  /// tab shows it (front first), or null. Never switches tabs. The tab's previous title is
  /// written back when it was seen.
  Future<int?> _lookMarker(MacTarget t) async {
    final tty = t.tty!;
    // The helper writes the marker and watches the titles in one process: a busy
    // session's spinner rewrites the title within a fraction of a second.
    for (var attempt = 0; attempt < 2; attempt++) {
      final r = await helper.mark(t.appPid, tty, _marker());
      if (r == null) return null;
      final i = r.index;
      if (i != null) {
        final old = i < r.before.length ? r.before[i] : null;
        if (old != null && !old.startsWith('Perch ')) {
          try {
            await _writeTty(tty, titleSequence(old));
          } catch (_) {}
        }
        return i;
      }
    }
    return null;
  }

  /// The moment after which input counts as the owner's: [ownerQuiet] ago, or just after
  /// Perch's own last keys when they were later.
  int _since() {
    var since = DateTime.now().subtract(ownerQuiet);
    final own = _ownKeys?.add(const Duration(milliseconds: 150));
    if (own != null && own.isAfter(since)) since = own;
    return since.millisecondsSinceEpoch;
  }

  /// One helper `send`, tried again while the owner is using the machine (for up to
  /// [ownerTries] × [ownerWait]).
  Future<MacSendResult> _send(MacTarget t, MacSend Function(int since) spec) async {
    var r = (outcome: MacSendOutcome.failed, posted: 0);
    for (var i = 0; i < ownerTries; i++) {
      if (i > 0) await Future<void>.delayed(ownerWait);
      r = await helper.send(t.appPid, spec(_since()));
      if (r.posted > 0) _ownKeys = DateTime.now();
      if (r.outcome != MacSendOutcome.ownerActive) return r;
    }
    log?.call('Did not switch or type into Warp: the owner is using this Mac.');
    return r;
  }

  /// Whether the owner has been quiet for [ownerQuiet] (asked of the helper: a `send` with
  /// nothing to post).
  Future<bool> _ownerQuiet(MacTarget t) async =>
      (await helper.send(t.appPid, MacSend(since: _since()))).outcome == MacSendOutcome.ok;

  /// Goes through the tabs of every Warp window (Cmd-Shift-]) looking for [t]'s marker; the
  /// found tab stays in front. At most once per [operation] per session, only while the
  /// owner is not using the machine, and it stops as soon as the owner is. A window is gone
  /// through for as many tabs as Warp's database says the largest window has (else
  /// [maxTabs]); titles do not tell a round (two tabs often share one, such as "zsh"). Unless
  /// the session was found, the tabs it went through are stepped back, so the owner's tab is
  /// in front again (again only while the owner is away).
  Future<int?> _cycleTo(MacTarget t) => _withKeys(() => _cycleToLocked(t));

  Future<int?> _cycleToLocked(MacTarget t) async {
    final tty = t.tty!;
    final last = _cycled[tty];
    if (last != null && DateTime.now().difference(last) < operation) return null;
    if (!await _ownerQuiet(t)) {
      log?.call('Did not look through Warp tabs for $tty: the owner is using this Mac.');
      return null;
    }
    _cycled[tty] = DateTime.now();
    final titles = await helper.titles(t.appPid);
    final count = titles?.length ?? 0;
    final tabs = min(await _mostWarpTabs() ?? maxTabs, maxTabs);
    for (var w = 0; w < count; w++) {
      if (!await helper.raise(t.appPid, w)) continue;
      await Future<void>.delayed(settle);
      var steps = 0;
      for (; steps < tabs - 1; steps++) {
        final r = await helper.send(
            t.appPid, MacSend(since: _since(), steps: const [KeyPress(MacKeys.rightBracket, MacKeys.command | MacKeys.shift)]));
        if (r.posted > 0) _ownKeys = DateTime.now();
        if (r.outcome != MacSendOutcome.ok) return null; // the owner came back: stop where it is
        await Future<void>.delayed(settle);
        if (await _lookMarker(t) == 0) return 0;
      }
      if (steps > 0) {
        await helper.send(t.appPid,
            MacSend(since: _since(), steps: List.filled(steps, const KeyPress(MacKeys.leftBracket, MacKeys.command | MacKeys.shift))));
        _ownKeys = DateTime.now();
      }
    }
    return null;
  }

  /// How many tabs the Warp window with the most tabs has, per Warp's database (null: it
  /// cannot be read).
  Future<int?> _mostWarpTabs() async {
    final tabs = await _readWarpTabs();
    if (tabs == null || tabs.isEmpty) return null;
    final per = <int, int>{};
    for (final x in tabs) {
      per[x.window] = (per[x.window] ?? 0) + 1;
    }
    return per.values.reduce(max);
  }

  /// The keys that show tab [index] (0-based) of a Warp window with [count] tabs: Cmd-1 …
  /// Cmd-8; Cmd-9 is the LAST tab, so a later one is Cmd-8 then Cmd-Shift-] onwards.
  static List<KeyStep> tabKeys(int index, int count) {
    if (index < 8) return [KeyPress(digitKeys[index], MacKeys.command)];
    if (index == count - 1) return [KeyPress(digitKeys[8], MacKeys.command)];
    return [
      KeyPress(digitKeys[7], MacKeys.command),
      for (var i = 8; i <= index; i++) const KeyPress(MacKeys.rightBracket, MacKeys.command | MacKeys.shift),
    ];
  }

  /// How Perch reaches [t]'s Warp tab: by its marker title (it shows in front of a window),
  /// or by its folder in Warp's database with proof from the session's own recent text.
  /// [mayCycle]: when neither works, go through the tabs once.
  Future<_WarpWay?> _warpWay(MacTarget t, {required bool mayCycle}) async {
    if (await _lookMarker(t) != null) return const _WarpWay.marker();
    // While Claude waits for the owner (a question, or idle for a minute) Warp shows its own
    // title ("Wants to run …", "Claude is waiting for your input") and ignores the marker.
    // The tab is then the one Warp's database lists in the session's folder (one window,
    // one such tab, one pane), and only once its text shows this session's own recent words.
    final tab = await _warpTabFor(t);
    if (tab != null) {
      final proof = _proofFor(t);
      if (proof.isEmpty) {
        log?.call('Not switching Warp tabs for ${t.tty}: nothing of the session is known to prove which tab it is.');
        return null;
      }
      return _WarpWay.folder(tab.index, tab.active, tab.count, proof);
    }
    if (!mayCycle) return null;
    return await _cycleTo(t) == null ? null : const _WarpWay.marker();
  }

  List<String> _proofFor(MacTarget t) {
    final pid = _claudeByTty[t.tty];
    if (pid == null) return const [];
    return [
      for (final s in recentText?.call(pid) ?? const <String>[])
        if (proofText(s).length >= 12) proofText(s)
    ];
  }

  /// Brings a tab found by folder forward (when it is not) and proves it shows the session.
  Future<bool> _warpSwitch(MacTarget t, _WarpWay way) async {
    final r = await _send(
        t,
        (since) => MacSend(
            since: since,
            switchKeys: way.index == way.active ? const [] : tabKeys(way.index, way.count),
            settleMs: way.index == way.active ? 0 : settle.inMilliseconds,
            proof: way.proof));
    if (r.outcome == MacSendOutcome.noProof) {
      log?.call('The Warp tab in the folder of ${t.tty} does not show that session: nothing typed.');
    }
    return r.outcome == MacSendOutcome.ok;
  }

  /// Posts [steps] to [t]'s Warp tab: found (once, see [_warpWay]), then checked and posted
  /// in one helper run. [needsInputBox]: a tab found by folder must show Claude Code's input
  /// box.
  Future<PostResult> _warpPost(MacTarget t, List<KeyStep> steps, {bool needsInputBox = false, bool mayCycle = true}) =>
      _withKeys(() => _warpPostLocked(t, steps, needsInputBox: needsInputBox, mayCycle: mayCycle));

  Future<PostResult> _warpPostLocked(MacTarget t, List<KeyStep> steps,
      {required bool needsInputBox, required bool mayCycle}) async {
    final way = await _warpWay(t, mayCycle: mayCycle);
    if (way == null) return PostResult.none;
    final MacSendResult r;
    if (way.byFolder) {
      if (!await _warpSwitch(t, way)) return PostResult.none;
      if (needsInputBox) {
        final ws = await helper.windows(t.appPid);
        if (ws == null || ws.isEmpty || !isPromptReady(screenText(ws.first.text))) return PostResult.none;
      }
      _folderMatched[t.tty!] = (at: DateTime.now(), proof: way.proof);
      r = await _send(t, (since) => MacSend(since: since, proof: way.proof, steps: steps));
    } else {
      r = await _send(t, (since) => MacSend(since: since, tty: t.tty, marker: _marker(), steps: steps));
    }
    if (r.outcome == MacSendOutcome.ok) return PostResult.ok;
    return r.posted > 0 ? PostResult.partial : PostResult.none;
  }

  /// Makes [t]'s tab the one that receives keys (Terminal.app: the selected tab of the front
  /// window; Warp: see [_warpWay]).
  Future<bool> _front(MacTarget t) => _withKeys(() => _frontLocked(t));

  Future<bool> _frontLocked(MacTarget t) async {
    switch (t.app) {
      case MacTerminalApp.terminal:
        return await _terminal(t.tty!, 'front') != null;
      case MacTerminalApp.warp:
        final way = await _warpWay(t, mayCycle: true);
        if (way == null) return false;
        if (way.byFolder) {
          if (!await _warpSwitch(t, way)) return false;
          _folderMatched[t.tty!] = (at: DateTime.now(), proof: way.proof);
          return true;
        }
        final r = await _send(t, (since) => MacSend(since: since, tty: t.tty, marker: _marker()));
        return r.outcome == MacSendOutcome.ok;
      case MacTerminalApp.tmux:
        return true;
    }
  }

  /// Mac key codes of the digits 1 to 9 (Warp: `Cmd-n` shows tab n, Cmd-9 the last).
  static const digitKeys = [18, 19, 20, 21, 23, 22, 26, 28, 25];

  /// When a tty's Warp tab was last brought forward by its folder, and the proof it showed.
  final Map<String, ({DateTime at, List<String> proof})> _folderMatched = {};

  /// The working folder of process [pid].
  Future<String?> _cwdOf(int pid) async {
    try {
      final r = await _run('/usr/sbin/lsof', ['-a', '-p', '$pid', '-d', 'cwd', '-Fn']);
      for (final l in const LineSplitter().convert(r.stdout)) {
        if (l.startsWith('n/')) return l.substring(1);
      }
    } catch (_) {}
    return null;
  }

  /// Warp's tabs from its database: window id, tab position, the tab's folder, and the
  /// window's front tab position.
  static const warpTabsQuery = 'select t.window_id, t.id, coalesce(tp.cwd, \'\'), w.active_tab_index '
      'from terminal_panes tp join pane_nodes pn on pn.id = tp.id join tabs t on t.id = pn.tab_id '
      'join windows w on w.id = t.window_id order by t.window_id, t.id';

  /// One row per tab (window, position, folder of its first pane, the window's front tab,
  /// and how many panes it is split into).
  static List<({int window, int index, String cwd, int active, int panes})> parseWarpTabs(String out) {
    final rows = <({int window, int index, String cwd, int active, int panes})>[];
    final positions = <int, int>{};
    final rowOf = <int, int>{};
    for (final line in const LineSplitter().convert(out)) {
      final f = line.split('\t');
      if (f.length != 4) continue;
      final w = int.tryParse(f[0]), tab = int.tryParse(f[1]), active = int.tryParse(f[3]);
      if (w == null || tab == null || active == null) continue;
      // A tab split into panes has several rows; its position counts once.
      final seen = rowOf[tab];
      if (seen != null) {
        final r = rows[seen];
        rows[seen] = (window: r.window, index: r.index, cwd: r.cwd, active: r.active, panes: r.panes + 1);
        continue;
      }
      final index = positions[w] = (positions[w] ?? -1) + 1;
      rowOf[tab] = rows.length;
      rows.add((window: w, index: index, cwd: f[2], active: active, panes: 1));
    }
    return rows;
  }

  Future<({int index, int active, int count})?> _warpTabFor(MacTarget t) async {
    final cwd = await _cwdOf(await _claudePidFor(t) ?? -1);
    if (cwd == null) return null;
    final tabs = await _readWarpTabs();
    if (tabs == null) return null;
    final windows = tabs.map((x) => x.window).toSet();
    final titles = await helper.titles(t.appPid);
    if (windows.length != 1 || titles == null || titles.length != 1) return null;
    final matches = tabs.where((x) => x.cwd == cwd).toList();
    if (matches.length != 1) return null;
    // A tab split into panes: which pane gets the keys is not known.
    if (matches.single.panes != 1) return null;
    return (index: matches.single.index, active: matches.single.active, count: tabs.length);
  }

  Future<List<({int window, int index, String cwd, int active, int panes})>?> _readWarpTabs() async {
    final RunResult r;
    try {
      r = await _run('/usr/bin/sqlite3', ['-readonly', '-separator', '\t', 'file:$warpDb?mode=ro', warpTabsQuery]);
    } catch (_) {
      return null;
    }
    return r.exitCode == 0 ? parseWarpTabs(r.stdout) : null;
  }

  /// The `claude` process of a target (remembered by [locate]).
  final Map<String, int> _claudeByTty = {};
  Future<int?> _claudePidFor(MacTarget t) async => _claudeByTty[t.tty];

  // ---------------------------------------------------------------- keys

  /// [ConsoleKeys] special characters as Mac key codes.
  static final Map<String, int> keyCodes = {
    ConsoleKeys.up: MacKeys.up,
    ConsoleKeys.down: MacKeys.down,
    ConsoleKeys.left: MacKeys.left,
    ConsoleKeys.right: MacKeys.right,
    ConsoleKeys.escape: MacKeys.escape,
    ConsoleKeys.tab: MacKeys.tab,
    ConsoleKeys.enter: MacKeys.enter,
  };

  /// The helper steps that press [keys]: special keys by key code, the rest typed as text.
  static List<KeyStep> stepsFor(String keys) {
    final steps = <KeyStep>[];
    final text = StringBuffer();
    void flush() {
      if (text.isEmpty) return;
      steps.add(TextStep(text.toString()));
      text.clear();
    }

    for (final rune in keys.runes) {
      final ch = String.fromCharCode(rune);
      final code = keyCodes[ch];
      if (code != null) {
        flush();
        steps.add(KeyPress(code));
      } else {
        text.write(ch);
      }
    }
    flush();
    return steps;
  }

  /// A message as a bracketed paste (line breaks stay line breaks, nothing is submitted),
  /// so Claude Code takes it exactly as if the owner pasted it.
  static String pasteOf(String text) => '\x1b[200~${sanitizeTyped(text)}\x1b[201~';

  /// Posts [steps] to [t]'s tab, brought forward and checked first: Terminal.app selects
  /// the tab by AppleScript, then the helper posts; Warp checks and posts in one helper run.
  Future<PostResult> _post(MacTarget t, List<KeyStep> steps, {bool needsInputBox = false, bool mayCycle = true}) {
    switch (t.app) {
      case MacTerminalApp.tmux:
        return Future.value(PostResult.none);
      case MacTerminalApp.warp:
        return _warpPost(t, steps, needsInputBox: needsInputBox, mayCycle: mayCycle);
      case MacTerminalApp.terminal:
        // Selecting the tab and posting are one step: no other operation's tab in between.
        return _withKeys(() async {
          if (!await _front(t)) return PostResult.none;
          final r = await helper.postSteps(t.appPid, steps);
          if (r != PostResult.none) _ownKeys = DateTime.now();
          return r;
        });
    }
  }

  /// How often the Enter after a typed message is tried (finding the tab again each time)
  /// before the message is reported typed but not sent.
  final int enterTries;

  Future<bool> _enter(MacTarget t) => _withKeys(() => _enterLocked(t));

  Future<bool> _enterLocked(MacTarget t) async {
    for (var i = 0; i < enterTries; i++) {
      if (i > 0) await Future<void>.delayed(settle);
      // No going through the tabs again: a tab that moved is not looked for twice.
      switch (await _post(t, const [KeyPress(MacKeys.enter)], needsInputBox: true, mayCycle: false)) {
        case PostResult.ok:
          return true;
        case PostResult.none:
          continue;
        case PostResult.partial:
          // The Enter may have gone out: another one could answer a dialog it opened.
          log?.call('The Enter for a message typed into ${t.tty} may have been pressed or not: not pressed again.');
          return false;
      }
    }
    return false;
  }

  @override
  Future<bool> canOperate(int pid) async => await locate(pid) != null;

  @override
  Future<bool> bringForward(int pid) async {
    final t = await locate(pid);
    if (t == null) return false;
    if (t.app == MacTerminalApp.tmux) return true;
    return _front(t);
  }

  @override
  Future<bool> type(int pid, String text) async => await typeMessage(pid, text) == TypeOutcome.sent;

  @override
  Future<TypeOutcome> typeMessage(int pid, String text) async {
    final t = await locate(pid);
    if (t == null) {
      log?.call('Cannot type into claude (pid $pid): it does not run in Terminal, Warp or tmux.');
      return TypeOutcome.notTyped;
    }
    if (t.app == MacTerminalApp.tmux) return tmux!.typeMessage(pid, text);
    // The paste, the look at the screen and the Enter in one hold: no other session's tab
    // switch can come between them.
    return _withKeys(() => _typeLocked(pid, t, text));
  }

  Future<TypeOutcome> _typeLocked(int pid, MacTarget t, String text) async {
    if (!await helper.trusted()) {
      log?.call('Cannot type into claude (pid $pid): the Accessibility permission is off for the app the host runs in.');
      return TypeOutcome.notTyped;
    }
    // The tab is identified by its marker title, or matched by folder with proof and
    // showing Claude Code's input box. The message, then a look at the screen, then Enter
    // on its own.
    final pasted = text.isEmpty
        ? (await _front(t) ? PostResult.ok : PostResult.none)
        : await _post(t, [TextStep(pasteOf(text))], needsInputBox: true);
    switch (pasted) {
      case PostResult.ok:
        break;
      case PostResult.none:
        log?.call('Cannot type into claude (pid $pid, ${t.app.name}, ${t.tty}): its tab was not found, the owner '
            'was using this Mac, or (matched by folder) it does not show the session or its input box.');
        return TypeOutcome.notTyped;
      case PostResult.partial:
        log?.call('Typing into claude (pid $pid) stopped on the way: the message may be partly typed.');
        return TypeOutcome.partial;
    }
    await Future<void>.delayed(beforeSubmit);
    final outcome = await submitPasted(text, screen: () => screen(pid), enter: () => _enter(t));
    if (outcome == TypeOutcome.dialog) log?.call('Typed into claude (pid $pid) but did not press Enter: a dialog opened.');
    if (outcome == TypeOutcome.typedNotSent) log?.call('Typed into claude (pid $pid) but could not press Enter.');
    return outcome;
  }

  @override
  Future<bool> keys(int pid, String keys) async {
    final t = await locate(pid);
    if (t == null) return false;
    if (t.app == MacTerminalApp.tmux) return tmux!.keys(pid, keys);
    return await _post(t, stepsFor(keys)) == PostResult.ok;
  }

  @override
  Future<bool> pressEnter(int pid) => keys(pid, ConsoleKeys.enter);

  /// Only a session in tmux can tell (Terminal.app and Warp give text without colours).
  @override
  Future<bool?> hasDraft(int pid) async {
    final t = tmux;
    if (t == null || await t.paneOf(pid) == null) return null;
    return t.hasDraft(pid);
  }

  // ---------------------------------------------------------------- screen

  /// The last [rows] non-empty rows of [text], trailing spaces trimmed (the shape of the
  /// Windows console reader).
  static String screenText(String text, {int rows = 60}) {
    final lines = const LineSplitter().convert(text).map((l) => l.trimRight()).toList();
    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    final visible = lines.length > rows ? lines.sublist(lines.length - rows) : lines;
    final kept = visible.where((l) => l.isNotEmpty);
    return kept.isEmpty ? '' : '${kept.join('\n')}\n';
  }

  @override
  Future<String?> screen(int pid) async {
    final t = await locate(pid);
    if (t == null) return null;
    switch (t.app) {
      case MacTerminalApp.tmux:
        return tmux!.screen(pid);
      case MacTerminalApp.terminal:
        final s = await _terminal(t.tty!, 'screen');
        return s == null ? null : screenText(s, rows: 1000);
      case MacTerminalApp.warp:
        // Only a tab in front can be read; reading never switches tabs.
        final i = await _lookMarker(t);
        if (i != null) {
          final ws = await helper.windows(t.appPid);
          if (ws == null || i >= ws.length) return null;
          return screenText(ws[i].text);
        }
        // Brought forward by folder in the last two minutes (a card being answered), still
        // the front tab per Warp, and still showing the session's own words: read it.
        final m = _folderMatched[t.tty];
        if (m == null || DateTime.now().difference(m.at) > const Duration(minutes: 2)) return null;
        final tab = await _warpTabFor(t);
        if (tab == null || tab.index != tab.active) return null;
        final ws = await helper.windows(t.appPid);
        if (ws == null || ws.isEmpty) return null;
        final flat = proofText(ws.first.text);
        if (!m.proof.any(flat.contains)) return null;
        return screenText(ws.first.text);
    }
  }
}

/// How Perch reaches a session's Warp tab: by its marker title, or by its folder in Warp's
/// database (tab [index] of [count], [active] in front) with [proof] from its recent text.
class _WarpWay {
  final bool byFolder;
  final int index, active, count;
  final List<String> proof;
  const _WarpWay.marker()
      : byFolder = false,
        index = 0,
        active = 0,
        count = 0,
        proof = const [];
  const _WarpWay.folder(this.index, this.active, this.count, this.proof) : byFolder = true;
}
