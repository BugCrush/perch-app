// Client for one host: picks a route, runs the encrypted channel, reconnects and catches up.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'board_file.dart';
import 'machine_store.dart';

/// refused = the host runs an older Perch; stopped =
/// remoteAccessStopped; needsPairing = no valid pairing (saved by phase 1, or the host
/// forgot its devices); awaitingApproval = this device asked to pair and waits until it is
/// allowed at the machine; denied = the machine did not allow it (denied, or nobody
/// decided in time); removed = the machine removed this device.
enum LinkState { connecting, online, offline, refused, stopped, needsPairing, awaitingApproval, denied, removed }

/// How an online connection reaches the host.
enum LinkRoute { lan, relay }

/// Shown when a watch-only device tries to act (the host would refuse it anyway).
const watchOnlyMessage = 'This device can only watch on this machine.';

/// Shown when a phase 1 host answers in the clear.
const olderHostMessage = 'This machine runs an older Perch host. Update it, then pair again.';

/// Shown when the host does not know a session menu action (it runs an older Perch).
const olderHostActionMessage =
    'This machine runs an older Perch host: update Perch on it to rename, delete or resume sessions.';

/// Shown when the host does not know the usage-limit choice (it runs an older Perch).
const olderHostLimitMessage = 'This machine runs an older Perch host: update Perch on it to choose what happens at a usage limit.';

/// Shown when the host does not know accounts (it runs an older Perch).
const olderHostAccountsMessage = 'This machine runs an older Perch host: update Perch on it to use accounts.';

/// Shown when the host does not know the task board (it runs an older Perch).
const olderHostTasksMessage = 'This machine runs an older Perch host: update Perch on it to use the task board.';

/// What the search screen says for a machine whose host cannot search ({machine}: its name).
String olderHostSearchMessage(String machine) => '$machine runs an older Perch host: update Perch on it to search.';

/// The phone's model table, as a connection syncs it with its host (the newer one wins).
abstract interface class ModelTableSource {
  ModelTable get table;

  /// The host had a newer table (another phone or the board page changed it).
  void adopt(ModelTable table);
}

/// The owner's projects as the phone keeps them (synced with every host; the newer list
/// wins).
abstract interface class ProjectSource {
  ProjectList get projects;

  /// A host had a newer list: keep it.
  void adoptProjects(ProjectList projects);
}

/// What a connection gives its host about the owner's accounts (the phone's store).
abstract interface class AccountSource {
  /// Every account with its token.
  List<AccountWithToken> get withTokens;

  /// Accounts the owner removed (a machine that still has one is told to forget it).
  Set<String> get removed;
}

/// A session menu action (rename, delete, resume) the host refused or did not answer.
class SessionActionFailed implements Exception {
  final String message;
  const SessionActionFailed(this.message);
  @override
  String toString() => message;
}

/// One WebSocket being tried, or in use, with its handshake.
class _Attempt {
  final LinkRoute route;
  final WebSocketChannel channel;
  final ClientHandshake handshake;
  StreamSubscription<dynamic>? sub;
  SecureSession? session;
  bool closed = false;

  /// A quiet LAN try while on the relay.
  bool probe = false;

  /// Opened with this device's own key (else the pairing secret: it asks to pair).
  final bool keyed;

  /// The app's hello went out on it.
  bool helloSent = false;

  /// Anything arrived on it (on the relay: the relay took the token).
  bool heard = false;

  /// A relay attempt made with this device's own relay token (else the shared one).
  final bool ownRelayToken;
  _Attempt(this.route, this.channel, this.handshake, {required this.keyed, this.ownRelayToken = false});

  void add(Object frame) {
    if (closed) return;
    try {
      channel.sink.add(frame);
    } catch (_) {}
  }

  void close() {
    if (closed) return;
    closed = true;
    sub?.cancel();
    try {
      channel.sink.close();
    } catch (_) {}
  }
}

typedef ChannelFactory = WebSocketChannel Function(Uri uri);

/// How a connection watches its own link (the app turns it on; tests and the notification
/// buttons' one-off connections run without it, so no timer of its own outlives them).
///
/// A socket can die without a close while the phone sleeps (Doze cuts the network, the
/// relay or the host gives up on it): the app then sat "online" with nothing arriving, or
/// waited for a relay `hostOnline` that could never come.
class LinkWatch {
  /// A link quiet this long in the foreground is checked: the relay is sent `ping` (it
  /// answers `pong` itself, without waking the machine's relay object or counting a
  /// message), a LAN host is asked for its devices (a small answer every host gives).
  final Duration quietCheck;

  /// How long a check, or a new link's `welcome`, may take before the link counts as dead.
  final Duration answerWithin;

  /// The same on coming back to the foreground, where the owner is looking: a link that
  /// died in the background is replaced this soon (never later than [answerWithin]).
  final Duration resumeAnswerWithin;

  /// How long a relay wait for the machine ("not connected to the relay") lasts before it
  /// is started again from scratch (in case a `hostOnline` was missed).
  final Duration waitingRetry;

  const LinkWatch(
      {this.quietCheck = const Duration(seconds: 30),
      this.answerWithin = const Duration(seconds: 10),
      this.resumeAnswerWithin = const Duration(seconds: 3),
      this.waitingRetry = const Duration(minutes: 2)});
}

/// How often in a row a machine is tried before the app leaves it offline. A new round
/// starts when the app comes back to the foreground, on a pull on the home screen, with
/// Reconnect, when the relay says the machine is back, and when a working link drops.
const connectTries = 3;

/// What the app says when a different Perch machine answers at one of this machine's LAN
/// addresses (it cannot tell a reset of this machine from another machine there).
const otherMachineMessage = 'At this machine\'s address another Perch machine answers; '
    'if Perch on this machine was reset (forget-devices), pair again by scanning its QR code.';

/// The relay's close codes for a device socket it refused by token: this id wants its own
/// token (the machine registered it), or the machine removed this device id.
const relayCloseOwnTokenRequired = 4033;
const relayCloseDeviceRevoked = 4034;

/// What the app says when the relay has waited a long time for the machine (or the LAN says
/// another machine is there): after `forget-devices` the machine has a new id and the relay
/// waits for the old one forever.
const resetHintMessage = 'The machine has not connected to the relay for a long time. If Perch on it was reset '
    '(forget-devices), pair again by scanning its QR code.';

WebSocketChannel defaultChannelFactory(Uri uri) => WebSocketChannel.connect(uri);

/// One session's conversation as seen by this device.
class SessionFeed {
  final String sessionId;
  SessionFeed(this.sessionId);

  final ValueNotifier<List<ConversationEvent>> _events = ValueNotifier(const []);
  final ValueNotifier<List<PromptRequest>> _prompts = ValueNotifier(const []);
  int _lastSeq = 0;

  /// Ordered by seq, no duplicates.
  ValueListenable<List<ConversationEvent>> get events => _events;
  ValueListenable<List<PromptRequest>> get openPrompts => _prompts;
  int get lastSeq => _lastSeq;

  void _add(Iterable<ConversationEvent> incoming) {
    final fresh = <ConversationEvent>[];
    for (final e in incoming) {
      if (e.seq <= _lastSeq) continue;
      fresh.add(e);
      _lastSeq = e.seq;
    }
    if (fresh.isNotEmpty) _events.value = [..._events.value, ...fresh];
  }

  final ValueNotifier<bool> _hasEarlier = ValueNotifier(false);
  bool _loadingEarlier = false;

  /// Whether the host holds older events than the first one here.
  ValueListenable<bool> get hasEarlier => _hasEarlier;

  /// The first page arrived: remember whether there is more before it.
  void _addFirst(Iterable<ConversationEvent> incoming, bool hasEarlier) {
    final first = _events.value.isEmpty;
    _add(incoming);
    if (first) _hasEarlier.value = hasEarlier;
  }

  void _prepend(List<ConversationEvent> incoming, bool hasEarlier) {
    _loadingEarlier = false;
    final firstSeq = _events.value.isEmpty ? null : _events.value.first.seq;
    final older = [for (final e in incoming) if (firstSeq == null || e.seq < firstSeq) e]
      ..sort((a, b) => a.seq.compareTo(b.seq));
    _hasEarlier.value = hasEarlier;
    if (older.isEmpty) return;
    if (_lastSeq == 0) _lastSeq = older.last.seq;
    _events.value = [...older, ..._events.value];
  }

  void _setPrompts(List<PromptRequest> prompts) => _prompts.value = List.unmodifiable(prompts);

  void _openPrompt(PromptRequest p) {
    if (_prompts.value.any((x) => x.promptId == p.promptId)) return;
    _prompts.value = [..._prompts.value, p];
  }

  void _closePrompt(String promptId) {
    if (!_prompts.value.any((x) => x.promptId == promptId)) return;
    _prompts.value = _prompts.value.where((x) => x.promptId != promptId).toList();
  }

  void _dispose() {
    _events.dispose();
    _prompts.dispose();
    _hasEarlier.dispose();
  }
}

class HostConnection {
  /// The machine; updated when the host reports a new name, relay URL or LAN addresses,
  /// and when this device renames it.
  Machine get machine => _machine;
  set machine(Machine m) {
    _machine = m;
    _updateDisplayName();
  }

  Machine _machine;
  final ChannelFactory _factory;
  final String deviceName;
  final String deviceId;

  /// How long the LAN addresses get before the relay is tried.
  final Duration lanTimeout;

  /// How long the relay gets to answer the handshake.
  final Duration relayTimeout;

  /// How often the LAN is tried again while connected through the relay.
  final Duration lanRetryInterval;

  /// Called when the host's `welcome` changed the machine's relay URL or LAN addresses.
  final void Function(Machine updated)? onMachineUpdated;

  /// The link's own checks (null: none, as in tests).
  final LinkWatch? watch;

  /// How long the relay may say "the machine is not connected" before the app hints that
  /// it may have been reset.
  final Duration resetHintAfter;

