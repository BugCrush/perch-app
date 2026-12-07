// macOS: the Terminal window an older host leaves behind when it switches to a new build.
//
// A 1.1.0 host switches through `launchctl kickstart`: the new host opens in a new Terminal
// window and the old one's window stays open as "[Process completed]". The plugin's setup
// step is new code even when the running host is old, so it records the old host's pid and
// terminal (tty) before it asks that host to switch (`<state>/old-host-window.json`). The
// new host, started by autostart's launcher, closes that window only when everything says
// it is the leftover: the record is recent, the old host is gone, and in one AppleScript
// run the window's selected tab is on that terminal, is not busy, runs no process, and the window's name carries the autostart title. The
// record is deleted either way.
import 'dart:convert';
import 'dart:io';

const oldHostWindowFile = 'old-host-window.json';

/// An older record is not trusted (the switch it was made for happened long ago, or never).
const oldHostWindowMaxAge = Duration(minutes: 30);

/// Runs a program (replaced in tests: they never run AppleScript against Terminal).
typedef WindowCommandRunner = Future<ProcessResult> Function(String executable, List<String> args);

Future<ProcessResult> _run(String executable, List<String> args) => Process.run(executable, args);

class OldHostWindow {
  final int pid;
  final String tty;
  final DateTime at;
  const OldHostWindow({required this.pid, required this.tty, required this.at});

  Map<String, Object> toJson() => {'pid': pid, 'tty': tty, 'at': at.toUtc().toIso8601String()};

  static OldHostWindow? fromJson(Object? j) {
    if (j is! Map) return null;
    final pid = j['pid'], tty = j['tty'], at = j['at'] is String ? DateTime.tryParse(j['at'] as String) : null;
    if (pid is! int || tty is! String || at == null || !tty.startsWith('/dev/')) return null;
    return OldHostWindow(pid: pid, tty: tty, at: at);
  }
}

/// The pid listening on TCP [port] on this machine (`lsof`), or null.
Future<int?> listeningPid(int port, {WindowCommandRunner run = _run}) async {
  try {
    final r = await run('/usr/sbin/lsof', ['-t', '-iTCP:$port', '-sTCP:LISTEN']);
    if (r.exitCode != 0) return null;
    return '${r.stdout}'.split('\n').map((l) => int.tryParse(l.trim())).whereType<int>().firstOrNull;
  } catch (_) {
    return null;
  }
}

/// The terminal of process [pid] (`/dev/ttys004`), or null.
Future<String?> terminalOf(int pid, {WindowCommandRunner run = _run}) async {
  try {
    final r = await run('/bin/ps', ['-o', 'tty=', '-p', '$pid']);
    final t = '${r.stdout}'.trim();
    return r.exitCode == 0 && t.startsWith('tty') ? '/dev/$t' : null;
  } catch (_) {
    return null;
  }
}

/// Whether process [pid] still runs.
Future<bool> processAlive(int pid, {WindowCommandRunner run = _run}) async {
  try {
    final r = await run('/bin/ps', ['-o', 'pid=', '-p', '$pid']);
    return r.exitCode == 0 && '${r.stdout}'.trim().isNotEmpty;
  } catch (_) {
    return true; // unknown: never close
  }
}

String _file(String stateDir) => '$stateDir${Platform.pathSeparator}$oldHostWindowFile';

/// The setup step, before it asks the host on [port] to switch: records that host's pid and
/// terminal. False when either is unknown (nothing is written).
Future<bool> recordOldHostWindow(String stateDir, int port,
    {WindowCommandRunner run = _run, DateTime Function()? clock}) async {
  final pid = await listeningPid(port, run: run);
  if (pid == null) return false;
  final tty = await terminalOf(pid, run: run);
  if (tty == null) return false;
  try {
    File(_file(stateDir)).writeAsStringSync(
        jsonEncode(OldHostWindow(pid: pid, tty: tty, at: (clock ?? DateTime.now)()).toJson()));
    return true;
  } catch (_) {
    return false;
  }
}

