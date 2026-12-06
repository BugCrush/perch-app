// Operates the console of a terminal Claude Code session from outside: types messages,
// presses keys, and reads the visible screen. The session stays in its terminal; nothing
// is killed.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'dialog_screen.dart';
import 'state_dir.dart';
import 'mac_console.dart';
import 'mac_helper.dart';
import 'tmux_console.dart';

abstract class TerminalConsole {
  /// Whether this machine can operate another process's console at all.
  bool get supported;

  /// Types [text] into the console of process [pid] and submits it (Enter). True on success.
  Future<bool> type(int pid, String text);

  /// Presses the characters of [keys] one by one, without Enter. Special keys are the
  /// private-use characters in [ConsoleKeys].
  Future<bool> keys(int pid, String keys);

  /// Presses Enter.
  Future<bool> pressEnter(int pid);

  /// The visible text of the console (one line per row, empty rows left out), or null.
  Future<String?> screen(int pid);

  /// Makes the session the one that receives keys and whose screen can be read, before a
  /// card is answered (macOS Warp: switches to its tab). False when that is not possible.
  Future<bool> bringForward(int pid);

  /// Whether this console can operate the session with process id [pid] at all (macOS:
  /// it runs in Terminal.app, Warp or tmux). False for terminals with no adapter (VS Code,
  /// Cursor, iTerm2, …): their messages go to the session's inbox instead.
  Future<bool> canOperate(int pid);
}

/// Older name, kept for existing call sites.
typedef ConsoleTyper = TerminalConsole;

/// What became of a message typed into a terminal session.
enum TypeOutcome {
  /// Typed and submitted (Enter).
  sent,

  /// Nothing reached the terminal (no key was posted): another route (the session's inbox)
  /// can still deliver it.
  notTyped,

  /// Some of the text may be in the input box (the typing helper failed or timed out on
  /// the way); not submitted.
  partial,

  /// The whole text is in the input box, but Enter could not be pressed.
  typedNotSent,

  /// The text was pasted, then one of Claude Code's dialogs or panels opened in place of
  /// the input box: Enter was not pressed (it would have answered the dialog).
  dialog,

  /// The text was pasted after text already in the input box (the owner's unsent draft):
  /// Enter was not pressed (it would have sent the draft too).
  draft,
}

/// A console that can tell the owner's unsent text in Claude Code's input box from its grey
/// placeholder or suggested prompt (tmux: the screen with its colours).
abstract interface class DraftReader {
  /// True: the box holds typed text; false: it is empty (or shows only grey text); null:
  /// this console cannot tell for that session.
  Future<bool?> hasDraft(int pid);
}

/// [text] as Perch may type it into a terminal: line breaks as `\n`, and no control
/// characters but `\n` and tab (an ESC sequence inside a message, such as the bracketed
/// paste's end `ESC[201~`, would end Perch's paste early and run the rest as keys).
String sanitizeTyped(String text) => text
    .replaceAll('\r\n', '\n')
    .replaceAll('\r', '\n')
    .replaceAll(RegExp(r'\x1b\[20[01]~'), '')
    .replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f]'), '');

/// [text] for a one-line text field (a dialog's "Type something", plan feedback): line
/// breaks become spaces (Enter there would submit the answer part-way).
String oneLine(String text) => sanitizeTyped(text).replaceAll(RegExp(r'\s*\n\s*'), ' ').trim();

/// When each process was first seen to have started: a pid whose process started at
/// another time since belongs to another program now (the session's `claude` ended and the
/// system gave its number to something else), and must not get keys.
class ProcessStarts {
  final Future<String?> Function(int pid) _read;
  final Map<int, String> _first = {};
  ProcessStarts(this._read);

  /// False when [pid] is now a different process than the one first seen; true when it is
  /// the same, or when its start cannot be read (nothing to compare).
  Future<bool> same(int pid) async {
    String? now;
    try {
      now = (await _read(pid))?.trim();
    } catch (_) {
      now = null;
    }
    if (now == null || now.isEmpty) return true;
    return _first.putIfAbsent(pid, () => now!) == now;
  }

  /// Notes [start] for [pid] if none is known yet; false when another one is.
  bool note(int pid, String start) => _first.putIfAbsent(pid, () => start) == start;

