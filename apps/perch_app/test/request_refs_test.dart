// Request references: the app puts a ref on every request it waits for and takes only the
// answers that name it; from an older host (answers without refs) it keeps the old rules.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:perch_app/src/connection/host_connection.dart';
import 'package:perch_protocol/perch_protocol.dart';

import 'fakes.dart';

const _newHost = Welcome(machineName: 'devbox', os: 'macos', hostVersion: '1.2.0', refs: true);
const _task = BoardTask(id: 't1', title: 'Fix', cwd: '/w', createdAtMs: 1, updatedAtMs: 1);

void main() {
  late FakeChannels channels;
  late HostConnection conn;

  setUp(() {
    channels = FakeChannels();
    conn = HostConnection(testMachine(id: 'm1', label: 'Desk'), channelFactory: channels.factory);
  });
  tearDown(() => conn.dispose());

  Future<FakeHostSide> online({Welcome hello = _newHost}) async {
    conn.connect();
    final host = channels.last;
    host.send(hello);
    host.send(Sessions(sessions: [summary('a'), summary('b')]));
    host.send(const TasksMessage(tasks: [_task]));
    await eventually(() => conn.link.value == LinkState.online && conn.supportsTasks);
    return host;
  }

  T last<T extends ClientMessage>(FakeHostSide h) => h.messages.whereType<T>().last;

  /// Whether [f] has settled (value or error) after the host's frames were handled.
  Future<bool> settled(Future<Object?> f) async {
    var done = false;
    unawaited(f.then((_) => done = true, onError: (_) => done = true));
    await pump(80);
    return done;
  }

  test('every awaited request carries a fresh ref', () async {
    final host = await online();
    conn.actionTimeout = const Duration(milliseconds: 300);
    final calls = <Future<Object?>>[
      conn.deleteSession('a'),
      conn.resumeSession('a'),
      conn.renameSession('a', 'x'),
      conn.setSessionModel('a', 'haiku'),
      conn.switchSessionAccount('a', 'acc'),
      conn.chooseLimit(LimitChoices.wait),
      conn.saveTask(_task),
      conn.moveTask('t1', TaskColumn.done),
      conn.deleteTask('t1'),
      conn.runTask('t1'),
      conn.sendTaskNotes('t1', 'n'),
      conn.gitRemotes(),
      conn.listCommands('a'),
      conn.listFiles('a', 'q'),
      conn.searchSessions('q'),
    ];
    for (final c in calls) {
      c.ignore();
    }
    await eventually(() => host.messages.length >= 1 + calls.length);
    final sent = host.messages.skip(1).take(calls.length).toList();
    final refs = [for (final m in sent) m.ref];
    expect(refs, everyElement(matches(RegExp(r'^[A-Za-z0-9]{12}$'))), reason: '${sent.map((m) => m.type)}');
    expect(refs.toSet(), hasLength(refs.length));
  });

  test("a new host's error for another request does not fail this one; its own answer does", () async {
    final host = await online();
    final resume = conn.resumeSession('a');
    await eventually(() => host.messages.whereType<ResumeSession>().isNotEmpty);
    final ref = last<ResumeSession>(host).ref!;
    host.send(const ErrorMessage(code: ErrorCodes.badRequest, message: 'something else', ref: 'otherref0000'));
    host.send(const SessionActionDone(action: SessionActions.resume, sessionId: 'a2', message: 'x', ref: 'otherref0000'));
    expect(await settled(resume), isFalse);
    host.send(SessionActionDone(action: SessionActions.resume, sessionId: 'a2', message: 'Resumed', ref: ref));
    expect(await resume, 'Resumed');

    final del = conn.deleteSession('b');
    await eventually(() => host.messages.whereType<DeleteSession>().isNotEmpty);
    host.send(ErrorMessage(code: ErrorCodes.noSuchSession, message: 'gone', ref: last<DeleteSession>(host).ref));
    await expectLater(del, throwsA(isA<SessionActionFailed>().having((e) => e.message, 'message', 'gone')));
  });

  test('two deletes at once: each completes with its own answer (by ref, and by session id from an older host)',
      () async {
    final host = await online(hello: welcome);
    final a = conn.deleteSession('a');
    final b = conn.deleteSession('b');
    await eventually(() => host.messages.whereType<DeleteSession>().length == 2);
    // An older host: no ref, but the session id tells them apart.
    host.send(const SessionActionDone(action: SessionActions.delete, sessionId: 'b', message: 'deleted b'));
    expect(await b, 'deleted b');
    expect(await settled(a), isFalse);
    host.send(const SessionActionDone(action: SessionActions.delete, sessionId: 'a', message: 'deleted a'));
    expect(await a, 'deleted a');

    // A new host: the ref decides.
    final c = conn.renameSession('a', 'one');
    final d = conn.renameSession('a', 'two');
    await eventually(() => host.messages.whereType<RenameSession>().length == 2);
    final refs = [for (final m in host.messages.whereType<RenameSession>()) m.ref];
    host.send(SessionActionDone(action: SessionActions.rename, sessionId: 'a', message: 'two', ref: refs[1]));
    expect(await d, 'two');
    expect(await settled(c), isFalse);
    host.send(SessionActionDone(action: SessionActions.rename, sessionId: 'a', message: 'one', ref: refs[0]));
    expect(await c, 'one');
  });

  test('an older host keeps the old rules: any error fails a session action, code sets for the rest', () async {
    final host = await online(hello: welcome);
    final resume = conn.resumeSession('a');
    await eventually(() => host.messages.whereType<ResumeSession>().isNotEmpty);
    host.send(const ErrorMessage(code: ErrorCodes.badRequest, message: 'no folder'));
    await expectLater(resume, throwsA(isA<SessionActionFailed>().having((e) => e.message, 'message', 'no folder')));

    final move = conn.moveTask('t1', TaskColumn.done);
    await eventually(() => host.messages.whereType<MoveTask>().isNotEmpty);
    host.send(const ErrorMessage(code: ErrorCodes.cannotType, message: 'not mine')); // not a task-edit error
    expect(await settled(move), isFalse);
    host.send(const ErrorMessage(code: ErrorCodes.badRequest, message: 'no such task'));
    await expectLater(move, throwsA(isA<SessionActionFailed>().having((e) => e.message, 'message', 'no such task')));
  });

  test("another request's error with the same code is ignored by tasks, limits and git remotes", () async {
    final host = await online();
    const other = ErrorMessage(code: ErrorCodes.badRequest, message: 'other', ref: 'otherref0000');

    final move = conn.moveTask('t1', TaskColumn.done);
    await eventually(() => host.messages.whereType<MoveTask>().isNotEmpty);
    host.send(other);
    expect(await settled(move), isFalse);
    host.send(ErrorMessage(code: ErrorCodes.badRequest, message: 'mine', ref: last<MoveTask>(host).ref));
    await expectLater(move, throwsA(isA<SessionActionFailed>().having((e) => e.message, 'message', 'mine')));

    final limit = conn.chooseLimit(LimitChoices.wait);
    await eventually(() => host.messages.whereType<UsageLimitChoice>().isNotEmpty);
    host.send(other);
    expect(await settled(limit), isFalse);
    host.send(ErrorMessage(code: ErrorCodes.badRequest, message: 'mine', ref: last<UsageLimitChoice>(host).ref));
    await expectLater(limit, throwsA(isA<SessionActionFailed>()));

    final remotes = conn.gitRemotes();
    await eventually(() => host.messages.whereType<ListGitRemotes>().isNotEmpty);
    host.send(other);
    expect(await settled(remotes), isFalse);
    host.send(const GitRemotesMessage(folders: []));
    expect(await remotes, isEmpty);
  });
}
