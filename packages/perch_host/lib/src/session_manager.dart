// Registry of sessions: Perch-run ones (child processes) and outside ones (terminal or
// background sessions listed by `claude agents --json`, watched through their transcript).
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:perch_protocol/perch_protocol.dart';

import 'claude_session.dart';
import 'compatibility.dart';
import 'console_typer.dart';
import 'dialog_screen.dart';
import 'external_sessions.dart';
import 'host_accounts.dart';
import 'hooks.dart' show perchHookEvents, perchHookHold;
import 'inbox.dart';
import 'limit_tracker.dart';
import 'mac_helper.dart' show proofText;
import 'push_notifier.dart' show PushSource;
import 'self_test.dart' show isSelfTestEntry, isSelfTestHook;
import 'session_search.dart';
import 'stream_parser.dart';
import 'terminal_prompts.dart';
import 'terminal_window.dart';
import 'transcript.dart';
import 'transcript_tailer.dart';
import 'typing_lock.dart';
import 'usage_limits.dart';

const int maxEventsPerSession = 5000;

/// Events sent on a first subscribe, and per `loadEarlier`.
const int historyPageSize = 300;

/// Why a session started from the phone shows nothing yet: its first instruction waits for
/// Claude Code's input box.
const pendingBoxReason = 'Waiting for Claude Code to show its input box: the first instruction is typed then.';

const takeOverNotice = 'Continued on phone. To take it back, run claude --resume in the terminal.';
const handBackNotice = 'Continued in the terminal.';

/// How long after a hand-back a `SessionEnd` hook is taken for the host's own copy's.
const handBackEndGrace = Duration(seconds: 15);
const trustReason = 'Trust this folder on the machine to continue';

class NoSuchSession implements Exception {
  final String id;
  NoSuchSession([this.id = '']);
  @override
  String toString() => 'No such session: $id';
}

class ReadOnlySession implements Exception {
  @override
  String toString() => 'This session cannot be controlled from Perch';
}

/// The terminal session is working; taking it over needs `force`.
class SessionBusy implements Exception {
  @override
  String toString() => 'Claude is still working in the terminal';
}

/// A message could not be typed into a terminal session (no live process, typing not
/// supported on this machine, or the typing helper failed). The app may offer a take-over.
class CannotType implements Exception {
  final String message;
  CannotType(this.message);
  @override
  String toString() => message;
}

/// A phone message was not typed: the terminal shows one of Claude Code's dialogs.
class TerminalShowsDialog implements Exception {
  final String message;
  TerminalShowsDialog(this.message);
  @override
  String toString() => message;
}

/// A phone message reached the terminal's input box but was not submitted: it waits there
/// (sending it again would type it twice), and no take-over is offered.
class TypedNotSent implements Exception {
  final String message;
  TypedNotSent(this.message);
  @override
  String toString() => message;
}

/// The error for a message that was not [TypeOutcome.sent] ([what]: "Your message").
Exception typingError(TypeOutcome outcome, {String what = 'Your message'}) => switch (outcome) {
      TypeOutcome.sent || TypeOutcome.notTyped => CannotType('Could not type into the terminal session.'),
      TypeOutcome.partial => TypedNotSent('$what may be partly typed into the terminal on this machine, but it was not '
          'sent. Check the terminal there before sending it again.'),
      TypeOutcome.typedNotSent => TypedNotSent('$what was typed into the terminal on this machine but not sent: Perch '
          'could not press Enter. Press Enter there to send it (sending it again would type it twice).'),
      TypeOutcome.dialog => TypedNotSent('$what was typed into the terminal on this machine but not sent: Claude Code '
          'asked something there just then. Answer it at the terminal; your text waits in the input box.'),
      TypeOutcome.draft => TypedNotSent('$what was added after text already waiting in the input box of the terminal on '
          'this machine (typed there and not sent), so Perch did not press Enter. Finish or clear it there.'),
    };

/// Nothing was typed: the session's input box holds text typed at the terminal and not
/// sent yet (Perch would send it along). The phone keeps its message.
class OwnerTyping extends TerminalShowsDialog {
  OwnerTyping()
      : super('Someone is typing in this session\'s terminal on this machine (its input box is not empty): '
            'Perch did not type your message. Send it again once that is sent or cleared.');
}

class TakeoverFailed implements Exception {
  final String message;
  TakeoverFailed(this.message);
  @override
  String toString() => message;
}

/// Claude Code's settings.json changed while Perch was putting the default model back.
class _ChangedMeanwhile implements Exception {
  const _ChangedMeanwhile();
}

/// A `PermissionRequest` hook of a terminal Perch cannot type into, waiting for the
/// phone's answer to the card for [tool] with [input].
class _HookWaiter {
  final String tool;
  final Map<String, dynamic> input;
  final Object? suggestions;
  final done = Completer<Map<String, dynamic>?>();
  _HookWaiter(this.tool, this.input, this.suggestions);

  void finish(Map<String, dynamic>? decision) {
    if (!done.isCompleted) done.complete(decision);
  }
}

/// Events, prompts and state of one session with a conversation buffer.
class _Session {
  final String id;
  String name;
  String cwd;
  String? model;
  final int startedAtMs;
  SessionOrigin origin;

  /// Running child process (origin perch).
  ClaudeSession? claude;
  final List<StreamSubscription<dynamic>> claudeSubs = [];

  /// Outside session data (origin external), and the Claude session id for both kinds.
  ExternalEntry? entry;
  String? claudeId;
  TranscriptTailer? tailer;
  StreamSubscription<TranscriptLine>? tailerSub;
  String? title;

  /// The Claude Code version its transcript says it runs (the latest line's `version`).
  String? transcriptVersion;

  /// The name the owner gave the session in Claude Code (`-n`, `/rename`, Perch's Rename):
  /// wins over every other name.
  String? customTitle;

  /// When the owner last sent the session a message (its transcript, or Perch sending to
  /// a session it runs).
  int? lastPromptAtMs;
  bool takenOver = false;

  /// The account Perch started (or resumed) it on; null: not started by Perch.
  String? accountId;

  /// The name given when Perch started it (`-n`); wins over Claude's titles.
  String? fixedName;

  /// Started from the phone and stopped at the "trust this folder" dialog; the first
  /// instruction is typed once the folder is trusted.
  bool trustPending = false;
  String? pendingInstruction;

  /// Since when the first instruction waits for Claude Code's input box (not for Trust),
  /// and whether the phone was told it still waits.
  DateTime? pendingSince;
  bool pendingNoticed = false;

  /// Tries of the first instruction that reached nothing ([TypeOutcome.notTyped]).
  int pendingTries = 0;

  /// The card for what a terminal session is waiting on, if any.
  PromptRequest? terminalPrompt;
  final Set<String> answeredTerminalPrompts = {};

  /// The tool use the open card stands for (its result closes the card), when known.
  String? promptToolUseId;

  /// When a hook opened the card: it then stays until a hook or the transcript closes it
  /// (or the session stops waiting for longer than the grace period).
  DateTime? hookPromptAt;

  /// The state a hook reported, and when; it wins over the listing for a short while.
  SessionState? hookState;
  String? hookReason;
  DateTime? hookStateAt;
  bool hookEnded = false;

  /// The listings started (SessionManager's count) when this session was last watched as
  /// an outside session: a listing that started before that cannot say it is gone.
  int watchedAt = 0;

  /// When the owner resumed this taken-over session in a terminal: the host's own copy,
  /// stopped then, still sends a `SessionEnd` with the same session id.
  DateTime? handedBackAt;

  /// The host's own copy as Claude Code lists it when it runs under a `.cmd` shim: the
  /// claude.exe ([child]) under the process the host started ([parent]).
  ({int parent, int child})? copyChild;

  /// Bumped whenever a hook closes the card (a slower hook in flight must not reopen it).
  int closeSeq = 0;

  /// Waiting `PermissionRequest` hooks (terminals Perch cannot type into).
  final List<_HookWaiter> hookWaiters = [];

  /// When the phone pressed Stop for a terminal Perch cannot press Esc in: the next stop
  /// check (before or after a tool) ends the turn.
  DateTime? stopRequestedAt;

  /// Subagents a `SubagentStart` hook reported and no `SubagentStop` ended yet (agent id ->
  /// agent type).
  final Map<String, String> hookAgents = {};

  /// The state Claude Code listed last (a turn that ended is checked for a usage limit on
  /// screen when no hook said so).
  SessionState? lastListedState;

  /// Transcript lines of known types Perch could not read.
  int malformedLines = 0;
  bool answering = false;
  Future<void>? refreshing;

  final List<ConversationEvent> buffer = [];
  int seq = 0;

  /// True while the transcript already on disk is being read in: those events are history,
  /// served by `history()`, not live updates to push to every client.
  bool readingBacklog = false;
  final Set<String> knownPrompts = {};

  _Session({
    required this.id,
    required this.name,
    required this.cwd,
    this.model,
    required this.startedAtMs,
    required this.origin,
  });
}

class SessionManager implements PushSource {
  final ClaudeLauncher launcher;
  final ExternalSessions external;
  /// Types into terminal sessions. Defaults to none; the host entry point passes the real one.
  final TerminalConsole typer;

  /// Delivers messages to terminal sessions no [typer] adapter can operate, through
  /// Claude Code's session inbox. Null: none (such sends raise [CannotType]).
  final ClaudeInbox? inbox;
  final String? _configDir;

  /// Opens a visible terminal window for a new session (Windows).
  final TerminalWindowOpener _openWindow;

  /// How long a new terminal session may take to appear in `claude agents --json`, and how
  /// often to look.
  final Duration terminalStartTimeout;
  final Duration terminalPoll;

  /// How often, and how long, to re-read a terminal's screen while answering a card.
  final Duration answerPoll;
  final Duration answerTimeout;

  /// How long what a hook said wins over `claude agents --json`, which may lag behind.
  final Duration hookGrace;

  /// How long an answer waits for the `PermissionRequest` hook of a terminal Perch cannot
  /// type into, when the card opened before it arrived.
  final Duration hookArrival;

  /// Raised to `drifted` when Claude Code shows or sends something Perch cannot read.
  final CompatibilityTracker compatibility;

  /// The accounts sessions can start on (null: every session uses the machine's login).
  final HostAccounts? accounts;

  SessionManager({
    required this.launcher,
    ExternalSessions? external,
    TerminalConsole? typer,
    this.inbox,
    this.accounts,
    String? claudeConfigDir,
    TerminalWindowOpener? openWindow,
    this.terminalStartTimeout = const Duration(seconds: 45),
    this.terminalPoll = const Duration(seconds: 1),
    this.answerPoll = const Duration(milliseconds: 300),
    this.answerTimeout = const Duration(seconds: 6),
    this.hookGrace = const Duration(seconds: 10),
    this.hookArrival = const Duration(seconds: 2),
    CompatibilityTracker? compatibility,
    LimitStore? limitStore,
    UsageLimitTracker Function(LimitSessions sessions)? limitTracker,
    this.searchIndexDir,
  })  : compatibility = compatibility ?? CompatibilityTracker(),
        external = external ?? ExternalSessions(launcher),
        typer = typer ?? UnsupportedTerminalConsole(),
        _configDir = claudeConfigDir,
        _openWindow = openWindow ?? openTerminalWindow {
    final t = this.typer;
    if (t is ProvableConsole) (t as ProvableConsole).recentText = _recentWords;
    final adapter = _LimitAdapter(this);
    limits = limitTracker?.call(adapter) ?? UsageLimitTracker(sessions: adapter, store: limitStore);
    limits.hits.listen((sid) {
      if (!_disposed) _usageLimits.add(sid);
    });
    limits.changes.listen(_limitChanged);
    _pausedIds = {for (final x in limits.current?.sessions ?? const <LimitedSession>[]) x.id};
    limits.start();
  }

  /// The machine's usage limit (one per machine: every session shares the account).
  late final UsageLimitTracker limits;

  /// What this machine is called (the usage-limit messages name it).
  String machineName = Platform.localHostname;

  Set<String> _pausedIds = {};

  /// The limit changed: sessions it paused or let go show their new state.
  void _limitChanged(UsageLimit? l) {
    if (_disposed) return;
    final now = {for (final x in l?.sessions ?? const <LimitedSession>[]) x.id};
    for (final id in {..._pausedIds, ...now}) {
      final s = _sessions[id];
      if (s != null) {
        _sessionUpdates.add(_summary(s));
      } else if (_externals[id] case final e?) {
        _sessionUpdates.add(_titled(e));
      }
    }
    _pausedIds = now;
  }

  /// A session paused by the usage limit (and not busy with anything else) is blocked,
  /// with the limit's words.
  SessionSummary _limited(SessionSummary s) {
    final reason = limits.pausedReason(s.id);
    if (reason == null || !s.live) return s;
    if (s.state != SessionState.idle && s.state != SessionState.blocked) return s;
    return s.copyWith(state: SessionState.blocked, reason: reason);
  }

  final _sessionUpdates = StreamController<SessionSummary>.broadcast();
  final _events = StreamController<({String sessionId, ConversationEvent event})>.broadcast();
  final _promptsOpened = StreamController<({String sessionId, PromptRequest prompt})>.broadcast();
  final _promptsClosed = StreamController<({String sessionId, String promptId})>.broadcast();
  final _usageUpdates = StreamController<UsageSnapshot>.broadcast();
  final _usageLimits = StreamController<String>.broadcast();

  /// Sessions with a buffer: Perch-run, taken over, and watched outside sessions.
  final Map<String, _Session> _sessions = {};

  /// Outside sessions from the last listing that are not in [_sessions].
  Map<String, ExternalEntry> _externals = {};
  final Map<String, Future<SessionSummary>> _takeovers = {};
  UsageSnapshot? _usage;
  bool _disposed = false;

  @override
  Stream<SessionSummary> get sessionUpdates => _sessionUpdates.stream;
  Stream<({String sessionId, ConversationEvent event})> get events => _events.stream;
  @override
  Stream<({String sessionId, PromptRequest prompt})> get promptsOpened => _promptsOpened.stream;
  @override
  Stream<({String sessionId, String promptId})> get promptsClosed => _promptsClosed.stream;
  Stream<UsageSnapshot> get usageUpdates => _usageUpdates.stream;

  /// Session ids, as a session hits a usage limit (Claude Code's quota notification, or a
  /// Perch-run session's usage window turning `rejected`).
  @override
  Stream<String> get usageLimits => _usageLimits.stream;
  UsageSnapshot? get usage => _usage;

  /// The session's summary now (an ended one's as it ended), or null when it is not known.
  @override
  SessionSummary? summaryOf(String sessionId) {
    final s = _sessions[sessionId];
    if (s != null) return _summary(s);
    final e = _externals[sessionId];
    if (e != null) return _titled(e);
    return _ended[sessionId]?.summary;
  }

  /// Listings started so far (`claude agents --json`, see [list]).
  int _listingsStarted = 0;

  /// The number (in [_listingsStarted]) of the latest listing that started later than any
  /// other finished one and did not fail.
  int _lastGoodListing = 0;

  /// A mark for [listedSince]: the listings started so far.
  int get listingMark => _listingsStarted;

  /// Whether a listing that started after [mark] has finished without failing: a session
  /// [summaryOf] still does not know then is gone for good (ended unseen, replaced by a new
  /// id after `/clear` or a move to another account, from before the host started).
  bool listedSince(int mark) => _lastGoodListing > mark;

  /// Whether Perch has keys for a terminal (an adapter), by process id; else it reaches it
  /// through the inbox. Learnt when a limit hits (macOS asks the console).
  final Map<int, bool> _operable = {};
  final Map<int, DateTime> _operableAt = {};

  /// How long an answer of [TerminalConsole.canOperate] is remembered.
  Duration operableFor = const Duration(minutes: 1);

  /// [TerminalConsole.canOperate], remembered for [operableFor] (a terminal not found once,
  /// or the Accessibility permission turned on later, is asked again).
  Future<bool> canOperateCached(int pid) async {
    final at = _operableAt[pid];
    final known = _operable[pid];
    if (known != null && at != null && DateTime.now().difference(at) < operableFor) return known;
    final now = await typer.canOperate(pid);
    _operable[pid] = now;
    _operableAt[pid] = DateTime.now();
    return now;
  }

  final TypingLocks _typing = TypingLocks();

  /// After how long a first instruction still waiting for the input box is reported.
  Duration pendingNotice = const Duration(minutes: 2);

  /// After how long a first instruction still waiting for the input box is given up (the
  /// phone is told, with its text): it no longer holds back a release update.
  Duration pendingGiveUp = const Duration(minutes: 10);

  /// How many times a first instruction that reached nothing ([TypeOutcome.notTyped]) is
  /// tried before it is given up.
  int maxPendingTries = 5;