  String? firstSeen(int pid) => _first[pid];

  /// Forgets [pid]'s start: the next look learns the process that has it then (a new
  /// session was listed under that pid, or its session is gone).
  void forget(int pid) => _first.remove(pid);
}

/// A console that remembers which process each pid belonged to ([ProcessStarts]). The
/// session manager tells it when a listing shows another session under a pid, or none:
/// pids are reused (fast on Windows), and a new `claude` with an old one's pid must not be
/// refused for the host's whole life.
abstract interface class ProcessMemory {
  void forgetProcess(int pid);
}

/// [ProcessMemory.forgetProcess] where [console] has it.
void forgetProcessOf(TerminalConsole console, int pid) {
  if (console is ProcessMemory) (console as ProcessMemory).forgetProcess(pid);
}

/// A console that types a message as paste, a fresh look at the screen, then Enter, and
/// says what became of it.
abstract interface class MessageTyper {
  Future<TypeOutcome> typeMessage(int pid, String text);
}

/// A console that tells a session's terminal tab apart from others by the session's own
/// recent text (macOS Warp, where a tab can be found only by its folder).
abstract interface class ProvableConsole {
  /// Returns recent words of the session whose `claude` has process id `pid` (its last
  /// messages), or nothing.
  set recentText(List<String> Function(int pid)? lookup);
}

/// Types [text] into [console] as a message: [MessageTyper.typeMessage] where the console
/// has it, else its plain [TerminalConsole.type] (sent, or not typed).
Future<TypeOutcome> typeMessageInto(TerminalConsole console, int pid, String text) async {
  if (console is MessageTyper) return (console as MessageTyper).typeMessage(pid, text);
  return await console.type(pid, text) ? TypeOutcome.sent : TypeOutcome.notTyped;
}

/// The end of typing a message, once its text is in the input box: one more look at the
/// [screen] (a dialog that opened meanwhile would take the Enter), then [enter], tried up
/// to [tries] times [gap] apart (a message typed but not submitted cannot simply be sent
/// again: it would be typed twice).
Future<TypeOutcome> submitPasted(String text,
    {required Future<String?> Function() screen,
    required Future<bool> Function() enter,
    int tries = 1,
    Duration gap = const Duration(milliseconds: 300)}) async {
  final now = await screen();
  switch (now == null ? PastedCheck.ok : checkPasted(now, text)) {
    case PastedCheck.dialog:
      return TypeOutcome.dialog;
    case PastedCheck.draft:
      return TypeOutcome.draft;
    case PastedCheck.ok:
      break;
  }
  for (var i = 0; i < tries; i++) {
    if (i > 0) await Future<void>.delayed(gap);
    if (await enter()) return TypeOutcome.sent;
  }
  return TypeOutcome.typedNotSent;
}

/// Special keys for [TerminalConsole.keys]: U+E000 plus the Windows virtual-key code.
abstract final class ConsoleKeys {
  static final up = String.fromCharCode(0xE000 + 0x26);
  static final down = String.fromCharCode(0xE000 + 0x28);
  static final left = String.fromCharCode(0xE000 + 0x25);
  static final right = String.fromCharCode(0xE000 + 0x27);
  static final escape = String.fromCharCode(0xE000 + 0x1B);
  static final tab = String.fromCharCode(0xE000 + 0x09);
  static final enter = String.fromCharCode(0xE000 + 0x0D);
}

/// Runs [executable] with [args] and returns what it printed on stdout.
typedef ScriptRunner = Future<String> Function(String executable, List<String> args);

/// [ScriptRunner] with a time limit, after which the helper is killed (`error timeout`).
typedef TimedScriptRunner = Future<String> Function(String executable, List<String> args, Duration timeout);

/// Windows: a helper PowerShell process attaches to the target's console
/// (`AttachConsole`), writes key events to `CONIN$` (`WriteConsoleInput`) or reads
/// `CONOUT$` (`ReadConsoleOutputCharacter`). The attach happens in the helper, never in the
/// host, so the host keeps its own console.
class WindowsTerminalConsole implements TerminalConsole, MessageTyper, ProcessMemory {
  final String stateDir;
  final TimedScriptRunner _run;
  String? _scriptPath;