  /// The owner's accounts, given to the host when it connects (null: none).
  AccountSource? accountSource;

  /// The owner's model table, synced with the host (null: none).
  ModelTableSource? modelSource;

  /// The owner's projects, synced with the host (null: none; default: [modelSource] when
  /// it keeps projects too, as the app's board store does).
  ProjectSource? projectSource;

  /// The board this device keeps (null: none, as in older tests). A host that keeps the
  /// board too ([Welcome.boardSync]) exchanges records with it.
  final BoardFile? boardFile;
  final List<StreamSubscription<dynamic>> _boardSubs = [];

  HostConnection(Machine machine,
      {ChannelFactory? channelFactory,
      this.deviceName = 'Android',
      this.deviceId = 'device',
      this.lanTimeout = const Duration(milliseconds: 1500),
      this.relayTimeout = const Duration(seconds: 10),
      this.lanRetryInterval = const Duration(seconds: 60),
      this.onMachineUpdated,
      this.watch,
      this.resetHintAfter = const Duration(minutes: 20),
      this.accountSource,
      this.modelSource,
      ProjectSource? projectSource,
      this.boardFile})
      : projectSource = projectSource ?? (modelSource is ProjectSource ? modelSource as ProjectSource : null),
        _machine = machine,
        _factory = channelFactory ?? defaultChannelFactory,
        _displayName = ValueNotifier(machine.displayName) {
    final f = boardFile;
    if (f != null) {
      _boardSubs
        ..add(f.changes.listen((c) {
          if (!identical(c.origin, this)) _sendRecords(c.records);
        }))
        ..add(f.keyChanges.listen((origin) {
          if (!identical(origin, this)) _sendKey();
        }));
    }
  }

  // ------------------------------------------------------------ board sync

  bool _boardSync = false;

  /// The host keeps the whole board and syncs it (its welcome said so).
  bool get boardSync => _boardSync;

  // ------------------------------------------------------------ attachments

  final ValueNotifier<bool> _attachments = ValueNotifier(false);

  /// The host takes attachments (its welcome said so; older hosts: no attach button).
  bool get attachments => _attachments.value;

  /// [attachments], to rebuild when a welcome changes it.
  ValueListenable<bool> get attachmentsListenable => _attachments;

  final _attachEvents = StreamController<HostMessage>.broadcast();
  final _welcomes = StreamController<Welcome>.broadcast();

  /// Every welcome: a new connection on the host (a relay-to-LAN switch, a permission change),
  /// which drops the uploads of the one before.
  Stream<Welcome> get welcomes => _welcomes.stream;

  /// The host's answers to uploads: [AttachAccepted], [AttachProgress], [AttachDone],
  /// [AttachFailed].
  Stream<HostMessage> get attachmentEvents => _attachEvents.stream;

  /// Sends one of the upload messages ([AttachStart], [AttachChunk], [AttachEnd],
  /// [AttachCancel]); false when there is no link to send it on.
  bool sendAttach(ClientMessage m) {
    assert(m is AttachStart || m is AttachChunk || m is AttachEnd || m is AttachCancel);
    if (_link.value != LinkState.online) return false;
    _send(m);
    return true;
  }

  /// The host sent its board key on this connection.
  bool _hostKeySeen = false;

  /// Waiting for the host's answer to this device's summary.
  bool _awaitingBoardAnswer = false;

  bool get _boardWritable => _link.value == LinkState.online && _boardSync && canControl && boardFile != null;

  void _sendRecords(List<BoardRecord> records) {
    if (!_boardWritable || records.isEmpty) return;
    _send(BoardRecordsFromApp(records: records));
    boardFile!.markSynced();
  }

  void _sendKey() {
    final k = boardFile?.boardKey;
    if (!_boardWritable || k == null) return;
    _send(BoardKeyFromApp(boardId: k.boardId, key: k.keyText, keyVersion: k.keyVersion));
  }

  void _onBoardSummary(Map<String, Map<String, String>> summary) {
    final f = boardFile;
    if (f == null || !_boardWritable) return;
    final out = f.board.newerThan(summary);
    if (out.isNotEmpty) _send(BoardRecordsFromApp(records: out));
    f.markSynced();
  }

  Future<void> _onBoardRecords(List<BoardRecord> records) async {
    final f = boardFile;
    if (f == null) return;
    f.mergeAll(records, origin: this);
    if (!_awaitingBoardAnswer) return;
    _awaitingBoardAnswer = false;
    if (!_boardWritable) return;
    // The host sends its key (when it has one) before this answer.
    if (!_hostKeySeen) {
      if (f.boardKey == null) {
        await f.ensureBoardKey(); // made here: every machine is given it
      } else {
        _sendKey();
      }
    }
  }

  Future<void> _onBoardKey(String boardId, String key, String keyVersion) async {
    _hostKeySeen = true;
    final f = boardFile;
    if (f == null) return;
    final k = BoardKey.tryFromJson({'boardId': boardId, 'key': key, 'keyVersion': keyVersion});
    if (k == null) return;
    final taken = await f.takeBoardKey(k, origin: this);
    if (!taken && f.boardKey != null && f.boardKey!.keyVersion != keyVersion) _sendKey(); // the host's is older
  }

  /// An older host (no board sync): its tasks join the board as records assigned to it (at
  /// their own time), and a task gone from it is deleted from the board.
  void _mergeLegacyTasks(List<BoardTask> tasks) {
    final f = boardFile;
    if (f == null || _boardSync) return;
    final mid = machine.id;
    final writer = 'legacy_${mid.replaceAll('-', '_')}';
    final ids = {for (final t in tasks) t.id};
    final now = DateTime.now().millisecondsSinceEpoch;
    f.mergeAll([
      for (final t in tasks)
        BoardRecord(RecordKinds.task, t.id, {
          for (final g in taskGroupValues(t.copyWith(machineId: mid)).entries)
            g.key: BoardGroup(g.value, Hlc(t.updatedAtMs > 0 ? t.updatedAtMs : 1, 0, writer)),
        }),
      for (final r in f.board.records)
        if (r.kind == RecordKinds.task &&
            !r.deleted &&
            !ids.contains(r.id) &&
            r.groups['content']?.value['machineId'] == mid &&
            r.groups['content']!.version.writer == writer)
          BoardRecord(RecordKinds.task, r.id, {
            'life': BoardGroup({'deleted': true, 'deletedAtMs': now}, Hlc(now, 0, writer))
          }),
    ], origin: this);
  }

  final ValueNotifier<String> _displayName;

  /// What the app calls this machine everywhere: this device's alias, else the name the
  /// host gives itself.
  ValueListenable<String> get displayName => _displayName;

  /// The name the host gives itself (the last one it said, else the saved one).
  String get ownName => _machineName.value ?? _machine.label;

  void _updateDisplayName() => _displayName.value = _machine.alias ?? ownName;

  final ValueNotifier<LinkState> _link = ValueNotifier(LinkState.offline);
  final ValueNotifier<LinkRoute?> _route = ValueNotifier(null);
  final ValueNotifier<List<SessionSummary>> _sessions = ValueNotifier(const []);
  final ValueNotifier<UsageSnapshot?> _usage = ValueNotifier(null);
  final ValueNotifier<String?> _machineName = ValueNotifier(null);
  final ValueNotifier<String?> _lastError = ValueNotifier(null);
  final ValueNotifier<DirListing?> _dirListing = ValueNotifier(null);
  final ValueNotifier<bool> _hooksInstalled = ValueNotifier(true);
  final ValueNotifier<Compatibility?> _compatibility = ValueNotifier(null);
  final ValueNotifier<UsageLimit?> _usageLimit = ValueNotifier(null);
  final _resumeReports = StreamController<ResumeReport>.broadcast();

  /// This machine's usage limit now (null: none, or an older host).
  ValueListenable<UsageLimit?> get usageLimit => _usageLimit;

  final ValueNotifier<AccountsMessage?> _accounts = ValueNotifier(null);
  final _signIns = StreamController<AccountSignInUpdate>.broadcast();
  final _accountReplies = StreamController<void>.broadcast();
  bool _accountsSynced = false;

  /// The machine's accounts: its own login, the accounts it holds and the active one (null:
  /// not known yet, or an older host without accounts).
  ValueListenable<AccountsMessage?> get accounts => _accounts;

  /// The steps of account sign-ins this device started on the machine.
  Stream<AccountSignInUpdate> get signIns => _signIns.stream;

  /// Whether the host knows accounts (it sent its accounts message).
  bool get supportsAccounts => _accounts.value != null;

  /// Gives the host every account of [accountSource] (and has it forget removed ones).
  void syncAccounts() {
    final src = accountSource;
    final host = _accounts.value;
    if (src == null || host == null || _link.value != LinkState.online || !canControl) return;
    final all = src.withTokens;
    if (all.isNotEmpty) _send(SyncAccounts(accounts: all));
    for (final a in host.accounts) {
      if (src.removed.contains(a.id)) _send(RemoveAccount(accountId: a.id));
    }
  }

  /// The machine forgets [accountId] (its token too).
  void removeAccount(String accountId) {
    if (supportsAccounts && _link.value == LinkState.online) _send(RemoveAccount(accountId: accountId));
  }

  /// New sessions on this machine start on [accountId] ([machineLoginAccountId]: the
  /// machine's own login). Completes when the host has it.
  Future<void> setActiveAccount(String accountId) =>
      _awaitAccounts((ref) => SetActiveAccount(accountId: accountId, ref: ref), (m) => m.activeAccountId == accountId);