  /// Short pieces of the latest messages of the session whose `claude` has process id
  /// [pid] (letters and digits only): what proves a Warp tab found by its folder really
  /// shows this session. The start of the owner's last message (Claude Code echoes it as
  /// typed) and the end of Claude's last line.
  List<String> _recentWords(int pid) {
    _Session? s;
    for (final x in _sessions.values) {
      if (x.entry?.pid == pid) s = x;
    }
    if (s == null) return const [];
    String? user, assistant;
    for (final e in s.buffer.reversed) {
      if (e.parentToolUseId != null) continue;
      if (user == null && e is UserMessage) user = e.text;
      if (assistant == null && e is AssistantText) assistant = e.text;
      if (user != null && assistant != null) break;
    }
    String? firstLine(String? t) => t?.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).firstOrNull;
    String? lastLine(String? t) => t?.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).lastOrNull;
    final out = <String>[];
    final u = proofText(firstLine(user) ?? '');
    if (u.length >= 12) out.add(u.length > 40 ? u.substring(0, 40) : u);
    final a = proofText(lastLine(assistant) ?? '');
    if (a.length >= 12) out.add(a.length > 40 ? a.substring(a.length - 40) : a);
    return out;
  }

  /// Runs [body] as the only operation that reads the screen of, presses keys in or types
  /// into the terminal session whose `claude` has process id [pid]: phone messages, card
  /// answers, Stop, a rename, the limit tracker's keys and "please continue", the task
  /// board's notes all go through this lock, so two of them never interleave their keys
  /// (two messages typed into one, a card answered with a message's Enter). Anything else
  /// that types into a terminal session (Model…) must do its whole read-check-type-confirm
  /// sequence inside it. Re-entrant: an operation already holding [pid]'s lock that calls
  /// another one (an answer that types the first instruction) goes straight on.
  Future<T> withTyping<T>(int pid, Future<T> Function() body) => _typing.run(pid, body);

  /// Whether a Claude Code session id belongs to a session Perch runs as a child process
  /// (its hooks say nothing about a terminal).
  bool isPerchRun(String claudeId) => _perchRun(claudeId);

  /// The window a usage snapshot says is used up, if any.
  static ({int resetsAt, String? type})? _rejectedWindow(UsageSnapshot u) {
    if (u.fiveHour?.status == 'rejected') return (resetsAt: u.fiveHour!.resetsAt, type: 'five_hour');
    if (u.sevenDay?.status == 'rejected') return (resetsAt: u.sevenDay!.resetsAt, type: 'seven_day');
    return null;
  }

  static String? _windowOfType(String? t) => switch (t) {
        'five_hour' => LimitWindows.fiveHour,
        'seven_day' => LimitWindows.sevenDay,
        'seven_day_opus' => LimitWindows.opus,
        'seven_day_sonnet' => LimitWindows.sonnet,
        _ => null,
      };

  /// Claude Code's own session id for a session, once known.
  String? claudeSessionIdOf(String sessionId) {
    final s = _sessions[sessionId];
    return s?.claude?.claudeSessionId ?? s?.claudeId;
  }

  /// The session whose Claude Code session id is [claudeId] (`/perch` in a terminal names
  /// its own session that way), listing the machine's sessions again when it is not known
  /// yet; null when Perch does not see it. A session listed only by process id is matched
  /// through Claude Code's own registry (`sessions/<pid>.json`).
  Future<SessionSummary?> sessionForClaudeId(String claudeId) async {
    SessionSummary? find() {
      for (final s in _sessions.values) {
        final pid = s.entry?.pid ?? s.claude?.pid;
        final cid = s.claude?.claudeSessionId ??
            s.claudeId ??
            s.entry?.claudeSessionId ??
            (pid == null ? null : registeredSessionId(pid));
        if (cid == claudeId) return _summary(s);
      }
      for (final e in _externals.values) {
        final cid = e.claudeSessionId ?? (e.pid == null ? null : registeredSessionId(e.pid!));
        if (cid == claudeId) return _titled(e);
      }
      return null;
    }

    if (claudeId.isEmpty) return null;
    final known = find();
    if (known != null) return known;
    try {
      await list();
    } catch (_) {}
    return find();
  }

  /// The Claude Code version [s] runs: what its own process or transcript says, else the
  /// installed version when it started after the host read that (null: not known; an old
  /// session may still run the binary from before an update).
  String? _versionOf(_Session s) {
    final own = s.claude?.claudeVersion;
    if (own != null && own.isNotEmpty) return own;
    return s.transcriptVersion ?? compatibility.versionAt(s.startedAtMs);
  }

  /// Real use of [s] that worked: evidence for the version it runs (none when unknown).
  void _worked(_Session s, String kind) {
    final v = _versionOf(s);
    if (v != null) compatibility.recordWorking(kind, version: v);
  }

  /// The transcript of [s] says it runs [version].
  void _transcriptVersion(_Session s, String? version) {
    if (version == null || version == s.transcriptVersion) return;
    s.transcriptVersion = version;
    compatibility.sawVersion(version);
  }

  /// The Claude Code version reported by any running session, if known.
  String? get claudeVersion {
    for (final s in _sessions.values) {
      final v = s.claude?.claudeVersion;
      if (v != null && v.isNotEmpty) return v;
    }
    return null;
  }

  SessionSummary _summary(_Session s) {
    if (s.origin == SessionOrigin.external) {
      // The session's own id: a session first listed as pid:<pid> keeps it.
      final base = s.entry?.summary.copyWith(id: s.id) ??
          SessionSummary(
              id: s.id, name: s.name, cwd: s.cwd, origin: SessionOrigin.external, state: SessionState.idle, startedAtMs: s.startedAtMs);
      var summary = base.copyWith(
          name: s.customTitle ?? s.fixedName ?? s.title ?? base.name,
          openPrompts: s.terminalPrompt == null ? 0 : 1,
          lastPromptAtMs: s.lastPromptAtMs ?? _transcriptFacts(s.claudeId)?.promptAt,
          accountId: _accountOf(s.accountId, s.claudeId));
      if (_hookStateFresh(s)) {
        summary = summary.copyWith(state: s.hookState, reason: s.hookReason, clearReason: s.hookReason == null);
      }
      if (s.hookEnded) summary = summary.copyWith(state: SessionState.stopped, live: false);
      if (s.trustPending) {
        summary = summary.copyWith(state: SessionState.blocked, reason: trustReason);
      } else if (s.pendingInstruction != null && !s.hookEnded) {
        // Not blocked: nothing failed (a start is not reported as failed, no push), it waits.
        summary = summary.copyWith(reason: pendingBoxReason);
      }
      return _limited(summary);
    }
    final c = s.claude;
    return _limited(SessionSummary(
      id: s.id,
      name: s.customTitle ?? s.title ?? s.name,
      cwd: s.cwd,
      origin: SessionOrigin.perch,
      state: c?.state ?? SessionState.stopped,
      model: s.model,
      startedAtMs: s.startedAtMs,
      reason: c?.reason,
      openPrompts: c?.openPrompts.length ?? 0,
      live: c != null && c.isAlive,
      lastPromptAtMs: s.lastPromptAtMs,
      accountId: _accountOf(s.accountId, c?.claudeSessionId ?? s.claudeId),
    ));
  }

  // ------------------------------------------------------------ accounts

  /// The account a session runs on: the one Perch started it on, else the machine's own
  /// login (a session the owner started by typing `claude`). Null without accounts.
  String? _accountOf(String? started, String? claudeId) {
    final a = accounts;
    if (a == null) return null;
    return started ?? a.accountOf(claudeId) ?? machineLoginAccountId;
  }

  /// The account to start on: [chosen], else the machine's active one; null without accounts.
  String? _startAccount(String? chosen) {
    final a = accounts;
    if (a == null) return null;
    final id = (chosen == null || chosen.isEmpty) ? a.activeId : chosen;
    if (id != machineLoginAccountId && a.byId(id) == null) {
      throw StateError('This machine does not have that account. Open Accounts in the app to add it again.');
    }
    return id;
  }

  /// The child environment for a session on [account] (its token added; none for the
  /// machine's login). Throws [StateError] when the account cannot be used.
  Future<Map<String, String>> _environmentFor(String? account) async {
    final base = launcher.childEnvironment();
    final a = accounts;
    if (a == null || account == null) return base;
    return a.environmentFor(account, base);
  }

  /// Remembers which account a session Perch started runs on, once Claude Code's id is known.
  void _noteAccount(_Session s) {
    final cid = s.claude?.claudeSessionId ?? s.claudeId;
    final acc = s.accountId;
    if (cid != null && acc != null && _uuid.hasMatch(cid)) accounts?.recordSession(cid, acc);
  }

  /// The listing running now, and the one that runs after it.
  Future<List<SessionSummary>>? _listRunning;
  Future<List<SessionSummary>>? _listQueued;

  /// Perch sessions plus outside ones. Also detects hand-back to a terminal.
  ///
  /// One listing at a time (two at once both handed a session back, and the older answer
  /// could undo the newer): a call while one runs waits for it and then for one more,
  /// shared by every call made meanwhile, so each caller gets a listing that started after
  /// it asked.
  Future<List<SessionSummary>> list() {
    final running = _listRunning;
    if (running == null) return _startListing();
    return _listQueued ??= running.then((_) {}, onError: (_) {}).then((_) {
      _listQueued = null;
      return _startListing();
    });
  }

  Future<List<SessionSummary>> _startListing() {
    final f = _list();
    _listRunning = f;
    f.then((_) {}, onError: (_) {}).whenComplete(() {
      if (identical(_listRunning, f)) _listRunning = null;
    });
    return f;
  }

  Future<List<SessionSummary>> _list() async {
    final listing = ++_listingsStarted;
    final entries = await external.tryListEntries();
    // `claude agents --json` failed or timed out: that says nothing about the sessions.
    // Everything stays as the last listing left it (no session forgotten, no hook it holds
    // let go, no paused session dropped from the usage limit).
    if (entries == null) return _currentList();

    // Hand-back: the owner resumed a taken-over session in a terminal.
    for (final s in _sessions.values.toList()) {
      if (s.origin != SessionOrigin.perch || !s.takenOver || s.claudeId == null) continue;
      final ourPid = s.claude?.pid;
      final candidates = entries.where((e) =>
          e.interactive && e.claudeSessionId == s.claudeId && e.pid != null && e.pid != ourPid);
      for (final e in candidates) {
        // A `.cmd` claude (npm's shim) runs through cmd.exe: Claude Code lists the host's own
        // copy under its claude.exe's pid, a child of [ourPid]. That is no hand-back (and it
        // can be listed before the terminal's own resume).
        if (ourPid != null && s.copyChild?.parent == ourPid && s.copyChild?.child == e.pid) continue;
        if (ourPid != null && await external.descendsFrom(e.pid!, ourPid)) {
          s.copyChild = (parent: ourPid, child: e.pid!);
          continue;
        }
        await _handBack(s, e);
        break;
      }
    }

    final ourClaudeIds = <String>{};
    final ourPids = <int>{};
    for (final s in _sessions.values) {
      if (s.origin != SessionOrigin.perch) continue;
      final cid = s.claude?.claudeSessionId ?? s.claudeId;
      if (cid != null) ourClaudeIds.add(cid);
      final pid = s.claude?.pid;
      if (pid != null) ourPids.add(pid);
      final child = s.copyChild;
      if (child != null && child.parent == pid) ourPids.add(child.child);
    }

    final ext = <String, ExternalEntry>{};
    final seenWatched = <String>{};
    final refresh = <_Session>[];
    for (final e in entries) {
      // The self-test of a new Claude Code version is not one of the owner's sessions.
      if (isSelfTestEntry(e)) {
        if (e.claudeSessionId != null) _selfTestIds.add(e.claudeSessionId!);
        continue;
      }
      if (e.claudeSessionId != null && ourClaudeIds.contains(e.claudeSessionId)) continue;
      if (_deleted.contains(e.summary.id) && !e.summary.live) continue;
      if (e.pid != null && ourPids.contains(e.pid)) continue;
      var known = _sessions[e.summary.id];
      // A session first seen before Claude Code listed it (folder not trusted yet) keeps
      // its `pid:` id once it is listed under its real one.
      if (known == null && e.pid != null) {
        final early = _sessions['pid:${e.pid}'];
        if (early != null && early.origin == SessionOrigin.external) known = early;
      }
      if (known != null) {
        if (known.origin == SessionOrigin.external) {
          known.entry = e;
          final listedId = e.claudeSessionId;
          if (listedId != null && known.claudeId != null && listedId != known.claudeId) {
            // The same process runs another conversation now (/clear, /resume).
            await _newConversation(known, listedId);
          }
          known.claudeId ??= e.claudeSessionId;
          _noteAccount(known);
          seenWatched.add(known.id);
          // A new session has no transcript until its first message.
          if (known.tailer == null) _startTailer(known, fromEnd: false, live: true);
          refresh.add(known);
        }
        continue;
      }
      ext[e.summary.id] = e;
    }
    // Claude session ids running now: an ended session that runs again is no longer ended.
    final runningIds = {
      for (final e in entries)
        if (e.claudeSessionId != null && e.summary.live) e.claudeSessionId!,
      ...ourClaudeIds,
    };
    _ended.removeWhere((_, e) => runningIds.contains(e.claudeId));
    // Watched outside sessions that are gone from the listing. Only those watched before
    // this listing asked Claude Code: one watched meanwhile (a session just started or
    // resumed from the phone) may simply be newer than what it was told.
    for (final s in _sessions.values.where((s) => s.origin == SessionOrigin.external).toList()) {
      if (!seenWatched.contains(s.id) && s.watchedAt < listing) {
        _remember(_summary(s), s.claudeId, runningIds);
        await _forget(s);
      }
    }
    for (final e in _externals.values) {
      if (!ext.containsKey(e.summary.id) && !_sessions.containsKey(e.summary.id)) {
        _remember(_titled(e), e.claudeSessionId, runningIds);
      }
    }
    for (final s in refresh) {
      await _refreshTerminalPrompt(s);
      final listed = s.entry?.summary.state;
      // A turn that ended without a hook saying why: a usage limit shows on screen.
      if (s.lastListedState == SessionState.working &&
          listed != null &&
          listed != SessionState.working &&
          !limits.isPaused(s.id)) {
        unawaited(_limitFromScreen(s));
      }
      s.lastListedState = listed;
    }
    _externals = ext;
    _notePidOwners(entries);
    limits.prune();
    if (listing > _lastGoodListing) _lastGoodListing = listing;
    return _currentList();
  }

  /// The session each pid was listed for last (its Claude id, else its Perch id).
  final Map<int, String> _pidOwners = {};

  /// Tells the console which pids now belong to another session than at the last listing
  /// (or to none): it forgets their process start, so a new `claude` that got an old one's
  /// pid is not refused for good, while a pid reused between two listings of the same
  /// session still is. Only after a listing that worked.
  void _notePidOwners(List<ExternalEntry> entries) {
    final now = <int, String>{
      for (final e in entries)
        if (e.pid != null) e.pid!: e.claudeSessionId ?? e.summary.id,
    };
    for (final pid in {..._pidOwners.keys, ...now.keys}) {
      if (_pidOwners[pid] != now[pid]) _forgetPid(pid);
    }
    _pidOwners
      ..clear()
      ..addAll(now);
  }

  /// [_notePidOwners] for one session found outside a listing (a start or resume from the
  /// phone, typed into before the next listing).
  void _notePidOwner(ExternalEntry e) {
    final pid = e.pid;
    if (pid == null) return;
    final owner = e.claudeSessionId ?? e.summary.id;
    if (_pidOwners[pid] == owner) return;
    _forgetPid(pid);
    _pidOwners[pid] = owner;
  }

  void _forgetPid(int pid) {
    forgetProcessOf(typer, pid);
    _operable.remove(pid);
    _operableAt.remove(pid);
  }

  /// Every session Perch knows now: watched and Perch-run, listed, ended.
  List<SessionSummary> _currentList() {
    final listed = [
      for (final s in _sessions.values) _summary(s),
      for (final e in _externals.values) _titled(e),
    ];
    final ids = {for (final s in listed) s.id};
    final ended = [
      for (final e in _ended.values)
        if (!ids.contains(e.summary.id)) e.summary,
    ];
    // Older conversations on the machine (from the search index), not running and not
    // listed already: Not running on the phone holds more than this host's own run.
    final known = {
      ...ids,
      ..._deleted,
      for (final e in _ended.values) e.claudeId,
      for (final s in _sessions.values) ?(s.claude?.claudeSessionId ?? s.claudeId),
      for (final e in _externals.values) ?e.claudeSessionId,
    };
    return _lastListed = [
      ...listed,
      ...ended,
      for (final c in _older.where((c) => !known.contains(c.claudeId)).take(maxOlder))
          SessionSummary(
            id: c.claudeId,
            name: c.name,
            cwd: c.cwd,
            origin: SessionOrigin.external,
            state: SessionState.stopped,
            startedAtMs: c.startedAtMs,
            lastPromptAtMs: c.lastAtMs,
            reason: 'Not running',
            live: false,
          ),
    ];
  }

  /// The newest conversations the search index knows ([recentConversations]), refreshed
  /// after every index update.
  List<RecentConversation> _older = const [];

  /// How many older conversations are listed at most.
  static const maxOlder = 30;

  /// How often the index (and with it [_older]) is brought up to date while the host runs.
  Duration olderRefresh = const Duration(minutes: 10);
  Timer? _olderTimer;

  void _refreshOlder() {
    final idx = searchIndexDir;
    if (idx == null || _disposed) return;
    try {
      _older = recentConversations(
          configDir: _configDir ?? claudeConfigDir(), indexDir: idx, limit: maxOlder + _ended.length + 10);
    } catch (_) {}
  }

  /// Sessions that ended while this host ran (oldest first), kept so they can be resumed,
  /// renamed or deleted from the phone: Claude Code stops listing a session when it ends.
  final Map<String, ({SessionSummary summary, String claudeId})> _ended = {};

  /// How many ended sessions are kept.
  static const maxEnded = 50;

  void _remember(SessionSummary s, String? claudeId, Set<String> running) {
    if (claudeId == null || running.contains(claudeId) || _selfTestIds.contains(claudeId)) return;
    _ended.remove(s.id);
    _ended[s.id] = (
      summary: s.copyWith(state: SessionState.stopped, live: false, reason: 'Not running', openPrompts: 0),
      claudeId: claudeId,
    );
    while (_ended.length > maxEnded) {
      _ended.remove(_ended.keys.first);
    }
  }

  List<SessionSummary>? _lastListed;

  /// Claude session ids of self-test sessions seen in the listing (their hooks are ignored).
  final Set<String> _selfTestIds = {};

  /// What was read from the end of transcripts (the owner's name for the session, else
  /// Claude's title; the time of the owner's last message), by Claude session id, with the
  /// file size and time they were read at: re-read only when the file changed.
  final Map<String, ({File file, int size, DateTime modified, DateTime found, String? title, int? promptAt})>
      _titles = {};

  /// How long a transcript file found for a conversation is trusted before Perch looks for
  /// a newer copy again (a conversation resumed from another project folder goes on in a
  /// new copy there): for the transcript facts, and for a followed transcript that went quiet.
  Duration transcriptRecheck = const Duration(seconds: 5);

  /// The cached tail facts of [cid]'s transcript (the most recently written one), or null.
  ({String? title, int? promptAt})? _transcriptFacts(String? cid) {
    if (cid == null) return null;
    try {
      var cached = _titles[cid];
      final now = DateTime.now();
      final recheck = cached == null || now.difference(cached.found) >= transcriptRecheck;
      final file = recheck ? findTranscript(cid, configDir: _configDir) : cached.file;
      if (file == null) {
        _titles.remove(cid);
        return null;
      }
      final stat = file.statSync();
      if (cached == null ||
          cached.file.path != file.path ||
          cached.size != stat.size ||
          cached.modified != stat.modified) {
        final t = latestTitles(file);
        cached = (
          file: file,
          size: stat.size,
          modified: stat.modified,
          found: now,
          title: t.custom ?? t.ai,
          promptAt: latestOwnerPromptMs(file),
        );
        _titles[cid] = cached;
      } else if (recheck) {
        _titles[cid] = (
          file: cached.file,
          size: cached.size,
          modified: cached.modified,
          found: now,
          title: cached.title,
          promptAt: cached.promptAt,
        );
      }
      return (title: cached.title, promptAt: cached.promptAt);
    } catch (_) {
      _titles.remove(cid); // a moved or deleted file: look again next time
      return null;
    }
  }

  /// A listed terminal session named by the latest `ai-title` in its transcript (Claude
  /// Code's placeholder names such as `harness-0f` are hard to recognise), else as listed,
  /// with the time of the owner's last message.
  SessionSummary _titled(ExternalEntry e) {
    final f = _transcriptFacts(e.claudeSessionId);
    final summary = e.summary.copyWith(accountId: _accountOf(null, e.claudeSessionId));
    if (f == null) return _limited(summary);
    return _limited(summary.copyWith(name: f.title, lastPromptAtMs: f.promptAt));
  }

  /// Working folders of current and recent sessions, most recently started first.
  /// Uses the last listing when there is one.
  Future<List<String>> recentFolders() async {
    final all = [...(_lastListed ?? await list())]..sort((a, b) => b.startedAtMs.compareTo(a.startedAtMs));
    return [for (final s in all) if (s.cwd.isNotEmpty) s.cwd];
  }

  /// Starts a session on [accountId] (null: the machine's active account): its token goes
  /// into the new `claude`'s environment; the machine's own login adds none.
  Future<SessionSummary> start(
      {required String cwd, required String prompt, String? name, String? model, String? accountId}) async {
    // In flight until the first instruction is typed or left pending: a terminal start
    // waits up to twice [terminalStartTimeout] before it marks anything, and a release
    // switch in between ended the host under it (no answer, the instruction lost).
    _starting++;
    try {
      return await _start(cwd: cwd, prompt: prompt, name: name, model: model, accountId: accountId);
    } finally {
      _starting--;
    }
  }

  /// Starts being opened right now ([start]).
  int _starting = 0;

  Future<SessionSummary> _start(
      {required String cwd, required String prompt, String? name, String? model, String? accountId}) async {
    if (cwd.trim().isEmpty || !Directory(cwd).existsSync()) {
      throw ArgumentError.value(cwd, 'cwd', 'Folder does not exist');
    }
    final account = _startAccount(accountId);
    final environment = await _environmentFor(account);
    final chosenModel = (model == null || model.trim().isEmpty) ? null : model.trim();
    if (typer.supported) {
      final given = (name == null || name.trim().isEmpty) ? null : name.trim();
      return _startInTerminal(
          cwd: cwd, prompt: prompt, name: given, model: chosenModel, account: account, environment: environment);
    }
    final s = _Session(
      id: newUuid(),
      name: (name == null || name.trim().isEmpty) ? _defaultName(prompt) : name.trim(),
      cwd: cwd,
      model: chosenModel,
      startedAtMs: DateTime.now().millisecondsSinceEpoch,
      origin: SessionOrigin.perch,
    )..accountId = account;
    _sessions[s.id] = s;
    unawaited(compatibility.sessionStarted(s.startedAtMs));
    final token = environment[oauthTokenVariable];
    final claude = ClaudeSession(
        launcher: token == null ? launcher : launcher.withEnvironment({oauthTokenVariable: token}),
        cwd: cwd,
        name: s.name,
        model: chosenModel);
    _attach(s, claude);
    _record(s, UserMessage(prompt));
    s.lastPromptAtMs = DateTime.now().millisecondsSinceEpoch;
    await claude.start(prompt);
    _publish(s);
    return _summary(s);
  }

  static bool _samePath(String a, String b) {
    String norm(String p) {
      var n = p.replaceAll('/', Platform.pathSeparator);
      while (n.length > 3 && n.endsWith(Platform.pathSeparator)) {
        n = n.substring(0, n.length - 1);
      }
      // NTFS and APFS (macOS) ignore case: ~/Desktop/Work and ~/Desktop/work are one folder.
      return Platform.isWindows || Platform.isMacOS ? n.toLowerCase() : n;
    }

    return norm(a) == norm(b);
  }

  /// Windows: opens a visible terminal window running interactive `claude` in [cwd], waits
  /// for it to appear in `claude agents --json`, and types the first instruction into it.
  /// The result is an ordinary terminal session.
  Future<SessionSummary> _startInTerminal(
      {required String cwd,
      required String prompt,
      String? name,
      String? model,
      String? account,
      required Map<String, String> environment}) async {
    final before = {
      for (final e in await external.listEntries())
        if (e.pid != null) e.pid!
    };
    await _openWindow(TerminalLaunch(
      cwd: cwd,
      executable: launcher.executable,
      args: [
        ...launcher.leadingArgs,
        if (name != null) ...['-n', name],
        if (model != null) ...['--model', model],
      ],
      environment: environment,
    ));
    final deadline = DateTime.now().add(terminalStartTimeout);
    ExternalEntry? found;
    while (true) {
      found = (await external.listEntries())
          .where((e) => e.interactive && e.pid != null && !before.contains(e.pid) && _samePath(e.summary.cwd, cwd))
          .firstOrNull;
      if (found != null || DateTime.now().isAfter(deadline)) break;
      await Future<void>.delayed(terminalPoll);
    }
    if (found == null) {
      return SessionSummary(
        id: newUuid(),
        name: name ?? _defaultName(prompt),
        cwd: cwd,
        origin: SessionOrigin.perch,
        state: SessionState.blocked,
        startedAtMs: DateTime.now().millisecondsSinceEpoch,
        reason: 'Claude Code did not start in a terminal window within ${terminalStartTimeout.inSeconds} seconds.',
        live: false,
      );
    }
    _externals[found.summary.id] = found;
    _notePidOwner(found);
    final s = _watch(found)
      ..fixedName = name
      ..accountId = account;
    _noteAccount(s);
    final pid = found.pid!;

    // Wait until Claude Code shows its input box or the folder-trust dialog.
    final readyBy = DateTime.now().add(terminalStartTimeout);
    var trust = false;
    var ready = false;
    while (true) {
      final screen = await typer.screen(pid);
      if (screen != null && detectDialog(screen) == DialogKind.trust) {
        trust = true;
        break;
      }
      ready = screen != null && isPromptReady(screen);
      if (ready || DateTime.now().isAfter(readyBy)) break;
      await Future<void>.delayed(terminalPoll);
    }
    if (trust) {
      s
        ..trustPending = true
        ..pendingInstruction = prompt;
      _publish(s);
      return _summary(s);
    }
    if (!ready) {
      // No input box yet (a slow start, or a start-up question Perch does not know, which
      // the instruction's Enter would answer): it stays pending and is typed once the box
      // shows (every listing looks), as after Trust.
      s
        ..pendingInstruction = prompt
        ..pendingSince = DateTime.now();
      _publish(s);
      return _summary(s);
    }
    if (await withTyping(pid, () => typeMessageInto(typer, pid, prompt)) != TypeOutcome.sent) {
      _publish(s);
      return _summary(s).copyWith(
          state: SessionState.blocked, reason: 'The terminal opened, but Perch could not type the instruction into it.');
    }
    _publish(s);
    return _summary(s);
  }

  static String _defaultName(String prompt) {
    final p = prompt.trim().replaceAll(RegExp(r'\s+'), ' ');
    return p.length <= 40 ? p : p.substring(0, 40);
  }

  void _attach(_Session s, ClaudeSession claude) {
    s.claude = claude;
    s.claudeSubs.add(claude.lines.listen((line) {
      switch (line) {
        case ParsedEvents(:final events):
          for (final e in events) {
            _record(s, e);
            _limitEvent(s, e);
          }
        case ParsedInit(:final claudeSessionId):
          if (claudeSessionId.isNotEmpty) s.claudeId = claudeSessionId;
          _noteAccount(s);
        case ParsedUsage(:final status, :final resetsAt, :final limitType):
          // Usage is the account's (decision 5): labelled with the account it ran on.
          final usage = line.usage.withAccount(_accountOf(s.accountId, s.claudeId));
          _usage = usage;
          if (!_disposed) {
            _usageUpdates.add(usage);
            limits.usageChanged(usage);
            final rejected = status == 'rejected' ? (resetsAt: resetsAt, type: limitType) : _rejectedWindow(usage);
            if (rejected != null) {
              limits.hit(s.id,
                  resetsAt: rejected.resetsAt > 0 ? DateTime.fromMillisecondsSinceEpoch(rejected.resetsAt * 1000) : null,
                  window: _windowOfType(rejected.type),
                  claudeWaiting: false);
            }
          }
        case ParsedMalformed(:final reason):
          compatibility.drift(
              reason: 'Claude Code sent a permission request Perch cannot read.',
              version: _versionOf(s),
              ofSession: true,
              session: '${s.title ?? s.name} (${s.id})',
              expected: 'a permission request with request_id and tool_name; got $reason');
        default:
          break;
      }
    }));
    s.claudeSubs.add(claude.changed.listen((_) => _publish(s)));
  }

  Future<void> _detachClaude(_Session s) async {
    for (final sub in s.claudeSubs) {
      await sub.cancel();
    }
    s.claudeSubs.clear();
    final c = s.claude;
    s.claude = null;
    await c?.stop();
  }

  /// Stamps and buffers an event, then broadcasts it.
  void _record(_Session s, ConversationEvent e) {
    e.seq = ++s.seq;
    // Transcript events carry their own time; the rest happen now.
    if (e.atMs == 0) e.atMs = DateTime.now().millisecondsSinceEpoch;
    s.buffer.add(e);
    if (s.buffer.length > maxEventsPerSession) {
      s.buffer.removeRange(0, s.buffer.length - maxEventsPerSession);
    }
    if (!_disposed && !s.readingBacklog) _events.add((sessionId: s.id, event: e));
  }

  /// Broadcasts prompt changes and the session summary.
  void _publish(_Session s) {
    if (_disposed) return;
    _releaseHookWaiters(s);
    final open = _openPrompts(s);
    final openIds = {for (final p in open) p.promptId};
    for (final p in open) {
      if (s.knownPrompts.add(p.promptId)) _promptsOpened.add((sessionId: s.id, prompt: p));
    }
    for (final id in s.knownPrompts.where((id) => !openIds.contains(id)).toList()) {
      s.knownPrompts.remove(id);
      _promptsClosed.add((sessionId: s.id, promptId: id));
    }
    _sessionUpdates.add(_summary(s));
  }

  List<PromptRequest> _openPrompts(_Session s) {
    final c = s.claude;
    if (c != null) return c.openPrompts;
    final t = s.terminalPrompt;
    return t == null ? const [] : [t];
  }

  // ------------------------------------------------------------ outside sessions

  /// Starts watching an outside session's transcript (once).
  _Session _watch(ExternalEntry e) {
    final existing = _sessions[e.summary.id];
    if (existing != null) return existing;
    final s = _Session(
      id: e.summary.id,
      name: e.summary.name,
      cwd: e.summary.cwd,
      startedAtMs: e.summary.startedAtMs,
      origin: SessionOrigin.external,
    )
      ..entry = e
      ..claudeId = e.claudeSessionId
      ..watchedAt = _listingsStarted;
    _sessions[s.id] = s;
    unawaited(compatibility.sessionStarted(s.startedAtMs));
    _externals.remove(s.id);
    _startTailer(s, fromEnd: false);
    return s;
  }

  /// [live]: the session was watched before its transcript existed (a new session), so
  /// devices already have its (empty) history and what is read now is news to them.
  void _startTailer(_Session s, {required bool fromEnd, bool live = false}) {
    final cid = s.claudeId;
    if (cid == null || s.tailer != null) return;
    final file = findTranscript(cid, configDir: _configDir);
    if (file == null) return;
    final t = TranscriptTailer(file,
        fromEnd: fromEnd,
        locate: () => findTranscript(cid, configDir: _configDir),
        relocateAfter: transcriptRecheck);
    s.tailer = t;
    s.tailerSub = t.lines.listen((line) {
      switch (line) {
        case TranscriptEvents(:final events, :final ownerPromptAtMs, :final version):
          _transcriptVersion(s, version);
          if (ownerPromptAtMs != null && ownerPromptAtMs > (s.lastPromptAtMs ?? 0)) {
            s.lastPromptAtMs = ownerPromptAtMs;
            if (!s.readingBacklog) _publish(s);
          }
          for (final e in events) {
            _record(s, e);
            _limitEvent(s, e);
            // The tool ran (or was refused): the card is answered.
            if (e is ToolResult &&
                s.terminalPrompt != null &&
                (s.terminalPrompt!.promptId == e.toolUseId || s.promptToolUseId == e.toolUseId)) {
              _dropCard(s);
              _publish(s);
            }
          }
        case TranscriptTitle(:final title, :final custom):
          if (custom ? s.customTitle != title : s.title != title) {
            if (custom) {
              s.customTitle = title;
            } else {
              s.title = title;
            }
            _publish(s);
          }
        case TranscriptMalformed(:final reason, :final version):
          _transcriptVersion(s, version);
          if (++s.malformedLines >= 3) {
            compatibility.drift(
                reason: "Claude Code's transcript has lines Perch cannot read.",
                version: _versionOf(s),
                ofSession: true,
                session: '${_summary(s).name} (${s.id})',
                expected: 'user and assistant lines with a message and its content; ${s.malformedLines} were not, '
                    'the last: $reason');
          }
        default:
          break;
      }
    });
    // Read what is already there now, so history() includes it on return. It is history,
    // not news: it is not broadcast as live events (that doubled the traffic on first open).
    s.readingBacklog = !fromEnd && !live;
    try {
      t.pollNow();
    } finally {
      s.readingBacklog = false;
    }
    // A transcript read without a line Perch could not read is evidence too.
    if (!fromEnd && s.buffer.isNotEmpty && s.malformedLines == 0) _worked(s, WorkingKinds.transcript);
  }

  Future<void> _stopTailer(_Session s) async {
    final t = s.tailer;
    if (t == null) return;
    t.pollNow(); // catch up before stopping
    await s.tailerSub?.cancel();
    s.tailerSub = null;
    await t.close();
    s.tailer = null;
  }

  /// A watched session whose process now runs the conversation [claudeId] (`/clear` or
  /// `/resume` in its terminal): its hooks, transcript and card follow the new id. The end
  /// the old conversation reported is not the session's.
  Future<void> _newConversation(_Session s, String claudeId) async {
    await _stopTailer(s);
    for (final w in s.hookWaiters) {
      w.finish(null);
    }
    s.hookWaiters.clear();
    _dropCard(s);
    s.answeredTerminalPrompts.clear();
    s.hookAgents.clear();
    s
      ..claudeId = claudeId
      ..hookEnded = false
      ..hookState = null
      ..hookReason = null
      ..hookStateAt = null
      ..stopRequestedAt = null
      ..title = null;
    _unknownLookedUp.remove(claudeId);
    _startTailer(s, fromEnd: false, live: true);
    _publish(s);
  }

  /// Stops watching a session that is gone: its held `PermissionRequest` hooks are let go
  /// (Claude Code's own dialog decides, if the session still runs anywhere) and its card is
  /// closed on every device.
  Future<void> _forget(_Session s) async {
    for (final w in s.hookWaiters) {
      w.finish(null);
    }
    s.hookWaiters.clear();
    final hadPrompts = s.knownPrompts.toList();
    s.knownPrompts.clear();
    _dropCard(s);
    await _stopTailer(s);
    if (_sessions[s.id] == s) _sessions.remove(s.id);
    if (!_disposed) {
      for (final id in hadPrompts) {
        _promptsClosed.add((sessionId: s.id, promptId: id));
      }
    }
  }

  /// Takes a terminal session over: closes the terminal's Claude process and resumes
  /// the same conversation under Perch.
  Future<SessionSummary> takeOver(String sessionId, {bool force = false}) {
    final pending = _takeovers[sessionId];
    if (pending != null) return pending;
    // Block body: returning the removed future from whenComplete would make it wait on itself.
    final f = _takeOver(sessionId, force).whenComplete(() {
      _takeovers.remove(sessionId);
    });
    _takeovers[sessionId] = f;
    return f;
  }

  Future<SessionSummary> _takeOver(String sessionId, bool force) async {
    final known = _sessions[sessionId];
    if (known != null && known.origin == SessionOrigin.perch) {
      final c = known.claude;
      if (c != null && c.isAlive) return _summary(known);
      if (known.claudeId == null) throw ReadOnlySession();
    }
    final entry = known?.entry ?? _externals[sessionId];
    if (entry == null && known == null) throw NoSuchSession(sessionId);
    final claudeId = entry?.claudeSessionId ?? known?.claudeId;
    if (claudeId == null) throw ReadOnlySession();
    if (entry != null && entry.summary.state == SessionState.working && !force) throw SessionBusy();

    final pid = entry?.pid;
    if (pid != null) {
      // Kill only the process Claude Code says runs this conversation: the pid of an old
      // listing may belong to another session (after /clear) or another program by now.
      final registered = registeredSessionId(pid);
      if (registered != null && registered != claudeId) {
        throw TakeoverFailed('The terminal process (pid $pid) now runs another conversation; nothing was closed.');
      }
      await external.killPid(pid);
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (await external.pidAlive(pid)) {
        if (DateTime.now().isAfter(deadline)) {
          throw TakeoverFailed('The terminal session did not close (pid $pid).');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }

    final s = known ?? _watch(entry!);
    final mode = s.tailer?.lastPermissionMode;
    await _stopTailer(s);
    _externals.remove(s.id);
    // The terminal is gone: what Perch knew of it no longer holds. Its listing entry (state,
    // pid: a later take-over must neither read "working" nor kill that pid again), its card
    // (the session's own control channel brings any new one) and the hooks it held.
    for (final w in s.hookWaiters) {
      w.finish(null);
    }
    s.hookWaiters.clear();
    _dropCard(s);
    s
      ..entry = null
      ..hookState = null
      ..hookReason = null
      ..hookStateAt = null
      ..stopRequestedAt = null
      ..lastListedState = null;
    s.hookAgents.clear();
    final claude = ClaudeSession(
      launcher: launcher,
      cwd: entry?.summary.cwd ?? s.cwd,
      resumeId: claudeId,
      permissionMode: mode,
    );
    s
      ..origin = SessionOrigin.perch
      ..takenOver = true
      ..claudeId = claudeId
      ..title = s.title ?? entry?.summary.name;
    _attach(s, claude);
    await claude.start(null);
    _record(s, Notice(takeOverNotice));
    _publish(s);
    if (claude.state == SessionState.blocked) {
      throw TakeoverFailed(claude.reason ?? 'Could not resume the session.');
    }
    return _summary(s);
  }

  /// The terminal resumed this session: stop our process and watch it again.
  Future<void> _handBack(_Session s, ExternalEntry e) async {
    await _detachClaude(s);
    s
      ..origin = SessionOrigin.external
      ..takenOver = false
      ..handedBackAt = DateTime.now()
      // Alive again in the terminal: the end its earlier process reported at the take-over
      // is over (and its SessionStart came while the session was still the host's).
      ..hookEnded = false
      ..entry = e
      ..watchedAt = _listingsStarted;
    s.knownPrompts.clear();
    _record(s, Notice(handBackNotice));
    _startTailer(s, fromEnd: true);
    _publish(s);
  }

  // ------------------------------------------------------------ commands

  _Session _controlled(String id) {
    final s = _sessions[id];
    if (s != null && s.origin == SessionOrigin.perch) return s;
    if (s != null || _externals.containsKey(id)) throw ReadOnlySession();
    throw NoSuchSession(id);
  }

  /// Where the search index is kept (`<state>/search-index`); null: every search reads the
  /// transcripts themselves (tests).
  final String? searchIndexDir;

  /// Runs index work off the main isolate (tests replace it).
  Future<R> Function<R>(FutureOr<R> Function() work) runIndexWork = Isolate.run;

  /// How long a search may take to bring the index up to date, waiting for an update
  /// already in flight included.
  Duration searchBudget = const Duration(seconds: 4);

  /// The update of the search index in flight (the start-up build or a search): only one
  /// writes the index at a time.
  Future<void>? _indexWriter;

  Future<R> _writingIndex<R>(Future<R> work) {
    final done = work.then<void>((_) {}, onError: (_) {});
    _indexWriter = done;
    unawaited(done.whenComplete(() {
      if (identical(_indexWriter, done)) _indexWriter = null;
    }));
    return work;
  }

  // The work sent to another isolate is made here, from plain values only: a closure made
  // inside an instance method shares its context with that method's other closures (the
  // refresh timer's holds the manager), and Isolate.run then refuses it as unsendable
  // (1.2.0 on the Mac: the index was never written, the error swallowed).
  static TranscriptSearch Function() _searchWork(
          String dir, String q, String? idx, Duration? budget, bool save) =>
      () => searchTranscripts(
          configDir: dir,
          query: q,
          indexDir: idx,
          save: save,
          budget: budget ?? const Duration(seconds: 4));

  static void Function() _indexUpdate(String dir, String idx) =>
      () => updateSearchIndex(configDir: dir, indexDir: idx);

  /// Builds the search index in the background (the host calls it once at start, so the
  /// first search is quick); a build already in flight is reused. Errors are ignored.
  Future<void> warmSearchIndex() async {
    final idx = searchIndexDir;
    if (idx == null) return;
    final busy = _indexWriter;
    if (busy != null) return busy;
    final dir = _configDir ?? claudeConfigDir();
    try {
      await _writingIndex(runIndexWork(_indexUpdate(dir, idx)));
    } catch (_) {}
    if (_disposed) return;
    _refreshOlder();
    _olderTimer ??= Timer.periodic(olderRefresh, (_) => unawaited(warmSearchIndex()));
  }

  /// Full-text search across every conversation on the machine (see session_search.dart),
  /// run in its own isolate. A hit in a session the machine lists carries that session's
  /// id (and name); any other hit carries Claude Code's session id, which [history] opens.
  Future<SearchResults> search(String query) async {
    final dir = _configDir ?? claudeConfigDir();
    final q = query;
    final idx = searchIndexDir;
    TranscriptSearch found;
    if (idx == null) {
      found = await runIndexWork(_searchWork(dir, q, null, null, true));
    } else {
      // Wait for an update of the index in flight (up to half the budget), then update it
      // while searching; still busy, search it without writing (in the rest of the budget).
      final waited = Stopwatch()..start();
      final patience = searchBudget ~/ 2;
      while (_indexWriter != null && waited.elapsed < patience) {
        try {
          await _indexWriter!.timeout(patience - waited.elapsed);
        } on TimeoutException {
          break;
        }
      }
      var left = searchBudget - waited.elapsed;
      if (left.isNegative) left = Duration.zero;
      if (_indexWriter == null) {
        found = await _writingIndex(
            runIndexWork(_searchWork(dir, q, idx, left, true)));
      } else {
        found = await runIndexWork(_searchWork(dir, q, idx, left, false));
      }
    }
    final listed = _listedByClaudeId();
    return SearchResults(
      query: query,
      truncated: found.truncated,
      hits: [
        for (final h in found.hits)
          SearchHit(
            sessionId: listed[h.claudeId]?.id ?? h.claudeId,
            name: (listed[h.claudeId]?.name.isNotEmpty ?? false) ? listed[h.claudeId]!.name : h.name,
            cwd: listed[h.claudeId]?.cwd ?? h.cwd,
            atMs: h.atMs,
            fromUser: h.fromUser,
            snippet: h.snippet,
            running: listed[h.claudeId]?.live ?? false,
          ),
      ],
    );
  }

  /// The sessions Perch lists now, by Claude Code's session id.
  Map<String, SessionSummary> _listedByClaudeId() {
    final out = <String, SessionSummary>{};
    for (final e in _ended.values) {
      out[e.claudeId] = e.summary;
    }
    for (final e in _externals.values) {
      final cid = e.claudeSessionId;
      if (cid != null) out[cid] = _titled(e);
    }
    for (final s in _sessions.values) {
      final cid = s.claude?.claudeSessionId ?? s.claudeId ?? s.entry?.claudeSessionId;
      if (cid != null) out[cid] = _summary(s);
    }
    return out;
  }

  /// An old conversation opened from a search: listed as not running from now on, like a
  /// session that ended while the host ran. Only a Claude Code session id (a UUID) with a
  /// transcript is opened.
  bool _openOldConversation(String claudeId) {
    if (!isClaudeSessionId(claudeId)) return false;
    final file = findTranscript(claudeId, configDir: _configDir);
    if (file == null) return false;
    var cwd = '';
    int? startedAt;
    String? first;
    try {
      for (final line in const LineSplitter().convert(file.readAsStringSync())) {
        final j = decodeJsonObject(line);
        if (j == null) continue;
        if (cwd.isEmpty && j['cwd'] is String) cwd = j['cwd'] as String;
        startedAt ??= transcriptTimeMs(j['timestamp']);
        if (first == null) {
          final t = parseTranscriptLine(line);
          if (t is TranscriptEvents) {
            for (final e in t.events) {
              if (e is UserMessage && e.text.trim().isNotEmpty) first ??= e.text.trim();
            }
          }
        }
        if (cwd.isNotEmpty && startedAt != null && first != null) break;
      }
    } catch (_) {}
    final titles = latestTitles(file);
    var name = titles.custom ?? titles.ai ?? (first ?? '').replaceAll(RegExp(r'\s+'), ' ');
    if (name.length > 60) name = '${name.substring(0, 59).trimRight()}…';
    final summary = SessionSummary(
      id: claudeId,
      name: name,
      cwd: cwd,
      origin: SessionOrigin.external,
      state: SessionState.stopped,
      startedAtMs: startedAt ?? 0,
    );
    _remember(summary, claudeId, const {});
    final kept = _ended[claudeId];
    if (kept == null) return false;
    if (!_disposed) _sessionUpdates.add(kept.summary);
    return true;
  }

  /// The events after [afterSeq] and the open prompts. A first look (afterSeq 0) gets only
  /// the latest [pageSize] events when [paged]; [hasEarlier] then says more are buffered.
  ({List<ConversationEvent> events, List<PromptRequest> openPrompts, bool hasEarlier}) history(String sessionId,
      {int afterSeq = 0, bool paged = false, int pageSize = historyPageSize}) {
    if (!_sessions.containsKey(sessionId) &&
        !_externals.containsKey(sessionId) &&
        !_ended.containsKey(sessionId)) {
      _openOldConversation(sessionId);
    }
    var s = _sessions[sessionId];
    if (s == null) {
      final e = _externals[sessionId];
      final ended = _ended[sessionId];
      if (e == null && ended != null) {
        final events = [for (final x in _endedEvents(ended.claudeId)) if (x.seq > afterSeq) x];
        final cut = paged && afterSeq == 0 && events.length > pageSize;
        return (events: cut ? events.sublist(events.length - pageSize) : events, openPrompts: const [], hasEarlier: cut);
      }
      if (e == null) throw NoSuchSession(sessionId);
      if (e.claudeSessionId == null) return (events: const [], openPrompts: const [], hasEarlier: false);
      s = _watch(e);
    } else if (s.origin == SessionOrigin.external && s.tailer == null) {
      _startTailer(s, fromEnd: false); // transcript may not have existed before
    }
    if (s.origin == SessionOrigin.external) unawaited(_refreshTerminalPrompt(s));
    final events = [for (final e in s.buffer) if (e.seq > afterSeq) e];
    final cut = paged && afterSeq == 0 && events.length > pageSize;
    return (
      events: cut ? events.sublist(events.length - pageSize) : events,
      openPrompts: _openPrompts(s),
      hasEarlier: cut,
    );
  }

  /// Up to [pageSize] buffered events just before [beforeSeq], oldest first, and whether
  /// still older ones are buffered.
  ({List<ConversationEvent> events, bool hasEarlier}) earlier(String sessionId, int beforeSeq,
      {int pageSize = historyPageSize}) {
    final s = _sessions[sessionId];
    final ended = _ended[sessionId];
    if (s == null && ended == null) {
      if (_externals.containsKey(sessionId)) return (events: const [], hasEarlier: false);
      throw NoSuchSession(sessionId);
    }
    final buffer = s?.buffer ?? _endedEvents(ended!.claudeId);
    final before = [for (final e in buffer) if (e.seq < beforeSeq) e];
    final from = before.length > pageSize ? before.length - pageSize : 0;
    return (events: before.sublist(from), hasEarlier: from > 0);
  }

  /// The conversation of an ended session, read from its transcript (the last
  /// [maxEventsPerSession] events, numbered from 1).
  List<ConversationEvent> _endedEvents(String claudeId) {
    final file = findTranscript(claudeId, configDir: _configDir);
    if (file == null) return const [];
    final out = <ConversationEvent>[];
    try {
      for (final line in const LineSplitter().convert(file.readAsStringSync())) {
        final t = parseTranscriptLine(line);
        if (t is TranscriptEvents) out.addAll(t.events);
      }
    } catch (_) {}
    final kept = out.length > maxEventsPerSession ? out.sublist(out.length - maxEventsPerSession) : out;
    for (var i = 0; i < kept.length; i++) {
      kept[i].seq = i + 1;
    }
    return kept;
  }

  /// Sends a user message. A terminal session gets it typed into its console (it stays in
  /// the terminal; the reply arrives through its transcript); a terminal no adapter can
  /// operate (VS Code, Cursor, iTerm2, …) gets it through the session's inbox. Throws
  /// [CannotType] when neither is possible; taking the session over is a separate,
  /// explicit [takeOver].
  ///
  /// [automatic]: Perch's own text (the limit tracker's "please continue"): never typed into
  /// an input box that is not empty ([CannotType]), as far as the screen can tell.
  Future<void> send(String sessionId, String text, {bool automatic = false}) async {
    _sending++;
    // Messages to one session go out in the order they came: each looks for its terminal
    // (and waits for a take-over) before the typing lock, and a quicker look let a second
    // message overtake the first (Mac, Terminal.app, 2.1.337).
    final before = _sendOrder[sessionId];
    final mine = Completer<void>();
    _sendOrder[sessionId] = mine.future;
    try {
      if (before != null) await before;
      await _send(sessionId, text, automatic: automatic);
    } finally {
      _sending--;
      mine.complete();
      if (identical(_sendOrder[sessionId], mine.future)) _sendOrder.remove(sessionId);
    }
  }

  /// The last message queued per session (see [send]); completes once it is done.
  final Map<String, Future<void>> _sendOrder = {};

  /// The text last seen in a session's input box by a check for Perch's own text, and since
  /// when it has stayed the same (screens without colours), by process id.
  final Map<int, ({String text, DateTime since})> _boxSeen = {};

  /// After how long the same unknown text in an input box (on a screen without colours, and
  /// no inbox to use instead) is taken for Claude Code's grey suggested prompt rather than
  /// the owner typing: Perch's own text may then be typed (the check after the paste still
  /// stops before Enter if it was a draft after all).
  Duration suggestionAfter = const Duration(minutes: 3);

  /// What the input box on [screen] means for Perch's own text ("please continue"). The
  /// console's own reading where it can tell typed text from grey text ([DraftReader]).
  /// Else text in the box is unknown: it goes through the session's inbox when there is one
  /// (nothing is typed into the box), or waits until the same text has stayed there for
  /// [suggestionAfter] (a suggestion does not change; someone typing does).
  Future<_AutoBox> _autoBox(int pid, String screen) async {
    final t = typer;
    if (t is DraftReader) {
      final d = await (t as DraftReader).hasDraft(pid);
      if (d != null) {
        _boxSeen.remove(pid);
        return d ? _AutoBox.draft : _AutoBox.clear;
      }
    }
    if (!hasDraftText(screen)) {
      _boxSeen.remove(pid);
      return _AutoBox.clear;
    }
    if ((inbox?.supported ?? false) && inbox!.socketPathFor(pid) != null) return _AutoBox.inbox;
    final text = inputBoxText(screen)!;
    final now = DateTime.now();
    final seen = _boxSeen[pid];
    if (seen == null || seen.text != text) {
      _boxSeen[pid] = (text: text, since: now);
      return _AutoBox.draft;
    }
    return now.difference(seen.since) >= suggestionAfter ? _AutoBox.clear : _AutoBox.draft;
  }

  /// Whether Perch's own text ("please continue") could be sent to session [id] now.
  Future<bool> atPrompt(String id) => _LimitAdapter(this).atPrompt(id);

  /// Messages being typed or sent right now.
  int _sending = 0;

  /// Nothing in flight: no message being typed, no card open or being answered, no
  /// `PermissionRequest` hook held for the phone, no first instruction waiting for a folder
  /// to be trusted or for an input box, no session being started. A host waits for this
  /// before it restarts into a new build.
  bool get quiet =>
      _sending == 0 &&
      _starting == 0 &&
      _takeovers.isEmpty &&
      _sessions.values.every((s) =>
          !s.answering && s.terminalPrompt == null && s.hookWaiters.isEmpty && s.pendingInstruction == null);

  Future<void> _send(String sessionId, String text, {bool automatic = false}) async {
    // A take-over requested just before this message: wait for it, then send to the result.
    final pending = _takeovers[sessionId];
    if (pending != null) await pending;
    final s = _sessions[sessionId];
    if (s == null && !_externals.containsKey(sessionId)) throw NoSuchSession(sessionId);
    limits.ownerPrompt(sessionId, text);
    if (s != null && s.origin == SessionOrigin.perch) {
      final c = s.claude;
      if (c != null && c.isAlive) {
        c.sendUser(text);
        _record(s, UserMessage(text));
        s.lastPromptAtMs = DateTime.now().millisecondsSinceEpoch;
        _publish(s);
        return;
      }
      if (!s.takenOver) throw StateError('This session has ended');
      // A taken-over session whose process ended: resume it again under Perch.
      await takeOver(sessionId);
      final again = _sessions[sessionId]?.claude;
      if (again == null) throw StateError('This session has ended');
      again.sendUser(text);
      _record(s, UserMessage(text));
      s.lastPromptAtMs = DateTime.now().millisecondsSinceEpoch;
      _publish(s);
      return;
    }
    final entry = s?.entry ?? _externals[sessionId];
    final pid = entry?.pid;
    if (pid == null) throw CannotType('This session is not running in a terminal Perch can type into.');
    final adapter = typer.supported && await typer.canOperate(pid);
    final viaInbox = !adapter && (inbox?.supported ?? false);
    if (!adapter && !viaInbox) {
      throw CannotType(typer.supported
          ? 'Perch cannot type into the terminal this session runs in.'
          : 'Typing into a terminal session is not supported on this machine.');
    }
    // Watch the transcript so the message and the reply reach every device.
    final watched = s ?? _watch(entry!);
    if (watched.tailer == null) _startTailer(watched, fromEnd: false);
    var inboxInstead = false;
    if (adapter) {
      // A dialog on the screen (one of Claude Code's own, with no card on the phone) would
      // take the paste and its Enter would pick an option: type nothing then. A screen that
      // cannot be read does not stop the message. Warp reads only the tab in front.
      await withTyping(pid, () async {
        await typer.bringForward(pid);
        final screen = await typer.screen(pid);
        if (screen != null && showsDialog(screen)) {
          throw TerminalShowsDialog('Claude Code is asking something in the terminal on this machine: '
              'answer it there, then send your message again.');
        }
        // The owner's unsent text in the box would go out with this one. Perch's own text
        // waits whenever the box is not empty; a phone message only when a console can tell
        // typed text from Claude Code's grey suggestion (plain screens are checked after the
        // paste instead: the draft then stays, with the message after it, unsent).
        if (screen != null) {
          if (automatic) {
            switch (await _autoBox(pid, screen)) {
              case _AutoBox.draft:
                throw CannotType('The terminal\'s input box is not empty: Perch typed nothing.');
              case _AutoBox.inbox:
                // Text Perch cannot tell from a suggestion: around the box, not into it.
                inboxInstead = true;
                return;
              case _AutoBox.clear:
                break;
            }
          }
          final t = typer;
          if (!automatic && t is DraftReader && await (t as DraftReader).hasDraft(pid) == true) throw OwnerTyping();
        }
        final outcome = await typeMessageInto(typer, pid, text);
        // Nothing reached the terminal (no permission to post keys, its tab not found, the
        // owner busy at the machine): the session's inbox can still deliver it, without
        // the take-over that would close the session in its terminal.
        if (outcome == TypeOutcome.notTyped && (inbox?.supported ?? false) && inbox!.socketPathFor(pid) != null) {
          inboxInstead = true;
          return;
        }
        if (outcome != TypeOutcome.sent) throw typingError(outcome);
      });
    }
    if (!adapter || inboxInstead) {
      if (!await inbox!.send(pid, text, folder: entry?.summary.cwd)) {
        throw CannotType(inboxInstead
            ? "Perch could not type into the terminal, and the session's inbox could not be reached."
            : "Could not reach the session's inbox (Claude Code 2.1.224 or later is needed).");
      }
    }
    // A new session writes its transcript only now: start reading it as soon as it is
    // there, rather than at the next listing.
    if (watched.tailer == null) unawaited(_tailWhenWritten(watched));
  }

  Future<void> _tailWhenWritten(_Session s) async {
    for (var i = 0; i < 40 && s.tailer == null && !_disposed && _sessions[s.id] == s; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      _startTailer(s, fromEnd: false, live: true);
    }
  }

  void answer(String sessionId, String promptId, PromptAnswer answer) {
    final s = _controlled(sessionId);
    final c = s.claude;
    if (c == null) throw PromptAlreadyAnswered();
    c.answer(promptId, answer);
  }

  /// Answers an open card. A Perch-run session gets it on its control channel; a terminal
  /// session gets the keys the owner would press ([CannotAnswerInTerminal] when the screen
  /// is not what Perch expects; nothing is guessed).
  Future<void> answerPrompt(String sessionId, String promptId, PromptAnswer answer) async {
    final s = _sessions[sessionId];
    if (s == null || s.origin == SessionOrigin.perch) return this.answer(sessionId, promptId, answer);
    final p = s.terminalPrompt;
    if (p == null || p.promptId != promptId || s.answering) throw PromptAlreadyAnswered();
    final pid = s.entry?.pid;
    if (pid == null || !typer.supported) {
      throw CannotAnswerInTerminal('This terminal cannot be operated from Perch on this machine.');
    }
    if (!await typer.canOperate(pid)) {
      // No keys for this terminal: the card is answered through the waiting hook (it may
      // arrive a moment after the card opened).
      var w = _waiterFor(s, p);
      final end = DateTime.now().add(hookArrival);
      while (w == null && DateTime.now().isBefore(end) && !_disposed) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        w = _waiterFor(s, p);
      }
      if (s.terminalPrompt?.promptId != promptId) throw PromptAlreadyAnswered();
      if (w == null) {
        throw CannotAnswerInTerminal('Answer this at the machine: Perch cannot operate the terminal this session runs '
            'in, and Claude Code did not hand the request to Perch (run perch_host hooks install).');
      }
      w.finish(_hookDecision(p, answer, w));
      s.answeredTerminalPrompts.add(promptId);
      final tuid = s.promptToolUseId;
      if (tuid != null) s.answeredTerminalPrompts.add(tuid);
      s.hookWaiters.remove(w);
      _dropCard(s);
      _worked(s, switch (p.kind) {
        PromptKind.question => WorkingKinds.question,
        PromptKind.permission => WorkingKinds.permission,
        PromptKind.plan => WorkingKinds.plan,
      });
      _publish(s);
      return;
    }
    s.answering = true;
    try {
      await withTyping(pid, () async {
        try {
          await TerminalAnswerer(typer, pid, poll: answerPoll, timeout: answerTimeout).answer(p, answer);
        } on CannotAnswerInTerminal {
          // Was it Claude Code drawing something Perch cannot read? (A dialog that is simply
          // gone is not.)
          final screen = await typer.screen(pid);
          if (screen != null) unawaited(_confirmScreenDrift(s, screen, _waitingFor(p.kind)));
          rethrow;
        }
      });
    } finally {
      s.answering = false;
    }
    s.answeredTerminalPrompts.add(promptId);
    final tuid = s.promptToolUseId;
    if (tuid != null) s.answeredTerminalPrompts.add(tuid);
    _dropCard(s);
    // Evidence that this Claude Code version still works with Perch.
    if (p.toolName != trustFolderTool) {
      _worked(s, switch (p.kind) {
        PromptKind.question => WorkingKinds.question,
        PromptKind.permission => WorkingKinds.permission,
        PromptKind.plan => WorkingKinds.plan,
      });
    }
    if (p.toolName == trustFolderTool) {
      final allowed = answer is PermissionAnswer && answer.allow;
      s.trustPending = false;
      // Not trusted: Claude Code exits, the instruction has nowhere to go.
      if (!allowed) s.pendingInstruction = null;
      _publish(s);
      if (allowed && s.pendingInstruction != null) {
        // Its transcript, started outside the typing lock (the lock is for keys only).
        if (s.tailer == null) _startTailer(s, fromEnd: false);
        s.pendingSince ??= DateTime.now();
        await _typeWhenReady(s, pid);
      }
      return;
    }
    _publish(s);
  }

  /// Types the first instruction once Claude Code shows its input box. When it takes
  /// longer than [answerTimeout] the instruction stays pending: the session's next look
  /// at its screen (every listing) types it once the box is there.
  Future<void> _typeWhenReady(_Session s, int pid) async {
    final end = DateTime.now().add(answerTimeout);
    while (true) {
      if (s.pendingInstruction == null || _disposed) return; // typed by a listing meanwhile
      final screen = await typer.screen(pid);
      if (screen != null && isPromptReady(screen)) break;
      if (DateTime.now().isAfter(end)) return;
      await Future<void>.delayed(answerPoll);
    }
    await _typePending(s, pid);
  }

  /// Types [s]'s pending first instruction (once: it is taken before typing). Never throws:
  /// what became of it reaches the phone as a [Notice] (an error here had no one to tell
  /// when a listing or opening the session typed it). Inside the typing lock it looks at
  /// the screen again (it may have changed while someone else held the lock): no input box,
  /// and it stays pending. When nothing of it reached the terminal it is put back for the
  /// next look, up to [maxPendingTries] times, then given up.
  Future<void> _typePending(_Session s, int pid) async {
    final text = s.pendingInstruction;
    if (text == null) return;
    s.pendingInstruction = null;
    if (s.tailer == null) _startTailer(s, fromEnd: false);
    TypeOutcome? outcome;
    try {
      outcome = await withTyping(pid, () async {
        final screen = await typer.screen(pid);
        if (screen == null || !isPromptReady(screen)) return null;
        return typeMessageInto(typer, pid, text);
      });
    } catch (_) {
      outcome = TypeOutcome.notTyped;
    }
    if (outcome == null) {
      s.pendingInstruction ??= text; // no input box any more: the next look tries again
      return;
    }
    if (outcome == TypeOutcome.notTyped) {
      if (++s.pendingTries < maxPendingTries) {
        s.pendingInstruction ??= text;
        return;
      }
      _givePendingUp(s, text, 'Perch could not type it into the terminal');
      return;
    }
    s.pendingSince = null;
    if (outcome != TypeOutcome.sent) _record(s, Notice(typingError(outcome, what: 'The first instruction').toString()));
    _publish(s);
  }

  /// Stops waiting to type [s]'s first instruction [text] and tells the phone why, with the
  /// text (the owner can send it again or type it there).
  void _givePendingUp(_Session s, String text, String why) {
    s
      ..pendingInstruction = null
      ..pendingSince = null;
    _record(s, Notice('Perch gave up typing the first instruction into the terminal on $machineName: $why. '
        'Send it again from the phone or type it there. It was: $text'));
    _publish(s);
  }

  /// Works out the card for a terminal session: the tool use it waits on (from its
  /// transcript), or the folder-trust dialog (from its screen). One at a time per session.
  Future<void> _refreshTerminalPrompt(_Session s) {
    final running = s.refreshing;
    if (running != null) return running;
    final f = _computeTerminalPrompt(s).whenComplete(() => s.refreshing = null);
    s.refreshing = f;
    return f;
  }

  Future<void> _computeTerminalPrompt(_Session s) async {
    if (s.origin != SessionOrigin.external || s.answering || _disposed) return;
    final wasPending = s.trustPending;
    // What the hooks said before the screen reads below: a card they close (or a state
    // they report) meanwhile makes what this works out out of date.
    final closeSeq = s.closeSeq;
    final hookStateAt = s.hookStateAt;
    s.tailer?.pollNow(); // the transcript as it is now
    final pid = s.entry?.pid;
    final state = _stateOf(s);
    final waiting = state == SessionState.waitingQuestion ||
        state == SessionState.waitingPermission ||
        state == SessionState.waitingPlan;
    // A card a hook opened stays while the session waits (and for a short grace period,
    // as the listing may lag); hooks and the transcript close it.
    final hookCard = s.terminalPrompt;
    final hookAt = s.hookPromptAt;
    if (hookCard != null &&
        hookAt != null &&
        (waiting || DateTime.now().difference(hookAt) < hookGrace || _waiterFor(s, hookCard) != null)) {
      if (s.promptToolUseId == null) {
        final call = _pendingCall(s, hookCard.toolName, hookCard.input);
        if (call != null) s.promptToolUseId = call.toolUseId;
      }
      return;
    }
    PromptRequest? next;
    String? nextToolUseId;
    if (waiting || s.trustPending || s.pendingInstruction != null) {
      final call = waiting ? pendingToolUse(s.buffer) : null;
      nextToolUseId = call?.toolUseId;
      // A question set whose first steps were answered from the screen before the
      // transcript had it: the terminal shows a later step (or the review), so the card
      // stays the screen's step rather than the whole set again.
      String? laterStep;
      if (call != null &&
          call.name == 'AskUserQuestion' &&
          typer.supported &&
          pid != null &&
          !s.answeredTerminalPrompts.contains(call.toolUseId) &&
          s.terminalPrompt?.promptId != call.toolUseId) {
        final screen = await typer.screen(pid);
        if (screen != null && _laterQuestionStep(screen, call)) laterStep = screen;
      }
      if (laterStep != null) {
        final p = screenPrompt(laterStep, s.id);
        next = p == null || s.answeredTerminalPrompts.contains(p.promptId)
            ? null
            : (s.terminalPrompt?.promptId == p.promptId ? s.terminalPrompt : p);
      } else if (call != null) {
        if (s.answeredTerminalPrompts.contains(call.toolUseId)) {
          next = null;
        } else if (s.terminalPrompt?.promptId == call.toolUseId) {
          next = s.terminalPrompt;
        } else {
          String? always;
          if (PromptRequest.kindForTool(call.name) == PromptKind.permission && typer.supported && pid != null) {
            final screen = await typer.screen(pid);
            if (screen != null) always = alwaysOptionOn(screen);
          }
          next = promptForToolUse(call, alwaysLabel: always);
        }
      } else if (typer.supported && pid != null) {
        final screen = await typer.screen(pid);
        // A first instruction with no input box on screen: checked on their own, ahead of
        // the cards below. A session Claude Code does not list yet (stuck on a start-up
        // question) counts as waiting, and in the chain these checks never ran.
        final noBox = s.pendingInstruction != null && !s.trustPending && (screen == null || !isPromptReady(screen));
        final waited = DateTime.now().difference(s.pendingSince ?? DateTime.now());
        if (noBox && waited >= pendingGiveUp) {
          // Waited long enough: it no longer holds back a release update, nor types out of
          // the blue much later.
          _givePendingUp(
              s, s.pendingInstruction!, 'Claude Code did not show its input box for ${pendingGiveUp.inMinutes} minutes');
        } else if (noBox && !s.pendingNoticed && waited > pendingNotice) {
          // Still no input box: tell the phone (once) why nothing happens.
          s.pendingNoticed = true;
          _record(s, Notice('The first instruction is still waiting: Claude Code in the terminal on $machineName '
              'has not shown its input box. Look at that terminal; Perch types it as soon as the box shows.'));
        }
        if (screen != null && detectDialog(screen) == DialogKind.trust) {
          final t = trustPrompt(s.id, s.cwd);
          next = s.answeredTerminalPrompts.contains(t.promptId) ? null : (s.terminalPrompt ?? t);
        } else if (screen != null && (s.trustPending || s.pendingInstruction != null) && isPromptReady(screen)) {
          // Trusted at the machine (or from the phone, and the input box came late): send
          // the first instruction now. Before the waiting branch: an unlisted session counts
          // as waiting, and a ready input box means no dialog is on screen.
          s.trustPending = false;
          s.pendingSince ??= DateTime.now();
          await _typePending(s, pid); // never throws: the phone gets a notice
        } else if (screen != null && waiting) {
          // Not in the transcript yet: the card comes from the dialog on screen.
          final p = screenPrompt(screen, s.id);
          if (p == null) unawaited(_confirmScreenDrift(s, screen, state));
          next = p == null || s.answeredTerminalPrompts.contains(p.promptId)
              ? null
              : (s.terminalPrompt?.promptId == p.promptId ? s.terminalPrompt : p);
        }
      }
    }
    if (s.answering || _disposed) return;
    // A hook may have opened a card while this ran: it wins.
    if (s.hookPromptAt != null && s.hookPromptAt != hookAt) return;
    // A hook closed a card (answered at the machine, the turn moved on) or reported a new
    // state while this ran: what it saw is old. Look again once this one is done.
    if (s.closeSeq != closeSeq || s.hookStateAt != hookStateAt) {
      if (wasPending != s.trustPending) _publish(s);
      Timer.run(() {
        if (!_disposed && _sessions[s.id] == s) unawaited(_refreshTerminalPrompt(s));
      });
      return;
    }
    if (next != null && s.answeredTerminalPrompts.contains(next.promptId)) next = null;
    final changed = s.terminalPrompt?.promptId != next?.promptId || wasPending != s.trustPending;
    s
      ..terminalPrompt = next
      ..promptToolUseId = next == null ? null : nextToolUseId
      ..hookPromptAt = null;
    if (changed) _publish(s);
  }

  // ------------------------------------------------------------ usage limits

  /// A live event of [s]: Claude Code's limit message pauses it; everything is news for the
  /// limit (new work after a reset, the shape of the resumed turn).
  void _limitEvent(_Session s, ConversationEvent e) {
    if (s.readingBacklog || _disposed) return;
    limits.activity(s.id, e);
    if (limits.isPaused(s.id) || e.parentToolUseId != null) return;
    final text = switch (e) {
      AssistantText(:final text) => text,
      TurnEnded(:final isError, :final text) when isError => text,
      _ => null,
    };
    if (text == null) return;
    final now = DateTime.now();
    // An old line read late is not a limit now.
    if (e.atMs > 0 && now.millisecondsSinceEpoch - e.atMs > const Duration(minutes: 10).inMilliseconds) return;
    if (parseLimitMessage(text, now) != null) unawaited(_limitHit(s, text: text));
  }

  /// [s] hit the usage limit ([text]: what Claude Code said, if anything). A terminal Perch
  /// can read gets its screen read too (the reset, whether Claude Code waits by itself, its
  /// options menu); words about the limit Perch cannot read raise drift, never a guess.
  Future<void> _limitHit(_Session s, {String? text}) async {
    if (_disposed) return;
    final m = text == null ? null : parseLimitMessage(text, DateTime.now());
    // At once (the notification and the card), with what the message says.
    limits.hit(s.id, resetsAt: m?.resetsAt, window: m?.window, claudeWaiting: (m?.claudeWaiting ?? false) ? true : null);
    final pid = s.origin == SessionOrigin.external ? s.entry?.pid : null;
    if (pid == null || !typer.supported) return;
    if (!await canOperateCached(pid)) return;
    // The waiting lines can take a moment to show.
    LimitScreen? seen;
    String? last;
    for (var i = 0; i < 6 && !_disposed; i++) {
      last = await typer.screen(pid);
      if (last != null) {
        final r = readLimitScreen(last, DateTime.now());
        if (r.kind != LimitScreenKind.none || r.resetsAt != null) {
          seen = r;
          if (r.kind != LimitScreenKind.unreadable && r.kind != LimitScreenKind.none) break;
        }
      }
      await Future<void>.delayed(answerPoll);
    }
    if (_disposed) return;
    if (seen?.kind == LimitScreenKind.unreadable && last != null) unawaited(_limitDrift(s, last));
    final known = seen?.kind == LimitScreenKind.unreadable ? null : seen;
    if (known == null) return;
    limits.hit(s.id,
        resetsAt: known.resetsAt, window: known.window, claudeWaiting: known.claudeWaiting, menu: known.kind == LimitScreenKind.menu, refine: true);
  }

  /// A turn of [s] ended with no hook saying why: is a usage limit on its screen?
  Future<void> _limitFromScreen(_Session s) async {
    final pid = s.entry?.pid;
    if (pid == null || !typer.supported || _disposed) return;
    if (!await canOperateCached(pid)) return;
    final screen = await typer.screen(pid);
    if (screen == null || _disposed) return;
    final r = readLimitScreen(screen, DateTime.now());
    switch (r.kind) {
      case LimitScreenKind.unreadable:
        unawaited(_limitDrift(s, screen));
        limits.hit(s.id);
      case LimitScreenKind.waiting || LimitScreenKind.menu || LimitScreenKind.continuingShortly:
        limits.hit(s.id,
            resetsAt: r.resetsAt, window: r.window, claudeWaiting: r.claudeWaiting, menu: r.kind == LimitScreenKind.menu);
      case LimitScreenKind.none when r.resetsAt != null:
        limits.hit(s.id, resetsAt: r.resetsAt, window: r.window);
      default:
        break;
    }
  }

  /// Claude Code shows words about a usage limit Perch cannot read: drift, when a second
  /// look a moment later still shows them.
  Future<void> _limitDrift(_Session s, String screen) async {
    if (compatibility.driftedOn(_versionOf(s), ofSession: true)) return;
    final pid = s.entry?.pid;
    if (pid == null) return;
    await Future<void>.delayed(answerPoll);
    final again = await typer.screen(pid);
    if (again == null || _disposed || readLimitScreen(again, DateTime.now()).kind != LimitScreenKind.unreadable) return;
    compatibility.drift(
        reason: 'Claude Code shows a usage limit in words Perch cannot read.',
        version: _versionOf(s),
        ofSession: true,
        session: '${_summary(s).name} (${s.id})',
        expected: "Claude Code's usage-limit lines (Usage limit reached · limit resets <time>; Continuing automatically "
            'at <time> · Esc to cancel)',
        screen: again);
  }

  /// What the subagents still running in [sessionId] do (for the "finished" notification:
  /// a turn that handed work to a background subagent is not finished).
  @override
  List<String> runningSubagents(String sessionId) {
    final s = _sessions[sessionId];
    if (s == null) return const [];
    return [for (final a in _agentsAt(s, DateTime.now())) a.description];
  }

  /// The subagents that were running in [s]'s turn that stopped at [hitAt]: subagent calls
  /// in that turn with no result or a failed one, and those a hook reported running.
  List<AgentRun> _agentsAt(_Session s, DateTime hitAt) {
    final until = hitAt.millisecondsSinceEpoch + 5000;
    final buf = s.buffer;
    var from = 0;
    for (var i = buf.length - 1; i >= 0; i--) {
      final e = buf[i];
      if (e is UserMessage && e.parentToolUseId == null && e.atMs <= until) {
        from = i;
        break;
      }
    }
    final results = {for (final e in buf) if (e is ToolResult) e.toolUseId: e};
    final finished = {for (final e in buf) if (e is SubagentFinished) e.taskId: e.status};
    final out = <AgentRun>[];
    void add(AgentRun a) {
      if (!out.any((x) => x.sameAs(a) && x.description == a.description)) out.add(a);
    }

    for (var i = from; i < buf.length; i++) {
      final e = buf[i];
      if (e.parentToolUseId != null || e.atMs > until) continue;
      if (e is ToolCall && (e.name == 'Task' || e.name == 'Agent')) {
        final r = results[e.toolUseId];
        if (r == null || r.isError) {
          add(AgentRun(e.input['subagent_type'] is String ? e.input['subagent_type'] as String : 'general-purpose',
              e.input['description'] is String ? e.input['description'] as String : ''));
        }
      } else if (e is SubagentStarted) {
        final st = finished[e.taskId];
        if (st == null || st != 'completed') add(AgentRun(e.subagentType, e.description));
      }
    }
    for (final type in s.hookAgents.values) {
      if (!out.any((x) => x.type.toLowerCase() == type.toLowerCase())) out.add(AgentRun(type));
    }
    return out;
  }

  /// Whether [s] waits for a message now: at its input prompt with no dialog (a terminal
  /// Perch reads), not working (one Perch reaches through its inbox), idle (one Perch runs).
  Future<bool> _atPrompt(_Session s) async {
    if (s.origin == SessionOrigin.perch) {
      final c = s.claude;
      return c != null && c.isAlive && c.openPrompts.isEmpty && c.state != SessionState.working;
    }
    if (s.answering || s.terminalPrompt != null) return false;
    final pid = s.entry?.pid;
    if (pid == null) return false;
    final state = _stateOf(s);
    if (typer.supported && await canOperateCached(pid)) {
      if (state == SessionState.working) return false;
      await typer.bringForward(pid);
      final screen = await typer.screen(pid);
      return screen != null &&
          isIdlePrompt(screen) &&
          !isUsageLimitMenu(screen) &&
          await _autoBox(pid, screen) != _AutoBox.draft;
    }
    return state != SessionState.working &&
        state != SessionState.waitingQuestion &&
        state != SessionState.waitingPermission &&
        state != SessionState.waitingPlan;
  }

  LimitSessionKind _limitKind(String id) {
    final s = _sessions[id];
    if (s != null && s.origin == SessionOrigin.perch) {
      return (s.claude?.isAlive ?? false) ? LimitSessionKind.perchRun : LimitSessionKind.none;
    }
    final e = s?.entry ?? _externals[id];
    final pid = e?.pid;
    if (e == null || pid == null || !e.summary.live || (s?.hookEnded ?? false)) return LimitSessionKind.none;
    if (typer.supported && (_operable[pid] ?? true)) return LimitSessionKind.terminal;
    return (inbox?.supported ?? false) ? LimitSessionKind.inbox : LimitSessionKind.watchOnly;
  }


  // ------------------------------------------------------------ hooks

  bool _hookStateFresh(_Session s) {
    final at = s.hookStateAt;
    return s.hookState != null && at != null && DateTime.now().difference(at) < hookGrace;
  }

  /// The session's state: what a hook said a moment ago, else what Claude Code lists.
  SessionState? _stateOf(_Session s) => _hookStateFresh(s) ? s.hookState : s.entry?.summary.state;

  void _setHookState(_Session s, SessionState state, {String? reason}) {
    s
      ..hookState = state
      ..hookReason = reason
      ..hookStateAt = DateTime.now();
  }

  void _dropCard(_Session s) {
    s
      ..terminalPrompt = null
      ..promptToolUseId = null
      ..hookPromptAt = null;
  }

  /// Closes the open card (answered at the machine, or the turn moved on): it is not
  /// offered again.
  void _closeCard(_Session s) {
    final p = s.terminalPrompt;
    if (p == null) return;
    s.answeredTerminalPrompts.add(p.promptId);
    final tuid = s.promptToolUseId;
    if (tuid != null) s.answeredTerminalPrompts.add(tuid);
    s.closeSeq++;
    _dropCard(s);
  }

  /// A turn ended or a new one began: cards named after their content (`screen:<hash>`,
  /// `hook:<hash>`) are forgotten as answered, so the very same request in a later turn is
  /// a new card. Tool use ids are unique and stay.
  static void _turnBoundary(_Session s) =>
      s.answeredTerminalPrompts.removeWhere((id) => id.startsWith('screen:') || id.startsWith('hook:'));

  static bool _sameJson(Object? a, Object? b) {
    if (a is Map && b is Map) {
      if (a.length != b.length) return false;
      for (final k in a.keys) {
        if (!b.containsKey(k) || !_sameJson(a[k], b[k])) return false;
      }
      return true;
    }
    if (a is List && b is List) {
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (!_sameJson(a[i], b[i])) return false;
      }
      return true;
    }
    return a == b;
  }

  /// The waiting hook for card [p], if any.
  _HookWaiter? _waiterFor(_Session s, PromptRequest p) {
    for (final w in s.hookWaiters) {
      if (w.tool == p.toolName && _sameJson(w.input, p.input)) return w;
    }
    return null;
  }

  /// Lets go (with no answer) every waiting hook whose card is no longer open: answered at
  /// the machine, the tool ran, the turn ended.
  void _releaseHookWaiters(_Session s) {
    if (s.hookWaiters.isEmpty) return;
    final p = s.terminalPrompt;
    for (final w in s.hookWaiters.toList()) {
      if (p == null || w.tool != p.toolName || !_sameJson(w.input, p.input)) {
        s.hookWaiters.remove(w);
        w.finish(null);
      }
    }
  }

  /// Whether a `PermissionRequest` hook of the session is waiting for the phone.
  bool isHoldingHook(String sessionId) => _sessions[sessionId]?.hookWaiters.isNotEmpty ?? false;

  /// The `decision` Claude Code takes from a `PermissionRequest` hook for [answer] (the
  /// same shape Perch answers its own sessions with).
  static Map<String, dynamic> _hookDecision(PromptRequest p, PromptAnswer answer, _HookWaiter w) {
    switch (answer) {
      case QuestionAnswer(:final answers):
        return {
          'behavior': 'allow',
          'updatedInput': {...w.input, 'answers': answers},
        };
      case PermissionAnswer(:final allow, :final always, :final message):
        final s = w.suggestions;
        return allow
            ? {
                'behavior': 'allow',
                'updatedInput': w.input,
                if (always && s is List && s.isNotEmpty) 'updatedPermissions': s,
              }
            : {'behavior': 'deny', 'message': (message == null || message.isEmpty) ? 'Denied by user' : message};
      case PlanAnswer(:final approve, :final feedback):
        if (approve) {
          // As the terminal's first "Yes, and use auto mode": the plan as received (Claude
          // Code injected its text and file) and the session switched to auto mode.
          return {
            'behavior': 'allow',
            'updatedInput': w.input,
            'updatedPermissions': [
              {'type': 'setMode', 'mode': 'auto', 'destination': 'session'}
            ],
          };
        }
        return {'behavior': 'deny', 'message': (feedback == null || feedback.isEmpty) ? 'Keep planning' : feedback};
    }
  }

  /// A waiting `PermissionRequest` hook (see hooks.dart): opens the card as [handleHook]
  /// does, then, for a terminal session Perch cannot type into, waits until the phone
  /// answers it (returns the hook's output with the decision) or the card closes some
  /// other way, or [limit] passes (returns null: Claude Code's dialog decides). Every other
  /// session gets null at once.
  Future<Map<String, dynamic>?> holdPermissionHook(Map<String, dynamic> j, {Duration? limit}) async {
    await handleHook(j);
    if (_disposed || j['hook_event_name'] != 'PermissionRequest') return null;
    final claudeId = j['session_id'];
    final tool = j['tool_name'];
    final input = j['tool_input'];
    if (claudeId is! String || tool is! String || input is! Map || _perchRun(claudeId)) return null;
    final s = await _hookSession(claudeId);
    final pid = s?.entry?.pid;
    // Only a session with a terminal dialog: a background one denies at once without a
    // decision, and must not wait for the phone.
    if (s == null || pid == null || s.entry?.interactive != true || _disposed) return null;
    if (!typer.supported || await typer.canOperate(pid)) return null;
    final p = s.terminalPrompt;
    final toolInput = input.cast<String, dynamic>();
    if (p == null || p.toolName != tool || !_sameJson(p.input, toolInput)) return null;
    final w = _HookWaiter(tool, toolInput, j['permission_suggestions']);
    s.hookWaiters.add(w);
    final timer = Timer(limit ?? perchHookHold, () {
      s.hookWaiters.remove(w);
      w.finish(null);
    });
    final decision = await w.done.future;
    timer.cancel();
    s.hookWaiters.remove(w);
    if (decision == null) return null;
    return {
      'hookSpecificOutput': {'hookEventName': 'PermissionRequest', 'decision': decision},
    };
  }

  /// The tool use in the transcript that waits for a result and matches [tool] and [input].
  ToolCall? _pendingCall(_Session s, String tool, Map<String, dynamic> input) {
    final done = {for (final e in s.buffer) if (e is ToolResult) e.toolUseId};
    for (final e in s.buffer.reversed) {
      if (e is ToolCall && e.name == tool && !done.contains(e.toolUseId) && _sameJson(e.input, input)) return e;
    }
    return null;
  }

  Future<List<SessionSummary>>? _listing;
  final Map<String, DateTime> _unknownLookedUp = {};

  /// One `claude agents --json` at a time for hooks about sessions not seen yet.
  Future<void> _refreshListing() => _listing ??= list().whenComplete(() => _listing = null);

  bool _perchRun(String claudeId) => _sessions.values
      .any((s) => s.origin == SessionOrigin.perch && (s.claude?.claudeSessionId ?? s.claudeId) == claudeId);

  /// The watched terminal session a hook is about, learning it from the listing if needed.
  Future<_Session?> _hookSession(String claudeId) async {
    _Session? known() {
      final s = _sessions[claudeId];
      if (s != null) return s.origin == SessionOrigin.external ? s : null;
      // A session first listed as pid:<pid> (before its folder was trusted).
      final early = _sessions.values
          .where((x) => x.origin == SessionOrigin.external && x.id.startsWith('pid:') && x.claudeId == claudeId)
          .firstOrNull;
      if (early != null) return early;
      final e = _externals[claudeId];
      return e == null ? null : _watch(e);
    }

    final s = known();
    if (s != null || _sessions.containsKey(claudeId)) return s;
    final last = _unknownLookedUp[claudeId];
    if (last != null && DateTime.now().difference(last) < const Duration(seconds: 2)) {
      // Looked up a moment ago: no new listing, but the one that lookup started may still
      // be running (it may well find the session).
      final running = _listing ?? _listRunning;
      if (running == null) return null;
      try {
        await running;
      } catch (_) {}
      return _disposed ? null : known();
    }
    _unknownLookedUp[claudeId] = DateTime.now();
    await _refreshListing();
    return known();
  }

  /// Opens [p] as the session's card unless it is already open or was answered.
  void _openHookCard(_Session s, PromptRequest p, {String? toolUseId}) {
    if (s.answering) return;
    final answered = s.answeredTerminalPrompts;
    if (answered.contains(p.promptId) || (toolUseId != null && answered.contains(toolUseId))) return;
    final cur = s.terminalPrompt;
    if (cur != null && (cur.promptId == p.promptId || (toolUseId != null && s.promptToolUseId == toolUseId))) {
      s.hookPromptAt ??= DateTime.now();
      return;
    }
    s
      ..terminalPrompt = p
      ..promptToolUseId = toolUseId
      ..hookPromptAt = DateTime.now();
  }

  static SessionState _waitingFor(PromptKind k) => switch (k) {
        PromptKind.question => SessionState.waitingQuestion,
        PromptKind.plan => SessionState.waitingPlan,
        PromptKind.permission => SessionState.waitingPermission,
      };

  /// A Claude Code hook's input (see hooks.dart). Opens and closes cards and updates the
  /// session's state at once; the 5-second listing stays the safety net.
  Future<void> handleHook(Map<String, dynamic> j) async {
    if (_disposed || isSelfTestHook(j)) return;
    final event = j['hook_event_name'];
    final claudeId = j['session_id'];
    if (claudeId is String && _selfTestIds.contains(claudeId)) return;
    // Without a session id or event the hook cannot be tied to a session of this host: a
    // synthetic or foreign payload is no evidence that Claude Code changed.
    if (event is! String || event.isEmpty || claudeId is! String || claudeId.isEmpty) return;
    if (!perchHookEvents.containsKey(event) || _perchRun(claudeId)) return;
    final tool = j['tool_name'];
    final input = j['tool_input'];
    final needsTool = event == 'PreToolUse' || event == 'PermissionRequest' || event == 'PostToolUse';
    final missing = needsTool && (tool is! String || tool.isEmpty || input is! Map)
        ? 'tool_name and tool_input'
        : event == 'PreToolUse' && (j['tool_use_id'] is! String || (j['tool_use_id'] as String).isEmpty)
            ? 'tool_use_id'
            : event == 'Notification' && j['notification_type'] is! String
                ? 'notification_type'
                : null;
    final s = await _hookSession(claudeId);
    if (s == null || _disposed) return;
    if (missing != null) {
      _hookDrift(s, j, missing);
      return;
    }
    final toolInput = input is Map ? input.cast<String, dynamic>() : <String, dynamic>{};
    switch (event) {
      case 'PreToolUse':
        final id = j['tool_use_id'] as String;
        final kind = PromptRequest.kindForTool(tool as String);
        if (kind == PromptKind.permission) return;
        s.tailer?.pollNow();
        _openHookCard(s, promptForToolUse(ToolCall(id, tool, toolInput)), toolUseId: id);
        if (s.terminalPrompt?.promptId == id) _setHookState(s, _waitingFor(kind));
      case 'PermissionRequest':
        if (!await _permissionFromHook(s, tool as String, toolInput, j['permission_suggestions'])) return;
      case 'PostToolUse':
        final p = s.terminalPrompt;
        final id = j['tool_use_id'];
        if (p != null &&
            ((id is String && (p.promptId == id || s.promptToolUseId == id)) ||
                (p.toolName == tool && _sameJson(p.input, toolInput)))) {
          _closeCard(s);
        }
        if (s.terminalPrompt == null) _setHookState(s, SessionState.working);
      case 'Stop':
        _closeCard(s);
        _turnBoundary(s);
        s.stopRequestedAt = null;
        _setHookState(s, SessionState.idle);
        limits.turnEnded(s.id);
      case 'StopFailure':
        // The turn ended on an API error; a usage limit pauses the session.
        _closeCard(s);
        _turnBoundary(s);
        s.stopRequestedAt = null;
        _setHookState(s, SessionState.idle);
        if (j['error'] == 'rate_limit') {
          final text = j['last_assistant_message'] is String ? j['last_assistant_message'] as String : null;
          unawaited(_limitHit(s, text: text));
        }
      case 'UserPromptSubmit':
        _closeCard(s);
        _turnBoundary(s);
        _setHookState(s, SessionState.working);
        final prompt = j['prompt'] is String ? j['prompt'] as String : null;
        limits.ownerPrompt(s.id, prompt);
      case 'SessionEnd':
        // Right after a hand-back the end is the host's own copy's (the listing still drops
        // the terminal's session if that is what ended).
        final back = s.handedBackAt;
        if (back != null && DateTime.now().difference(back) < handBackEndGrace) return;
        _closeCard(s);
        s.stopRequestedAt = null;
        s.hookEnded = true;
      case 'SessionStart':
        s.hookEnded = false;
        _setHookState(s, SessionState.idle);
      case 'SubagentStart':
        if (s.terminalPrompt == null) _setHookState(s, SessionState.working);
        final type = j['agent_type'] is String ? j['agent_type'] as String : '';
        if (j['agent_id'] is String) s.hookAgents[j['agent_id'] as String] = type;
        limits.agentStarted(s.id, AgentRun(type));
      case 'SubagentStop':
        // Says nothing about the main session (seen live arriving after its Stop).
        if (j['agent_id'] is String) s.hookAgents.remove(j['agent_id'] as String);
      case 'Notification':
        final type = j['notification_type'] as String;
        final message = j['message'] is String ? j['message'] as String : '';
        if (type == 'idle_prompt') {
          if (s.terminalPrompt == null) _setHookState(s, SessionState.idle);
        } else if (type == 'permission_prompt') {
          if (s.terminalPrompt == null) _setHookState(s, SessionState.waitingPermission);
        } else if (type == 'quota_auto_resume_fired') {
          // Claude Code continued by itself after the reset.
          _record(s, Notice(message.isEmpty ? 'Usage limit reset · Claude Code continued' : message));
          _setHookState(s, SessionState.working);
          limits.claudeContinued(s.id);
        } else if (type == 'quota_auto_resume_stale' || type == 'quota_auto_resume_disabled') {
          // It waits for Enter, or gave up waiting: Perch acts as if it never waited.
          if (message.isNotEmpty) _record(s, Notice(message));
          limits.claudeStopped(s.id);
        } else if (type.startsWith('quota_')) {
          if (message.isNotEmpty) _record(s, Notice(message));
          if (!type.contains('warn')) {
            _setHookState(s, SessionState.blocked, reason: message.isEmpty ? null : message);
            unawaited(_limitHit(s, text: message));
          }
        } else {
          return;
        }
    }
    _publish(s);
  }

  /// A permission request (or a question / plan approval asked through one): its card,
  /// named after the waiting tool use in the transcript when it is there already.
  /// Returns false when nothing changed.
  Future<bool> _permissionFromHook(_Session s, String tool, Map<String, dynamic> input, Object? suggestions) async {
    final cur = s.terminalPrompt;
    if (cur != null && cur.toolName == tool && _sameJson(cur.input, input)) {
      s.hookPromptAt ??= DateTime.now();
      return false;
    }
    s.tailer?.pollNow();
    final call = _pendingCall(s, tool, input);
    final id = call?.toolUseId ?? 'hook:${s.id}:${(tool + jsonEncode(input)).hashCode.toRadixString(16)}';
    if (s.answeredTerminalPrompts.contains(id)) return false;
    final kind = PromptRequest.kindForTool(tool);
    String? always;
    if (kind == PromptKind.permission) {
      // Read the screen once to learn whether the terminal offers "Yes, and …". When the
      // dialog is not drawn yet, Claude Code's own suggestions say the same.
      final seq = s.closeSeq;
      final pid = s.entry?.pid;
      final screen = pid != null && typer.supported ? await typer.screen(pid) : null;
      if (s.closeSeq != seq || _disposed) return false;
      if (screen != null && detectDialog(screen) == DialogKind.permission) {
        always = alwaysOptionOn(screen);
      } else {
        if (suggestions is List && suggestions.isNotEmpty) always = "Yes, and don't ask again";
        if (screen != null && screenDrift(screen) != null) {
          unawaited(_confirmScreenDrift(s, screen, SessionState.waitingPermission));
        }
      }
    }
    _openHookCard(s, promptForToolUse(ToolCall(id, tool, input), alwaysLabel: always), toolUseId: call?.toolUseId);
    if (s.terminalPrompt?.promptId == id) _setHookState(s, _waitingFor(kind));
    return true;
  }

  /// A hook about [s] (a session of this host) without the fields Perch needs: Claude Code
  /// changed what it sends. Shown, not stored: anything on the machine can post a hook.
  void _hookDrift(_Session s, Map<String, dynamic> j, String missing) {
    final event = j['hook_event_name'] is String ? j['hook_event_name'] as String : 'unknown';
    compatibility.drift(
      reason: 'A Claude Code hook ($event) arrived without the fields Perch needs.',
      version: _versionOf(s),
      ofSession: true,
      persist: false,
      session: '${_summary(s).name} (${s.id})',
      expected: '$missing; it had: ${(j.keys.toList()..sort()).join(', ')}',
    );
  }

  static String _expectedFor(SessionState? state) => switch (state) {
        SessionState.waitingQuestion => 'a question',
        SessionState.waitingPlan => 'a plan approval',
        SessionState.waitingPermission => 'a permission request',
        _ => 'a dialog',
      };

  /// Raises drift when [screen] shows a dialog Perch cannot read and a second look a
  /// moment later still does (a dialog that was mid-change or went away is not drift).
  Future<void> _confirmScreenDrift(_Session s, String screen, SessionState? waitingFor) async {
    if (screenDrift(screen) == null && !_unreadableQuestion(screen, s.id)) return;
    if (compatibility.driftedOn(_versionOf(s), ofSession: true)) return;
    final pid = s.entry?.pid;
    if (pid == null || !typer.supported) return;
    await Future<void>.delayed(answerPoll);
    final again = await typer.screen(pid);
    if (again == null || _disposed) return;
    final why = screenDrift(again) ??
        (_unreadableQuestion(again, s.id) ? 'Claude Code shows a question Perch cannot read.' : null);
    if (why == null) return;
    compatibility.drift(
        reason: why,
        version: _versionOf(s),
        ofSession: true,
        session: '${_summary(s).name} (${s.id})',
        expected: _expectedFor(waitingFor),
        screen: again);
  }

  /// Whether [screen] shows a step of [call]'s question set after its first question: a
  /// later question, or the review (which lists every question, the first one too).
  static bool _laterQuestionStep(String screen, ToolCall call) => laterQuestionStep(screen, call.input['questions']);

  /// A dialog recognised as a question whose text or options cannot be read.
  static bool _unreadableQuestion(String screen, String sessionId) =>
      detectDialog(screen) == DialogKind.question && screenPrompt(screen, sessionId) == null;

  /// Whether the stop-check hooks are installed (see hooks.dart); without them Stop
  /// cannot reach a terminal Perch cannot press Esc in.
  bool stopHooks = true;

  /// How long a Stop waits for the session's next tool step.
  static const stopRequestLife = Duration(minutes: 2);

  /// Interrupts the session's current work. A terminal session gets Esc in its terminal,
  /// as the owner would press it. A terminal with no adapter (VS Code, Cursor, iTerm2, …)
  /// stops at its next tool step through the stop-check hooks, or at once when it is
  /// waiting on a permission request held for the phone. [CannotType] when neither works.
  Future<void> interrupt(String sessionId) async {
    final s = _sessions[sessionId];
    if (s != null && s.origin == SessionOrigin.perch) return s.claude?.interrupt();
    final e = s?.entry ?? _externals[sessionId];
    if (e == null) throw NoSuchSession(sessionId);
    final pid = e.pid;
    if (pid == null || !typer.supported) throw CannotType('This terminal cannot be operated from Perch on this machine.');
    if (await typer.canOperate(pid)) {
      if (!await withTyping(pid, () => typer.keys(pid, ConsoleKeys.escape))) {
        throw CannotType('Could not press Esc in the terminal session.');
      }
      return;
    }
    final watched = s ?? _watch(e);
    final p = watched.terminalPrompt;
    final w = p == null ? null : _waiterFor(watched, p);
    if (p != null && w != null) {
      // Waiting on a request held for the phone: refuse it and interrupt, as Esc would.
      w.finish({'behavior': 'deny', 'message': 'Stopped from Perch', 'interrupt': true});
      watched.hookWaiters.remove(w);
      watched.answeredTerminalPrompts.add(p.promptId);
      final tuid = watched.promptToolUseId;
      if (tuid != null) watched.answeredTerminalPrompts.add(tuid);
      _dropCard(watched);
      _publish(watched);
      return;
    }
    if (!stopHooks) {
      throw CannotType('Stop needs the newer Perch hooks on this machine: run perch_host hooks install.');
    }
    // Nothing running: nothing to stop (a request left over would stop the next turn).
    if (_stateOf(watched) == SessionState.idle) return;
    watched.stopRequestedAt = DateTime.now();
  }

  /// A stop check (`PreToolUse` or `PostToolBatch`, see hooks.dart): answers at once.
  /// When Stop was pressed for the session, the hook output that ends the turn (and, before
  /// a tool, refuses that tool); otherwise null.
  Map<String, dynamic>? stopCheck(Map<String, dynamic> j) {
    final claudeId = j['session_id'];
    final event = j['hook_event_name'];
    if (claudeId is! String || event is! String) return null;
    final s = _sessions[claudeId] ??
        _sessions.values.where((x) => x.origin == SessionOrigin.external && x.claudeId == claudeId).firstOrNull;
    final at = s?.stopRequestedAt;
    if (s == null || at == null) return null;
    s.stopRequestedAt = null;
    if (DateTime.now().difference(at) > stopRequestLife) return null;
    // Claude Code runs no Stop hook for a turn a hook ended: say idle now.
    _closeCard(s);
    _setHookState(s, SessionState.idle);
    _publish(s);
    return {
      'continue': false,
      'stopReason': 'Stopped from Perch',
      if (event == 'PreToolUse')
        'hookSpecificOutput': {
          'hookEventName': 'PreToolUse',
          'permissionDecision': 'deny',
          'permissionDecisionReason': 'Stopped from Perch',
        },
    };
  }

  Future<void> stop(String sessionId) async {
    final s = _sessions[sessionId];
    if (s != null && s.origin == SessionOrigin.perch) {
      await s.claude?.stop();
      _publish(s);
      return;
    }
    final e = s?.entry ?? _externals[sessionId];
    if (e == null) throw NoSuchSession(sessionId);
    if (e.pid == null) throw ReadOnlySession();
    await external.killPid(e.pid!);
    limits.forget(sessionId);
  }

  // ------------------------------------------------------------ rename, delete, resume

  /// The longest session name Perch sets.
  static const maxNameLength = 100;

  static final _uuid = RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');

  /// What Perch knows of a session for rename, delete and resume.
  ({_Session? s, ExternalEntry? entry, SessionSummary? ended, String? claudeId, String cwd, int? pid, bool running})
      _target(String id) {
    final s = _sessions[id];
    final entry = s?.entry ?? _externals[id];
    // An older conversation the phone saw in Not running (from the search index), never
    // opened here: known from now on, as when it is opened.
    if (s == null && entry == null && !_ended.containsKey(id) && !_deleted.contains(id)) _openOldConversation(id);
    final ended = _ended[id];
    if (s == null && entry == null && ended == null) throw NoSuchSession(id);
    final child = s?.origin == SessionOrigin.perch ? s?.claude : null;
    final pid = s?.origin == SessionOrigin.perch ? child?.pid : entry?.pid;
    final running = (child != null && child.isAlive) || (s?.origin != SessionOrigin.perch && entry?.pid != null);
    return (
      s: s,
      entry: entry,
      ended: ended?.summary,
      claudeId: s?.claude?.claudeSessionId ??
          s?.claudeId ??
          entry?.claudeSessionId ??
          ended?.claudeId ??
          (pid == null ? null : registeredSessionId(pid)),
      cwd: s?.cwd ?? entry?.summary.cwd ?? ended?.summary.cwd ?? '',
      pid: pid,
      running: running,
    );
  }

  /// The Claude Code session id of the live session with process id [pid], from Claude
  /// Code's own registry (`<config dir>/sessions/<pid>.json`), or null.
  String? registeredSessionId(int pid) {
    try {
      final sep = Platform.pathSeparator;
      final f = File('${_configDir ?? claudeConfigDir()}${sep}sessions$sep$pid.json');
      final j = jsonDecode(f.readAsStringSync());
      if (j is Map && j['pid'] == pid && j['sessionId'] is String) return j['sessionId'] as String;
    } catch (_) {}
    return null;
  }

  /// Whether Claude Code's registry in [configDir] has the running process [pid].
  static bool _registeredIn(String configDir, int pid) {
    try {
      final sep = Platform.pathSeparator;
      final j = jsonDecode(File('$configDir${sep}sessions$sep$pid.json').readAsStringSync());
      return j is Map && j['pid'] == pid;
    } catch (_) {
      return false;
    }
  }

  /// Whether Claude Code lists [claudeId] as running right now (also a session Perch has
  /// not seen yet, such as one the owner just resumed).
  Future<bool> _listedRunning(String claudeId) async =>
      (await external.listEntries()).any((e) => e.claudeSessionId == claudeId && e.pid != null);

  static String _checkedName(String raw) {
    final name = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (name.isEmpty) throw ArgumentError('Enter a name');
    if (name.length > maxNameLength) throw ArgumentError('At most $maxNameLength characters');
    return name;
  }

  /// Renames a session for Claude Code too. A running session gets `/rename <name>` typed
  /// into its terminal (Claude Code's own command; only where Perch can type, and only
  /// while Claude waits for input). A session that is not running gets what Claude Code's
  /// own rename writes: a `custom-title` and an `agent-name` line at the end of its
  /// conversation (the resume list reads the first, a resumed session the second) and the
  /// `<id>/custom-title.json` beside it. Returns the name set.
  Future<String> rename(String sessionId, String rawName) async {
    final name = _checkedName(rawName);
    final t = _target(sessionId);
    final cid = t.claudeId;
    if (t.running) {
      final pid = t.pid;
      if (t.s?.origin == SessionOrigin.perch || pid == null) {
        throw StateError('Perch cannot rename a session it runs itself. Rename it after it ends.');
      }
      if (!typer.supported || !await typer.canOperate(pid)) {
        throw CannotType('Perch cannot type /rename into the terminal this session runs in. '
            'Type /rename $name there, or rename it from Perch after it ends.');
      }
      await withTyping(pid, () async {
        // Warp reads only the tab in front; the input box shows mid-turn too (type-ahead),
        // so only an idle prompt will do.
        await typer.bringForward(pid);
        final screen = await typer.screen(pid);
        if (screen == null || !isIdlePrompt(screen) || detectDialog(screen) != DialogKind.none) {
          throw StateError('Claude is busy or waiting for an answer: rename the session when it is idle.');
        }
        final outcome = await typeMessageInto(typer, pid, '/rename $name');
        if (outcome == TypeOutcome.notTyped) throw CannotType('Could not type /rename into the terminal.');
        if (outcome != TypeOutcome.sent) throw typingError(outcome, what: '/rename');
      });
      final watched = t.s;
      if (watched != null) {
        watched.customTitle = name;
        _publish(watched);
      }
      return name;
    }
    if (cid == null || !_uuid.hasMatch(cid)) throw StateError('Claude Code has no conversation saved for this session.');
    if (await _listedRunning(cid)) {
      throw StateError('This session is running again: rename it in its terminal or try again.');
    }
    final file = findTranscript(cid, configDir: _configDir);
    if (file == null) throw StateError('Claude Code has no conversation saved for this session.');
    final lines = '${jsonEncode({'type': 'custom-title', 'customTitle': name, 'sessionId': cid})}\n'
        '${jsonEncode({'type': 'agent-name', 'agentName': name, 'sessionId': cid})}\n';
    final raf = file.openSync(mode: FileMode.append);
    try {
      final len = raf.lengthSync();
      var lead = '';
      if (len > 0) {
        raf.setPositionSync(len - 1);
        if (raf.readByteSync() != 10) lead = '\n';
      }
      raf.writeStringSync('$lead$lines');
      raf.flushSync();
    } finally {
      raf.closeSync();
    }
    try {
      final side = Directory('${file.parent.path}${Platform.pathSeparator}$cid');
      side.createSync(recursive: true);
      File('${side.path}${Platform.pathSeparator}custom-title.json').writeAsStringSync(jsonEncode({'customTitle': name}));
    } catch (_) {
      // The resume list falls back to the transcript.
    }
    _titles.remove(cid);
    final s = t.s;
    if (s != null) {
      s.customTitle = name;
      _publish(s);
    }
    final ended = _ended[sessionId];
    if (ended != null) {
      _ended[sessionId] = (summary: ended.summary.copyWith(name: name), claudeId: ended.claudeId);
      if (!_disposed) _sessionUpdates.add(_ended[sessionId]!.summary);
    }
    return name;
  }

  /// [model] as Model… takes it: null for the default (null, empty or `default`).
  static String? _modelName(String? model) {
    final m = model?.trim() ?? '';
    return (m.isEmpty || m.toLowerCase() == 'default') ? null : m;
  }

  /// What Model… types into a terminal session for [model].
  static String modelCommand(String? model) => '/model ${_modelName(model) ?? 'default'}';

  /// Switches a running session's model ([model] null, empty or `default`: the default).
  /// A session the host runs gets it directly; a terminal session gets `/model <name>`
  /// typed (only where Perch can type, and only while Claude waits for input). Returns a
  /// line for the phone.
  Future<String> setModel(String sessionId, String? model) async {
    final name = _modelName(model);
    if (name != null && !validModelName(name)) throw ArgumentError('Not a model name: $name');
    final said = name == null ? 'Model: your default' : 'Model: $name';
    final t = _target(sessionId);
    if (!t.running) throw StateError('This session is not running: choose its model when it starts again.');
    final s = t.s;
    if (s != null && s.origin == SessionOrigin.perch) {
      await s.claude!.setModel(name, timeout: modelConfirmWait);
      s.model = name;
      _publish(s);
      return said;
    }
    final pid = t.pid;
    final command = modelCommand(model);
    if (pid == null || !typer.supported || !await typer.canOperate(pid)) {
      throw CannotType('Perch cannot type into the terminal this session runs in. Type $command there.');
    }
    // `/model <name>` also saves the default for new sessions in the settings of the
    // session's own config folder; Perch can put it back only in the folder it watches.
    // Claude Code registers a running session (`sessions/<pid>.json`) only in its own.
    final configDir = _configDir ?? claudeConfigDir();
    if (!_registeredIn(configDir, pid)) {
      throw StateError('This session uses another Claude Code settings folder than Perch, which could not put '
          'your default model back after the switch. Type $command in its terminal.');
    }
    // One switch at a time per settings file (each puts back the default it found, so a
    // second one started meanwhile would take the first one's model for the default),
    // and nothing else typed into this session meanwhile.
    final settings = File('$configDir${Platform.pathSeparator}settings.json');
    return _serially(_settingsLocks, settings.absolute.path.toLowerCase(),
        () => withTyping(pid, () => _typeModel(pid, name, command, settings, said)));
  }

  /// Model… switches waiting for one another, by settings file (shared by every manager in
  /// this process). Inside it, the session's shared typing lock (`withTyping`): messages,
  /// card answers and Model… wait for one another.
  static final _settingsLocks = <String, Future<void>>{};

  /// Runs [body] after every earlier [body] queued under [key] in [locks] has finished.
  static Future<T> _serially<T>(Map<String, Future<void>> locks, String key, Future<T> Function() body) async {
    final earlier = locks[key];
    final done = Completer<void>();
    locks[key] = done.future;
    try {
      if (earlier != null) await earlier;
      return await body();
    } finally {
      done.complete();
      if (identical(locks[key], done.future)) locks.remove(key);
    }
  }

  Future<String> _typeModel(int pid, String? name, String command, File settings, String said) async {
    // Warp reads only the tab in front: a tab behind is brought forward first (typing
    // would switch to it anyway). A screen that can be read where it is (Terminal.app,
    // tmux, Warp's front tab) is checked first, so a busy session's tab is not switched to.
    var screen = await typer.screen(pid);
    if (screen == null) {
      await typer.bringForward(pid);
      screen = await typer.screen(pid);
    }
    if (screen == null) throw CannotType('Perch cannot read this terminal right now. Type $command there.');
    if (!isIdlePrompt(screen) || detectDialog(screen) != DialogKind.none) {
      throw StateError('Claude is busy or waiting for an answer: switch the model when it is idle.');
    }
    // The default as it is now, to put back after the switch. Read it before typing:
    // Claude Code may be writing the file this moment (try again for a while); a file
    // Perch cannot read is never taken for "no default".
    var before = _defaultModelIn(settings);
    final readBy = DateTime.now().add(modelSaveWait);
    while (!before.readable && DateTime.now().isBefore(readBy)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      before = _defaultModelIn(settings);
    }
    if (!before.readable) {
      throw StateError('Perch cannot read your Claude Code settings (settings.json) right now, so it could not put '
          'your default model back after the switch. Try again, or type $command in the terminal.');
    }
    final defaultBefore = before.model;
    // What the screen shows before typing: only a newer answer is this one's.
    final answersBefore = _modelAnswers.allMatches(screen).length;
    final answeredBefore = _answeredPart(screen);
    // Claude Code may ask to confirm ("Switch model?": the next reply re-reads the whole
    // conversation on the new model). The owner asked for the switch: choose Yes. Then its
    // answer: "Set model to … and saved as your default for new sessions" (2.1.326). The
    // phone hears "done" only when that answer shows.
    String? answer;
    Object? failure;
    StackTrace? failedAt;
    // Whether keys reached the terminal, and whether an Enter may have (Claude Code may
    // then have saved the model as the default, whatever the typing reported).
    var landed = false;
    var entered = false;
    try {
      final outcome = await typeMessageInto(typer, pid, command);
      landed = outcome != TypeOutcome.notTyped;
      entered = outcome == TypeOutcome.sent || outcome == TypeOutcome.partial || outcome == TypeOutcome.typedNotSent;
      // Nothing typed, or pasted with no Enter (a dialog opened, the owner's draft): told
      // as for a message; nothing to watch.
      if (!entered) throw typingError(outcome, what: command);
      final end = DateTime.now().add(modelConfirmWait);
      var confirmed = false;
      String? last;
      while (answer == null && DateTime.now().isBefore(end)) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        final now = await typer.screen(pid);
        if (now == null) continue;
        last = now;
        if (!confirmed && isModelSwitchConfirm(now)) {
          if (!await typer.keys(pid, '1')) throw CannotType('Could not confirm $command in the terminal.');
          confirmed = true;
          continue;
        }
        answer = _newModelAnswer(now, answersBefore, answeredBefore);
      }
      if (answer == null) {
        // Never leave the session in Claude Code's question: Esc cancels it ("Esc to cancel").
        if (last != null && isModelSwitchConfirm(last)) {
          await typer.keys(pid, ConsoleKeys.escape);
          final after = await typer.screen(pid);
          if (after != null && isModelSwitchConfirm(after)) {
            throw StateError('Claude Code asks "Switch model?" in the terminal and Perch could not answer it: '
                'answer it there.');
          }
        }
        // The typing itself did not end cleanly: say so as for a message.
        if (outcome != TypeOutcome.sent) throw typingError(outcome, what: command);
        throw StateError('Claude Code did not confirm the switch to ${name ?? 'your default'}: '
            'check the terminal, or type $command there.');
      }
    } catch (e, st) {
      failure = e;
      failedAt = st;
    }
    // Model… switches this session only: put the owner's default for new sessions back
    // whenever keys reached the terminal (also when the switch was not confirmed: Claude
    // Code may have saved it anyway). Its save may come a moment after its answer: waited
    // for, unless the answer says nothing was saved (or no Enter was pressed).
    String? warning;
    if (landed) {
      final quick = !entered || (answer != null && !_modelSaved.hasMatch(answer));
      warning = await _restoreDefaultModel(settings, defaultBefore, wait: quick ? Duration.zero : modelSaveWait);
    }
    if (failure != null) {
      if (warning == null) Error.throwWithStackTrace(failure, failedAt!);
      throw switch (failure) {
        CannotType(:final message) => CannotType('$message $warning'),
        TypedNotSent(:final message) => TypedNotSent('$message $warning'),
        TerminalShowsDialog(:final message) => TerminalShowsDialog('$message $warning'),
        StateError(:final message) => StateError('$message $warning'),
        _ => StateError('$failure $warning'),
      };
    }
    return warning == null ? said : '$said. $warning';
  }

  /// Claude Code's answers to `/model` (2.1.326).
  static final _modelAnswers = RegExp(r'Set model to|Kept model as');

  /// An answer that says the model was saved as the default ("… and saved as your default
  /// for new sessions", 2.1.326).
  static final _modelSaved = RegExp(r'\bsaved\b', caseSensitive: false);

  /// [screen] up to the end of its last `/model` answer (null: none shows). Unchanged after
  /// typing means the screen has not moved on: its last answer is an earlier one.
  static String? _answeredPart(String screen) {
    final all = _modelAnswers.allMatches(screen).toList();
    if (all.isEmpty) return null;
    final eol = screen.indexOf('\n', all.last.start);
    return screen.substring(0, eol < 0 ? screen.length : eol).trimRight();
  }

  /// The answer to the `/model` just typed on [screen], or null: the last answer, below the
  /// last `/model` command on the screen, and newer than the answers shown before typing
  /// ([before] of them, the screen up to the last being [answeredBefore]): more of them now,
  /// or the screen up to the last one changed (a screen that scrolled the earlier ones away
  /// has no more than before). A wrapped answer is joined with its continuation lines.
  static String? _newModelAnswer(String screen, int before, String? answeredBefore) {
    final all = _modelAnswers.allMatches(screen).toList();
    if (all.isEmpty) return null;
    final at = screen.lastIndexOf('/model ');
    if (at >= 0 && all.last.start < at) return null;
    if (all.length <= before && _answeredPart(screen) == answeredBefore) return null;
    final lines = screen.substring(all.last.start).split('\n');
    final answer = [lines.first.trim()];
    for (final l in lines.skip(1).take(3)) {
      final t = l.trim();
      if (t.isEmpty || !l.startsWith(' ') || RegExp(r'^[❯>●⎿─│]').hasMatch(t)) break;
      answer.add(t);
    }
    return answer.join(' ');
  }

  /// The `model` in Claude Code's user settings: its value as JSON text, or null when the
  /// file or the key is absent. Not [readable]: the file exists but is not a JSON object
  /// (Claude Code writing it this moment, or broken); its model is then unknown.
  static ({bool readable, String? model}) _defaultModelIn(File settings) {
    final String text;
    try {
      if (!settings.existsSync()) return (readable: true, model: null);
      text = settings.readAsStringSync();
    } catch (_) {
      return (readable: false, model: null);
    }
    try {
      final j = jsonDecode(text);
      if (j is! Map) return (readable: false, model: null);
      return (readable: true, model: j.containsKey('model') ? jsonEncode(j['model']) : null);
    } catch (_) {
      return (readable: false, model: null);
    }
  }

  /// A model as JSON text ([_defaultModelIn]) for the phone.
  static String _shownModel(String? json) {
    if (json == null) return "none (Claude Code's own default)";
    try {
      final v = jsonDecode(json);
      if (v is String) return v;
    } catch (_) {}
    return json;
  }

  /// Waits (up to [wait]) for Claude Code to save the new default, then writes [before]
  /// back (removing the key when there was none). Only `model` changes; the file keeps
  /// Claude Code's own layout (2-space JSON). Never writes a file it could not read, and
  /// never over a change written meanwhile (read again just before; tried again on it).
  /// Returns null when the default is as it was, or what the owner should know.
  Future<String?> _restoreDefaultModel(File settings, String? before, {required Duration wait}) async {
    final end = DateTime.now().add(wait);
    var now = _defaultModelIn(settings);
    while ((!now.readable || now.model == before) && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      now = _defaultModelIn(settings);
    }
    final was = _shownModel(before);
    final back = before == null ? 'remove "model"' : 'set "model" back to "$was"';
    if (!now.readable) {
      return 'Perch could not put your default model back: it cannot read your Claude Code settings.json, '
          'so new sessions may start on the model you chose. Check it there ($back).';
    }
    if (now.model == before) return null;
    for (var tries = 0; tries < 3; tries++) {
      try {
        final text = settings.readAsStringSync();
        final j = jsonDecode(text) as Map<String, dynamic>;
        if ((j.containsKey('model') ? jsonEncode(j['model']) : null) == before) return null;
        if (before == null) {
          j.remove('model');
        } else {
          j['model'] = jsonDecode(before);
        }
        beforeModelRestoreWrite?.call();
        _replaceFile(settings, '${const JsonEncoder.withIndent('  ').convert(j)}\n', unchangedFrom: text);
        return null;
      } on _ChangedMeanwhile {
        continue;
      } catch (_) {
        break;
      }
    }
    return 'Perch could not put your default model back: your default for new sessions is now '
        '${_shownModel(_defaultModelIn(settings).model)}. In Claude Code\'s settings.json, $back.';
  }

  /// Called just before the restored settings are written (tests: a write by Claude Code
  /// at that moment).
  void Function()? beforeModelRestoreWrite;

  /// Replaces [file]'s content in one step: a new file beside it (same folder, same
  /// permissions) renamed over it, so Claude Code's settings watcher never reads a
  /// half-written file. A link is followed: the file it points to is replaced.
  ///
  /// With [unchangedFrom]: the file is read again just before the rename, and nothing is
  /// replaced when it no longer holds that text ([_ChangedMeanwhile]).
  static void _replaceFile(File file, String text, {String? unchangedFrom}) {
    final real = File(file.resolveSymbolicLinksSync());
    final sep = Platform.pathSeparator;
    final name = real.uri.pathSegments.last;
    final temp = File('${real.parent.path}$sep.$name.perch-$pid-${DateTime.now().microsecondsSinceEpoch}.tmp');
    try {
      temp.writeAsStringSync(text, flush: true);
      if (!Platform.isWindows) {
        final mode = real.statSync().mode & 0xfff;
        final r = Process.runSync('chmod', [mode.toRadixString(8), temp.path]);
        if (r.exitCode != 0) throw FileSystemException('Could not set the permissions', temp.path);
      }
      if (unchangedFrom != null && real.readAsStringSync() != unchangedFrom) throw const _ChangedMeanwhile();
      temp.renameSync(real.path);
    } catch (_) {
      try {
        if (temp.existsSync()) temp.deleteSync();
      } catch (_) {}
      rethrow;
    }
  }

  /// How long Perch waits for Claude Code to save a switched model as the default.
  Duration modelSaveWait = const Duration(seconds: 2);

  /// How long after typing `/model` Perch watches for Claude Code's question and answer.
  Duration modelConfirmWait = const Duration(seconds: 8);

  /// How long a session being deleted may take to end.
  Duration endTimeout = const Duration(seconds: 10);

  /// Deletes a session for Claude Code too: ends it if it runs (and waits until its
  /// process is gone), then removes exactly what belongs to that Claude Code session id:
  /// its conversation (`projects/<folder>/<id>.jsonl`, in every project folder that has
  /// one), the folder beside it (`<id>/`: subagent conversations, tool results, the name
  /// file), and `file-history/<id>`, `session-env/<id>`, `tasks/<id>` in Claude Code's
  /// folder. Returns how many files and folders were removed.
  Future<int> delete(String sessionId) async {
    final t = _target(sessionId);
    final cid = t.claudeId;
    if (cid != null && !_uuid.hasMatch(cid)) throw StateError('Not a Claude Code session id: $cid');
    if (cid == null && t.running) {
      throw StateError("Claude Code has not said this session's id yet, so nothing was ended or deleted. Try again "
          'in a moment.');
    }
    if (t.running) {
      final s = t.s;
      if (s != null && s.origin == SessionOrigin.perch) {
        await s.claude?.stop();
      } else if (t.pid != null) {
        await external.killPid(t.pid!);
        final end = DateTime.now().add(endTimeout);
        while (await external.pidAlive(t.pid!)) {
          if (DateTime.now().isAfter(end)) throw StateError('The session did not end, so nothing was deleted.');
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
    }
    if (cid != null && await _listedRunning(cid)) {
      throw StateError('This session is running again, so nothing was deleted.');
    }
    var removed = 0;
    if (cid != null) {
      final sep = Platform.pathSeparator;
      final root = _configDir ?? claudeConfigDir();
      final projects = Directory('$root${sep}projects');
      final targets = <FileSystemEntity>[];
      if (projects.existsSync()) {
        for (final d in projects.listSync(followLinks: false).whereType<Directory>()) {
          targets
            ..add(File('${d.path}$sep$cid.jsonl'))
            ..add(Directory('${d.path}$sep$cid'));
        }
      }
      for (final dir in const ['file-history', 'session-env', 'tasks']) {
        targets.add(Directory('$root$sep$dir$sep$cid'));
      }
      for (final e in targets) {
        try {
          if (e.existsSync()) {
            e.deleteSync(recursive: true);
            removed++;
          }
        } catch (_) {}
      }
      _titles.remove(cid);
    }
    final s = _sessions[sessionId];
    if (s != null) {
      for (final w in s.hookWaiters) {
        w.finish(null);
      }
      s.hookWaiters.clear();
      await _stopTailer(s);
      await _detachClaude(s);
      _sessions.remove(sessionId);
    }
    _externals.remove(sessionId);
    _ended.remove(sessionId);
    _deleted.add(sessionId);
    limits.forget(sessionId);
    if (cid != null) _deleted.add(cid);
    return removed;
  }

  /// Deleted session ids: never listed again (Claude Code may list an ended background
  /// session for a while).
  final Set<String> _deleted = {};

  /// Resumes a session that is not running in a new terminal window on this machine
  /// (`claude --resume <id>` in its folder: Terminal.app on the Mac, a console window on
  /// Windows), as a session started from the phone. Returns its summary once Claude Code
  /// lists it. It runs on [accountId]; null: the account it ran on before (when Perch
  /// started it and that account is still here), else the machine's active account.
  Future<SessionSummary> resume(String sessionId, {String? accountId}) async {
    final t = _target(sessionId);
    if (t.running) throw StateError('This session is already running.');
    final cid = t.claudeId;
    if (cid == null || !_uuid.hasMatch(cid)) throw StateError('Claude Code has no conversation saved for this session.');
    if (!typer.supported) throw StateError('Perch cannot open a terminal window on this machine.');
    if (t.cwd.isEmpty || !Directory(t.cwd).existsSync()) {
      throw StateError("This session's folder no longer exists: ${t.cwd}");
    }
    if (findTranscript(cid, configDir: _configDir) == null) {
      throw StateError('Claude Code has no conversation saved for this session.');
    }
    final previous = accounts?.accountOf(cid);
    final account = _startAccount(accountId ??
        (previous != null && (previous == machineLoginAccountId || accounts?.byId(previous) != null) ? previous : null));
    final environment = await _environmentFor(account);
    final before = {
      for (final e in await external.listEntries())
        if (e.pid != null) e.pid!
    };
    await _openWindow(TerminalLaunch(
      cwd: t.cwd,
      executable: launcher.executable,
      args: [...launcher.leadingArgs, '--resume', cid],
      environment: environment,
    ));
    final deadline = DateTime.now().add(terminalStartTimeout);
    ExternalEntry? found;
    while (true) {
      found = (await external.listEntries())
          .where((e) =>
              e.interactive &&
              e.pid != null &&
              !before.contains(e.pid) &&
              (e.claudeSessionId == cid || (e.claudeSessionId == null && _samePath(e.summary.cwd, t.cwd))))
          .firstOrNull;
      if (found != null || DateTime.now().isAfter(deadline)) break;
      await Future<void>.delayed(terminalPoll);
    }
    if (found == null) {
      throw StateError('Claude Code did not start in a terminal window within ${terminalStartTimeout.inSeconds} seconds.');
    }
    _ended.remove(sessionId);
    final old = _sessions[sessionId];
    if (old != null && old.origin == SessionOrigin.perch && !(old.claude?.isAlive ?? false)) {
      await _detachClaude(old);
      _sessions.remove(sessionId);
    }
    _externals[found.summary.id] = found;
    _notePidOwner(found);
    final s = _watch(found)
      ..accountId = account
      ..claudeId ??= cid;
    if (account != null) accounts?.recordSession(cid, account);
    _publish(s);
    return _summary(s);
  }

  /// Moves a session to another account (decision 3: only when the owner switches that
  /// session). A running one is ended first (its conversation is kept), then its
  /// conversation is resumed in a new terminal window under [accountId]'s token. Claude
  /// Code cannot change the account of a running session to a stored token (`/login` signs
  /// in afresh in a browser and replaces the machine's own login).
  Future<SessionSummary> switchAccount(String sessionId, String accountId) async {
    final a = accounts;
    if (a == null) throw StateError('This Perch host does not support accounts.');
    _startAccount(accountId);
    await a.tokenFor(accountId); // an expired or unreadable account fails before anything ends
    final t = _target(sessionId);
    final cid = t.claudeId;
    if (cid == null || !_uuid.hasMatch(cid)) {
      throw StateError("Claude Code has not saved this session's conversation yet, so it cannot move to another account.");
    }
    if (!typer.supported) throw StateError('Perch cannot open a terminal window on this machine.');
    if (findTranscript(cid, configDir: _configDir) == null) {
      throw StateError('Claude Code has no conversation saved for this session.');
    }
    if (t.running) {
      final s = t.s;
      if (s != null && s.origin == SessionOrigin.perch) {
        await s.claude?.stop();
      } else if (t.pid != null) {
        await external.killPid(t.pid!);
        final end = DateTime.now().add(endTimeout);
        while (await external.pidAlive(t.pid!) || await _listedRunning(cid)) {
          if (DateTime.now().isAfter(end)) throw StateError('The session did not end, so it was not moved.');
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
      }
      await list(); // it is listed as not running now
    }
    // Ending first is deliberate: two Claude Code processes on one conversation would both
    // write its transcript. When the resume then fails, the ended session stays listed (its
    // conversation is kept) and the owner is told exactly how to pick it up again.
    final SessionSummary moved;
    try {
      moved = await resume(sessionId, accountId: accountId);
    } catch (e) {
      if (!t.running) rethrow;
      final why = e is StateError ? e.message : '$e';
      throw StateError('$why The session was ended and its conversation is kept: resume it from its menu, or at '
          'the machine run claude --resume $cid in ${t.cwd}.');
    }
    // A new id after the move: the push notifier carries the phone's mutes over.
    if (moved.id != sessionId) onSessionMoved?.call(sessionId, moved.id);
    return moved;
  }

  /// A session moved to another account came back under a new id (the push notifier
  /// carries the phone's mutes over).
  void Function(String from, String to)? onSessionMoved;

  /// The usage-limit card's Switch account: every session the limit paused moves to
  /// [accountId] (ended and resumed under its token), then Perch continues each one as
  /// after a reset. [makeDefault]: new sessions on this machine start on it too.
  Future<void> switchLimitedTo(String accountId, {bool makeDefault = false}) async {
    final a = accounts;
    if (a == null) throw StateError('This Perch host does not support accounts.');
    final l = limits.current;
    if (l == null || l.sessions.isEmpty) throw StateError('No session is paused by a usage limit.');
    _startAccount(accountId);
    await a.tokenFor(accountId);
    if (makeDefault) a.setActive(accountId);
    final failed = <String>[];
    for (final x in l.sessions) {
      limits.beginMove(x.id);
      try {
        final moved = await switchAccount(x.id, accountId);
        limits.moved(x.id, moved.id);
      } catch (e) {
        limits.moveFailed(x.id);
        failed.add('${x.name.isEmpty ? 'A session' : x.name} (${e is StateError ? e.message : e})');
      }
    }
    if (failed.isNotEmpty) {
      throw StateError("Couldn't move to ${a.labelOf(accountId)}: ${failed.join('; ')}");
    }
  }

  /// Stops Perch sessions and kills outside ones; returns how many.
  Future<int> killAll() async {
    var n = 0;
    for (final s in _sessions.values.toList()) {
      if (s.origin != SessionOrigin.perch) continue;
      final c = s.claude;
      if (c == null) continue;
      if (c.state == SessionState.finished || c.state == SessionState.stopped) continue;
      await c.stop();
      _publish(s);
      n++;
    }
    await list();
    final outside = [
      for (final e in _externals.values) e,
      for (final s in _sessions.values)
        if (s.origin == SessionOrigin.external && s.entry != null) s.entry!,
    ];
    for (final e in outside) {
      if (e.pid == null) continue;
      await external.killPid(e.pid!);
      n++;
    }
    return n;
  }

  Future<void> dispose() async {
    _disposed = true;
    _olderTimer?.cancel();
    await limits.dispose();
    for (final s in _sessions.values) {
      for (final w in s.hookWaiters) {
        w.finish(null);
      }
      s.hookWaiters.clear();
    }
    for (final s in _sessions.values) {
      await _stopTailer(s);
      await _detachClaude(s);
    }
    await _sessionUpdates.close();
    await _events.close();
    await _promptsOpened.close();
    await _promptsClosed.close();
    await _usageUpdates.close();
    await _usageLimits.close();
  }
}

/// The session manager as the usage-limit tracker sees it.
/// What an input box means for Perch's own text: empty (or grey text), the owner's draft
/// (or unknown text, for now), or unknown text that the session's inbox can go around.
enum _AutoBox { clear, draft, inbox }

class _LimitAdapter implements LimitSessions {
  final SessionManager m;
  _LimitAdapter(this.m);

  _Session? _s(String id) {
    final s = m._sessions[id];
    if (s != null) return s;
    final e = m._externals[id];
    return e == null ? null : m._watch(e);
  }

  int? _pid(String id) {
    final s = m._sessions[id];
    return s?.origin == SessionOrigin.external ? (s?.entry?.pid) : (s == null ? m._externals[id]?.pid : null);
  }

  @override
  LimitSessionKind kindOf(String id) => m._limitKind(id);

  @override
  String nameOf(String id) {
    final n = m.summaryOf(id)?.name.trim();
    return n == null || n.isEmpty ? 'A session' : n;
  }

  @override
  String get machineName => m.machineName;

  @override
  Future<String?> screenOf(String id) async {
    final pid = _pid(id);
    if (pid == null || !m.typer.supported) return null;
    return m.typer.screen(pid);
  }

  @override
  Future<bool> keys(String id, String keys) async {
    final pid = _pid(id);
    if (pid == null || !m.typer.supported) return false;
    return m.withTyping(pid, () async {
      await m.typer.bringForward(pid);
      return m.typer.keys(pid, keys);
    });
  }

  @override
  Future<bool> typeLine(String id, String text) async {
    final pid = _pid(id);
    if (pid == null || !m.typer.supported) return false;
    return m.withTyping(pid, () async {
      await m.typer.bringForward(pid);
      return await typeMessageInto(m.typer, pid, text) == TypeOutcome.sent;
    });
  }

  @override
  Future<T> exclusive<T>(String id, Future<T> Function() body) {
    final pid = _pid(id);
    return pid == null ? body() : m.withTyping(pid, body);
  }

  @override
  Future<bool> atPrompt(String id) async {
    final s = _s(id);
    return s != null && await m._atPrompt(s);
  }

  @override
  int? ownerPromptAt(String id) {
    final s = m._sessions[id];
    return s?.lastPromptAtMs ?? m._transcriptFacts(s?.claudeId ?? m._externals[id]?.claudeSessionId)?.promptAt;
  }

  @override
  Future<void> send(String id, String text) => m.send(id, text, automatic: true);

  @override
  void note(String id, String text) {
    final s = _s(id);
    if (s != null) m._record(s, Notice(text));
  }

  @override
  List<AgentRun> agentsAt(String id, DateTime hitAt) {
    final s = m._sessions[id];
    return s == null ? const [] : m._agentsAt(s, hitAt);
  }

  @override
  UsageSnapshot? get usage => m._usage;
}