  /// Pause between a message's text and the Enter that submits it.
  final Duration beforeSubmit;

  final bool _available;

  WindowsTerminalConsole(
      {required this.stateDir,
      ScriptRunner? run,
      this.beforeSubmit = const Duration(milliseconds: 300),
      bool? available})
      : _run = run != null ? ((e, a, t) => run(e, a)) : _runHelper,
        _available = available ?? Platform.isWindows;

  /// How long the helper may take to type [text] ([keys]: key by key, 30 ms apart): 30 s,
  /// plus 400 ms per line break (it types each as backslash and Enter with pauses), plus
  /// 5 ms per character. A long multi-line message is no longer cut off at 30 s.
  static Duration typingTimeout(String text, {bool keys = false}) {
    final breaks = '\n'.allMatches(text.replaceAll('\r\n', '\n').replaceAll('\r', '\n')).length;
    return Duration(milliseconds: 30000 + breaks * 400 + text.length * (keys ? 40 : 5));
  }

  static const scriptName = 'perch_console.ps1';

  @override
  bool get supported => _available;

  /// UTF-16LE bytes in base64, so quotes, line breaks and non-ASCII survive the command line.
  /// Windows line breaks become a single `\n`.
  static String encodeText(String text) {
    final normalized = sanitizeTyped(text);
    final bytes = <int>[];
    for (final unit in normalized.codeUnits) {
      bytes
        ..add(unit & 0xff)
        ..add(unit >> 8);
    }
    return base64Encode(bytes);
  }

  /// The text travels in the helper's command line (base64, not hidden). That includes the
  /// one-time sign-in code typed into `claude setup-token` (accounts), and that is accepted:
  /// the code works once, for that one sign-in, within minutes, and is used up seconds after
  /// it is typed; the helper's command line lives about a second and is readable only by
  /// the same Windows user (and admins), who can read the console it is typed into anyway
  /// (and the token vault: DPAPI is per user). Moving it to stdin would change the typing
  /// path of every terminal session for no gain. The token itself never goes through here
  /// (it is read from the screen; vault writes take it on stdin).
  static List<String> argumentsFor(String scriptPath, String action, int pid, [String text = '', String? expectStart]) => [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        // No -WindowStyle Hidden: the helper shares the host's console, and that flag
        // would hide the host's own window.
        '-File',
        scriptPath,
        '-Action',
        action,
        '-TargetPid',
        '$pid',
        '-TextB64',
        text.isEmpty ? '' : encodeText(text),
        if (expectStart != null) ...['-ExpectStart', expectStart],
      ];

  /// When each target process started, as the helper reported it (`start <ticks>`): the
  /// helper refuses a pid whose process started at another time (`error pid-reused`).
  final Map<int, String> _starts = {};

  @override
  void forgetProcess(int pid) => _starts.remove(pid);

  /// [out] without the helper's first line `start <ticks>` (noted for [pid]).
  String _afterStart(int pid, String out) {
    final m = RegExp(r'^start ?(\d*)\r?\n').firstMatch(out);
    if (m == null) return out;
    final ticks = m[1]!;
    if (ticks.isNotEmpty) _starts.putIfAbsent(pid, () => ticks);
    return out.substring(m.end);
  }

  /// The helper prints `ok screen` on the first line, then the screen; anything else is a failure.
  static String? parseScreenOutput(String out) {
    final nl = out.indexOf('\n');
    final first = (nl < 0 ? out : out.substring(0, nl)).trim();
    if (first != 'ok screen') return null;
    return nl < 0 ? '' : out.substring(nl + 1);
  }

  String _ensureScript() {
    final existing = _scriptPath;
    if (existing != null && File(existing).existsSync()) return existing;
    final dir = Directory(stateDir)..createSync(recursive: true);
    final f = File('${dir.path}${Platform.pathSeparator}$scriptName');
    if (!f.existsSync() || f.readAsStringSync() != consoleScript) f.writeAsStringSync(consoleScript);
    return _scriptPath = f.path;
  }

  Future<String?> _call(String action, int pid, [String text = '']) async {
    if (!supported) return null;
    try {
      final out = await _run('powershell.exe', argumentsFor(_ensureScript(), action, pid, text, _starts[pid]),
          typingTimeout(text, keys: action == 'keys'));
      return _afterStart(pid, out);
    } catch (_) {
      return null;
    }
  }

