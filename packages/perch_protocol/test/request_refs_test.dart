// Request references: an optional `ref` on the requests the app awaits, echoed by the host on
// the error or SessionActionDone that answers it. Older apps and hosts neither send nor read it.
import 'dart:convert';

import 'package:perch_protocol/perch_protocol.dart';
import 'package:test/test.dart';

const _task = BoardTask(id: 't1', title: 'Fix', cwd: '/w', createdAtMs: 1, updatedAtMs: 1);

final _withRef = <ClientMessage>[
  const SetActiveAccount(accountId: 'a1', ref: 'r1234567'),
  const RemoveAccount(accountId: 'a1', ref: 'r1234567'),
  const UsageLimitChoice(choice: LimitChoices.wait, ref: 'r1234567'),
  const SaveTask(task: _task, ref: 'r1234567'),
  const MoveTask(taskId: 't1', column: TaskColumn.done, ref: 'r1234567'),
  const DeleteTask(taskId: 't1', ref: 'r1234567'),
  const RunTask(taskId: 't1', ref: 'r1234567'),
  const TaskNotes(taskId: 't1', notes: 'n', ref: 'r1234567'),
  const ListGitRemotes(ref: 'r1234567'),
  const DeleteSession(sessionId: 's1', ref: 'r1234567'),
  const ResumeSession(sessionId: 's1', ref: 'r1234567'),
  const SwitchSessionAccount(sessionId: 's1', accountId: 'a1', ref: 'r1234567'),
  const SetSessionModel(sessionId: 's1', model: 'haiku', ref: 'r1234567'),
  const RenameSession(sessionId: 's1', name: 'x', ref: 'r1234567'),
  const ListCommands(sessionId: 's1', ref: 'r1234567'),
  const ListFiles(sessionId: 's1', query: 'q', ref: 'r1234567'),
  const SearchSessions(query: 'q', ref: 'r1234567'),
  // A conversation screen's own requests: their errors (cannotType, typedNotSent, …) go
  // only to the screen that sent them.
  const SendMessage(sessionId: 's1', text: 'hi', ref: 'r1234567'),
  const AnswerPrompt(sessionId: 's1', promptId: 'p1', answer: PermissionAnswer(allow: true), ref: 'r1234567'),
  const Interrupt(sessionId: 's1', ref: 'r1234567'),
  const TakeOver(sessionId: 's1', force: true, ref: 'r1234567'),
];

void main() {
  test('every awaited request carries its ref through a round trip', () {
    for (final m in _withRef) {
      final back = decodeClient(encodeClient(m));
      expect(back, isNotNull, reason: m.type);
      expect(back!.runtimeType, m.runtimeType);
      expect(back.ref, 'r1234567', reason: m.type);
      expect(jsonEncode(back.toJson()), encodeClient(m), reason: m.type);
    }
  });

  test('without a ref nothing is encoded, and old JSON decodes with ref null', () {
    expect(const DeleteSession(sessionId: 's1').toJson(), {'type': 'deleteSession', 'sessionId': 's1'});
    expect(const ListGitRemotes().toJson(), {'type': 'listGitRemotes'});
    final old = decodeClient('{"type":"resumeSession","sessionId":"s1"}');
    expect(old, isA<ResumeSession>());
    expect(old!.ref, isNull);
    // Messages that take no ref never have one.
    expect(decodeClient('{"type":"listSessions","ref":"r1234567"}')!.ref, isNull);
  });

  test('a ref that is not a short string is dropped, not refused', () {
    final long = 'x' * 65;
    final m = decodeClient(jsonEncode({'type': 'deleteSession', 'sessionId': 's1', 'ref': long}));
    expect(m, isA<DeleteSession>());
    expect(m!.ref, isNull);
    final n = decodeClient('{"type":"deleteSession","sessionId":"s1","ref":7}');
    expect(n!.ref, isNull);
  });

  test('clientRef reads the ref of a frame the host cannot decode', () {
    expect(clientRef('{"type":"deleteSession","sessionId":"","ref":"r1234567"}'), 'r1234567');
    expect(clientRef('{"type":"somethingNew","ref":"abcdefgh"}'), 'abcdefgh');
    expect(clientRef('{"type":"somethingNew"}'), isNull);
    expect(clientRef('not json'), isNull);
  });

  test('ErrorMessage and SessionActionDone carry a ref only when set', () {
    const e = ErrorMessage(code: ErrorCodes.badRequest, message: 'no', ref: 'r1234567');
    final eb = decodeHost(encodeHost(e)) as ErrorMessage;
    expect(eb.ref, 'r1234567');
    expect(eb.code, ErrorCodes.badRequest);
    expect(const ErrorMessage(code: 'x', message: 'y').toJson(), {'type': 'error', 'code': 'x', 'message': 'y'});
    expect((decodeHost('{"type":"error","code":"x","message":"y"}') as ErrorMessage).ref, isNull);
    expect(const ErrorMessage(code: 'x', message: 'y').withRef('abcdefgh').ref, 'abcdefgh');
    expect(const ErrorMessage(code: 'x', message: 'y').withRef(null).toJson().containsKey('ref'), isFalse);

    const d = SessionActionDone(action: SessionActions.delete, sessionId: 's1', message: 'ok', ref: 'r1234567');
    final db = decodeHost(encodeHost(d)) as SessionActionDone;
    expect(db.ref, 'r1234567');
    expect(db.sessionId, 's1');
    expect(const SessionActionDone(action: 'delete', sessionId: 's1').toJson().containsKey('ref'), isFalse);
    expect((decodeHost('{"type":"sessionActionDone","action":"delete","sessionId":"s1","message":""}')
            as SessionActionDone)
        .ref, isNull);
  });

  test('Welcome advertises refs; older hosts decode as false', () {
    const w = Welcome(machineName: 'm', os: 'macos', hostVersion: '1.2.0', refs: true);
    expect((decodeHost(encodeHost(w)) as Welcome).refs, isTrue);
    expect(const Welcome(machineName: 'm', os: 'macos', hostVersion: '1').toJson().containsKey('refs'), isFalse);
    expect((decodeHost('{"type":"welcome","machineName":"m","os":"macos","hostVersion":"1.1.0"}') as Welcome).refs,
        isFalse);
  });

  test('newRequestRef makes 12 url-safe characters, different each time', () {
    final a = newRequestRef(), b = newRequestRef();
    expect(a, matches(RegExp(r'^[A-Za-z0-9]{12}$')));
    expect(a, isNot(b));
  });
}
