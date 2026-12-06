// Decides when the owner's phone is told something, seals what it is told, and hands it
// to the relay (POST /m/<machine id>/push). The relay, FCM and Google see only the sealed
// payload and an opaque per-session collapse key.
//
// Notified: a card opens (question, permission, plan); a session is blocked; a usage
// limit is hit; a turn finishes (any session).
// Not notified: while the owner is at the machine, that is, used its keyboard or mouse in
// the last 60 seconds (a locked machine counts as idle). Where that cannot be read, a
// session the owner typed into at the terminal in the last 2 minutes (a
// `UserPromptSubmit` hook whose prompt Perch did not type) instead. Never to a device that
// shows that session in the foreground right now. The same rule holds for "usage is back"
// and "resumed without the subagent"; only the relay owner's shared-pool warning goes
// regardless (once per threshold, about no session). Muting a session is per phone: the
// app drops those notifications itself.
// Withdrawn: when the card is answered anywhere, or the session moves on.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:perch_protocol/perch_protocol.dart';

import 'compatibility.dart' show CompatibilityTracker;
import 'host_state.dart';
import 'inbox.dart' show isPerchInboxPrompt;
import 'input_idle.dart' show InputIdleReader, PerchKeyLog;
import 'session_manager.dart' show trustReason;
import 'terminal_prompts.dart' show trustFolderTool;

/// What the notifier watches (the session manager).
abstract interface class PushSource {
  Stream<({String sessionId, PromptRequest prompt})> get promptsOpened;
  Stream<({String sessionId, String promptId})> get promptsClosed;
  Stream<SessionSummary> get sessionUpdates;
  Stream<String> get usageLimits;
  SessionSummary? summaryOf(String sessionId);

  /// What the subagents still running in [sessionId] do (their short descriptions; empty
  /// strings when they have none). Empty when none run.
  List<String> runningSubagents(String sessionId);
}

/// The first few words of a subagent's description, for a notification.
String shortTask(String description, {int words = 4}) {
  final w = description.trim().split(RegExp(r'\s+')).where((x) => x.isNotEmpty).toList();
  if (w.length <= words) return w.join(' ');
  return '${w.take(words).join(' ')}…';
}

/// "finished", or what the turn handed to subagents still running when it ended.
String finishedWhat(List<String> subagents) {
  if (subagents.isEmpty) return pushWhat(PushKinds.finished);
  final what = subagents.map(shortTask).firstWhere((d) => d.isNotEmpty, orElse: () => '');
  final who = subagents.length == 1 ? 'a subagent' : '${subagents.length} subagents';
  return what.isEmpty ? 'handed work to $who' : 'handed work to $who · $what';
}

/// Posts [body] to [uri]; returns the HTTP status and the answer (replaced in tests).
typedef PushPoster = Future<({int status, String body})> Function(Uri uri, Map<String, String> headers, String body);

Future<({int status, String body})> defaultPushPoster(Uri uri, Map<String, String> headers, String body) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final req = await client.postUrl(uri).timeout(const Duration(seconds: 15));
    headers.forEach(req.headers.set);
    req.add(utf8.encode(body));
    final res = await req.close().timeout(const Duration(seconds: 20));
    final answer = await utf8.decoder.bind(res).join();
    return (status: res.statusCode, body: answer);
  } finally {
    client.close(force: true);
  }
}

/// The words after `<session name>: `.
String pushWhat(String kind, {PromptRequest? prompt}) {
  switch (kind) {
    case PushKinds.question:
      final qs = prompt?.input['questions'];
      final n = qs is List ? qs.length : 1;
      return n <= 1 ? 'asked a question' : 'asked $n questions';
    case PushKinds.permission:
      return 'wants permission to use ${prompt?.toolName ?? 'a tool'}';
    case PushKinds.plan:
      return 'has a plan to approve';
    case PushKinds.usageLimit:
      return 'hit a usage limit';
    case PushKinds.finished:
      return 'finished';
    case PushKinds.resumedChanged:
      return 'resumed without the subagent';
    default:
      return 'is blocked';
  }
}

class _Shown {
  final String kind;

  /// Null for one restored after a restart (its words are not kept on disk).
  String? body;
  String? promptId;

  /// Read from the state folder at start and not seen again yet.
  bool restored;
  _Shown(this.kind, this.body, this.promptId, {this.restored = false});
}