  static bool _ok(String? out) => out != null && out.trimLeft().startsWith('ok');

  /// Types [text] and Enter in one helper run, with no look at the screen in between: for
  /// consoles that are not Claude Code's (`claude setup-token`). Messages to a session go
  /// through [typeMessage].
  @override
  Future<bool> type(int pid, String text) async => _ok(await _call('type', pid, text));

  /// What a `paste` run left behind: null when the whole text was typed.
  static TypeOutcome? pasteOutcome(String? out) {
    if (out == null) return TypeOutcome.notTyped; // the helper did not run
    final t = out.trimLeft();
    if (t.startsWith('ok')) return null;
    // Refused before any key: the console could not be attached or opened, or the pid
    // belongs to another process now. Nothing typed; the inbox may deliver it instead.
    if (t.startsWith('error AttachConsole') || t.startsWith(r'error CONIN$') || t.startsWith('error pid-reused')) {
      return TypeOutcome.notTyped;
    }
    // Stopped while typing (killed by the timeout, WriteConsoleInput failed), or ended with
    // no word of why (PowerShell died mid-typing): part of the text may be there, so it
    // must not go out a second time through the inbox.
    return TypeOutcome.partial;
  }

  /// The text (line breaks as backslash + Enter), a look at the screen, then Enter: a
  /// dialog that opened meanwhile does not get the message's Enter.
  @override
  Future<TypeOutcome> typeMessage(int pid, String text) async {
    if (!supported) return TypeOutcome.notTyped;
    if (text.isNotEmpty) {
      final failed = pasteOutcome(await _call('paste', pid, text));
      if (failed != null) return failed;
      await Future<void>.delayed(beforeSubmit);
    }
    return submitPasted(text, screen: () => screen(pid), enter: () => pressEnter(pid), tries: 3);
  }

  @override
  Future<bool> keys(int pid, String keys) async => _ok(await _call('keys', pid, keys));

  @override
  Future<bool> pressEnter(int pid) async => _ok(await _call('enter', pid));

  @override
  Future<bool> bringForward(int pid) async => supported;

  @override
  Future<bool> canOperate(int pid) async => supported;

  @override
  Future<String?> screen(int pid) async {
    final out = await _call('screen', pid);
    return out == null ? null : parseScreenOutput(out);
  }

  /// Runs the helper and collects its stdout (UTF-8). It starts on the host's console (a
  /// detached PowerShell prints nothing) and leaves it at once for the target's console.
  static Future<String> _runHelper(String executable, List<String> args, Duration timeout) async {
    final p = await Process.start(executable, args);
    unawaited(p.stdin.close().catchError((Object _) {}));
    unawaited(p.stderr.drain<void>().catchError((Object _) {}));
    try {
      return await p.stdout.transform(const Utf8Decoder(allowMalformed: true)).join().timeout(timeout);
    } on TimeoutException {
      p.kill();
      return 'error timeout';
    }
  }
}

/// Older name, kept for existing call sites.
typedef WindowsConsoleTyper = WindowsTerminalConsole;

/// Platforms without a console mechanism yet (macOS, Linux).
class UnsupportedTerminalConsole implements TerminalConsole {
  @override
  bool get supported => false;

  @override
  Future<bool> type(int pid, String text) async => false;

  @override
  Future<bool> keys(int pid, String keys) async => false;

  @override
  Future<bool> pressEnter(int pid) async => false;

  @override
  Future<String?> screen(int pid) async => null;

  @override
  Future<bool> bringForward(int pid) async => false;

  @override
  Future<bool> canOperate(int pid) async => false;
}

/// Older name, kept for existing call sites.
typedef UnsupportedConsoleTyper = UnsupportedTerminalConsole;

/// Windows: the console helper. macOS: Terminal.app and Warp (plus tmux when installed).
/// Linux: tmux when installed, else none.
TerminalConsole defaultTerminalConsole() {
  if (Platform.isWindows) return WindowsTerminalConsole(stateDir: stateDirectory());
  final tmuxBin = TmuxTerminalConsole.findTmux();
  final tmux = tmuxBin == null ? null : TmuxTerminalConsole(tmux: tmuxBin, socketDirs: TmuxTerminalConsole.defaultSocketDirs());
  if (Platform.isMacOS) {
    return MacTerminalConsole(
        helper: MacHelper(binDir: '${stateDirectory()}/bin'),
        tmux: tmux,
        log: (line) => stdout.writeln('${DateTime.now().toIso8601String().substring(11, 23)}  $line'));
  }
  return tmux ?? UnsupportedTerminalConsole();
}

