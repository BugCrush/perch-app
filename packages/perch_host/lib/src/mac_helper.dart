// macOS: a small Swift helper, compiled on first use with the Xcode command-line tools,
// that posts keyboard events to an app (CGEventPostToPid: the app need not be in front)
// and reads or raises its windows through Accessibility. Both need the Accessibility
// permission for the app the host runs in (System Settings > Privacy & Security >
// Accessibility: Terminal).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Result of running a program: its exit code and stdout.
typedef RunResult = ({int exitCode, String stdout});

/// Runs [executable] with [args].
typedef MacRunner = Future<RunResult> Function(String executable, List<String> args);

/// Runs [executable] with [args] for at most [timeout]; a process still running then is
/// killed (a helper that types on after Perch gave up would type into whatever tab is in
/// front by then) and the result is exit code -1: what it printed so far, then the line
/// `error timeout`.
Future<RunResult> runProcess(String executable, List<String> args,
    {Duration timeout = const Duration(seconds: 20)}) async {
  final p = await Process.start(executable, args);
  unawaited(p.stdin.close().catchError((Object _) {}));
  unawaited(p.stderr.drain<void>().catchError((Object _) {}));
  final buf = StringBuffer();
  final out = p.stdout.transform(const Utf8Decoder(allowMalformed: true)).forEach(buf.write);
  try {
    final code = await p.exitCode.timeout(timeout);
    await out;
    return (exitCode: code, stdout: buf.toString());
  } on TimeoutException {
    p.kill(ProcessSignal.sigkill);
    // Its output so far (the helper's `posting` line says keys went out); a moment for the
    // last of it to arrive, but no waiting on a child that still holds the pipe.
    await out.timeout(const Duration(milliseconds: 300), onTimeout: () {}).catchError((Object _) {});
    final got = buf.toString();
    return (exitCode: -1, stdout: '${got.isEmpty || got.endsWith('\n') ? got : '$got\n'}error timeout');
  }
}

/// The helper prints this line, flushed, just before its first key event: a run killed at
/// its time limit without it posted nothing.
const helperPostingLine = 'posting';

/// [out]'s lines, trimmed, without empty ones.
List<String> _outLines(String out) =>
    [for (final l in const LineSplitter().convert(out)) if (l.trim().isNotEmpty) l.trim()];

/// Whether a run killed at its time limit had started posting keys.
bool _timedOut(List<String> lines) => lines.isNotEmpty && lines.last == 'error timeout';

/// Runs the helper with a time limit (replaced in tests).
typedef HelperRunner = Future<RunResult> Function(String executable, List<String> args, Duration timeout);

/// What a `post` run did.
enum PostResult {
  /// Every step was posted.
  ok,

  /// Nothing was posted (no helper, no permission, a bad step).
  none,

  /// It stopped part-way (or was killed by its time limit): some keys may have been posted.
  partial,
}

/// One window of an app, front first: its title and the text of its first text area
/// (Warp: the front tab's screen and scrollback, last 400 lines).
class AxWindow {
  final String title;
  final String text;
  const AxWindow(this.title, this.text);
}

/// Mac virtual key codes and modifier flags used by the helper.
abstract final class MacKeys {
  static const up = 126, down = 125, left = 123, right = 124, escape = 53, tab = 48, enter = 36, backspace = 51;
  static const rightBracket = 30, leftBracket = 33;
  static const command = 1 << 20, shift = 1 << 17;
}

/// One step for `post`: text typed character by character, a key, or a pause.
sealed class KeyStep {
  const KeyStep();
  String get arg;
}

class TextStep extends KeyStep {
  final String text;
  const TextStep(this.text);
  @override
  String get arg => 't:${base64Encode(utf8.encode(text))}';

  /// How many key events the helper posts for [text] with [chunk] UTF-16 units per event
  /// (control characters, such as a paste's ESC and its line breaks, one each).
  int events(int chunk) {
    var n = 0, run = 0;
    for (final r in text.runes) {
      final units = r > 0xffff ? 2 : 1;
      if (r < 0x20 || r == 0x7f || chunk <= 1) {
        if (run > 0) n++;
        run = 0;
        n++;
      } else if (run + units > chunk) {
        n++;
        run = units;
      } else {
        run += units;
      }
    }
    return run > 0 ? n + 1 : n;
  }
}