/// The file in the state folder that lists the notifications the phones show (session id,
/// kind, card id: no words), so a restarted host can still withdraw them.
const pushShownFile = 'push-shown.json';

class PushNotifier {
  final PushSource source;
  final HostState state;

  /// The notification title (the app shows its own alias for the machine instead, if any).
  String machineName;
  final PushPoster poster;

  /// How long a reason to notify must hold before the notification goes (a card answered
  /// at once is not worth a buzz), and how long a withdraw waits for a follow-up card.
  final Duration settle;

  /// Typing at the terminal silences that session for this long (only where [inputIdle]
  /// cannot be read).
  final Duration terminalQuiet;

  /// The time since the machine's last keyboard or mouse input (null reader, or a null
  /// answer: unknown, the [terminalQuiet] rule applies).
  final InputIdleReader? inputIdle;

  /// Keyboard or mouse input this recent means the owner is at the machine: nothing is sent.
  final Duration deskActive;

  /// When Perch itself pressed keys in a terminal (that input is not the owner's).
  final PerchKeyLog? perchKeys;

  /// After a restart, how long the sessions get to show their cards again before the
  /// notifications left from before are checked (and withdrawn when nothing holds them).
  final Duration restoreGrace;

  /// A card or a blocked session not told because the owner was at the
  /// machine is checked again this often while it holds, at most [rechecks] times: told
  /// once the owner has left. Not a finished turn (the owner saw it end) nor a usage limit
  /// (it cannot tell when it is over; "usage is back" follows when it is).
  final Duration recheck;
  final int rechecks;

  /// A post that failed (no answer, 5xx, 429) is tried again after each of these.
  final List<Duration> retryDelays;
  final DateTime Function() _clock;

  /// One line per notification sent or withdrawn (the console), without its text.
  final void Function(String line)? log;

  /// False while remote access is stopped: nothing is sent.
  bool enabled = true;

  /// Devices that show [sessionId] in the foreground now (the server knows).
  Iterable<String> Function(String sessionId) focusedDevices = (_) => const [];

  PushNotifier({
    required this.source,
    required this.state,
    required this.machineName,
    PushPoster? poster,
    this.settle = const Duration(milliseconds: 1500),
    this.terminalQuiet = const Duration(minutes: 2),
    this.inputIdle,
    this.deskActive = const Duration(seconds: 60),
    this.perchKeys,
    this.restoreGrace = const Duration(seconds: 45),
    this.recheck = const Duration(minutes: 1),
    this.rechecks = 10,
    this.retryDelays = const [Duration(seconds: 5), Duration(seconds: 30)],
    DateTime Function()? clock,
    this.log,
  })  : poster = poster ?? defaultPushPoster,
        _clock = clock ?? DateTime.now;

  final List<StreamSubscription<dynamic>> _subs = [];
  final Map<String, Map<String, PromptRequest>> _open = {};
  final Map<String, SessionState> _states = {};
  final Map<String, _Shown> _shown = {};
  final Map<String, Timer> _pendingNotify = {};
  final Map<String, Timer> _pendingWithdraw = {};
  final Map<String, Timer> _recheckTimers = {};

  /// What became of each open card's notification: true told (or kept on the phone as the
  /// same words), false not told (the owner was at the machine). A card missing here was
  /// never decided: its wait was replaced by a newer reason in the same session.
  final Map<String, Map<String, bool>> _fate = {};

  /// A withdraw was called off by a new reason: the same text need not buzz again.
  final Set<String> _kept = {};
  final List<({String text, DateTime at})> _perchTexts = [];
  final Map<String, DateTime> _typedAt = {};
  final Map<String, DateTime> _limitAt = {};

  /// The ids each session had before it moved (newest first): a mute set on a phone under
  /// an older id still holds (in memory: a restart forgets them).
  final Map<String, List<String>> _formerIds = {};
  /// Each device's posts, one after another.
  final Map<String, Future<void>> _queues = {};
  final Map<String, int> _generation = {};

  void start() {
    _restore();
    _subs
      ..add(source.promptsOpened.listen((p) => _promptOpened(p.sessionId, p.prompt)))
      ..add(source.promptsClosed.listen((p) => _promptClosed(p.sessionId, p.promptId)))
      ..add(source.sessionUpdates.listen(_sessionUpdated))
      ..add(source.usageLimits.listen(_usageLimit));
  }