/// Older name, kept for existing call sites.
TerminalConsole defaultConsoleTyper() => defaultTerminalConsole();

/// The helper script (based on experiments/phase1/inject.ps1 and screen.ps1).
/// `-Action type`: the text, then Enter. `-Action paste`: the text only (Perch looks at the
/// screen before it presses Enter with `-Action enter`). A line break inside the text is typed as a
/// backslash followed by Enter, which Claude Code's prompt takes as a new line; only the
/// final Enter submits. `-Action keys`: the characters only; U+E000 + a virtual-key code is
/// pressed as that key. `-Action enter`: Enter. Each key is a key-down and key-up record.
/// Prints `ok ...` or `error ...`. `-Action screen` prints `ok screen`, then the visible
/// rows of the console, as UTF-8 bytes.
const consoleScript = r'''
param([string]$Action = 'type', [int]$TargetPid, [string]$TextB64 = '', [string]$ExpectStart = '')
$started = ''
try {
  try { $started = [string](Get-Process -Id $TargetPid -ErrorAction Stop).StartTime.ToUniversalTime().Ticks } catch {}
  $text = ''
  if ($TextB64) { $text = [Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($TextB64)) }
  Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class PerchConsole {
  [StructLayout(LayoutKind.Explicit, CharSet = CharSet.Unicode)]
  public struct INPUT_RECORD {
    [FieldOffset(0)] public ushort EventType;
    [FieldOffset(4)] public int bKeyDown;
    [FieldOffset(8)] public ushort wRepeatCount;
    [FieldOffset(10)] public ushort wVirtualKeyCode;
    [FieldOffset(12)] public ushort wVirtualScanCode;
    [FieldOffset(14)] public char UnicodeChar;
    [FieldOffset(16)] public uint dwControlKeyState;
  }
  [StructLayout(LayoutKind.Sequential)] public struct COORD { public short X; public short Y; }
  [StructLayout(LayoutKind.Sequential)] public struct SMALL_RECT { public short Left, Top, Right, Bottom; }
  [StructLayout(LayoutKind.Sequential)] public struct INFO { public COORD Size; public COORD Cursor; public ushort Attr; public SMALL_RECT Window; public COORD Max; }
  [DllImport("kernel32.dll", SetLastError = true)] public static extern bool FreeConsole();
  [DllImport("kernel32.dll", SetLastError = true)] public static extern bool AttachConsole(uint pid);
  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  public static extern IntPtr CreateFile(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  public static extern bool WriteConsoleInput(IntPtr h, INPUT_RECORD[] buf, uint len, out uint written);
  [DllImport("kernel32.dll", SetLastError = true)] public static extern bool GetConsoleScreenBufferInfo(IntPtr h, out INFO info);
  [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
  public static extern bool ReadConsoleOutputCharacter(IntPtr h, StringBuilder sb, uint len, COORD at, out uint read);
  [DllImport("kernel32.dll")] public static extern bool CloseHandle(IntPtr h);

  static INPUT_RECORD Key(char c, ushort vk, bool down) {
    var r = new INPUT_RECORD();
    r.EventType = 1; r.bKeyDown = down ? 1 : 0; r.wRepeatCount = 1; r.wVirtualKeyCode = vk; r.UnicodeChar = c;
    return r;
  }

  static bool Press(IntPtr h, char c, ushort vk, ref uint total) {
    uint n;
    var recs = new INPUT_RECORD[] { Key(c, vk, true), Key(c, vk, false) };
    if (!WriteConsoleInput(h, recs, 2, out n)) return false;
    total += n;
    return true;
  }

  // U+E000 + virtual-key code: that key (Enter, Esc, Tab and Backspace also carry their character).
  static bool PressChar(IntPtr h, char c, ref uint total) {
    if (c >= 0xE000 && c < 0xE100) {
      ushort vk = (ushort)(c - 0xE000);
      char uc = (vk == 0x0D || vk == 0x1B || vk == 0x09 || vk == 0x08) ? (char)vk : '\0';
      return Press(h, uc, vk, ref total);
    }
    return Press(h, c, 0, ref total);
  }

  static IntPtr Open(uint pid, string name, out string error) {
    error = null;
    FreeConsole();
    if (!AttachConsole(pid)) { error = "error AttachConsole " + Marshal.GetLastWin32Error(); return IntPtr.Zero; }
    IntPtr h = CreateFile(name, 0xC0000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
    if (h == new IntPtr(-1)) { error = "error " + name + " " + Marshal.GetLastWin32Error(); FreeConsole(); return IntPtr.Zero; }
    return h;
  }

  public static string Send(uint pid, string action, string text) {
    string error;
    IntPtr h = Open(pid, "CONIN$", out error);
    if (error != null) return error;
    uint total = 0;
    try {
      if (action == "enter") {
        if (!Press(h, '\r', 0x0D, ref total)) return "error WriteConsoleInput " + Marshal.GetLastWin32Error();
        return "ok records=" + total;
      }
      if (action == "keys") {
        foreach (char c in text) {
          if (!PressChar(h, c, ref total)) return "error WriteConsoleInput " + Marshal.GetLastWin32Error();
          System.Threading.Thread.Sleep(30);
        }
        return "ok records=" + total;
      }
      string[] lines = text.Split('\n');
      for (int i = 0; i < lines.Length; i++) {
        foreach (char c in lines[i]) {
          if (!Press(h, c, 0, ref total)) return "error WriteConsoleInput " + Marshal.GetLastWin32Error();
        }
        if (i < lines.Length - 1) {
          System.Threading.Thread.Sleep(100);
          if (!Press(h, '\\', 0, ref total)) return "error WriteConsoleInput " + Marshal.GetLastWin32Error();
          System.Threading.Thread.Sleep(100);
          if (!Press(h, '\r', 0x0D, ref total)) return "error WriteConsoleInput " + Marshal.GetLastWin32Error();
          System.Threading.Thread.Sleep(100);
        }
      }
      if (action == "paste") return "ok records=" + total;
      System.Threading.Thread.Sleep(300);
      if (!Press(h, '\r', 0x0D, ref total)) return "error WriteConsoleInput " + Marshal.GetLastWin32Error();
      return "ok records=" + total;
    } finally {
      CloseHandle(h);
      FreeConsole();
    }
  }

  public static string Screen(uint pid) {
    string error;
    IntPtr h = Open(pid, "CONOUT$", out error);
    if (error != null) return error;
    try {
      INFO i;
      if (!GetConsoleScreenBufferInfo(h, out i)) return "error info " + Marshal.GetLastWin32Error();
      var all = new StringBuilder("ok screen\n");
      for (short y = i.Window.Top; y <= i.Window.Bottom; y++) {
        var sb = new StringBuilder(i.Size.X + 1); uint n;
        ReadConsoleOutputCharacter(h, sb, (uint)i.Size.X, new COORD { X = 0, Y = y }, out n);
        var line = sb.ToString(0, (int)Math.Min(n, (uint)sb.Length)).TrimEnd();
        if (line.Length > 0) { all.Append(line); all.Append('\n'); }
      }
      return all.ToString();
    } finally {
      CloseHandle(h);
      FreeConsole();
    }
  }
}
"@
  if ($ExpectStart -and $started -and $started -ne $ExpectStart) {
    # Another process has this pid now: no AttachConsole, no keys.
    $result = 'error pid-reused'
  } elseif ($Action -eq 'screen') {
    $result = [PerchConsole]::Screen([uint32]$TargetPid)
  } else {
    $result = [PerchConsole]::Send([uint32]$TargetPid, $Action, $text)
  }
  # Raw UTF-8 bytes: changing the console's output code page would change the host's too.
  $bytes = [Text.Encoding]::UTF8.GetBytes("start " + $started + "`n" + $result + "`n")
  $out = [Console]::OpenStandardOutput()
  $out.Write($bytes, 0, $bytes.Length)
  $out.Flush()
} catch {
  Write-Output ("error " + $_.Exception.Message)
}
''';