/// Sets how many UTF-16 units of text one key event carries for the text steps after it.
class ChunkStep extends KeyStep {
  final int units;
  const ChunkStep(this.units);
  @override
  String get arg => 'c:$units';
}

class KeyPress extends KeyStep {
  final int code;
  final int flags;
  const KeyPress(this.code, [this.flags = 0]);
  @override
  String get arg => flags == 0 ? 'k:$code' : 'k:$code:$flags';
}

class Pause extends KeyStep {
  final int ms;
  const Pause(this.ms);
  @override
  String get arg => 'd:$ms';
}

/// One `send` run of the helper: checks, then keys, in one process.
class MacSend {
  /// Refuse when there was keyboard or mouse input after this moment (ms since the epoch),
  /// checked before any key of the run: the owner is using the machine.
  final int? since;

  /// The session's terminal and a fresh marker title: the window showing it is raised and
  /// must then be in front (Warp's front tab of its front window gets the keys).
  final String? tty;
  final String? marker;

  /// Keys that bring the tab forward (Warp's Cmd-n), then a pause.
  final List<KeyStep> switchKeys;
  final int settleMs;

  /// The front window's text, as letters and digits ([proofText]), must contain one of these.
  final List<String> proof;

  final List<KeyStep> steps;

  const MacSend(
      {this.since,
      this.tty,
      this.marker,
      this.switchKeys = const [],
      this.settleMs = 0,
      this.proof = const [],
      this.steps = const []});

  Map<String, dynamic> toJson(int chunk) => {
        'since': ?since,
        'tty': ?tty,
        'marker': ?marker,
        if (switchKeys.isNotEmpty) 'switch': [for (final k in switchKeys) k.arg],
        if (settleMs > 0) 'settle': settleMs,
        if (proof.isNotEmpty) 'proof': proof,
        if (steps.isNotEmpty) 'steps': [ChunkStep(chunk).arg, for (final k in steps) k.arg],
      };
}

enum MacSendOutcome { ok, ownerActive, notFront, noProof, failed }

typedef MacSendResult = ({MacSendOutcome outcome, int posted});

/// [text] as the helper compares it: letters and digits only, lower case (the terminal
/// wraps lines and renders markdown, so only the words survive).
String proofText(String text) => text.toLowerCase().replaceAll(RegExp(r'[^\p{L}\p{M}\p{N}]', unicode: true), '');

class MacHelper {
  /// Folder for the compiled helper (`<state dir>/bin`).
  final String binDir;

  /// Folders searched for a prebuilt helper of this source (the release ships one next to
  /// the compiled host, so no Xcode tools are needed). Default: the host executable's folder.
  final List<String> prebuiltDirs;
  final MacRunner _run;
  String? _path;

  final HelperRunner _timedRun;

  /// UTF-16 units of text per key event (`CGEventKeyboardSetUnicodeString` takes up to 20;
  /// one per event took 6 ms per character, and a 3,300-character message ran past the
  /// time limit). Control characters always go one per event.
  final int textChunk;

  /// The same for Warp (the `send` command): one character (grapheme cluster) per event
  /// until chunks of [textChunk] are checked live in Warp; they were only ever checked in
  /// Terminal.app. Set to 20 once a live check shows Warp takes them whole.
  final int warpTextChunk;

  MacHelper(
      {required this.binDir,
      List<String>? prebuiltDirs,
      MacRunner? run,
      HelperRunner? timedRun,
      this.textChunk = 20,
      this.warpTextChunk = 1})
      : prebuiltDirs = prebuiltDirs ?? [File(Platform.resolvedExecutable).parent.path],
        _run = run ?? runProcess,
        _timedRun = timedRun ?? (run != null ? ((e, a, t) => run(e, a)) : ((e, a, t) => runProcess(e, a, timeout: t)));