  // ------------------------------------------------------------ what the phones show, on disk

  File get _shownFile => File('${state.directory}${Platform.pathSeparator}$pushShownFile');
  Timer? _restoreTimer;

  void _restore() {
    try {
      final f = _shownFile;
      if (!f.existsSync()) return;
      final j = jsonDecode(f.readAsStringSync());
      final list = j is Map ? j['shown'] : null;
      if (list is! List) return;
      for (final e in list) {
        if (e is! Map) continue;
        final sid = e['sessionId'], kind = e['kind'], promptId = e['promptId'];
        if (sid is! String || kind is! String || sid.isEmpty) continue;
        _shown[sid] = _Shown(kind, null, promptId is String ? promptId : null, restored: true);
      }
    } catch (e) {
      log?.call('Push: could not read $pushShownFile: $e');
    }
    if (_shown.isNotEmpty) _restoreTimer = Timer(restoreGrace, _sweepRestored);
  }

  void _save() {
    try {
      final f = _shownFile;
      final tmp = File('${f.path}.tmp');
      tmp.writeAsStringSync(jsonEncode({
        'shown': [
          for (final e in _shown.entries)
            {'sessionId': e.key, 'kind': e.value.kind, if (e.value.promptId != null) 'promptId': e.value.promptId},
        ],
      }));
      tmp.renameSync(f.path);
    } catch (e) {
      log?.call('Push: could not write $pushShownFile: $e');
    }
  }

  /// The grace after a restart is over: a notification from before that nothing holds now
  /// (its card did not show again, the session moved on or is gone) is withdrawn.
  void _sweepRestored() {
    _restoreTimer = null;
    if (_disposed) return;
    for (final e in _shown.entries.toList()) {
      final shown = e.value;
      if (!shown.restored) continue;
      final sid = e.key;
      final st = source.summaryOf(sid)?.state;
      final holds = switch (shown.kind) {
        _ when sid == usageLimitPushId => true, // usageCleared withdraws it
        _ when sid == driftPushId => _driftShows(),
        _ when shown.promptId != null => false, // its card was not found again
        PushKinds.blocked || PushKinds.usageLimit => st == SessionState.blocked,
        PushKinds.finished => st == SessionState.idle || st == SessionState.finished,
        PushKinds.resumedChanged => st != null && st != SessionState.stopped,
        _ => false,
      };
      shown.restored = false;
      if (!holds) _scheduleWithdraw(sid);
    }
  }

  // ------------------------------------------------------------ what Perch and the owner do

  static String _norm(String s) => s.trim().replaceAll(RegExp(r'\s+'), ' ');

  /// Perch is about to type or send [text] (a message, or a new session's first
  /// instruction): its `UserPromptSubmit` hook is not the owner at the terminal.
  void perchTyping(String text) {
    final now = _clock();
    _perchTexts
      ..removeWhere((t) => now.difference(t.at) > terminalQuiet)
      ..add((text: _norm(text), at: now));
  }

  /// A Claude Code hook's input (the server passes every one).
  void onHook(Map<String, dynamic> j) {
    if (j['hook_event_name'] != 'UserPromptSubmit') return;
    final sid = j['session_id'];
    if (sid is! String || sid.isEmpty) return;
    final now = _clock();
    // A phone message delivered through the inbox (terminals Perch cannot type into):
    // the owner is away, not at the terminal.
    if (j['prompt'] is String && isPerchInboxPrompt(j['prompt'] as String)) return;
    final prompt = j['prompt'] is String ? _norm(j['prompt'] as String) : null;
    _perchTexts.removeWhere((t) => now.difference(t.at) > terminalQuiet);
    final i = prompt == null ? -1 : _perchTexts.indexWhere((t) => t.text == prompt);
    if (i >= 0) {
      _perchTexts.removeAt(i);
    } else {
      _typedAt[sid] = now;
    }
  }

  bool _ownerAtTerminal(String sid) {
    final t = _typedAt[sid];
    return t != null && _clock().difference(t) < terminalQuiet;
  }