  Future<void> _awaitAccounts(ClientMessage Function(String ref) build, bool Function(AccountsMessage m) done) async {
    if (_link.value != LinkState.online) throw const SessionActionFailed('Not connected to this machine.');
    if (!supportsAccounts) throw const SessionActionFailed(olderHostAccountsMessage);
    final ref = newRequestRef();
    final finished = Completer<void>();
    final subs = <StreamSubscription<dynamic>>[
      _accountReplies.stream.listen((_) {
        final now = _accounts.value;
        if (now != null && done(now) && !finished.isCompleted) finished.complete();
      }),
      _errors.stream.listen((e) {
        if (finished.isCompleted || !_answers(e, ref)) return;
        finished.completeError(SessionActionFailed(isUnknownMessageError(e) ? olderHostAccountsMessage : e.message));
      }),
    ];
    try {
      _send(build(ref));
      await finished.future.timeout(actionTimeout,
          onTimeout: () => throw const SessionActionFailed('The machine did not answer. Try again.'));
    } finally {
      for (final s in subs) {
        await s.cancel();
      }
    }
  }

  /// One step of adding an account (the answers arrive on [signIns]; a refusal on [errors]).
  void accountSignIn(AccountSignIn step) {
    if (step.action == AccountSignInActions.start || step.action == AccountSignInActions.atMachine) {
      _ownSignIns.add(step.flowId);
    }
    _send(step);
  }

  /// The sign-ins this device started here: only their steps (and tokens) are taken.
  final Set<String> _ownSignIns = {};

  /// Whether this device started the sign-in [flowId] on this machine and it is not over.
  bool ownsSignIn(String flowId) => _ownSignIns.contains(flowId);

  /// Ends [sessionId] and resumes its conversation on [accountId] in a new terminal window.
  Future<String> switchSessionAccount(String sessionId, String accountId) =>
      _act(SessionActions.switchAccount, sessionId,
          (ref) => SwitchSessionAccount(sessionId: sessionId, accountId: accountId, ref: ref));

  /// Sessions that resumed after a usage limit (a toast for those that changed).
  Stream<ResumeReport> get resumeReports => _resumeReports.stream;

  /// The owner's usage-limit choice ([choice] one of [LimitChoices]): for the machine, or
  /// with [sessionId] for that session only. Completes when the host has it; throws
  /// [SessionActionFailed] with what to tell the owner.
  Future<void> chooseLimit(String choice, {String? sessionId, String? accountId, bool makeDefault = false}) async {
    if (_link.value != LinkState.online) throw const SessionActionFailed('Not connected to this machine.');
    // The host pushes the limit to every device whenever it changes: only a limit that
    // shows this choice (or no longer has anything to choose for) is the answer.
    bool shows(UsageLimit? l) {
      if (!LimitChoices.lasting.contains(choice)) return true; // continue now, switch: done once answered
      if (l == null) return true;
      if (sessionId == null) return l.choice == choice;
      return l.session(sessionId) == null || l.choiceFor(sessionId) == choice;
    }

    final ref = newRequestRef();
    final done = Completer<void>();
    final subs = <StreamSubscription<dynamic>>[
      _limitReplies.stream.listen((l) {
        if (!done.isCompleted && shows(l)) done.complete();
      }),
      _errors.stream.listen((e) {
        if (done.isCompleted || !_answers(e, ref, _limitErrors)) return;
        done.completeError(SessionActionFailed(isUnknownMessageError(e) ? olderHostLimitMessage : e.message));
      }),
    ];
    try {
      _send(UsageLimitChoice(
          choice: choice, sessionId: sessionId, accountId: accountId, makeDefault: makeDefault, ref: ref));
      await done.future.timeout(actionTimeout,
          onTimeout: () => throw const SessionActionFailed('The machine did not answer. Try again.'));
    } finally {
      for (final s in subs) {
        await s.cancel();
      }
    }
  }

  final _limitReplies = StreamController<UsageLimit?>.broadcast();

  /// Whether [e] answers the request [ref]. A host that echoes refs names the request on its
  /// errors: only that ref counts. An older host's errors carry none: a request then takes only
  /// the errors it can cause ([codes]; null: any), not a card answered elsewhere or a message
  /// that could not be typed (an unknown message is a badRequest).
  static bool _answers(ErrorMessage e, String ref, [Set<String>? codes]) =>
      e.ref != null ? e.ref == ref : (codes == null || codes.contains(e.code));

  static const _limitErrors = {ErrorCodes.badRequest, ErrorCodes.noSuchSession, ErrorCodes.watchOnly};
  static const _taskEditErrors = {ErrorCodes.badRequest, ErrorCodes.watchOnly};
  static const _taskRunErrors = {
    ErrorCodes.badRequest,
    ErrorCodes.watchOnly,
    ErrorCodes.noSuchSession,
    ErrorCodes.sessionBusy,
    ErrorCodes.readOnlySession,
    ErrorCodes.spawnFailed,
    ErrorCodes.cannotType,
    ErrorCodes.terminalDialog,
    ErrorCodes.typedNotSent,
  };
  static const _remotesErrors = {ErrorCodes.badRequest};

  // ------------------------------------------------------------ task board

  final ValueNotifier<List<BoardTask>?> _tasks = ValueNotifier(null);
  final ValueNotifier<ModelTable?> _hostModels = ValueNotifier(null);
  final ValueNotifier<ProjectList?> _hostProjects = ValueNotifier(null);

  /// The project list the host has (null: not known yet, or an older host).
  ValueListenable<ProjectList?> get hostProjects => _hostProjects;
  final _taskReplies = StreamController<void>.broadcast();
  final _remotes = StreamController<List<GitFolder>>.broadcast();

  /// The machine's tasks (null: not known yet, or an older host without a board).
  ValueListenable<List<BoardTask>?> get tasks => _tasks;

  /// The model table the host has (null: not known yet, or an older host).
  ValueListenable<ModelTable?> get hostModelTable => _hostModels;

  /// Whether the host has a task board (it sent its tasks).
  bool get supportsTasks => _tasks.value != null;

  /// When the host last said `welcome` (null: not online yet).
  DateTime? onlineSince;

  /// How long after `welcome` a host without tasks counts as an older one.
  Duration boardGrace = const Duration(seconds: 4);

  /// The host has been online a while without sending tasks: it runs an older Perch.
  bool get boardMissing {
    final since = onlineSince;
    return _link.value == LinkState.online &&
        _tasks.value == null &&
        since != null &&
        DateTime.now().difference(since) >= boardGrace;
  }

  /// Sends [m] and completes when the host's tasks satisfy [done]; throws
  /// [SessionActionFailed] with what to tell the owner.
  Future<void> _taskAct(ClientMessage Function(String ref) build, bool Function(List<BoardTask> tasks) done,
      {Set<String> errors = _taskEditErrors}) async {
    if (_link.value != LinkState.online) throw const SessionActionFailed('Not connected to this machine.');
    if (!canControl) throw const SessionActionFailed(watchOnlyMessage);
    final ref = newRequestRef();
    final finished = Completer<void>();
    final subs = <StreamSubscription<dynamic>>[
      _taskReplies.stream.listen((_) {
        final now = _tasks.value;
        if (now != null && done(now) && !finished.isCompleted) finished.complete();
      }),
      _errors.stream.listen((e) {
        if (finished.isCompleted || !_answers(e, ref, errors)) return;
        finished.completeError(SessionActionFailed(isUnknownMessageError(e) ? olderHostTasksMessage : e.message));
      }),
    ];
    try {
      _send(build(ref));
      await finished.future.timeout(actionTimeout,
          onTimeout: () => throw const SessionActionFailed('The machine did not answer. Try again.'));
    } finally {
      for (final s in subs) {
        await s.cancel();
      }
    }
  }

  BoardTask? _task(List<BoardTask> tasks, String id) => tasks.where((t) => t.id == id).firstOrNull;

  /// Creates or edits a task on this machine; completes when the machine has it.
  Future<void> saveTask(BoardTask task) {
    final before = _tasks.value == null ? null : _task(_tasks.value!, task.id)?.updatedAtMs;
    return _taskAct((ref) => SaveTask(task: task, ref: ref), (all) {
      final t = _task(all, task.id);
      return t != null && (before == null || t.updatedAtMs > before) && t.title == task.title.trim();
    });
  }

  Future<void> moveTask(String id, TaskColumn column) =>
      _taskAct((ref) => MoveTask(taskId: id, column: column, ref: ref), (all) => _task(all, id)?.column == column);

  Future<void> deleteTask(String id) =>
      _taskAct((ref) => DeleteTask(taskId: id, ref: ref), (all) => _task(all, id) == null);

  /// Sends the task to Claude (a new session, or [sessionId]); completes when the card is
  /// in progress.
  Future<void> runTask(String id, {String? sessionId}) {
    final before = _tasks.value == null ? null : _task(_tasks.value!, id)?.sentAtMs;
    return _taskAct((ref) => RunTask(taskId: id, sessionId: sessionId, ref: ref), (all) {
      final t = _task(all, id);
      return t != null && t.column == TaskColumn.inProgress && t.sentAtMs != null && t.sentAtMs != before;
    }, errors: _taskRunErrors);
  }

  Future<void> sendTaskNotes(String id, String notes) {
    final before = _tasks.value == null ? null : _task(_tasks.value!, id)?.sentAtMs;
    return _taskAct((ref) => TaskNotes(taskId: id, notes: notes, ref: ref), (all) {
      final t = _task(all, id);
      return t != null && t.column == TaskColumn.inProgress && t.sentAtMs != before;
    }, errors: _taskRunErrors);
  }

  /// The git remotes of the machine's known folders.
  Future<List<GitFolder>> gitRemotes() async {
    if (_link.value != LinkState.online) throw const SessionActionFailed('Not connected to this machine.');
    final ref = newRequestRef();
    final done = Completer<List<GitFolder>>();
    final subs = <StreamSubscription<dynamic>>[
      _remotes.stream.listen((f) {
        if (!done.isCompleted) done.complete(f);
      }),
      _errors.stream.listen((e) {
        if (done.isCompleted || !_answers(e, ref, _remotesErrors)) return;
        done.completeError(SessionActionFailed(isUnknownMessageError(e) ? olderHostTasksMessage : e.message));
      }),
    ];
    try {
      _send(ListGitRemotes(ref: ref));
      return await done.future.timeout(actionTimeout,
          onTimeout: () => throw const SessionActionFailed('The machine did not answer. Try again.'));
    } finally {
      for (final s in subs) {
        await s.cancel();
      }
    }
  }