  /// How long a `post` of [steps] may take: 20 s, plus 25 ms per key event (the helper
  /// waits 6 ms after each), plus its pauses.
  static Duration postTimeout(List<KeyStep> steps, {int chunk = 20}) {
    var ms = 0;
    for (final s in steps) {
      ms += switch (s) {
        TextStep() => s.events(chunk) * 25,
        KeyPress() => 25,
        Pause(:final ms) => ms,
        _ => 0,
      };
    }
    return Duration(milliseconds: 20000 + ms);
  }

  /// The helper's file name carries a hash of its source, so a changed source is rebuilt.
  static String get fileName => 'perch-mac-helper-${_hash(helperSource)}';

  static String _hash(String s) {
    var h = 0x811c9dc5;
    for (final c in utf8.encode(s)) {
      h = ((h ^ c) * 0x01000193) & 0xffffffff;
    }
    return h.toRadixString(16).padLeft(8, '0');
  }

  /// The compiled helper, building it when missing; null when it cannot be built.
  Future<String?> path() async {
    final known = _path;
    if (known != null && File(known).existsSync()) return known;
    for (final d in prebuiltDirs) {
      final shipped = File('$d${Platform.pathSeparator}$fileName');
      if (shipped.existsSync()) return _path = shipped.path;
    }
    final dir = Directory(binDir)..createSync(recursive: true);
    final exe = '${dir.path}/$fileName';
    if (!File(exe).existsSync()) {
      final src = File('${dir.path}/perch_mac_helper.swift')..writeAsStringSync(helperSource);
      try {
        final r = await _run('/usr/bin/swiftc', ['-O', src.path, '-o', exe]);
        if (r.exitCode != 0 || !File(exe).existsSync()) return null;
      } catch (_) {
        return null;
      }
    }
    return _path = exe;
  }

  Future<RunResult?> _call(List<String> args, {Duration timeout = const Duration(seconds: 20)}) async {
    final exe = await path();
    if (exe == null) return null;
    try {
      return await _timedRun(exe, args, timeout);
    } catch (_) {
      return null;
    }
  }

  /// Whether the host may post keys and read other apps' windows.
  Future<bool> trusted() async => (await _call(['trusted']))?.stdout.trim() == 'yes';

  /// Posts [steps] to app [pid]; true when the helper says ok.
  Future<bool> post(int pid, List<KeyStep> steps) async => await postSteps(pid, steps) == PostResult.ok;

  /// Posts [steps] to app [pid], text in chunks of [textChunk], within a time limit that
  /// grows with the text ([postTimeout]); says how far it got.
  Future<PostResult> postSteps(int pid, List<KeyStep> steps) async {
    if (steps.isEmpty) return PostResult.ok;
    final all = [ChunkStep(textChunk), ...steps];
    final r = await _call(['post', '$pid', ...all.map((s) => s.arg)], timeout: postTimeout(steps, chunk: textChunk));
    return parsePost(r);
  }

  /// The helper's answer to `post`: `ok`, or `error <why> posted=<events>` (after a
  /// `posting` line once keys went out); killed at its time limit: partial only when it had
  /// said `posting`.
  static PostResult parsePost(RunResult? r) {
    if (r == null) return PostResult.none;
    final lines = _outLines(r.stdout);
    final out = lines.isEmpty ? '' : lines.last;
    if (r.exitCode == 0 && out == 'ok') return PostResult.ok;
    if (_timedOut(lines)) return lines.contains(helperPostingLine) ? PostResult.partial : PostResult.none;
    final posted = RegExp(r'posted=(\d+)').firstMatch(out);
    return posted != null && int.parse(posted[1]!) > 0 ? PostResult.partial : PostResult.none;
  }

  /// The app's windows, front first; null when they cannot be read.
  Future<List<AxWindow>?> windows(int pid) async {
    final r = await _call(['windows', '$pid']);
    if (r == null || r.exitCode != 0) return null;
    return parseWindows(r.stdout);
  }

  static List<AxWindow>? parseWindows(String out) {
    try {
      final j = jsonDecode(out.trim());
      if (j is! List) return null;
      return [
        for (final w in j)
          if (w is Map) AxWindow('${w['title'] ?? ''}', '${w['text'] ?? ''}')
      ];
    } catch (_) {
      return null;
    }
  }