  /// Whether the owner is at the machine: recent keyboard or mouse input; where that
  /// cannot be read, recent typing at this session's terminal.
  Future<bool> _ownerAtMachine(String sid) async {
    Duration? idle;
    try {
      idle = await inputIdle?.call();
    } catch (_) {}
    if (idle != null) {
      if (idle >= deskActive) return false;
      final keys = perchKeys;
      // The last input was Perch typing a phone message or answering a card: it hides the
      // owner's, so the owner's input sampled when Perch began decides (else the terminal rule).
      if (keys != null && keys.covers(_clock().subtract(idle))) {
        final owner = keys.ownerInput;
        if (owner != null) return _clock().difference(owner) < deskActive;
        return _ownerAtTerminal(sid);
      }
      return true;
    }
    return _ownerAtTerminal(sid);
  }

  // ------------------------------------------------------------ reasons

  static String _cardKind(PromptRequest p) => p.toolName == trustFolderTool
      ? PushKinds.blocked
      : switch (p.kind) {
          PromptKind.question => PushKinds.question,
          PromptKind.permission => PushKinds.permission,
          PromptKind.plan => PushKinds.plan,
        };

  void _promptOpened(String sid, PromptRequest p) {
    (_open[sid] ??= {})[p.promptId] = p;
    final shown = _shown[sid];
    // Found again after a restart (the card the phone shows; its id may be a new one for
    // the same card): no second buzz.
    if (shown != null &&
        shown.restored &&
        (shown.promptId == p.promptId || (shown.promptId != null && shown.kind == _cardKind(p)))) {
      shown
        ..restored = false
        ..promptId = p.promptId
        ..body = _bodyFor(sid, _cardKind(p), p);
      (_fate[sid] ??= {})[p.promptId] = true;
      _save();
      return;
    }
    _scheduleCard(sid, p);
  }

  void _scheduleCard(String sid, PromptRequest p) =>
      _schedule(sid, _cardKind(p), prompt: p, holds: () => _open[sid]?.containsKey(p.promptId) ?? false);

  void _promptClosed(String sid, String promptId) {
    _open[sid]?.remove(promptId);
    _fate[sid]?.remove(promptId);
    if (_shown[sid]?.promptId == promptId) _reconsider(sid);
  }

  static bool _busy(SessionState? s) =>
      s == SessionState.working ||
      s == SessionState.waitingQuestion ||
      s == SessionState.waitingPermission ||
      s == SessionState.waitingPlan;

  void _sessionUpdated(SessionSummary s) {
    final sid = s.id;
    final prev = _states[sid];
    final now = s.state;
    _states[sid] = now;
    final shown = _shown[sid];
    if (now == SessionState.blocked && prev != SessionState.blocked) {
      final limit = _limitAt[sid];
      final byLimit = limit != null && _clock().difference(limit) < const Duration(seconds: 30);
      // The folder-trust card says it; a usage limit has its own words.
      if (s.reason != trustReason && !byLimit) {
        _schedule(sid, PushKinds.blocked, holds: () => _states[sid] == SessionState.blocked);
      }
    }
    if (now != SessionState.blocked &&
        shown != null &&
        (shown.kind == PushKinds.blocked || shown.kind == PushKinds.usageLimit) &&
        shown.promptId == null) {
      _scheduleWithdraw(sid);
    }
    if (_busy(prev) && (now == SessionState.idle || now == SessionState.finished)) {
      _schedule(sid, PushKinds.finished,
          holds: () => _states[sid] == SessionState.idle || _states[sid] == SessionState.finished);
    }
    if (shown?.kind == PushKinds.finished && now == SessionState.working) _scheduleWithdraw(sid);
    if (now == SessionState.stopped && shown != null) _scheduleWithdraw(sid);
  }

  void _usageLimit(String sid) {
    _limitAt[sid] = _clock();
    _schedule(sid, PushKinds.usageLimit, holds: () => true);
  }

  /// [from] runs on as [to] (ended and resumed under a new id, e.g. on another account): its
  /// notifications name the earlier ids, so a phone that muted it under one keeps it quiet.
  void sessionMoved(String from, String to) {
    if (from == to) return;
    _formerIds[to] = [from, ...?_formerIds.remove(from)].where((x) => x != to).toList();
  }

  Map<String, List<String>> _formersOf(Iterable<String> ids) => {
        for (final id in ids)
          if (_formerIds[id] case final f? when f.isNotEmpty) id: f,
      };