  /// Gives the host the phone's model table (it keeps the newer one). A host with board
  /// sync gets it as a record instead.
  void syncModelTable() {
    final src = modelSource;
    if (src == null || _boardSync || _link.value != LinkState.online || _hostModels.value == null || !canControl) return;
    _send(SyncModelTable(table: src.table));
  }

  void _onHostModels(ModelTable table) {
    _hostModels.value = table;
    final src = modelSource;
    if (src == null || _boardSync) return;
    if (table.updatedAtMs > src.table.updatedAtMs) {
      src.adopt(table);
    } else if (table.updatedAtMs < src.table.updatedAtMs && canControl) {
      _send(SyncModelTable(table: src.table));
    }
  }

  final _commands = StreamController<CommandsMessage>.broadcast();
  final Map<String, List<SlashCommandInfo>> _commandCache = {};

  /// The slash commands [sessionId] can run (Claude Code's own, the owner's, the project's,
  /// plugins'), asked once per session while connected; empty when the host cannot say (an
  /// older host).
  Future<List<SlashCommandInfo>> listCommands(String sessionId) async {
    final hit = _commandCache[sessionId];
    if (hit != null) return hit;
    if (_link.value != LinkState.online) return const [];
    final ref = newRequestRef();
    final done = Completer<List<SlashCommandInfo>>();
    final subs = <StreamSubscription<dynamic>>[
      _commands.stream.listen((m) {
        if (m.sessionId == sessionId && !done.isCompleted) done.complete(m.commands);
      }),
      _errors.stream.listen((e) {
        if (!done.isCompleted && isUnknownMessageError(e) && _answers(e, ref)) done.complete(const []);
      }),
    ];
    try {
      _send(ListCommands(sessionId: sessionId, ref: ref));
      final list = await done.future.timeout(actionTimeout, onTimeout: () => const []);
      if (list.isNotEmpty) _commandCache[sessionId] = list;
      return list;
    } finally {
      for (final s in subs) {
        await s.cancel();
      }
    }
  }

  final _files = StreamController<FilesMessage>.broadcast();

  /// The files and folders of [sessionId]'s folder matching [query] (what follows `@`), best
  /// first; empty when offline or the host is slow, null when the host cannot list them (an
  /// older host).
  Future<List<FileMention>?> listFiles(String sessionId, String query) async {
    if (_link.value != LinkState.online) return const [];
    final ref = newRequestRef();
    final done = Completer<List<FileMention>?>();
    final subs = <StreamSubscription<dynamic>>[
      _files.stream.listen((m) {
        if (m.sessionId == sessionId && m.query == query && !done.isCompleted) done.complete(m.files);
      }),
      _errors.stream.listen((e) {
        if (!done.isCompleted && isUnknownMessageError(e) && _answers(e, ref)) done.complete(null);
      }),
    ];
    try {
      _send(ListFiles(sessionId: sessionId, query: query, ref: ref));
      return await done.future.timeout(actionTimeout, onTimeout: () => const []);
    } finally {
      for (final s in subs) {
        await s.cancel();
      }
    }
  }

  final _searches = StreamController<SearchResults>.broadcast();

  /// Searches every conversation on this machine for [query]. Null when the host cannot
  /// search (an older host: [olderHostSearchMessage]); an empty result when offline or the
  /// host does not answer in time.
  Future<SearchResults?> searchSessions(String query) async {
    if (_link.value != LinkState.online) return SearchResults(query: query, hits: const []);
    final ref = newRequestRef();
    final done = Completer<SearchResults?>();
    final subs = <StreamSubscription<dynamic>>[
      _searches.stream.listen((m) {
        if (m.query == query && !done.isCompleted) done.complete(m);
      }),
      _errors.stream.listen((e) {
        if (!done.isCompleted && isUnknownMessageError(e) && _answers(e, ref)) done.complete(null);
      }),
    ];
    try {
      _send(SearchSessions(query: query, ref: ref));
      return await done.future
          .timeout(const Duration(seconds: 15), onTimeout: () => SearchResults(query: query, hits: const []));
    } finally {
      for (final s in subs) {
        await s.cancel();
      }
    }
  }

  /// Gives the host the phone's project list (it keeps the newer one).
  void syncProjects() {
    final src = projectSource;
    if (src == null || _boardSync || _link.value != LinkState.online || _hostProjects.value == null || !canControl) return;
    _send(SyncProjects(projects: src.projects));
  }

  void _onHostProjects(ProjectList list) {
    _hostProjects.value = list;
    final src = projectSource;
    if (src == null || _boardSync) return;
    if (list.updatedAtMs > src.projects.updatedAtMs) {
      src.adoptProjects(list);
    } else if (list.updatedAtMs < src.projects.updatedAtMs && canControl) {
      _send(SyncProjects(projects: src.projects));
    }
  }

  /// Switches a running session's model ([model] null: the default).
  Future<String> setSessionModel(String sessionId, String? model) =>
      _act(SessionActions.model, sessionId, (ref) => SetSessionModel(sessionId: sessionId, model: model, ref: ref));

  /// Sends [m] once the connection is online (now, or when it gets there within
  /// [within]); false when it did not.
  Future<bool> sendWhenOnline(ClientMessage m, {Duration within = const Duration(seconds: 20)}) async {
    if (_link.value != LinkState.online) {
      final online = Completer<void>();
      void check() {
        if (_link.value == LinkState.online && !online.isCompleted) online.complete();
      }

      _link.addListener(check);
      try {
        if (_link.value == LinkState.offline && !_disposed) connect();
        await online.future.timeout(within);
      } on TimeoutException {
        return false;
      } finally {
        _link.removeListener(check);
      }
    }
    _send(m);
    return true;
  }

  /// The owner closed the "instant updates are off" note for this machine.
  final ValueNotifier<bool> hooksNoteDismissed = ValueNotifier(false);
  final _errors = StreamController<ErrorMessage>.broadcast();
  final Map<String, SessionFeed> _feeds = {};

  /// The connection in use (handshake done), and the ones still being tried.
  _Attempt? _active;
  final List<_Attempt> _pending = [];
  int _generation = 0;

  /// A relay socket told `hostOffline`, waiting for `hostOnline`.
  _Attempt? _waiting;

  /// LAN tries while on the relay.
  final List<_Attempt> _probes = [];
  Timer? _lanTimer;
  Timer? _relayTimer;
  Timer? _probeTimer;
  Timer? _probeTimeout;
  bool _relayTried = false;

  /// A LAN address refused the hello (another machine id there: another Perch machine at
  /// a stale address, or this one reset). Not proof this device was removed.
  bool _lanBadKey = false;

  /// A LAN address finished the handshake, then refused this device's key (`badKey`).
  /// Anyone at a stale address can say that: with a relay the relay decides; without one
  /// it means what it meant before (pair again, or removed).
  bool _lanKeyRefused = false;

  /// The relay refused the hello: the machine behind it does not know this pairing.
  bool _relayBadKey = false;

  /// The relay already sent this connect back once for the other token (4033): a second
  /// switch waits for the usual retry, so two tokens refused in turn cannot spin.
  bool _relayTokenSwitched = false;
  String? _olderHost;
  Timer? _retry;
  Duration _backoff = const Duration(seconds: 1);

  /// Tries of this round so far (see [connectTries]), and LAN probes of a relay wait.
  int _tries = 0;
  int _waitProbes = 0;

  /// Whether this round has tries left. The board page in a browser on the machine itself
  /// has no pull and no foreground to come back to: it keeps trying.
  bool get _mayTry => _tries < connectTries || deviceId == boardPageDeviceId;
  bool _disposed = false;

  /// [watch]'s timers: the quiet check, a check's answer, a new link's welcome.
  Timer? _watchTimer;
  Timer? _answerTimer;
  Timer? _welcomeTimer;

  /// When a frame last arrived on the link in use (or the relay wait).
  DateTime _lastHeard = DateTime.now();

  /// When the current relay wait began, and when the first one of this offline spell did
  /// (for [resetHintAfter]; cleared once online).
  DateTime? _waitingAt;
  DateTime? _waitingSince;

  ValueListenable<LinkState> get link => _link;

  final ValueNotifier<String> _permission = ValueNotifier(DevicePermissions.full);
  final ValueNotifier<DevicesMessage?> _devices = ValueNotifier(null);

  /// What this device may do on the machine ([DevicePermissions]; an older host: full).
  ValueListenable<String> get permission => _permission;

  /// Whether this device may act (not only watch). The host refuses anyway.
  bool get canControl => _permission.value == DevicePermissions.full;

  /// The machine's devices and pending requests (full-control devices; null: not known).
  ValueListenable<DevicesMessage?> get devices => _devices;

  void listDevices() => _send(const ListDevices());
  void decideDevice(String deviceId, String decision) => _send(DecideDevice(deviceId: deviceId, decision: decision));
  void setDevicePermission(String deviceId, String permission) =>
      _send(SetDevicePermission(deviceId: deviceId, permission: permission));
  void renameDevice(String deviceId, String name) => _send(RenameDevice(deviceId: deviceId, name: name));
  void removeDevice(String deviceId) => _send(RemoveDevice(deviceId: deviceId));

