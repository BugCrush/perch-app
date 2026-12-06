import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:perch_host/src/compatibility.dart';
import 'package:perch_host/src/host_state.dart';
import 'package:perch_host/src/inbox.dart' show wrapInboxText;
import 'package:perch_host/src/input_idle.dart' show PerchKeyLog;
import 'package:perch_host/src/push_notifier.dart';
import 'package:perch_host/src/session_manager.dart' show trustReason;
import 'package:perch_host/src/terminal_prompts.dart' show trustFolderTool;
import 'package:perch_host/src/version_store.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:test/test.dart';

const sid = 'a1b2c3d4-0000-4000-8000-000000000001';
const other = 'a1b2c3d4-0000-4000-8000-000000000002';

class FakeSource implements PushSource {
  final opened = StreamController<({String sessionId, PromptRequest prompt})>.broadcast(sync: true);
  final closed = StreamController<({String sessionId, String promptId})>.broadcast(sync: true);
  final updates = StreamController<SessionSummary>.broadcast(sync: true);
  final limits = StreamController<String>.broadcast(sync: true);
  final Map<String, SessionSummary> summaries = {};

  @override
  Stream<({String sessionId, PromptRequest prompt})> get promptsOpened => opened.stream;
  @override
  Stream<({String sessionId, String promptId})> get promptsClosed => closed.stream;
  @override
  Stream<SessionSummary> get sessionUpdates => updates.stream;
  @override
  Stream<String> get usageLimits => limits.stream;
  @override
  SessionSummary? summaryOf(String sessionId) => summaries[sessionId];

  /// Subagents still running per session (their descriptions).
  final Map<String, List<String>> subagents = {};
  @override
  List<String> runningSubagents(String sessionId) => subagents[sessionId] ?? const [];

  void state(String id, SessionState s, {String? reason}) {
    final sum = SessionSummary(
        id: id,
        name: summaries[id]?.name ?? 'Fix login',
        cwd: 'C:\\x',
        origin: SessionOrigin.external,
        state: s,
        startedAtMs: 1,
        reason: reason);
    summaries[id] = sum;
    updates.add(sum);
  }
}

PromptRequest question(String id, {int n = 1}) => PromptRequest(
      promptId: id,
      kind: PromptKind.question,
      toolName: 'AskUserQuestion',
      input: {
        'questions': [
          for (var i = 0; i < n; i++) {'question': 'Secret question $i?', 'options': []}
        ]
      },
    );

PromptRequest permission(String id, String tool) =>
    PromptRequest(promptId: id, kind: PromptKind.permission, toolName: tool, input: {'command': 'rm -rf secret-dir'});

PromptRequest plan(String id) =>
    PromptRequest(promptId: id, kind: PromptKind.plan, toolName: 'ExitPlanMode', input: {'plan': 'The secret plan'});

class Sent {
  final Uri uri;
  final Map<String, String> headers;
  final String raw;
  final Map<String, dynamic> body;
  final PushNote note;
  Sent(this.uri, this.headers, this.raw, this.body, this.note);
}