  // ------------------------------------------------------------ usage limits

  /// The machine's usage limit reset with [sessionIds] still paused: one notification for
  /// the machine ("Usage is back · 2 sessions paused"), with Continue and Open in the app.
  /// Sent only while the owner is away, like a session's notifications: at the machine
  /// (recent keyboard or mouse input; where that cannot be read, a session typed into at its
  /// terminal in the last 2 minutes is left out) they see the sessions there. Muting is the
  /// phone's.
  Future<void> usageBack(List<String> sessionIds) async {
    final away = [
      for (final s in sessionIds)
        if (!await _ownerAtMachine(s)) s
    ];
    if (away.isEmpty || _disposed) return;
    final body = 'Usage is back · ${away.length} ${away.length == 1 ? 'session' : 'sessions'} paused';
    final posted = _post(
      PushNote(
        title: machineName,
        body: body,
        machineId: state.machineId,
        sessionId: usageLimitPushId,
        kind: PushKinds.usageBack,
        sessionIds: away,
        formerIds: _formersOf(away),
      ),
      usageLimitPushId,
    );
    if (posted) _setShown(usageLimitPushId, _Shown(PushKinds.usageBack, body, null));
  }

  void _setShown(String sid, _Shown shown) {
    _shown[sid] = shown;
    _save();
  }

  /// The machine's limit is over (every session resumed): its notification goes.
  void usageCleared() {
    if (_shown.remove(usageLimitPushId) == null) return;
    _save();
    _post(PushNote(machineId: state.machineId, sessionId: usageLimitPushId, kind: PushKinds.withdraw), usageLimitPushId,
        withdraw: true);
  }

  /// [sessionId] resumed after the limit but not the same way: [text] is the note
  /// ("Resumed without the subagent"). Not to a device showing that session (its toast says
  /// it); the app drops it for a muted session, and while it is in front (the toast). Not
  /// while the owner is at the machine (like a session's notifications).
  Future<void> resumedChanged(String sessionId, String text) async {
    if (_disposed || await _ownerAtMachine(sessionId) || _disposed) return;
    final name = source.summaryOf(sessionId)?.name.trim();
    final what = text.isEmpty ? pushWhat(PushKinds.resumedChanged) : '${text[0].toLowerCase()}${text.substring(1)}';
    final body = '${name == null || name.isEmpty ? 'A session' : name} $what';
    final posted = _post(
      PushNote(
          title: machineName, body: body, machineId: state.machineId, sessionId: sessionId, kind: PushKinds.resumedChanged,
          formerIds: _formersOf([sessionId])),
      sessionId,
      except: focusedDevices(sessionId).toList(),
    );
    if (posted) _setShown(sessionId, _Shown(PushKinds.resumedChanged, body, null));
  }

  /// The relay's shared pool is [percent]% used today: one notification to this
  /// (the relay owner's) machine's devices. Sent whether or not the owner is at the machine:
  /// it comes once per threshold, nothing at the machine shows it, and it is not about a
  /// session the owner could be watching.
  void relayPool(int percent) {
    if (_disposed) return;
    final body = 'Shared relay pool $percent% used today. Friends\' machines pause at 100% until 00:00 UTC; yours keep working.';
    _post(
      PushNote(title: machineName, body: body, machineId: state.machineId, sessionId: relayPoolPushId, kind: PushKinds.relayPool),
      relayPoolPushId,
    );
  }

  // ------------------------------------------------------------ Claude Code changed

  final Set<String> _driftSending = {};
  CompatibilityTracker? _tracker;
  Timer? _driftRecheck;

  /// Per drifted version, the checks so far after it could not be told (the owner at the
  /// machine, or the relay did not take it): at most [rechecks].
  final Map<String, int> _driftChecks = {};

  /// Notifies when [tracker] shows a drift: once per Claude Code version (kept in its
  /// store, so a restart that shows the stored drift again does not buzz again), and only
  /// while the owner is away from the machine (its window says it there; checked again
  /// every [recheck], at most [rechecks] times). The words name the version only, nothing
  /// from the screen. Only apps that show it get it ([PushKinds.drift] in their hello: a
  /// 1.1.0 app took it for a session); it is withdrawn when the drift clears.
  void watchCompatibility(CompatibilityTracker tracker) {
    _tracker = tracker;
    _subs.add(tracker.changes.listen((_) => unawaited(_claudeChanged(tracker))));
    unawaited(_claudeChanged(tracker));
  }