  /// The machine was paired again (a new pairing link: a new secret, or the same one after
  /// this device was removed): takes [m] as it is (its device key too, or none) and starts
  /// over. This object stays (the screens hold it), with its feeds, which resubscribe on
  /// the welcome.
  ///
  /// A pairing link with another secret starts a new request to pair (a new proof, made
  /// for its first hello); the same link scanned again while this device still asks with
  /// the same secret keeps the proof, or the machine would take it for another app.
  void repair(Machine m) {
    if (_disposed) return;
    final old = machine;
    if (m.pairingProof == null &&
        m.keyBytes == null &&
        old.keyBytes == null &&
        old.pairingProof != null &&
        m.secret == old.secret) {
      machine = m.copyWith(pairingProof: old.pairingProof);
      onMachineUpdated?.call(machine); // saved again with the proof
    } else {
      machine = m;
    }
    _devices.value = null;
    _waitingSince = null;
    _backoff = const Duration(seconds: 1);
    connect();
  }

  /// After the machine removed this device (or forgot its key): drops the key and asks to
  /// pair again with the pairing secret (the machine must allow it).
  void askToPairAgain() {
    if (machine.deviceKey != null) _changed(machine.copyWith(clearDeviceKey: true));
    connect();
  }

  /// How the connection reaches the host (null while not connected).
  ValueListenable<LinkRoute?> get route => _route;
  ValueListenable<List<SessionSummary>> get sessions => _sessions;
  ValueListenable<UsageSnapshot?> get usage => _usage;
  ValueListenable<String?> get machineName => _machineName;

  /// Whether the host has Perch's Claude Code hooks (cards and states arrive at once).
  ValueListenable<bool> get hooksInstalled => _hooksInstalled;

  /// Whether the host still understands its Claude Code (null: an older host).
  ValueListenable<Compatibility?> get compatibility => _compatibility;

  /// The answer to the last [listDir]; null while it is on its way.
  ValueListenable<DirListing?> get dirListing => _dirListing;

  /// The last `error` message from the host.
  ValueListenable<String?> get lastError => _lastError;

  /// Every `error` message from the host, as it arrives.
  Stream<ErrorMessage> get errors => _errors.stream;
  final _actionsDone = StreamController<SessionActionDone>.broadcast();

  /// Renames a session for Claude Code too; completes with the host's line, or throws
  /// [SessionActionFailed] with what to tell the owner.
  Future<String> renameSession(String sessionId, String name) =>
      _act(SessionActions.rename, sessionId, (ref) => RenameSession(sessionId: sessionId, name: name, ref: ref));

  /// Deletes a session for Claude Code too (ends it first if it runs).
  Future<String> deleteSession(String sessionId) =>
      _act(SessionActions.delete, sessionId, (ref) => DeleteSession(sessionId: sessionId, ref: ref));

  /// Resumes a session that is not running in a terminal window on the machine.
  Future<String> resumeSession(String sessionId) =>
      _act(SessionActions.resume, sessionId, (ref) => ResumeSession(sessionId: sessionId, ref: ref));

  /// How long a session menu action may take (a resume waits for the terminal window).
  Duration actionTimeout = const Duration(seconds: 90);

  /// The actions whose [SessionActionDone] names the session asked for (a resume or an account
  /// switch may answer with the session's new id).
  static const _sameSessionActions = {SessionActions.rename, SessionActions.delete, SessionActions.model};

  Future<String> _act(String action, String sessionId, ClientMessage Function(String ref) build) async {
    if (_link.value != LinkState.online) throw const SessionActionFailed('Not connected to this machine.');
    if (!canControl) throw const SessionActionFailed(watchOnlyMessage);
    final ref = newRequestRef();
    bool mine(SessionActionDone d) {
      if (d.action != action) return false;
      if (d.ref != null) return d.ref == ref;
      // An older host: no ref; the session id still tells two deletes apart.
      return !_sameSessionActions.contains(action) || d.sessionId == sessionId;
    }

    final done = Completer<String>();
    final subs = <StreamSubscription<dynamic>>[
      _actionsDone.stream.listen((d) {
        if (mine(d) && !done.isCompleted) done.complete(d.message);
      }),
      _errors.stream.listen((e) {
        if (done.isCompleted || !_answers(e, ref)) return;
        done.completeError(SessionActionFailed(isUnknownMessageError(e) ? olderHostActionMessage : e.message));
      }),
    ];
    try {
      _send(build(ref));
      return await done.future.timeout(actionTimeout,
          onTimeout: () => throw const SessionActionFailed('The machine did not answer. Try again.'));
    } finally {
      for (final s in subs) {
        await s.cancel();
      }
    }
  }

  /// The LAN WebSocket URIs, in the order of the pairing link.
  List<Uri> get lanUris => [
        for (final a in machine.lan)
          if (_hostPort(a) case final hp?) Uri(scheme: 'ws', host: hp.$1, port: hp.$2, path: '/ws')
      ];

  static (String, int)? _hostPort(String a) {
    final i = a.lastIndexOf(':');
    if (i <= 0) return null;
    final p = int.tryParse(a.substring(i + 1));
    return p == null ? null : (a.substring(0, i), p);
  }

  /// The relay WebSocket URI for this device, or null without a relay. Its token is this
  /// device's own once the relay asked for it ([Machine.usesOwnRelayToken]), else the
  /// machine's shared one (older relays and hosts, and before this device has its key).
  Uri? get relayUri {
    final url = machine.relayUrl;
    final token = machine.relayToken;
    if (url == null || token == null || machine.secretBytes == null) return null;
    return relaySocketUri(url, machine.id, 'device', {'d': deviceId, 't': token});
  }

  /// Connects now: every LAN address at once (the first to finish the handshake wins);
  /// with no answer within [lanTimeout], the relay. While on the relay it tries the LAN
  /// again every [lanRetryInterval] and moves over quietly when it answers. A try that fails
  /// is repeated after 1s, then 2s: [connectTries] in all, then the machine stays offline
  /// until a new round (this call is one). Never when pairing is needed, the host is too
  /// old, or it stopped remote access.
  ///
  /// [quiet]: the state shown stays as it is until the new try settles (a relay wait
  /// started again by [LinkWatch.waitingRetry]).
  void connect({bool quiet = false}) {
    _tries = 0;
    _waitProbes = 0;
    _backoff = const Duration(seconds: 1);
    _try(quiet: quiet);
  }

  /// The owner pulled the home screen down: a new round for a machine that is not online
  /// (a link that looks online is checked). Ends when the round's first try ends; the
  /// others follow by themselves.
  Future<void> refresh() async {
    switch (_link.value) {
      case LinkState.needsPairing || LinkState.removed || LinkState.denied:
        return; // trying again cannot help
      case LinkState.online || LinkState.awaitingApproval:
        _check(resumed: true);
        return;
      default:
        break;
    }
    if (_disposed) return;
    connect();
    final ended = Completer<void>();
    void look() {
      if (_link.value != LinkState.connecting && !ended.isCompleted) ended.complete();
    }

    _link.addListener(look);
    look();
    // A little more than a try can take (a removed machine never says it ended).
    await ended.future.timeout(lanTimeout + relayTimeout + const Duration(seconds: 1), onTimeout: () {});
    if (!_disposed) _link.removeListener(look);
  }

  /// One try of the round.
  void _try({bool quiet = false}) {
    if (_disposed) return;
    _tries++;
    _retry?.cancel();
    _closeAll();
    if (machine.needsPairing) {
      _link.value = LinkState.needsPairing;
      return;
    }
    if (!quiet || _link.value == LinkState.online) _link.value = LinkState.connecting;
    _startWatch();
    final gen = ++_generation;
    _lanBadKey = false;
    _lanKeyRefused = false;
    _relayBadKey = false;
    _relayTokenSwitched = false;
    _olderHost = null;
    _relayTried = false;
    for (final uri in lanUris) {
      _start(LinkRoute.lan, uri, gen);
    }
    if (_pending.isEmpty) {
      _lanFailed(gen);
      return;
    }
    _lanTimer = Timer(lanTimeout, () {
      if (gen != _generation || _active != null) return;
      for (final a in _pending.toList()) {
        a.close();
      }
      _pending.clear();
      _lanFailed(gen);
    });
  }

  void _start(LinkRoute route, Uri uri, int gen, {bool probe = false, bool ownRelayToken = false}) {
    final secret = machine.channelSecret;
    if (secret == null) return;
    final WebSocketChannel ch;
    try {
      ch = _factory(uri);
    } catch (e) {
      _lastError.value = '$e';
      return;
    }
    final a = _Attempt(route, ch, ClientHandshake(secret: secret, machineId: machine.id, deviceId: deviceId),
        keyed: machine.keyBytes != null, ownRelayToken: ownRelayToken)
      ..probe = probe;
    (probe ? _probes : _pending).add(a);
    ch.ready.catchError((Object _) {});
    a.sub = ch.stream.listen(
      (frame) => _onRaw(a, frame, gen),
      onDone: () => _attemptEnded(a, gen),
      onError: (Object _) => _attemptEnded(a, gen),
      cancelOnError: true,
    );
    a.add(a.handshake.hello);
  }