/// Why the window of [rec] must be left alone, or null when the new host may try to close
/// it (the AppleScript then checks the window itself).
String? leftoverWindowVeto(OldHostWindow? rec, {required DateTime now, required bool oldAlive}) {
  if (rec == null) return 'no record';
  final age = now.difference(rec.at);
  if (age.isNegative || age > oldHostWindowMaxAge) return 'the record is too old';
  if (oldAlive) return 'the old host still runs';
  // Not compared with this host's own terminal: macOS gives a finished window's terminal to
  // the next window, so the new host's window often has the old one's tty (1.1.0 -> 1.2.0
  // left the old window open). The AppleScript tells them apart: it closes only a window
  // that is not busy and runs no process, which this host's own never is.
  return null;
}

/// Closes the Terminal.app windows whose selected tab is on terminal `item 1`, is not busy
/// and runs no process (the shell ended: "[Process completed]"), and whose name contains
/// `item 2` (any name when empty), all checked in this one run. Prints how many it closed.
/// Windows are taken by index from the last (closing one shifts the later ones); a window
/// that cannot be read (closed, still listed) is skipped.
const closeFinishedWindowScript = r'''
on run argv
  set theTty to item 1 of argv
  set theTitle to item 2 of argv
  set closed to 0
  tell application "Terminal"
    repeat with i from (count of windows) to 1 by -1
      try
        set t to selected tab of window i
        if (tty of t is theTty) and (busy of t is false) and ((count of (processes of t)) is 0) and (theTitle is "" or (name of window i contains theTitle)) then
          close window i
          set closed to closed + 1
        end if
      end try
    end repeat
  end tell
  return closed
end run
''';

/// macOS: runs [closeFinishedWindowScript] for [tty] and [title]; returns how many windows
/// it closed (0 when it could not run).
Future<int> closeFinishedWindows(String tty, {String title = '', WindowCommandRunner run = _run}) async {
  try {
    final r = await run('/usr/bin/osascript', ['-e', closeFinishedWindowScript, tty, title]);
    return r.exitCode == 0 ? int.tryParse('${r.stdout}'.trim()) ?? 0 : 0;
  } catch (_) {
    return 0;
  }
}

/// The new host at `serve` (macOS, started by autostart's launcher): closes the window the
/// recorded old host left, if everything says it is that leftover ([leftoverWindowVeto],
/// then the AppleScript's own checks with [title], the autostart title). Deletes the record
/// either way. Returns a line for the console, or null when there was no record.
Future<String?> closeOldHostWindow(
    {required String stateDir,
    required String title,
    required int ownPid,
    WindowCommandRunner run = _run,
    DateTime Function()? clock,
    int attempts = 5,
    Duration retryDelay = const Duration(seconds: 2)}) async {
  final f = File(_file(stateDir));
  if (!f.existsSync()) return null;
  OldHostWindow? rec;
  try {
    rec = OldHostWindow.fromJson(jsonDecode(f.readAsStringSync()));
  } catch (_) {}
  try {
    f.deleteSync();
  } catch (_) {}
  if (title.trim().isEmpty) return 'Old host window left alone: no autostart title';
  final veto = leftoverWindowVeto(rec,
      now: (clock ?? DateTime.now)(),
      oldAlive: rec == null ? false : await processAlive(rec.pid, run: run));
  if (veto != null) return 'Old host window left alone: $veto.';
  // The old launcher's shell may end a moment after the old host did: a few tries.
  for (var i = 0; i < attempts; i++) {
    if (i > 0) await Future<void>.delayed(retryDelay);
    if (await closeFinishedWindows(rec!.tty, title: title, run: run) > 0) {
      return 'Closed the window the old host left (${rec.tty}).';
    }
  }
  return 'No finished window of the old host to close.';
}