void main() {
  late Directory tmp;
  late HostState state;
  List<int> phoneKey() => state.device('phone')!.keyBytes!;
  late FakeSource source;
  late PushNotifier notifier;
  late List<Sent> sent;
  late DateTime now;
  const settle = Duration(milliseconds: 30);

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('perch_push_');
    state = HostState.load(tmp.path)
      ..setRelay('https://relay.example')
      ..approveDevice('phone', name: 'Phone', permission: DevicePermissions.full)
      ..confirmKey('phone');
    source = FakeSource();
    sent = [];
    now = DateTime(2026, 11, 14, 12);
    notifier = PushNotifier(
      source: source,
      state: state,
      machineName: 'Desk',
      settle: settle,
      clock: () => now,
      poster: (uri, headers, body) async {
        final j = jsonDecode(body) as Map<String, dynamic>;
        var note = openPush(phoneKey(), state.machineId, j['payload'] as String);
        for (final d in state.devices) {
          final k = d.keyBytes;
          if (note == null && k != null) note = openPush(k, state.machineId, j['payload'] as String);
        }
        sent.add(Sent(uri, headers, body, j, note!));
        return (status: 200, body: '{"sent":1,"failed":0}');
      },
    )..start();
    source.summaries[sid] = SessionSummary(
        id: sid, name: 'Fix login', cwd: 'C:\\x', origin: SessionOrigin.external, state: SessionState.idle, startedAtMs: 1);
  });

  tearDown(() async {
    await notifier.dispose();
    tmp.deleteSync(recursive: true);
  });

  Future<void> settled() async {
    await Future<void>.delayed(settle * 3);
    await notifier.idle;
  }

  test('a question is sealed and posted to the relay with the host token', () async {
    source.opened.add((sessionId: sid, prompt: question('toolu_1')));
    await settled();
    expect(sent, hasLength(1));
    final s = sent.single;
    expect(s.uri.toString(), 'https://relay.example/m/${state.machineId}/push');
    expect(s.headers['Authorization'], 'Bearer ${state.hostToken}');
    expect(s.body['priority'], 'high');
    expect(s.body['collapseKey'], pushTag(phoneKey(), sid));
    expect(s.body.containsKey('withdraw'), isFalse);
    expect(s.note.toJson(), {
      'title': 'Desk',
      'body': 'Fix login: asked a question',
      'machineId': state.machineId,
      'sessionId': sid,
      'kind': 'question',
      'promptId': 'toolu_1',
    });
  });

  test('nothing readable leaves the host', () async {
    source.opened.add((sessionId: sid, prompt: permission('toolu_2', 'Bash')));
    await settled();
    final raw = sent.single.raw;
    for (final s in ['Desk', 'Fix login', sid, 'toolu_2', 'Bash', 'permission', 'secret', state.machineId]) {
      expect(raw.contains(s), isFalse, reason: s);
    }
    expect(raw.contains(base64UrlNoPad(state.secret)), isFalse);
    expect(sent.single.note.body, 'Fix login: wants permission to use Bash');
  });

  test('wording for each reason', () async {
    expect(pushWhat(PushKinds.question, prompt: question('a', n: 2)), 'asked 2 questions');
    expect(pushWhat(PushKinds.question, prompt: question('a')), 'asked a question');
    expect(pushWhat(PushKinds.permission, prompt: permission('a', 'Edit')), 'wants permission to use Edit');
    expect(pushWhat(PushKinds.plan), 'has a plan to approve');
    expect(pushWhat(PushKinds.blocked), 'is blocked');
    expect(pushWhat(PushKinds.usageLimit), 'hit a usage limit');
    expect(pushWhat(PushKinds.finished), 'finished');
  });

  test('two questions, a plan', () async {
    source.opened.add((sessionId: sid, prompt: question('toolu_1', n: 2)));
    await settled();
    source.summaries[other] = source.summaries[sid]!.copyWith(name: 'Docs');
    source.opened.add((sessionId: other, prompt: plan('toolu_3')));
    await settled();
    expect(sent.map((s) => s.note.body), ['Fix login: asked 2 questions', 'Docs: has a plan to approve']);
    expect(sent.map((s) => s.note.kind), ['question', 'plan']);
    expect(sent[0].body['collapseKey'], isNot(sent[1].body['collapseKey']));
  });

  test('withdrawn when the card is answered anywhere', () async {
    source.opened.add((sessionId: sid, prompt: question('toolu_1')));
    await settled();
    source.closed.add((sessionId: sid, promptId: 'toolu_1'));
    await settled();
    expect(sent, hasLength(2));
    final w = sent[1];
    expect(w.body['withdraw'], isTrue);
    expect(w.body['priority'], 'normal');
    expect(w.body['collapseKey'], pushTag(phoneKey(), sid));
    expect(w.note.kind, PushKinds.withdraw);
    expect(w.note.sessionId, sid);
    expect(w.note.body, '');
  });

  test('a card answered at once is never notified (nor withdrawn)', () async {
    source.opened.add((sessionId: sid, prompt: question('toolu_1')));
    source.closed.add((sessionId: sid, promptId: 'toolu_1'));
    await settled();
    expect(sent, isEmpty);
  });

  test('the same card reopened under a new id does not buzz again', () async {
    source.opened.add((sessionId: sid, prompt: question('hook:1')));
    await settled();
    source.closed.add((sessionId: sid, promptId: 'hook:1'));
    source.opened.add((sessionId: sid, prompt: question('toolu_1')));
    await settled();
    expect(sent, hasLength(1));
    // And answering the new one withdraws it.
    source.closed.add((sessionId: sid, promptId: 'toolu_1'));
    await settled();
    expect(sent.last.note.kind, PushKinds.withdraw);
  });

  group('two open cards in one session', () {
    test('a second card answered at once does not cost the first its notification', () async {
      source.opened.add((sessionId: sid, prompt: question('toolu_a')));
      source.opened.add((sessionId: sid, prompt: permission('toolu_b', 'Bash')));
      source.closed.add((sessionId: sid, promptId: 'toolu_b'));
      await settled();
      await settled();
      expect(sent.map((s) => s.note.promptId), ['toolu_a']);
      expect(sent.single.note.body, 'Fix login: asked a question');
    });

    test('answering the newer card keeps the notification while the older is open', () async {
      source.opened.add((sessionId: sid, prompt: question('toolu_a')));
      await settled();
      source.opened.add((sessionId: sid, prompt: question('toolu_b')));
      await settled();
      expect(sent, hasLength(2));
      source.closed.add((sessionId: sid, promptId: 'toolu_b'));
      await settled();
      await settled();
      expect(sent.where((s) => s.note.isWithdraw), isEmpty, reason: 'toolu_a is still open');
      expect(sent, hasLength(2), reason: 'the same words: no second buzz');
      source.closed.add((sessionId: sid, promptId: 'toolu_a'));
      await settled();
      await settled();
      expect(sent.last.note.kind, PushKinds.withdraw);
    });

    test('answering the newer card of other words tells the older again', () async {
      source.opened.add((sessionId: sid, prompt: question('toolu_a')));
      await settled();
      source.opened.add((sessionId: sid, prompt: permission('toolu_b', 'Bash')));
      await settled();
      source.closed.add((sessionId: sid, promptId: 'toolu_b'));
      await settled();
      await settled();
      expect(sent.map((s) => s.note.kind), ['question', 'permission', 'question']);
      expect(sent.last.note.promptId, 'toolu_a');
    });

    test('answering the older card first withdraws nothing; the newer one then withdraws', () async {
      source.opened.add((sessionId: sid, prompt: question('toolu_a')));
      await settled();
      source.opened.add((sessionId: sid, prompt: question('toolu_b')));
      await settled();
      source.closed.add((sessionId: sid, promptId: 'toolu_a'));
      await settled();
      expect(sent.where((s) => s.note.isWithdraw), isEmpty);
      source.closed.add((sessionId: sid, promptId: 'toolu_b'));
      await settled();
      await settled();
      expect(sent.last.note.kind, PushKinds.withdraw);
    });
  });

  test('a card answered, a follow-up card opened and answered at once: the notification is withdrawn', () async {
    source.opened.add((sessionId: sid, prompt: question('toolu_a')));
    await settled();
    source.closed.add((sessionId: sid, promptId: 'toolu_a'));
    source.opened.add((sessionId: sid, prompt: question('toolu_b')));
    source.closed.add((sessionId: sid, promptId: 'toolu_b'));
    await settled();
    await settled();
    expect(sent.map((s) => s.note.kind), ['question', PushKinds.withdraw]);
  });

  group('after a host restart', () {
    late PushNotifier again;

    PushNotifier restart() {
      again = PushNotifier(
        source: source,
        state: state,
        machineName: 'Desk',
        settle: settle,
        restoreGrace: settle * 4,
        clock: () => now,
        poster: notifier.poster,
      )..start();
      return again;
    }

    File shownFile() => File('${tmp.path}${Platform.pathSeparator}push-shown.json');

    test('what is shown is kept in the state folder without its words', () async {
      source.opened.add((sessionId: sid, prompt: permission('toolu_1', 'Bash')));
      await settled();
      final raw = shownFile().readAsStringSync();
      expect(raw, contains(sid));
      expect(raw, contains('toolu_1'));
      for (final s in ['Fix login', 'Bash', 'wants']) {
        expect(raw.contains(s), isFalse, reason: s);
      }
      source.closed.add((sessionId: sid, promptId: 'toolu_1'));
      await settled();
      expect(shownFile().readAsStringSync().contains(sid), isFalse);
    });

    test('a card no longer open after the restart is withdrawn', () async {
      source.opened.add((sessionId: sid, prompt: question('toolu_1')));
      await settled();
      await notifier.dispose();
      notifier = restart();
      await Future<void>.delayed(settle * 8);
      await notifier.idle;
      expect(sent.map((s) => s.note.kind), ['question', PushKinds.withdraw]);
    });

    test('a card found again after the restart does not buzz twice, and its answer withdraws', () async {
      source.opened.add((sessionId: sid, prompt: question('toolu_1')));
      await settled();
      await notifier.dispose();
      notifier = restart();
      source.opened.add((sessionId: sid, prompt: question('toolu_1')));
      await Future<void>.delayed(settle * 8);
      await notifier.idle;
      expect(sent, hasLength(1));
      source.closed.add((sessionId: sid, promptId: 'toolu_1'));
      await settled();
      expect(sent.last.note.kind, PushKinds.withdraw);
    });

    test('a finished turn stays while the session is idle, and goes when it works again', () async {
      source.state(sid, SessionState.working);
      source.state(sid, SessionState.idle);
      await settled();
      await notifier.dispose();
      notifier = restart();
      await Future<void>.delayed(settle * 8);
      await notifier.idle;
      expect(sent, hasLength(1));
      source.state(sid, SessionState.working);
      await settled();
      expect(sent.last.note.kind, PushKinds.withdraw);
    });
  });

  test('blocked, then moving on withdraws', () async {
    source.state(sid, SessionState.working);
    source.state(sid, SessionState.blocked, reason: 'Something went wrong');
    await settled();
    expect(sent.single.note.body, 'Fix login: is blocked');
    expect(sent.single.note.kind, PushKinds.blocked);
    source.state(sid, SessionState.working);
    await settled();
    expect(sent.last.note.kind, PushKinds.withdraw);
  });

  test('the folder-trust wait is told once, as blocked, by its card', () async {
    final trust = PromptRequest(promptId: 'trust:1', kind: PromptKind.permission, toolName: trustFolderTool, input: {});
    source.opened.add((sessionId: sid, prompt: trust));
    source.state(sid, SessionState.blocked, reason: trustReason);
    await settled();
    expect(sent.single.note.body, 'Fix login: is blocked');
    expect(sent.single.note.promptId, 'trust:1');
  });

  test('a usage limit has its own words and is not also told as blocked', () async {
    source.state(sid, SessionState.working);
    source.limits.add(sid);
    source.state(sid, SessionState.blocked, reason: 'Claude usage limit reached');
    await settled();
    expect(sent.single.note.body, 'Fix login: hit a usage limit');
    expect(sent.single.note.kind, PushKinds.usageLimit);
  });

  test('a finished turn is told for every session', () async {
    source.state(sid, SessionState.working);
    source.state(sid, SessionState.idle);
    await settled();
    expect(sent.single.note.body, 'Fix login: finished');

    // The next turn starts: the old notification goes.
    source.state(sid, SessionState.working);
    await settled();
    expect(sent.last.note.kind, PushKinds.withdraw);

    // Hours later, still told.
    now = now.add(const Duration(hours: 5));
    source.state(sid, SessionState.idle);
    await settled();
    expect(sent.last.note.kind, PushKinds.finished);
  });

  test('a turn that handed work to a subagent says so, not finished', () async {
    source.subagents[sid] = ['Research the login flow in the auth module'];
    source.state(sid, SessionState.working);
    source.state(sid, SessionState.idle);
    await settled();
    expect(sent.single.note.body, 'Fix login: handed work to a subagent · Research the login flow…');
    expect(sent.single.note.kind, PushKinds.finished);

    // Two at once, one without a description.
    source.subagents[sid] = ['Check tests', ''];
    source.state(sid, SessionState.working);
    source.state(sid, SessionState.idle);
    await settled();
    expect(sent.last.note.body, 'Fix login: handed work to 2 subagents · Check tests');

    // When the subagents are done and the turn ends again: finished.
    source.subagents.remove(sid);
    source.state(sid, SessionState.working);
    source.state(sid, SessionState.idle);
    await settled();
    expect(sent.last.note.body, 'Fix login: finished');
  });

  group('the owner at the machine', () {
    late Duration? idle;
    late PushNotifier atDesk;
    late int reads;

    setUp(() async {
      await notifier.dispose();
      idle = const Duration(seconds: 5);
      reads = 0;
      atDesk = PushNotifier(
        source: source,
        state: state,
        machineName: 'Desk',
        settle: settle,
        clock: () => now,
        inputIdle: () async {
          reads++;
          return idle;
        },
        poster: (uri, headers, body) async {
          final j = jsonDecode(body) as Map<String, dynamic>;
          sent.add(Sent(uri, headers, body, j, openPush(phoneKey(), state.machineId, j['payload'] as String)!));
          return (status: 200, body: '{}');
        },
      )..start();
      notifier = atDesk;
    });

    test('keyboard or mouse used in the last 60 seconds: nothing is sent', () async {
      source.opened.add((sessionId: sid, prompt: question('toolu_1')));
      source.state(sid, SessionState.working);
      source.state(sid, SessionState.idle);
      await settled();
      expect(sent, isEmpty);
      expect(reads, greaterThan(0));

      idle = const Duration(seconds: 61);
      source.state(sid, SessionState.working);
      source.state(sid, SessionState.idle);
      await settled();
      expect(sent.single.note.kind, PushKinds.finished);
    });

    test('when the idle time is known, typing at the terminal no longer decides', () async {
      idle = const Duration(minutes: 3);
      notifier.onHook({'hook_event_name': 'UserPromptSubmit', 'session_id': sid, 'prompt': 'typed by hand'});
      source.opened.add((sessionId: sid, prompt: question('toolu_1')));
      await settled();
      expect(sent.single.note.kind, 'question');
    });

    test('input that was Perch typing a phone message is not the owner', () async {
      await notifier.dispose();
      final keys = PerchKeyLog(clock: () => now);
      notifier = PushNotifier(
        source: source,
        state: state,
        machineName: 'Desk',
        settle: settle,
        clock: () => now,
        perchKeys: keys,
        // The last input was 2 s ago: when Perch pressed Enter.
        inputIdle: () async => const Duration(seconds: 2),
        poster: (uri, headers, body) async {
          final j = jsonDecode(body) as Map<String, dynamic>;
          sent.add(Sent(uri, headers, body, j, openPush(phoneKey(), state.machineId, j['payload'] as String)!));
          return (status: 200, body: '{}');
        },
      )..start();
      source.state(sid, SessionState.working);
      source.state(sid, SessionState.idle);
      await settled();
      expect(sent, isEmpty, reason: 'no Perch keys: that input was the owner');

      now = now.subtract(const Duration(seconds: 2));
      keys
        ..began()
        ..ended();
      now = now.add(const Duration(seconds: 2));
      source.state(sid, SessionState.working);
      source.state(sid, SessionState.idle);
      await settled();
      expect(sent.single.note.kind, PushKinds.finished);
    });

    test('Perch\'s keys after the owner\'s input do not hide the owner', () async {
      await notifier.dispose();
      var ownerIdle = const Duration(seconds: 30);
      final keys = PerchKeyLog(clock: () => now, sampler: () async => ownerIdle);
      notifier = PushNotifier(
        source: source,
        state: state,
        machineName: 'Desk',
        settle: settle,
        clock: () => now,
        perchKeys: keys,
        // The latest input: Perch's keys, 2 s ago.
        inputIdle: () async => const Duration(seconds: 2),
        poster: atDesk.poster,
      )..start();
      now = now.subtract(const Duration(seconds: 2));
      await keys.begin();
      keys.ended();
      now = now.add(const Duration(seconds: 2));
      source.state(sid, SessionState.working);
      source.state(sid, SessionState.idle);
      await settled();
      expect(sent, isEmpty, reason: 'the owner typed 32 s ago');

      // The owner left long before Perch typed: told.
      ownerIdle = const Duration(minutes: 5);
      now = now.subtract(const Duration(seconds: 2));
      final away = PerchKeyLog(clock: () => now, sampler: () async => ownerIdle);
      await away.begin();
      away.ended();
      now = now.add(const Duration(seconds: 2));
      await notifier.dispose();
      notifier = PushNotifier(
        source: source,
        state: state,
        machineName: 'Desk',
        settle: settle,
        clock: () => now,
        perchKeys: away,
        inputIdle: () async => const Duration(seconds: 2),
        poster: atDesk.poster,
      )..start();
      source.state(sid, SessionState.working);
      source.state(sid, SessionState.idle);
      await settled();
      expect(sent.single.note.kind, PushKinds.finished);
    });

    test('a card still open after the owner left is told on a later check', () async {
      await notifier.dispose();
      var checks = 0;
      notifier = PushNotifier(
        source: source,
        state: state,
        machineName: 'Desk',
        settle: settle,
        recheck: settle * 3,
        rechecks: 3,
        clock: () => now,
        inputIdle: () async {
          checks++;
          return idle;
        },
        poster: atDesk.poster,
      )..start();
      source.opened.add((sessionId: sid, prompt: question('toolu_1')));
      await settled();
      expect(sent, isEmpty);
      idle = const Duration(minutes: 2);
      await Future<void>.delayed(settle * 8);
      await notifier.idle;
      expect(sent.single.note.promptId, 'toolu_1');

      // A card answered meanwhile is not told; a finished turn is not checked again.
      idle = const Duration(seconds: 5);
      source.opened.add((sessionId: other, prompt: question('toolu_2')));
      source.state(sid, SessionState.working);
      source.state(sid, SessionState.idle);
      await settled();
      source.closed.add((sessionId: other, promptId: 'toolu_2'));
      idle = const Duration(minutes: 2);
      await Future<void>.delayed(settle * 6);
      await notifier.idle;
      expect(sent, hasLength(1));

      // At most [rechecks] times.
      idle = const Duration(seconds: 5);
      checks = 0;
      source.opened.add((sessionId: other, prompt: question('toolu_3')));
      await Future<void>.delayed(settle * 14);
      expect(checks, 4, reason: 'the first decision and 3 checks');
      expect(sent, hasLength(1));
    });

    test('usage back and a changed resume wait for the owner to be away; the relay pool does not', () async {
      notifier.usageBack([sid]);
      notifier.resumedChanged(sid, 'Resumed without the subagent');
      notifier.relayPool(80);
      await settled();
      expect(sent.map((s) => s.note.kind), [PushKinds.relayPool]);

      idle = const Duration(minutes: 2);
      notifier.usageBack([sid, other]);
      notifier.resumedChanged(sid, 'Resumed without the subagent');
      await settled();
      expect(sent.map((s) => s.note.kind),
          unorderedEquals([PushKinds.relayPool, PushKinds.usageBack, PushKinds.resumedChanged]));
      expect(sent.firstWhere((s) => s.note.kind == PushKinds.usageBack).note.sessionIds, [sid, other]);
    });

    test('a drift is notified once per version, only while the owner is away, without screen content', () async {
      state.setPushKinds('phone', [PushKinds.drift]);
      final store = VersionStore.load(tmp.path);
      final compat = CompatibilityTracker(store: store)..setVersion('2.1.340');
      notifier.watchCompatibility(compat);
      compat.drift(reason: 'Claude Code shows a dialog Perch cannot recognise.', session: 'Fix login (x)', expected: 'a question',
          screen: 'Secret screen line');
      await settled();
      expect(sent, isEmpty, reason: 'at the machine: the host window says it');

      idle = const Duration(minutes: 2);
      compat.setSelfTestEnabled(true); // any later change while it still shows
      await settled();
      final n = sent.single.note;
      expect(n.kind, PushKinds.drift);
      expect(n.sessionId, driftPushId);
      expect(n.body, 'Claude Code 2.1.340 changed: Perch may not read it correctly');
      expect(sent.single.raw, isNot(contains('Secret')));

      compat.setSelfTestEnabled(false);
      await settled();
      expect(sent, hasLength(1), reason: 'once per version');
      // A restarted host shows the stored drift again but does not buzz again.
      final again = CompatibilityTracker(store: VersionStore.load(tmp.path));
      notifier.watchCompatibility(again);
      again.setVersion('2.1.340');
      await settled();
      expect(sent, hasLength(1));
      await compat.close();
      await again.close();
    });

    group('drift', () {
      late CompatibilityTracker compat;
      late int status;
      setUp(() async {
        await notifier.dispose();
        status = 200;
        notifier = PushNotifier(
          source: source,
          state: state,
          machineName: 'Desk',
          settle: settle,
          recheck: settle * 3,
          rechecks: 3,
          retryDelays: const [],
          clock: () => now,
          inputIdle: () async => idle,
          poster: (uri, headers, body) async {
            await atDesk.poster(uri, headers, body);
            return (status: status, body: '{}');
          },
        )..start();
        state.setPushKinds('phone', [PushKinds.drift]);
        compat = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
        notifier.watchCompatibility(compat);
      });
      tearDown(() => compat.close());

      void drift() => compat.drift(reason: 'r', session: 's', expected: 'e');

      test('skipped while the owner was at the machine: told once they leave, with nothing else changing', () async {
        // Before: told only if the status changed again after the owner left.
        drift();
        await settled();
        expect(sent, isEmpty);
        idle = const Duration(minutes: 2);
        await Future<void>.delayed(settle * 8);
        await notifier.idle;
        expect(sent.single.note.kind, PushKinds.drift);
        expect(compat.store.driftNotified, {'2.1.340'});
      });

      test('at most a few checks while the owner stays at the machine', () async {
        drift();
        await Future<void>.delayed(settle * 20);
        await notifier.idle;
        expect(sent, isEmpty);
        idle = const Duration(minutes: 2);
        await Future<void>.delayed(settle * 8);
        expect(sent, isEmpty, reason: 'given up after 3 checks; the next change of the status tries again');
      });

      test('a drift seen in a session of unknown version is not notified', () async {
        idle = const Duration(minutes: 2);
        compat.drift(reason: 'r', session: 's', expected: 'e', ofSession: true);
        await settled();
        expect(compat.current.status, CompatibilityStatus.drifted);
        expect(sent, isEmpty);
        expect(compat.store.driftNotified, isEmpty);
      });

      test('marked as told only once the relay took it', () async {
        idle = const Duration(minutes: 2);
        status = 503;
        drift();
        await settled();
        expect(sent, hasLength(1));
        expect(compat.store.driftNotified, isEmpty);
        status = 200;
        await Future<void>.delayed(settle * 8);
        await notifier.idle;
        expect(sent, hasLength(2));
        expect(compat.store.driftNotified, {'2.1.340'});
      });

      test('only to apps that show it, and withdrawn when the drift clears', () async {
        // A 1.1.0 app showed it as a session and opened a session screen for "perch:drift".
        state
          ..approveDevice('old-app', name: 'Old', permission: DevicePermissions.full)
          ..confirmKey('old-app');
        idle = const Duration(minutes: 2);
        drift();
        await settled();
        expect([for (final s in sent) s.body['devices']], [
          ['phone']
        ]);
        compat.selfTestStarted();
        compat.selfTestFinished(version: '2.1.340', passed: true);
        await settled();
        expect([for (final s in sent) s.note.kind], [PushKinds.drift, PushKinds.withdraw]);
        expect(sent.last.note.sessionId, driftPushId);
        expect(sent.last.body['devices'], ['phone']);
      });

      test('a told drift that cleared while the host was down is withdrawn after a restart', () async {
        idle = const Duration(minutes: 2);
        drift();
        await settled();
        expect(sent, hasLength(1));
        await notifier.dispose();
        final again = PushNotifier(
          source: source,
          state: state,
          machineName: 'Desk',
          settle: settle,
          restoreGrace: settle * 2,
          clock: () => now,
          inputIdle: () async => idle,
          poster: atDesk.poster,
        )..start();
        notifier = again;
        final passed = CompatibilityTracker(store: VersionStore.load(tmp.path))..setVersion('2.1.340');
        addTearDown(passed.close);
        passed.selfTestFinished(version: '2.1.340', passed: true);
        again.watchCompatibility(passed);
        await Future<void>.delayed(settle * 6);
        await again.idle;
        expect(sent.last.note.kind, PushKinds.withdraw);
        expect(sent.last.note.sessionId, driftPushId);
      });
    });

    test('an unreadable idle time falls back to the terminal rule', () async {
      idle = null;
      notifier.onHook({'hook_event_name': 'UserPromptSubmit', 'session_id': sid, 'prompt': 'typed by hand'});
      source.opened.add((sessionId: sid, prompt: question('toolu_1')));
      await settled();
      expect(sent, isEmpty);
      source.opened.add((sessionId: other, prompt: question('toolu_9')));
      await settled();
      expect(sent.single.note.sessionId, other);
    });
  });

  test('a new session started from Perch is matched by its first prompt hook', () async {
    notifier.perchTyping('Write the  report\n');
    notifier.onHook({'hook_event_name': 'UserPromptSubmit', 'session_id': sid, 'prompt': 'Write the report'});
    source.state(sid, SessionState.working);
    source.state(sid, SessionState.idle);
    await settled();
    expect(sent.single.note.body, 'Fix login: finished');
  });

  test('without an idle time, typing at the terminal silences that session for two minutes', () async {
    notifier.onHook({'hook_event_name': 'UserPromptSubmit', 'session_id': sid, 'prompt': 'typed by hand'});
    source.opened.add((sessionId: sid, prompt: question('toolu_1')));
    source.state(sid, SessionState.working);
    source.state(sid, SessionState.idle);
    await settled();
    expect(sent, isEmpty);

    // Another session is not silenced.
    source.opened.add((sessionId: other, prompt: question('toolu_9')));
    await settled();
    expect(sent.single.note.sessionId, other);

    now = now.add(const Duration(minutes: 2, seconds: 1));
    source.opened.add((sessionId: sid, prompt: question('toolu_2')));
    await settled();
    expect(sent.last.note.sessionId, sid);
  });

  test('what Perch typed is not the owner at the terminal', () async {
    notifier.perchTyping('from the phone');
    notifier.onHook({'hook_event_name': 'UserPromptSubmit', 'session_id': sid, 'prompt': 'from the phone'});
    source.opened.add((sessionId: sid, prompt: question('toolu_1')));
    await settled();
    expect(sent, hasLength(1));
  });

  test('a phone message delivered through the inbox is not the owner at the terminal', () async {
    // Claude Code fires UserPromptSubmit for inbox messages too, with the wrapper and its
    // own notice around the text (VS Code, Cursor, iTerm2 sessions).
    notifier.perchTyping('from the phone');
    notifier.onHook({
      'hook_event_name': 'UserPromptSubmit',
      'session_id': sid,
      'prompt': 'Another Claude session sent a message:\n${wrapInboxText('from the phone')}\n\nThis came from another Claude session.',
    });
    source.opened.add((sessionId: sid, prompt: question('toolu_1')));
    source.state(sid, SessionState.working);
    await settled();
    expect(sent.single.note.kind, 'question');
    source.closed.add((sessionId: sid, promptId: 'toolu_1'));
    source.state(sid, SessionState.idle);
    await settled();
    // The finished turn is told too.
    expect(sent.map((x) => x.note.kind), contains('finished'));
  });

  test('a device showing the session in the foreground is excepted', () async {
    state.approveDevice('tablet', name: 'Tablet', permission: DevicePermissions.full);
    notifier.focusedDevices = (id) => id == sid ? ['phone'] : const [];
    source.opened.add((sessionId: sid, prompt: question('toolu_1')));
    source.summaries[other] = source.summaries[sid]!.copyWith(name: 'Docs');
    source.opened.add((sessionId: other, prompt: question('toolu_2')));
    await settled();
    // One post per device, each sealed with that device's key.
    expect(sent[0].body['except'], ['phone']);
    expect(sent[0].body['devices'], ['tablet']);
    expect(sent.skip(1).map((s) => s.body.containsKey('except')), [false, false]);
    expect(sent.skip(1).map((s) => (s.body['devices'] as List).single), ['phone', 'tablet']);
  });

  test('nothing is sent while remote access is stopped or without a relay', () async {
    notifier.enabled = false;
    source.opened.add((sessionId: sid, prompt: question('toolu_1')));
    await settled();
    notifier.enabled = true;
    state.setRelay(null);
    source.opened.add((sessionId: other, prompt: question('toolu_2')));
    await settled();
    expect(sent, isEmpty);
  });

  group('when the relay fails', () {
    late List<int> answers;
    late List<String> attempts;

    PushNotifier failing({List<Duration> delays = const [Duration(milliseconds: 5), Duration(milliseconds: 10)]}) =>
        PushNotifier(
          source: source,
          state: state,
          machineName: 'Desk',
          settle: settle,
          retryDelays: delays,
          clock: () => now,
          poster: (uri, headers, body) async {
            final j = jsonDecode(body) as Map<String, dynamic>;
            final note = openPush(phoneKey(), state.machineId, j['payload'] as String)!;
            attempts.add(note.kind);
            final status = answers.isEmpty ? 200 : answers.removeAt(0);
            if (status == 0) throw const SocketException('no route');
            if (status == 200) sent.add(Sent(uri, headers, body, j, note));
            return (status: status, body: '{}');
          },
        )..start();

    setUp(() async {
      await notifier.dispose();
      answers = [];
      attempts = [];
    });

    test('a failed post is tried again, at most twice', () async {
      notifier = failing();
      answers = [0, 503];
      source.opened.add((sessionId: sid, prompt: question('toolu_1')));
      await settled();
      expect(attempts, ['question', 'question', 'question']);
      expect(sent.single.note.kind, 'question');

      answers = [0, 0, 0];
      source.opened.add((sessionId: other, prompt: question('toolu_2')));
      await settled();
      expect(attempts.skip(3), ['question', 'question', 'question'], reason: 'three attempts in all');
    });

    test('a refusal is not tried again', () async {
      notifier = failing();
      answers = [403];
      source.opened.add((sessionId: sid, prompt: question('toolu_1')));
      await settled();
      expect(attempts, ['question']);
    });

    test('a failed post that a newer one for its session replaced is not tried again', () async {
      notifier = failing(delays: [settle * 3]);
      answers = [0];
      source.opened.add((sessionId: sid, prompt: question('toolu_1')));
      await Future<void>.delayed(settle * 2);
      source.closed.add((sessionId: sid, promptId: 'toolu_1'));
      await Future<void>.delayed(settle * 6);
      await notifier.idle;
      expect(attempts, ['question', PushKinds.withdraw]);
    });

    test('a slow device does not hold back the others', () async {
      state.approveDevice('pixel', name: 'Pixel', permission: DevicePermissions.full);
      state.confirmKey('pixel');
      final hang = Completer<void>();
      final got = <String>[];
      notifier = PushNotifier(
        source: source,
        state: state,
        machineName: 'Desk',
        settle: settle,
        clock: () => now,
        poster: (uri, headers, body) async {
          final j = jsonDecode(body) as Map<String, dynamic>;
          final d = (j['devices'] as List).single as String;
          if (d == 'pixel') await hang.future;
          got.add('$d ${j['withdraw'] == true ? 'withdraw' : 'note'}');
          return (status: 200, body: '{}');
        },
      )..start();
      source.opened.add((sessionId: sid, prompt: question('toolu_1')));
      await Future<void>.delayed(settle * 3);
      source.closed.add((sessionId: sid, promptId: 'toolu_1'));
      await Future<void>.delayed(settle * 3);
      expect(got, ['phone note', 'phone withdraw']);
      hang.complete();
      await notifier.idle;
      expect(got, ['phone note', 'phone withdraw', 'pixel note', 'pixel withdraw']);
    });
  });

  test('what was not sent while remote access was stopped is not taken as shown', () async {
    notifier.enabled = false;
    source.opened.add((sessionId: sid, prompt: question('toolu_1')));
    await settled();
    notifier.enabled = true;
    source.closed.add((sessionId: sid, promptId: 'toolu_1'));
    source.opened.add((sessionId: sid, prompt: question('toolu_2')));
    await settled();
    await settled();
    expect(sent.map((s) => s.note.kind), ['question'], reason: 'the new card buzzes; nothing to withdraw');
    expect(File('${tmp.path}${Platform.pathSeparator}$pushShownFile').readAsStringSync(), contains('toolu_2'));
  });

  test('a session that moved to a new id names its earlier ids (a mute set under them holds)', () async {
    notifier.sessionMoved(sid, other);
    source.summaries[other] = source.summaries[sid]!;
    source.opened.add((sessionId: other, prompt: question('toolu_1')));
    await settled();
    expect(sent.single.note.formerIds, {
      other: [sid]
    });
    notifier.sessionMoved(other, 'pid:7');
    notifier.usageBack(['pid:7', sid]);
    await settled();
    expect(sent.last.note.kind, PushKinds.usageBack);
    expect(sent.last.note.formerIds, {
      'pid:7': [other, sid]
    });
    // Other sessions name none.
    source.opened.add((sessionId: sid, prompt: question('toolu_2')));
    await settled();
    expect(sent.last.note.formerIds, isEmpty);
  });

  test('relay URLs become the push endpoint', () {
    expect(relayHttpUri('https://r.example', 'm1', 'push').toString(), 'https://r.example/m/m1/push');
    expect(relayHttpUri('wss://r.example/base/', 'm1', 'push').toString(), 'https://r.example/base/m/m1/push');
    expect(relayHttpUri('http://127.0.0.1:8799', 'm1', 'push').toString(), 'http://127.0.0.1:8799/m/m1/push');
  });

  group('per-device sealing', () {
    test('every device with its key gets its own sealed copy; nothing is sealed with the pairing secret', () async {
      final keyed = state.approveDevice('pixel', name: 'Pixel', permission: DevicePermissions.watch);
      state.confirmKey('pixel');
      source.opened.add((sessionId: sid, prompt: question('toolu_k')));
      await settled();
      expect(sent, hasLength(2));
      for (final post in sent) {
        expect(post.body['devices'], hasLength(1));
        expect(openPush(state.secret, state.machineId, post.body['payload'] as String), isNull,
            reason: 'the pairing secret opens no notification');
        expect(post.body['collapseKey'], isNot(pushTag(state.secret, sid)));
      }
      final own = sent.firstWhere((s) => (s.body['devices'] as List).contains('pixel'));
      expect(openPush(keyed.keyBytes!, state.machineId, own.body['payload'] as String)!.body,
          'Fix login: asked a question');
      expect(own.body['collapseKey'], pushTag(keyed.keyBytes!, sid));
    });

    test('a device that has not used its key yet gets its copy sealed with that key too', () async {
      final d = state.approveDevice('pixel', name: 'Pixel', permission: DevicePermissions.full);
      source.opened.add((sessionId: sid, prompt: question('toolu_u')));
      await settled();
      expect(sent.map((s) => (s.body['devices'] as List).single), ['phone', 'pixel']);
      expect(openPush(d.keyBytes!, state.machineId, sent[1].body['payload'] as String), isNotNull);
    });

    test('no approved device: nothing is posted', () async {
      state.removeDevice('phone');
      source.opened.add((sessionId: sid, prompt: question('toolu_n')));
      await settled();
      expect(sent, isEmpty);
    });

    test('a focused keyed device is left out', () async {
      state.approveDevice('pixel', name: 'Pixel', permission: DevicePermissions.full);
      state.confirmKey('pixel');
      notifier.focusedDevices = (_) => ['pixel'];
      source.opened.add((sessionId: sid, prompt: question('toolu_f')));
      await settled();
      expect(sent.single.body['devices'], ['phone']);
      expect(sent.single.body['except'], ['pixel']);
    });
  });
}