  void _onRaw(_Attempt a, dynamic frame, int gen) {
    if (gen != _generation || a.closed) return;
    a.heard = true;
    if (identical(a, _active) || identical(a, _waiting)) _lastHeard = DateTime.now();
    if (frame is String) {
      if (a.route == LinkRoute.relay) {
        _onRelayControl(a, frame);
      } else if (!identical(a, _active) && !a.probe) {
        // A phase 1 host answering in the clear.
        if (decodeHost(frame) is ErrorMessage) _olderHost = olderHostMessage;
        _dropAttempt(a, gen);
      }
      return;
    }
    final bytes = frame is Uint8List ? frame : Uint8List.fromList((frame as List).cast<int>());
    if (identical(a, _active)) {
      final String? text;
      try {
        text = a.session!.open(bytes);
      } on ChannelError catch (e) {
        a.close();
        _active = null;
        _route.value = null;
        _stopProbing();
        if (e.reason == ChannelErrors.badKey) {
          _setNeedsPairing();
        } else if (e.reason == ErrorCodes.deviceRemoved) {
          _setRemoved();
        } else {
          _onDisconnected();
        }
        return;
      }
      if (text != null) _onFrame(text);
      return;
    }
    if (identical(a, _waiting)) return;
    if (a.session != null) {
      _onLanAnswer(a, bytes, gen);
      return;
    }
    try {
      a.session = a.handshake.finish(bytes);
    } on ChannelError catch (e) {
      if (a.probe) {
        a.close();
        _probes.remove(a);
        return;
      }
      // Refused at the hello: the machine id there is not this machine's. On the LAN that
      // can be another Perch machine at a stale address: only the relay (which reaches this
      // machine id alone) or a refusal after the handshake says this device was removed.
      if (e.reason == ChannelErrors.badKey) {
        if (a.route == LinkRoute.lan) {
          _lanBadKey = true;
        } else {
          _relayBadKey = true;
        }
      }
      _dropAttempt(a, gen);
      return;
    }
    if (a.route == LinkRoute.lan && (a.probe || _active == null)) {
      // Anything listening at a saved LAN address can answer the handshake (its reply holds
      // no proof of the key): the address counts only once a frame the host sealed with
      // this device's key opens ([_onLanAnswer]). One hello at a time: two connections of
      // the same device asking to pair would take the request from each other.
      _helloToNext(a.probe ? _probes : _pending);
      return;
    }
    if (_active != null) {
      _dropAttempt(a, gen);
      return;
    }
    _adopt(a);
  }

  /// The app's hello (with the pairing proof when [a] asks to pair with the secret; the
  /// board page is let in over loopback without a request).
  Hello _helloFor(_Attempt a) => Hello(
      deviceName: deviceName,
      pairing: 2,
      proof: a.keyed || deviceId == boardPageDeviceId ? null : _pairingProof(),
      // With its key, this app reaches the relay with its own token when the relay asks for
      // it: the host may register that token (the board page never uses a relay).
      relayToken: a.keyed && deviceId != boardPageDeviceId,
      // The notifications this app shows that a 1.1.0 app did not: the host sends them only
      // to apps that say so.
      pushKinds: newerPushKinds);

  /// The proof of this device's request to pair ([Machine.pairingProof]): made and saved
  /// with the machine the first time it is needed.
  String _pairingProof() {
    final p = machine.pairingProof;
    if (p != null) return p;
    final made = newPairingProof();
    _changed(machine.copyWith(pairingProof: made));
    return made;
  }

  /// Sends the hello on [a] (not the link in use yet: a LAN address being confirmed).
  void _sendHello(_Attempt a) {
    final s = a.session;
    if (s == null || a.closed || a.helloSent) return;
    a.helloSent = true;
    try {
      for (final f in s.seal(encodeClient(_helloFor(a)))) {
        a.add(f);
      }
    } catch (_) {}
  }

  /// Sends the hello on the first LAN attempt in [list] whose handshake is done, unless one
  /// there already carries it.
  void _helloToNext(List<_Attempt> list) {
    if (list.any((x) => x.helloSent && !x.closed)) return;
    final next = list.where((x) => !x.closed && x.session != null && x.route == LinkRoute.lan).firstOrNull;
    if (next != null) _sendHello(next);
  }

  /// A frame on a LAN address whose handshake is done: if it opens, the host there holds
  /// this device's key and the address is taken (the link, or the move from the relay);
  /// otherwise the address is dropped and the next one (or the relay) is tried.
  void _onLanAnswer(_Attempt a, Uint8List bytes, int gen) {
    final String? text;
    try {
      text = a.session!.open(bytes);
    } on ChannelError catch (e) {
      a.close();
      if (a.probe) {
        _probes.remove(a);
        _helloToNext(_probes);
        return;
      }
      if (e.reason == ChannelErrors.badKey) _lanKeyRefused = true;
      _dropAttempt(a, gen);
      return;
    }
    if (a.probe) {
      _switchToLan(a);
    } else if (_active != null) {
      _dropAttempt(a, gen);
      return;
    } else {
      _adopt(a);
    }
    if (text != null) _onFrame(text);
  }

  /// `hostOffline` / `hostOnline` from the relay.
  void _onRelayControl(_Attempt a, String text) {
    Object? m;
    try {
      m = jsonDecode(text);
    } catch (_) {
      return;
    }
    if (m is! Map) return;
    switch (m['t']) {
      case 'hostOffline':
        if (identical(a, _active)) {
          _active = null;
          _route.value = null;
        }
        _pending.remove(a);
        _relayTimer?.cancel();
        _welcomeTimer?.cancel();
        if (_waiting != null && !identical(_waiting, a)) _waiting!.close();
        _waiting = a;
        final now = DateTime.now();
        _waitingAt = now;
        _lastHeard = now;
        final since = _waitingSince ??= now;
        _lastError.value = _lanBadKey || now.difference(since) >= resetHintAfter
            ? resetHintMessage
            : 'The machine is not connected to the relay.';
        _link.value = LinkState.offline;
        _startProbing();
      case 'hostOnline':
        // The host (re)connected to the relay. Waiting for it: start now. On a link in use
        // (or a handshake under way): the host lost this device's channel with its old
        // relay socket and would never answer on it, so start a new handshake. An idle
        // phone otherwise stayed "online" and received nothing.
        if (identical(a, _waiting) || identical(a, _active) || _pending.contains(a)) _reconnectNow();
    }
  }

  /// Starts again at once with a new round.
  void _reconnectNow() => connect();

  void _adopt(_Attempt a) {
    _pending.remove(a);
    for (final other in _pending) {
      other.close();
    }
    _pending.clear();
    _lanTimer?.cancel();
    _relayTimer?.cancel();
    if (_waiting != null && !identical(_waiting, a)) _waiting!.close();
    _waiting = null;
    _active = a;
    _lastHeard = DateTime.now();
    _route.value = a.route;
    if (a.route == LinkRoute.relay) {
      _startProbing();
    } else {
      _stopProbing();
    }
    if (!a.helloSent) {
      a.helloSent = true;
      _send(_helloFor(a));
    }
    // A handshake whose welcome never comes (the socket died just after it) must not leave
    // the link "connecting" for good.
    final w = watch;
    _welcomeTimer?.cancel();
    if (w != null) {
      _welcomeTimer = Timer(w.answerWithin, () {
        if (identical(_active, a) && _link.value == LinkState.connecting) _linkDead(a);
      });
    }
  }

  void _dropAttempt(_Attempt a, int gen) {
    a.close();
    _pending.remove(a);
    if (_active == null) _helloToNext(_pending);
    if (_pending.isEmpty && _active == null && _waiting == null) _lanFailed(gen);
  }

  void _attemptEnded(_Attempt a, int gen) {
    if (gen != _generation) return;
    if (a.route == LinkRoute.relay && !a.probe && !a.heard && !a.closed && _relayRefusedToken(a)) return;
    if (a.probe) {
      a.closed = true;
      _probes.remove(a);
      _helloToNext(_probes);
      return;
    }
    if (identical(a, _active) || identical(a, _waiting)) {
      a.closed = true;
      if (identical(a, _active)) _active = null;
      if (identical(a, _waiting)) _waiting = null;
      _route.value = null;
      _stopProbing();
      _onDisconnected();
      return;
    }
    if (a.closed) return;
    _dropAttempt(a, gen);
  }

  /// A relay attempt that ended before anything arrived: the relay may have refused its
  /// token. 4033: this device id wants its own token (the machine registered it), so the
  /// next try (at once, once per connect) uses it. 4034: the machine removed this device.
  /// Anything else after a try with the own token (a refused upgrade shows no status): the
  /// next try goes back to the shared token, which an older relay, or one whose machine
  /// registered nothing, still takes; a relay that wants the own one says 4033 again.
  /// True: handled here (the device is removed).
  bool _relayRefusedToken(_Attempt a) {
    final code = a.channel.closeCode;
    final url = machine.relayUrl;
    if (code == relayCloseDeviceRevoked) {
      a.close();
      _pending.remove(a);
      _relayTimer?.cancel();
      _setRemoved(machine.keyBytes != null
          ? '$ownName removed this device.'
          : '$ownName removed this device earlier. To pair again, use the same network as $ownName.');
      return true;
    }
    if (code == relayCloseOwnTokenRequired) {
      if (!a.ownRelayToken && machine.keyBytes != null && url != null) {
        _changed(machine.copyWith(ownTokenRelay: url));
        if (!_relayTokenSwitched) {
          _relayTokenSwitched = true;
          _relayTried = false; // the next relay try follows at once with the own token
        }
      }
      return false;
    }
    if (a.ownRelayToken && machine.ownTokenRelay != null) _changed(machine.copyWith(clearOwnTokenRelay: true));
    return false;
  }

  /// No LAN address answered (or every answer was a refusal): the relay, if there is one.
  void _lanFailed(int gen) {
    if (gen != _generation || _active != null || _waiting != null) return;
    _lanTimer?.cancel();
    if (_relayBadKey) {
      _setNeedsPairing();
      return;
    }
    if (_olderHost != null) {
      _lastError.value = _olderHost;
      _link.value = LinkState.refused;
      return;
    }
    final uri = relayUri;
    if (uri == null && _lanKeyRefused) {
      _setNeedsPairing();
      return;
    }
    if (uri != null && !_relayTried) {
      _relayTried = true;
      _start(LinkRoute.relay, uri, gen, ownRelayToken: machine.usesOwnRelayToken);
      if (_pending.isEmpty) {
        _onDisconnected();
        return;
      }
      _relayTimer?.cancel();
      _relayTimer = Timer(relayTimeout, () {
        if (gen != _generation || _active != null || _waiting != null) return;
        for (final a in _pending.toList()) {
          a.close();
        }
        _pending.clear();
        _onDisconnected();
      });
      return;
    }
    if (_lanBadKey || _lanKeyRefused) _lastError.value = otherMachineMessage;
    _onDisconnected();
  }