  /// The status now (a change event may be stale by the time it arrives: a self-test that
  /// passed right after it started).
  Future<void> _claudeChanged(CompatibilityTracker tracker) async {
    if (_disposed) return;
    final c = tracker.current;
    final v = c.claudeVersion;
    final store = tracker.store;
    // No version known yet (a restart before the first read): nothing is decided.
    if (v == null) return;
    // Only a drift filed under the version (one seen in a session of unknown version may
    // come from the binary before an update: shown at the machine, not notified).
    if (c.status != CompatibilityStatus.drifted || !tracker.driftedOn(v)) {
      _driftRecheck?.cancel();
      _driftRecheck = null;
      // The drift cleared (a self-test passed, another version): the phones' note goes.
      if (_shown.remove(driftPushId) != null) {
        _save();
        _post(PushNote(machineId: state.machineId, sessionId: driftPushId, kind: PushKinds.withdraw), driftPushId,
            withdraw: true);
      }
      return;
    }
    if (store.driftNotified.contains(v) || !_driftSending.add(v)) return;
    try {
      if (await _ownerAtMachine(driftPushId) || _disposed) return _recheckDrift(tracker, v);
      final body = 'Claude Code $v changed: Perch may not read it correctly';
      final delivered = Completer<bool>();
      final posted = _post(
        PushNote(title: machineName, body: body, machineId: state.machineId, sessionId: driftPushId, kind: PushKinds.drift),
        driftPushId,
        delivered: delivered.complete,
      );
      // Nothing to tell (no relay, no app that shows it).
      if (!posted) return;
      _setShown(driftPushId, _Shown(PushKinds.drift, body, null));
      if (!await delivered.future) return _recheckDrift(tracker, v);
      _driftRecheck?.cancel();
      _driftRecheck = null;
      store.driftNotified.add(v);
      store.save();
    } finally {
      _driftSending.remove(v);
    }
  }

  /// Whether the drift note still holds (after a restart).
  bool _driftShows() {
    final t = _tracker;
    final v = t?.current.claudeVersion;
    return t != null && v != null && t.current.status == CompatibilityStatus.drifted && t.driftedOn(v);
  }

  void _recheckDrift(CompatibilityTracker tracker, String v) {
    if (_disposed || _driftRecheck != null) return;
    final n = _driftChecks[v] ?? 0;
    if (n >= rechecks) return;
    _driftChecks[v] = n + 1;
    _driftRecheck = Timer(recheck, () {
      _driftRecheck = null;
      unawaited(_claudeChanged(tracker));
    });
  }

  // ------------------------------------------------------------ sending

  void _schedule(String sid, String kind, {PromptRequest? prompt, required bool Function() holds}) {
    final withdrawing = _pendingWithdraw.remove(sid);
    if (withdrawing != null) {
      withdrawing.cancel();
      _kept.add(sid);
    }
    _pendingNotify.remove(sid)?.cancel();
    _recheckTimers.remove(sid)?.cancel();
    late final Timer timer;
    timer = Timer(settle, () async {
      if (_pendingNotify[sid] == timer) _pendingNotify.remove(sid);
      if (_disposed) return;
      if (!holds()) return _reconsider(sid);
      final atMachine = await _ownerAtMachine(sid);
      if (_disposed) return;
      // A newer reason arrived while the idle time was read: that one decides.
      if (_pendingNotify.containsKey(sid)) return;
      if (!holds()) return _reconsider(sid);
      if (atMachine) {
        if (prompt != null) (_fate[sid] ??= {})[prompt.promptId] = false;
        _recheckLater(sid, kind, prompt, holds, rechecks);
        return _reconsider(sid);
      }
      final told = _notify(sid, kind, prompt);
      if (prompt != null) (_fate[sid] ??= {})[prompt.promptId] = told;
    });
    _pendingNotify[sid] = timer;
  }