  /// The app's window titles, front first; null when they cannot be read.
  Future<List<String>?> titles(int pid) async {
    final r = await _call(['titles', '$pid']);
    if (r == null || r.exitCode != 0) return null;
    try {
      final j = jsonDecode(r.stdout.trim());
      return j is List ? [for (final t in j) '$t'] : null;
    } catch (_) {
      return null;
    }
  }

  /// Sets terminal [tty]'s title to [marker] and returns which of app [pid]'s windows
  /// (front first) then shows it (null: none) and the titles just before; null when the
  /// helper cannot run. Writing and watching in one process beats a busy session's spinner.
  Future<({int? index, List<String> before})?> mark(int pid, String tty, String marker) async {
    final r = await _call(['mark', '$pid', tty, marker]);
    if (r == null || r.exitCode != 0) return null;
    try {
      final j = jsonDecode(r.stdout.trim()) as Map<String, dynamic>;
      final i = (j['index'] as num).toInt();
      return (index: i < 0 ? null : i, before: [for (final t in j['before'] as List) '$t']);
    } catch (_) {
      return null;
    }
  }

  /// Checks and posts in one helper run ([MacSend]): nothing can change between the
  /// checks and the keys (CLAUDE.md: raise, read the titles again, post only if first).
  Future<MacSendResult> send(int pid, MacSend spec) async {
    final r = await _call(['send', '$pid', base64Encode(utf8.encode(jsonEncode(spec.toJson(warpTextChunk))))],
        timeout: postTimeout([...spec.switchKeys, ...spec.steps], chunk: warpTextChunk) +
            Duration(milliseconds: spec.settleMs + 2000));
    return parseSend(r);
  }

  /// The helper's answer to `send` (its last line); killed at its time limit, one key counts
  /// as posted only when it had said `posting` (the marker watch or the proof read can take
  /// the time before any key).
  static MacSendResult parseSend(RunResult? r) {
    if (r == null) return (outcome: MacSendOutcome.failed, posted: 0);
    final lines = _outLines(r.stdout);
    if (_timedOut(lines)) return (outcome: MacSendOutcome.failed, posted: lines.contains(helperPostingLine) ? 1 : 0);
    try {
      final j = jsonDecode(lines.isEmpty ? '' : lines.last) as Map<String, dynamic>;
      final posted = (j['posted'] as num?)?.toInt() ?? 0;
      final outcome = switch (j['result']) {
        'ok' => MacSendOutcome.ok,
        'owner-active' => MacSendOutcome.ownerActive,
        'not-found' || 'not-front' => MacSendOutcome.notFront,
        'no-proof' => MacSendOutcome.noProof,
        _ => MacSendOutcome.failed,
      };
      return (outcome: outcome, posted: posted);
    } catch (_) {
      final posted = RegExp(r'posted=(\d+)').firstMatch(r.stdout);
      return (outcome: MacSendOutcome.failed, posted: posted == null ? 0 : int.parse(posted[1]!));
    }
  }

  /// Raises window [index] (front first) to the front of its app, without activating the app.
  Future<bool> raise(int pid, int index) async {
    final r = await _call(['raise', '$pid', '$index']);
    return r != null && r.exitCode == 0 && r.stdout.trim() == 'ok';
  }
}