  void _startProbing() {
    if (_probeTimer != null || lanUris.isEmpty) return;
    _probeTimer = Timer.periodic(lanRetryInterval, (_) => _probeLan());
  }

  void _stopProbing() {
    _probeTimer?.cancel();
    _probeTimer = null;
    _probeTimeout?.cancel();
    for (final p in _probes) {
      p.close();
    }
    _probes.clear();
  }

  /// One quiet try of the LAN addresses while on the relay.
  void _probeLan() {
    if (_active?.route == LinkRoute.lan) {
      _stopProbing();
      return;
    }
    if (_active == null && ++_waitProbes > connectTries) {
      _stopProbing(); // the relay says when the machine is back
      return;
    }
    for (final p in _probes) {
      p.close();
    }
    _probes.clear();
    for (final uri in lanUris) {
      _start(LinkRoute.lan, uri, _generation, probe: true);
    }
    _probeTimeout?.cancel();
    _probeTimeout = Timer(lanTimeout, () {
      for (final p in _probes) {
        p.close();
      }
      _probes.clear();
    });
  }

  /// The LAN answered while on the relay, with a frame sealed with this device's key: move
  /// over (welcome then resubscribes the feeds).
  void _switchToLan(_Attempt a) {
    _probes.remove(a);
    _stopProbing();
    final old = _active ?? _waiting;
    _active = null;
    _waiting = null;
    old?.close();
    _relayTimer?.cancel();
    _retry?.cancel();
    _answerTimer?.cancel();
    _active = a;
    _lastHeard = DateTime.now();
    _route.value = LinkRoute.lan;
    if (!a.helloSent) {
      a.helloSent = true;
      _send(_helloFor(a));
    }
  }

  void _setNeedsPairing() {
    if (machine.deviceKey != null) {
      // Its own key does not open the channel: the machine removed it (the pairing secret
      // may still be good: asking again needs no QR).
      _setRemoved();
      return;
    }
    _retry?.cancel();
    _lastError.value = 'This machine no longer knows this device. Pair again by scanning its QR code.';
    _link.value = LinkState.needsPairing;
  }

  void _setRemoved([String? message]) {
    _retry?.cancel();
    _lastError.value = message ?? '$ownName removed this device.';
    _link.value = LinkState.removed;
  }

  void _closeAll() {
    _lanTimer?.cancel();
    _relayTimer?.cancel();
    _answerTimer?.cancel();
    _welcomeTimer?.cancel();
    _stopProbing();
    for (final a in _pending) {
      a.close();
    }
    _pending.clear();
    _active?.close();
    _active = null;
    _waiting?.close();
    _waiting = null;
    _route.value = null;
  }

  void _onDisconnected() {
    if (_disposed) return;
    final s = _link.value;
    if (s == LinkState.refused ||
        s == LinkState.stopped ||
        s == LinkState.needsPairing ||
        s == LinkState.denied ||
        s == LinkState.removed) {
      return;
    }
    _link.value = LinkState.offline;
    _retry?.cancel();
    if (!_mayTry) return; // offline until a new round
    _retry = Timer(_backoff, _try);
    final next = _backoff * 2;
    _backoff = next > const Duration(seconds: 15) ? const Duration(seconds: 15) : next;
  }

  // ------------------------------------------------------------ watching the link

  void _startWatch() {
    final w = watch;
    if (w == null || _watchTimer != null || _disposed) return;
    // Ticks often enough to find a quiet link within about [LinkWatch.quietCheck].
    final tick = w.quietCheck ~/ 2;
    _watchTimer = Timer.periodic(tick > Duration.zero ? tick : w.quietCheck, (_) => _watchTick());
  }

  void _watchTick() {
    final w = watch;
    if (w == null || _disposed || !_foreground) return;
    final now = DateTime.now();
    final waitedAt = _waitingAt;
    if (_waiting != null && waitedAt != null && now.difference(waitedAt) >= w.waitingRetry) {
      // A missed hostOnline must not keep the phone waiting: ask the relay again.
      if (_mayTry) _try(quiet: true);
      return;
    }
    if (_active != null || _waiting != null) {
      if (now.difference(_lastHeard) >= w.quietCheck) _check();
      return;
    }
    // Offline with nothing under way and no retry (should not happen): try again.
    if (_mayTry && _link.value == LinkState.offline && _pending.isEmpty && !(_retry?.isActive ?? false)) _try();
  }

  /// Asks the far end for any answer; none within [LinkWatch.answerWithin]: the link is dead.
  /// [resumed]: the owner is looking, so the answer has less time, an older check does not
  /// stand in for this one, and a dead link is replaced at once (never shown as offline).
  void _check({bool resumed = false}) {
    final w = watch;
    final a = _active ?? _waiting;
    if (resumed) _answerTimer?.cancel();
    if (w == null || a == null || (_answerTimer?.isActive ?? false)) return;
    if (a.route == LinkRoute.relay) {
      a.add('ping'); // the relay's own `pong`, never forwarded to the host
    } else if (_link.value == LinkState.online && a.session != null) {
      _send(const ListDevices()); // never text on the LAN: the host closes on it
    } else {
      return;
    }
    final sent = DateTime.now();
    final within = resumed && w.resumeAnswerWithin < w.answerWithin ? w.resumeAnswerWithin : w.answerWithin;
    _answerTimer = Timer(within, () {
      if (_disposed || !identical(_active ?? _waiting, a)) return;
      if (!_lastHeard.isBefore(sent)) return;
      if (resumed) {
        _reconnectNow();
      } else {
        _linkDead(a);
      }
    });
  }

  /// [a] stopped answering (half-open after the phone slept): drop it and start again.
  void _linkDead(_Attempt a) {
    if (_disposed) return;
    a.close();
    if (identical(a, _active)) _active = null;
    if (identical(a, _waiting)) _waiting = null;
    _answerTimer?.cancel();
    _welcomeTimer?.cancel();
    _route.value = null;
    _stopProbing();
    _onDisconnected();
  }

  /// The app came back to the foreground: a new round of tries for a link that is offline
  /// (the last one may be used up) or still connecting; a link that looks online is checked
  /// now. Android cuts the network of an app in the background (always with Battery Saver),
  /// so a try begun there can never answer: left alone it ran out 11.5 s after the owner
  /// opened the app, which then said "offline" (found 2026-12-29).
  void _resumed() {
    if (_disposed) return;
    switch (_link.value) {
      case LinkState.offline || LinkState.connecting:
        _reconnectNow();
      case LinkState.online || LinkState.awaitingApproval:
        _check(resumed: true);
      default:
        break;
    }
  }

  void _send(ClientMessage m) {
    final a = _active;
    final s = a?.session;
    if (a == null || s == null) return;
    try {
      for (final f in s.seal(encodeClient(m))) {
        a.add(f);
      }
    } catch (_) {}
  }

  void _updateRouteInfo(String? relayUrl, List<String> lan) {
    // The board page stays on the address it was opened from (localhost): the host lets
    // it in without approval only over loopback.
    if (deviceId == boardPageDeviceId) return;
    var m = machine;
    if (relayUrl != m.relayUrl) m = relayUrl == null ? m.copyWith(clearRelay: true) : m.copyWith(relayUrl: relayUrl);
    if (lan.isNotEmpty && !listEquals(lan, m.lan)) m = m.copyWith(lan: List.unmodifiable(lan));
    _changed(m);
  }

  /// The host told its own name (welcome or machineRenamed): it is saved as the
  /// machine's label, so cards and notifications have it while offline.
  void _setOwnName(String name) {
    _machineName.value = name;
    if (name.isNotEmpty && name != machine.label) {
      _changed(machine.copyWith(label: name));
    } else {
      _updateDisplayName();
    }
  }

  void _changed(Machine m) {
    if (identical(m, machine)) return;
    machine = m;
    onMachineUpdated?.call(m);
  }