  /// A second chance for a reason dropped because the owner was at the machine.
  void _recheckLater(String sid, String kind, PromptRequest? prompt, bool Function() holds, int left) {
    if (left <= 0 || kind == PushKinds.finished || kind == PushKinds.usageLimit) return;
    _recheckTimers.remove(sid)?.cancel();
    late final Timer timer;
    timer = Timer(recheck, () async {
      if (_recheckTimers[sid] == timer) _recheckTimers.remove(sid);
      bool stale() =>
          _disposed ||
          !holds() ||
          _pendingNotify.containsKey(sid) ||
          _recheckTimers.containsKey(sid) ||
          (prompt != null && _shown[sid]?.promptId == prompt.promptId);
      if (stale()) return;
      final atMachine = await _ownerAtMachine(sid);
      if (stale()) return;
      if (atMachine) return _recheckLater(sid, kind, prompt, holds, left - 1);
      final told = _notify(sid, kind, prompt);
      if (prompt != null) (_fate[sid] ??= {})[prompt.promptId] = told;
    });
    _recheckTimers[sid] = timer;
  }

  /// Nothing waits to be decided in [sid]: makes what the phone shows match its open cards.
  /// The card the phone shows was answered: another open card that was told (or never
  /// decided) takes its place, else the notification is withdrawn. An open card whose wait
  /// was replaced by a newer reason that came to nothing is told now.
  void _reconsider(String sid) {
    if (_disposed || _pendingNotify.containsKey(sid) || _pendingWithdraw.containsKey(sid)) return;
    final open = _open[sid] ?? const <String, PromptRequest>{};
    final fate = _fate[sid] ?? const <String, bool>{};
    final shown = _shown[sid];
    if (shown != null && shown.promptId != null && !open.containsKey(shown.promptId)) {
      final next = open.values.where((p) => fate[p.promptId] != false).lastOrNull;
      if (next == null) return _scheduleWithdraw(sid);
      if (fate[next.promptId] == true && shown.body == _bodyFor(sid, _cardKind(next), next)) {
        shown.promptId = next.promptId;
        _save();
        return;
      }
      // Its words replace the answered card's (no buzz when they are the same).
      _kept.add(sid);
      return _scheduleCard(sid, next);
    }
    final untold = open.values.where((p) => !fate.containsKey(p.promptId)).lastOrNull;
    if (untold != null) _scheduleCard(sid, untold);
  }

  void _scheduleWithdraw(String sid) {
    if (!_shown.containsKey(sid)) return;
    _pendingWithdraw.remove(sid)?.cancel();
    _pendingWithdraw[sid] = Timer(settle, () {
      _pendingWithdraw.remove(sid);
      final shown = _shown.remove(sid);
      _save();
      _kept.remove(sid);
      if (shown != null) {
        _post(PushNote(machineId: state.machineId, sessionId: sid, kind: PushKinds.withdraw), sid, withdraw: true);
      }
      _reconsider(sid);
    });
  }

  String _bodyFor(String sid, String kind, PromptRequest? prompt) {
    final name = source.summaryOf(sid)?.name.trim();
    final what = kind == PushKinds.finished ? finishedWhat(source.runningSubagents(sid)) : pushWhat(kind, prompt: prompt);
    return '${name == null || name.isEmpty ? 'A session' : name}: $what';
  }

  /// Tells the phone; true when it now shows this (sent, or the same words kept).
  bool _notify(String sid, String kind, PromptRequest? prompt) {
    final body = _bodyFor(sid, kind, prompt);
    final shown = _shown[sid];
    // A card replaced by the same card (answered, asked again): no second buzz.
    if (shown != null && _kept.remove(sid) && shown.body == body) {
      shown.promptId = prompt?.promptId;
      _save();
      return true;
    }
    final posted = _post(
      PushNote(
        title: machineName,
        body: body,
        machineId: state.machineId,
        sessionId: sid,
        kind: kind,
        promptId: prompt?.promptId,
        formerIds: _formersOf([sid]),
      ),
      sid,
      except: focusedDevices(sid).toList(),
    );
    // Not sent (remote access stopped, no relay, no device to tell): nothing new is shown.
    if (posted) _setShown(sid, _Shown(kind, body, prompt?.promptId));
    return posted;
  }