/// The helper's Swift source.
const helperSource = r'''
// Perch's macOS helper (written and compiled by the Perch host).
//   trusted                 yes or no: may this process use Accessibility
//   post <pid> <step>...    t:<base64 UTF-8> types text, k:<code>[:<flags>] presses a key,
//                           d:<ms> waits, c:<n> sends up to n UTF-16 units of text per key
//                           event from then on (control characters one each); prints ok,
//                           or error <why> posted=<key events posted before it>; any
//                           command prints the line "posting" (flushed) before its first key
//   windows <pid>           JSON array, front window first: {"title", "text"}
//   titles <pid>            JSON array of the window titles, front first
//   mark <pid> <tty> <title>  sets that terminal's title (OSC 0) and watches the window
//                           titles for it for up to 0.5 s; prints {"index", "before"}
//                           (index -1: not shown in front in any window)
//   raise <pid> <index>     raises that window within its app; prints ok
//   send <pid> <base64 JSON>  in one run: {"since": ms} refuses when there was keyboard or
//                           mouse input after that moment (before any key of this run);
//                           {"tty", "marker"} writes the marker title, raises the window
//                           showing it and requires it in front; {"switch": [steps],
//                           "settle": ms} posts those keys (Cmd-n) and waits; {"proof":
//                           [text]} requires the front window's text (letters and digits)
//                           to contain one of them; then {"steps": [...]} as post. Prints
//                           {"result": ok|owner-active|not-found|not-front|no-proof,
//                           "posted": <key events>}; a marker title is put back as it was
import ApplicationServices
import CoreGraphics
import Foundation

var posted = 0
func fail(_ why: String) -> Never { print("error \(why) posted=\(posted)"); exit(1) }
let a = CommandLine.arguments
guard a.count >= 2 else { fail("usage") }
if a[1] == "trusted" { print(AXIsProcessTrusted() ? "yes" : "no"); exit(0) }
guard a.count >= 3, let p = Int32(a[2]) else { fail("usage") }
if !AXIsProcessTrusted() { fail("not-trusted") }
let pid = pid_t(p)

func post(_ key: CGKeyCode, _ flags: UInt64, _ text: [UInt16]?) {
  // Before the first key: a run killed at its time limit then tells whether keys went out.
  if posted == 0 { print("posting"); fflush(stdout) }
  for down in [true, false] {
    guard let e = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down) else { fail("event") }
    e.flags = CGEventFlags(rawValue: flags)
    if var t = text { e.keyboardSetUnicodeString(stringLength: t.count, unicodeString: &t) }
    e.postToPid(pid)
  }
  posted += 1
  usleep(6000)
}

var chunk = 1
func postText(_ s: String) {
  var buf: [UInt16] = []
  func flush() { if !buf.isEmpty { post(0, 0, buf); buf = [] } }
  for ch in s {
    let units = Array(String(ch).utf16)
    let control = ch.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f }
    if control || chunk <= 1 { flush(); post(0, 0, units); continue }
    if buf.count + units.count > chunk { flush() }
    buf += units
  }
  flush()
}

func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
  var v: AnyObject?
  return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}

func windows() -> [AXUIElement] {
  let app = AXUIElementCreateApplication(pid)
  return (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []
}

func textOf(_ e: AXUIElement, _ depth: Int) -> String? {
  if (attr(e, kAXRoleAttribute) as? String) == (kAXTextAreaRole as String) { return attr(e, kAXValueAttribute) as? String }
  if depth > 4 { return nil }
  for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
    if let t = textOf(c, depth + 1) { return t }
  }
  return nil
}

func titlesNow() -> [String] { windows().map { (attr($0, kAXTitleAttribute) as? String) ?? "" } }

// OSC 0 to the session's terminal: Warp shows it as the tab's title.
func writeTitle(_ tty: String, _ title: String) {
  guard let h = FileHandle(forWritingAtPath: tty) else { return }
  h.write(Data("\u{1b}]0;\(title)\u{1b}\\".utf8))
  try? h.close()
}

// The window showing [marker] as its title, watched for up to tries x 20 ms; -1: none.
func watch(_ marker: String, _ tries: Int) -> Int {
  for _ in 0..<tries {
    if let i = titlesNow().firstIndex(of: marker) { return i }
    usleep(20000)
  }
  return -1
}

// When the last keyboard or mouse input happened, in ms since the epoch.
func lastInputMs() -> Double {
  let any = CGEventType(rawValue: ~UInt32(0)) ?? .null
  let secs = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: any)
  return (Date().timeIntervalSince1970 - secs) * 1000
}

// Letters and digits only, lower case: text as the terminal draws it (wrapped, markdown
// rendered) still contains a message's words.
func alnum(_ s: String) -> String {
  var out = String.UnicodeScalarView()
  for u in s.lowercased().unicodeScalars where CharacterSet.alphanumerics.contains(u) { out.append(u) }
  return String(out)
}

func json(_ o: Any) -> String { String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)! }

func runStep(_ step: String) {
  let body = String(step.dropFirst(2))
  if step.hasPrefix("t:") {
    guard let d = Data(base64Encoded: body), let s = String(data: d, encoding: .utf8) else { fail("text") }
    postText(s)
  } else if step.hasPrefix("c:") {
    chunk = max(1, min(20, Int(body) ?? 1))
  } else if step.hasPrefix("k:") {
    let parts = body.split(separator: ":")
    guard let k = UInt16(parts[0]) else { fail("key") }
    post(CGKeyCode(k), parts.count > 1 ? UInt64(parts[1]) ?? 0 : 0, nil)
  } else if step.hasPrefix("d:") {
    usleep(useconds_t((Int(body) ?? 0) * 1000))
  } else { fail("step") }
}

switch a[1] {
case "post":
  for step in a.dropFirst(3) { runStep(step) }
  print("ok")
case "send":
  // Checks and posts in one run, so nothing can change in between: the owner's input
  // (since), the session's tab in front (marker), switch keys, the front tab's text
  // (proof), then the steps.
  guard a.count >= 4, let d = Data(base64Encoded: a[3]),
    let spec = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { fail("usage") }
  var restore: (String, String)? = nil
  func done(_ r: String) -> Never {
    if let (t, title) = restore { writeTitle(t, title) }
    print(json(["result": r, "posted": posted] as [String: Any]))
    exit(0)
  }
  if let since = spec["since"] as? Double, lastInputMs() > since { done("owner-active") }
  if let tty = spec["tty"] as? String, let marker = spec["marker"] as? String {
    let before = titlesNow()
    writeTitle(tty, marker)
    var i = watch(marker, 25)
    if i < 0 { writeTitle(tty, ""); done("not-found") }
    restore = (tty, i < before.count && !before[i].hasPrefix("Perch ") ? before[i] : "")
    if i > 0 {
      let ws = windows()
      guard i < ws.count, AXUIElementPerformAction(ws[i], kAXRaiseAction as CFString) == .success else { done("not-found") }
      usleep(50000)
      writeTitle(tty, marker)
      i = watch(marker, 15)
      if i != 0 { done("not-front") }
    }
  }
  for s in (spec["switch"] as? [String]) ?? [] { runStep(s) }
  if let settle = spec["settle"] as? Int, settle > 0 { usleep(useconds_t(settle * 1000)) }
  if let proofs = spec["proof"] as? [String], !proofs.isEmpty {
    let ws = windows()
    let text = ws.isEmpty ? "" : (textOf(ws[0], 0) ?? "")
    let flat = alnum(text)
    if !proofs.contains(where: { !$0.isEmpty && flat.contains($0) }) { done("no-proof") }
  }
  for s in (spec["steps"] as? [String]) ?? [] { runStep(s) }
  done("ok")
case "windows":
  var out: [[String: String]] = []
  for w in windows() {
    var text = textOf(w, 0) ?? ""
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
    if lines.count > 400 { text = lines.suffix(400).joined(separator: "\n") }
    out.append(["title": (attr(w, kAXTitleAttribute) as? String) ?? "", "text": text])
  }
  print(json(out))
case "titles":
  print(json(titlesNow()))
case "mark":
  guard a.count >= 5, FileManager.default.isWritableFile(atPath: a[3]) else { fail("usage") }
  let marker = a[4]
  let before = titlesNow()
  writeTitle(a[3], marker)
  let index = watch(marker, 25)
  // A marker no window showed would stay the tab's title: clear it (Warp then shows its own).
  if index < 0 { writeTitle(a[3], "") }
  print(json(["index": index, "before": before] as [String: Any]))
case "raise":
  guard a.count >= 4, let i = Int(a[3]) else { fail("usage") }
  let ws = windows()
  guard i >= 0 && i < ws.count else { fail("no-window") }
  if AXUIElementPerformAction(ws[i], kAXRaiseAction as CFString) != .success { fail("raise") }
  print("ok")
default:
  fail("usage")
}
''';