  void _onFrame(String frame) {
    final m = decodeHost(frame);
    if (m == null) return; // unknown types are ignored
    switch (m) {
      case Welcome(
          :final machineName,
          :final hooksInstalled,
          :final compatibility,
          :final relayUrl,
          :final lanAddresses,
          :final permission,
          :final boardSync,
          :final attachments
        ):
        _permission.value = permission ?? DevicePermissions.full;
        _boardSync = boardSync;
        _attachments.value = attachments;
        if (!_welcomes.isClosed) _welcomes.add(m);
        _hostKeySeen = false;
        _awaitingBoardAnswer = false;
        if (_permission.value != DevicePermissions.full) _devices.value = null;
        _updateRouteInfo(relayUrl, lanAddresses);
        _setOwnName(machineName);
        _hooksInstalled.value = hooksInstalled;
        _compatibility.value = compatibility;
        // The host tells the limit right after (only when there is one).
        _usageLimit.value = null;
        // And its accounts (a host without accounts never does).
        _accounts.value = null;
        _accountsSynced = false;
        // And its tasks and model table (a host without a board never does).
        _tasks.value = null;
        _hostModels.value = null;
        _hostProjects.value = null;
        _commandCache.clear();
        onlineSince = DateTime.now();
        _welcomeTimer?.cancel();
        _waitingSince = null;
        _link.value = LinkState.online;
        _tries = 0;
        _waitProbes = 0;
        _backoff = const Duration(seconds: 1);
        if (focusedSession != null) _sendFocus();
        for (final f in _feeds.values) {
          f._loadingEarlier = false; // a request lost with the old link
          _send(Subscribe(sessionId: f.sessionId, afterSeq: f.lastSeq));
        }
        final bf = boardFile;
        if (boardSync && bf != null) {
          _awaitingBoardAnswer = true;
          _send(BoardSummaryFromApp(summary: bf.board.summary()));
        }
      case Sessions(:final sessions, :final usage):
        _sessions.value = List.unmodifiable(sessions);
        if (usage != null) _usage.value = usage;
      case SessionUpdated(:final session):
        final list = [..._sessions.value];
        final i = list.indexWhere((s) => s.id == session.id);
        if (i >= 0) {
          list[i] = session;
        } else {
          list.add(session);
        }
        _sessions.value = List.unmodifiable(list);
      case Events(:final sessionId, :final events, :final openPrompts, :final hasEarlier):
        final f = _feeds[sessionId];
        if (f != null) {
          f._addFirst(events, hasEarlier);
          f._setPrompts(openPrompts);
        }
      case EarlierEvents(:final sessionId, :final events, :final hasEarlier):
        _feeds[sessionId]?._prepend(events, hasEarlier);
      case EventMessage(:final sessionId, :final event):
        _feeds[sessionId]?._add([event]);
      case PromptOpened(:final sessionId, :final prompt):
        _feeds[sessionId]?._openPrompt(prompt);
      case PromptClosed(:final sessionId, :final promptId):
        _feeds[sessionId]?._closePrompt(promptId);
      case UsageMessage(:final usage):
        _usage.value = usage;
      case CompatibilityMessage(:final compatibility):
        _compatibility.value = compatibility;
      case ErrorMessage(:final code, :final message):
        _lastError.value = message;
        if (code == ErrorCodes.badCode || code == ErrorCodes.tooManyAttempts) {
          _link.value = LinkState.refused;
          _retry?.cancel();
        } else if (code == ErrorCodes.pairingDenied || code == ErrorCodes.pairingExpired) {
          _link.value = LinkState.denied;
          _retry?.cancel();
        } else if (code == ErrorCodes.deviceRemoved) {
          _setRemoved(message);
        } else if (code == ErrorCodes.awaitingApproval) {
          _link.value = LinkState.awaitingApproval;
        }
        if (!_errors.isClosed) _errors.add(m);
      case DirListing():
        _dirListing.value = m;
      case RemoteAccessStopped():
        _link.value = LinkState.stopped;
        _retry?.cancel();
      case MachineRenamed(:final machineName):
        _setOwnName(machineName);
      case SessionActionDone():
        if (!_actionsDone.isClosed) _actionsDone.add(m);
      case UsageLimitMessage(:final limit):
        _usageLimit.value = limit;
        if (!_limitReplies.isClosed) _limitReplies.add(limit);
      case ResumeReport():
        if (!_resumeReports.isClosed) _resumeReports.add(m);
      case AccountsMessage():
        _accounts.value = m;
        if (!_accountsSynced) {
          _accountsSynced = true;
          syncAccounts();
        }
        if (!_accountReplies.isClosed) _accountReplies.add(null);
      case AccountSignInUpdate(:final flowId, :final state):
        // Only a sign-in this device started, on a connection that may control the machine:
        // a token from any other is never taken.
        if (!_ownSignIns.contains(flowId) || !canControl) return;
        if (state == AccountSignInStates.done ||
            state == AccountSignInStates.failed ||
            state == AccountSignInStates.cancelled) {
          _ownSignIns.remove(flowId);
        }
        if (!_signIns.isClosed) _signIns.add(m);
      case TasksMessage(:final tasks):
        _tasks.value = List.unmodifiable(tasks);
        _mergeLegacyTasks(tasks);
        if (!_taskReplies.isClosed) _taskReplies.add(null);
      case GitRemotesMessage(:final folders):
        if (!_remotes.isClosed) _remotes.add(folders);
      case ModelTableMessage(:final table):
        _onHostModels(table);
      case ProjectsMessage(:final projects):
        _onHostProjects(projects);
      case CommandsMessage():
        if (!_commands.isClosed) _commands.add(m);
      case FilesMessage():
        if (!_files.isClosed) _files.add(m);
      case SearchResults():
        if (!_searches.isClosed) _searches.add(m);
      case PairingPending(:final machineName):
        if (machineName.isNotEmpty) _setOwnName(machineName);
        _lastError.value = 'Waiting for approval on $ownName. Allow this device there.';
        _welcomeTimer?.cancel();
        _link.value = LinkState.awaitingApproval;
        _tries = 0;
        _backoff = const Duration(seconds: 1);
      case DeviceKey(:final key, :final permission):
        _permission.value = permission;
        // The key ends the request to pair: its proof is no longer needed.
        if (key != machine.deviceKey || machine.pairingProof != null) {
          // A new key: the relay takes the shared token for this id until the machine has
          // registered the new key's token (the relay then says so with 4033).
          _changed(machine.copyWith(
              deviceKey: key, clearPairingProof: true, clearOwnTokenRelay: key != machine.deviceKey));
        }
      case DevicesMessage(:final devices):
        _devices.value = m;
        final me = devices.where((d) => d.thisDevice).firstOrNull;
        if (me != null) _permission.value = me.permission;
      case BoardSummaryFromHost(:final summary):
        _onBoardSummary(summary);
      case BoardRecordsFromHost(:final records):
        unawaited(_onBoardRecords(records));
      case BoardKeyFromHost(:final boardId, :final key, :final keyVersion):
        unawaited(_onBoardKey(boardId, key, keyVersion));
      case AttachAccepted() || AttachProgress() || AttachDone() || AttachFailed():
        if (!_attachEvents.isClosed) _attachEvents.add(m);
    }
  }

  /// The feed for a session (cached). Subscribes from its last seen event.
  SessionFeed feed(String sessionId) {
    final existing = _feeds[sessionId];
    if (existing != null) return existing;
    final f = SessionFeed(sessionId);
    _feeds[sessionId] = f;
    if (_link.value == LinkState.online) _send(Subscribe(sessionId: sessionId, afterSeq: f.lastSeq));
    return f;
  }

  /// Asks for the page of events before the first one this device has (once at a time).
  void loadEarlier(String sessionId) {
    final f = _feeds[sessionId];
    if (f == null || !f._hasEarlier.value || f._loadingEarlier || f._events.value.isEmpty) return;
    if (_link.value != LinkState.online) return;
    f._loadingEarlier = true;
    _send(LoadEarlier(sessionId: sessionId, beforeSeq: f._events.value.first.seq));
  }

  void startSession({required String cwd, required String prompt, String? name, String? model, String? accountId}) =>
      _send(StartSession(
          cwd: cwd,
          prompt: prompt,
          name: (name == null || name.trim().isEmpty) ? null : name.trim(),
          model: (model == null || model.trim().isEmpty) ? null : model.trim(),
          accountId: accountId));
  /// Sends a message; returns its request ref (a newer host names it on the error that
  /// answers it, so only the screen that sent it takes that error).
  String send(String sessionId, String text) => _sendRef((ref) => SendMessage(sessionId: sessionId, text: text, ref: ref));
  String answer(String sessionId, String promptId, PromptAnswer answer) =>
      _sendRef((ref) => AnswerPrompt(sessionId: sessionId, promptId: promptId, answer: answer, ref: ref));
  String interrupt(String sessionId) => _sendRef((ref) => Interrupt(sessionId: sessionId, ref: ref));
  void stopSession(String sessionId) => _send(StopSession(sessionId: sessionId));
  String takeOver(String sessionId, {bool force = false}) =>
      _sendRef((ref) => TakeOver(sessionId: sessionId, force: force, ref: ref));

  String _sendRef(ClientMessage Function(String ref) build) {
    final ref = newRequestRef();
    _send(build(ref));
    return ref;
  }
  void killAll() => _send(const KillAll());

  /// Turns the host's self-test of new Claude Code versions on or off.
  void setSelfTest(bool enabled) => _send(SetSelfTest(enabled: enabled));

  /// Runs the host's self-test now.
  void runSelfTest() => _send(const RunSelfTest());
  void listSessions() => _send(const ListSessions());

  /// Asks for the sub-folders of [path] on the host (null: the roots and suggestions).
  void listDir(String? path) {
    _dirListing.value = null;
    _send(ListDir(path: path));
  }

  /// The open session screens, oldest first (a screen can be pushed over another one, or
  /// the same session opened twice): the top one is the session shown.
  final List<String> _focusStack = [];
  bool _foreground = true;

  String? get _focus => _focusStack.isEmpty ? null : _focusStack.last;

  /// The session this device shows now, as the host is told it (none in the background).
  String? get focusedSession => _foreground ? _focus : null;

  /// A session screen opened: the host sends this device no notification for it. Each
  /// call is matched by one [unfocusSession] when that screen closes.
  void focusSession(String sessionId) {
    final before = _focus;
    _focusStack.add(sessionId);
    if (_focus != before) _sendFocus();
  }

  /// That session screen closed: the screen below it (if any) is shown again.
  void unfocusSession(String sessionId) {
    final i = _focusStack.lastIndexOf(sessionId);
    if (i < 0) return;
    final before = _focus;
    _focusStack.removeAt(i);
    if (_focus != before) _sendFocus();
  }

  /// The app went to the background (false) or came back (true).
  set appInForeground(bool value) {
    if (_foreground == value) return;
    _foreground = value;
    _sendFocus();
    if (value) _resumed();
  }

  void _sendFocus() {
    if (_link.value == LinkState.online) _send(FocusSession(sessionId: focusedSession));
  }

  /// Removes a prompt locally (after the host said it was already answered elsewhere).
  void dropPrompt(String sessionId, String promptId) => _feeds[sessionId]?._closePrompt(promptId);

  void dispose() {
    _disposed = true;
    for (final s in _boardSubs) {
      s.cancel();
    }
    _retry?.cancel();
    _watchTimer?.cancel();
    _closeAll();
    for (final f in _feeds.values) {
      f._dispose();
    }
    _feeds.clear();
    _errors.close();
    _actionsDone.close();
    _permission.dispose();
    _devices.dispose();
    _resumeReports.close();
    _limitReplies.close();
    _signIns.close();
    _accountReplies.close();
    _taskReplies.close();
    _remotes.close();
    _commands.close();
    _files.close();
    _searches.close();
    _attachEvents.close();
    _welcomes.close();
    _attachments.dispose();
  }
}