  /// Sends [note] to every allowed device: one post per device, sealed with its own key (its
  /// collapse tag from it too). Nothing is sealed with the pairing secret (keyless access was
  /// removed on 2026-11-19). With no target there is no post at all (an empty `devices` list).
  /// False when nothing was handed to the relay.
  ///
  /// The drift note ([driftPushId]) goes only to apps that show it ([DeviceRecord.pushKinds]).
  /// [delivered] hears, once every device's post has ended, whether the relay took any.
  bool _post(PushNote note, String sid,
      {bool withdraw = false, List<String> except = const [], void Function(bool)? delivered}) {
    final url = state.relayUrl;
    if (!enabled || url == null) return false;
    final skip = except.toSet();
    final bodies = [
      for (final d in state.devices)
        if (!skip.contains(d.id) &&
            d.keyBytes != null &&
            (sid != driftPushId || d.pushKinds.contains(PushKinds.drift)))
          (device: d.id, body: _body(d.keyBytes!, note, sid, withdraw, [d.id], except)),
    ];
    if (bodies.isEmpty) return false;
    final uri = relayHttpUri(url, state.machineId, 'push');
    final headers = {
      'Authorization': 'Bearer ${state.hostToken}',
      'X-Perch-Device-Token-Hash': tokenHash(state.deviceToken),
      if (state.relayInvite != null) 'X-Perch-Invite': state.relayInvite!,
      'Content-Type': 'application/json',
    };
    final gen = (_generation[sid] ?? 0) + 1;
    _generation[sid] = gen;
    // One at a time per device, in order: a withdraw never overtakes its notification, and a
    // slow device holds back only its own.
    final sends = <Future<bool>>[];
    for (final b in bodies) {
      final f = (_queues[b.device] ?? Future<void>.value())
          .then((_) => _send(uri, headers, b.body, note.kind, withdraw, sid, gen));
      _queues[b.device] = f;
      sends.add(f);
    }
    if (delivered != null) unawaited(Future.wait(sends).then((r) => delivered(r.any((ok) => ok))));
    return true;
  }

  /// Posts one sealed body; a failure (no answer, a 5xx or 429) is tried again after each of
  /// [retryDelays], unless a newer post for the same session replaced it meanwhile (a
  /// notification since withdrawn, a withdraw of something shown again). True when the
  /// relay took it (a 2xx answer).
  Future<bool> _send(
      Uri uri, Map<String, String> headers, String body, String kind, bool withdraw, String sid, int gen) async {
    for (var attempt = 0;; attempt++) {
      try {
        final r = await poster(uri, headers, body);
        // The relay says how many devices it handed the message to: {"sent":n,"failed":m}.
        final answer = r.body.length > 100 ? r.body.substring(0, 100) : r.body;
        log?.call('Push ${withdraw ? 'withdrawn' : 'sent ($kind)'}: relay answered ${r.status} $answer');
        if (r.status >= 200 && r.status < 300) return true;
        if (r.status < 500 && r.status != 429) return false;
      } catch (e) {
        log?.call('Push ${withdraw ? 'withdraw' : kind} failed: $e');
      }
      if (attempt >= retryDelays.length || _disposed) return false;
      await Future<void>.delayed(retryDelays[attempt]);
      if (_disposed || _generation[sid] != gen) return false;
    }
  }

  String _body(List<int> key, PushNote note, String sid, bool withdraw, List<String> devices, List<String> except) =>
      jsonEncode({
        'payload': sealPush(key, state.machineId, note),
        'collapseKey': pushTag(key, sid),
        'priority': withdraw ? 'normal' : 'high',
        if (withdraw) 'withdraw': true,
        'devices': devices,
        if (except.isNotEmpty) 'except': except,
      });

  /// Waits for the notifications already handed to the relay (tests).
  Future<void> get idle async {
    while (true) {
      final pending = _queues.values.toList();
      await Future.wait(pending);
      final now = _queues.values.toList();
      if (now.length == pending.length && [for (var i = 0; i < now.length; i++) identical(now[i], pending[i])].every((x) => x)) {
        return;
      }
    }
  }

  bool _disposed = false;

  Future<void> dispose() async {
    _disposed = true;
    for (final s in _subs) {
      await s.cancel();
    }
    for (final t in [..._pendingNotify.values, ..._pendingWithdraw.values, ..._recheckTimers.values]) {
      t.cancel();
    }
    _driftRecheck?.cancel();
    _pendingNotify.clear();
    _pendingWithdraw.clear();
    _restoreTimer?.cancel();
    await idle;
  }
}
