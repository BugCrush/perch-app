import 'dart:async';
import 'dart:io';

import 'package:perch_host/src/claude_session.dart';
import 'package:perch_host/src/console_typer.dart';
import 'package:perch_host/src/external_sessions.dart';
import 'package:perch_host/src/stream_parser.dart';
import 'package:perch_protocol/perch_protocol.dart';

/// A launcher that runs the scripted stand-in for `claude`.
ClaudeLauncher fakeLauncher({Map<String, String>? env}) => ClaudeLauncher(
      Platform.resolvedExecutable,
      [
        'run',
        '${Directory.current.path}${Platform.pathSeparator}test${Platform.pathSeparator}fixtures'
            '${Platform.pathSeparator}fake_claude.dart'
      ],
      env,
    );

List<ConversationEvent> collectEvents(ClaudeSession s) {
  final out = <ConversationEvent>[];
  s.lines.listen((l) {
    if (l is ParsedEvents) out.addAll(l.events);
  });
  return out;
}

Future<void> waitUntil(FutureOr<bool> Function() cond, {Duration timeout = const Duration(seconds: 30)}) async {
  final end = DateTime.now().add(timeout);
  while (!await cond()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('condition not met within $timeout');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

Future<void> waitForState(ClaudeSession s, SessionState want, {Duration timeout = const Duration(seconds: 30)}) async {
  try {
    await waitUntil(() => s.state == want, timeout: timeout);
  } on TimeoutException {
    throw TimeoutException('state is ${s.state} (reason ${s.reason}), wanted $want');
  }
}

/// A TerminalConsole that records what it was asked to do and shows scripted screens.
class FakeConsoleTyper implements TerminalConsole, MessageTyper, DraftReader, ProcessMemory {
  @override
  bool supported;

  /// Pids whose process the session manager told it to forget (a new session listed).
  final List<int> forgotten = [];

  @override
  void forgetProcess(int pid) => forgotten.add(pid);
  bool result;

  /// `type` calls (text submitted with Enter).
  final List<({int pid, String text})> calls = [];

  /// Every action in order: `type:<text>`, `keys:<keys>`, `enter`, `screen`.
  final List<String> actions = [];

  /// What [screen] returns; null means the screen cannot be read.
  String? currentScreen;

  /// Called after each key press / typing so a test can change the screen in response.
  void Function(String action)? onAction;

  FakeConsoleTyper({this.supported = true, this.result = true, this.currentScreen});

  void _did(String a) {
    actions.add(a);
    onAction?.call(a);
  }

  /// How long each `type` takes; when set, `typed:<text>` is recorded once it is done.
  Duration? typeDelay;

  @override
  Future<bool> type(int pid, String text) async {
    calls.add((pid: pid, text: text));
    _did('type:$text');
    final d = typeDelay;
    if (d != null) {
      await Future<void>.delayed(d);
      actions.add('typed:$text');
    }
    return result;
  }

  /// What [typeMessage] reports; null: sent when [type] succeeds, else not typed.
  TypeOutcome? outcome;

  /// What [hasDraft] says (null: this console cannot tell).
  bool? draft;

  @override
  Future<bool?> hasDraft(int pid) async => draft;

  @override
  Future<TypeOutcome> typeMessage(int pid, String text) async {
    final ok = await type(pid, text);
    return outcome ?? (ok ? TypeOutcome.sent : TypeOutcome.notTyped);
  }

  @override
  Future<bool> keys(int pid, String keys) async {
    _did('keys:$keys');
    return result;
  }

  @override
  Future<bool> pressEnter(int pid) async {
    _did('enter');
    return result;
  }

  /// Screen reads so far.
  int screenCalls = 0;

  /// Called with the read's number before the screen is returned (a test can hold a read
  /// there, as a slow terminal); the screen returned is the one shown when it was asked.
  Future<void> Function(int call)? onScreen;

  @override
  Future<String?> screen(int pid) async {
    actions.add('screen');
    final shown = currentScreen;
    final n = ++screenCalls;
    final hold = onScreen;
    if (hold != null) await hold(n);
    return shown;
  }

  /// Called when a session's tab is brought forward (a Warp tab can be read only in front).
  void Function()? onBringForward;

  @override
  Future<bool> bringForward(int pid) async {
    onBringForward?.call();
    return supported;
  }

  /// Whether [canOperate] says yes; null: whenever [supported].
  bool? operable;

  /// Called with the call's number before [canOperate] answers (a test can hold one there,
  /// as a slow look for the session's terminal).
  Future<void> Function(int call)? onCanOperate;
  int _canOperateCalls = 0;

  @override
  Future<bool> canOperate(int pid) async {
    final n = ++_canOperateCalls;
    final hold = onCanOperate;
    if (hold != null) await hold(n);
    return operable ?? supported;
  }

  /// Actions other than reading the screen.
  List<String> get presses => [for (final a in actions) if (a != 'screen') a];
}

typedef FakeTerminalConsole = FakeConsoleTyper;

/// An ExternalSessions whose entries and kills are controlled by the test.
class FakeExternalSessions extends ExternalSessions {
  FakeExternalSessions() : super(const ClaudeLauncher('unused-claude'));

  List<ExternalEntry> entries = [];
  final List<int> kills = [];

  /// When true, killing a pid removes its entry (the process is gone).
  bool killRemoves = true;

  ExternalEntry entry({
    int? pid,
    String? sessionId,
    required String cwd,
    String kind = 'interactive',
    String? status = 'idle',
    String? state,
    String? waitingFor,
    String? name,
  }) =>
      ExternalSessions.entryFromJson({
        'pid': ?pid,
        'sessionId': ?sessionId,
        'cwd': cwd,
        'kind': kind,
        'startedAt': 1794410986545,
        if (kind == 'interactive') 'status': ?status,
        'state': ?state,
        'waitingFor': ?waitingFor,
        'name': ?name,
      })!;

  /// How many times the listing was asked for.
  int listCalls = 0;

  /// When true, `claude agents --json` fails (a non-zero exit, a timeout).
  bool failing = false;

  /// Called with the call's number after the entries were taken and before they are
  /// returned (a test can hold a listing there, as a slow `claude agents --json`).
  Future<void> Function(int call)? onList;

  @override
  Future<List<ExternalEntry>?> tryListEntries() async {
    final call = ++listCalls;
    final snapshot = List.of(entries);
    final fails = failing;
    final hold = onList;
    if (hold != null) await hold(call);
    return fails ? null : snapshot;
  }

  @override
  Future<void> killPid(int pid) async {
    kills.add(pid);
    if (killRemoves) entries.removeWhere((e) => e.pid == pid);
  }

  @override
  Future<bool> pidAlive(int pid) async => entries.any((e) => e.pid == pid);

  /// Pids that run under a process the host started (a `.cmd` shim's claude.exe).
  final Set<int> ownChildren = {};

  @override
  Future<bool> descendsFrom(int pid, int ancestor) async => ownChildren.contains(pid);
}
