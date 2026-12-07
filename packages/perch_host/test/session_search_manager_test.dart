import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:perch_host/src/session_manager.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:test/test.dart';

import 'helpers.dart';

void main() {
  late Directory tmp;
  late String config;
  late FakeExternalSessions external;
  late SessionManager manager;
  final sep = Platform.pathSeparator;
  const old = '33333333-3333-4333-8333-333333333333';
  const live = '44444444-4444-4444-8444-444444444444';

  String user(String text) => jsonEncode({
        'type': 'user',
        'cwd': '/work/app',
        'timestamp': '2026-11-19T10:00:00.000Z',
        'message': {'role': 'user', 'content': text},
      });
  String claude(String text) => jsonEncode({
        'type': 'assistant',
        'cwd': '/work/app',
        'timestamp': '2026-11-19T10:01:00.000Z',
        'message': {
          'role': 'assistant',
          'content': [
            {'type': 'text', 'text': text}
          ]
        },
      });

  void transcript(String id, List<String> lines) => File('$config${sep}projects${sep}work-app$sep$id.jsonl')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync('${lines.join('\n')}\n');

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('perch_search_mgr_');
    config = '${tmp.path}${sep}config';
    external = FakeExternalSessions();
    manager = SessionManager(launcher: fakeLauncher(), external: external, claudeConfigDir: config);
  });

  tearDown(() async {
    await manager.dispose();
    tmp.deleteSync(recursive: true);
  });

  test('a hit in a session the machine lists opens that session, marked running', () async {
    transcript(live, [user('rename the parser'), claude('Renamed the parser module.')]);
    external.entries = [external.entry(pid: 4242, sessionId: live, cwd: '/work/app', name: 'Parser work')];
    await manager.list();
    final r = await manager.search('parser');
    expect(r.query, 'parser');
    expect(r.hits, hasLength(2));
    final listed = (await manager.list()).firstWhere((s) => s.cwd == '/work/app');
    expect(r.hits.every((h) => h.sessionId == listed.id), isTrue);
    expect(r.hits.first.running, isTrue);
    expect(r.hits.first.name, 'Parser work');
  });

  test('an old conversation nobody lists opens by its id and is listed as not running from then on', () async {
    transcript(old, [user('why does the cache miss'), claude('The cache key ignored the locale.')]);
    final r = await manager.search('cache');
    expect(r.hits.first.sessionId, old);
    expect(r.hits.first.running, isFalse);
    expect(r.hits.first.name, 'why does the cache miss');

    final updates = <SessionSummary>[];
    final sub = manager.sessionUpdates.listen(updates.add);
    final h = manager.history(old);
    expect([for (final e in h.events) if (e is AssistantText) e.text], ['The cache key ignored the locale.']);
    await Future<void>.delayed(Duration.zero);
    expect(updates.single.id, old);
    expect(updates.single.state, SessionState.stopped);
    final listed = await manager.list();
    expect(listed.firstWhere((s) => s.id == old).reason, 'Not running');
    await sub.cancel();
  });

  test('older conversations from the index are listed as not running, newest first, without the running ones', () async {
    // The owner could not find an old conversation in Not running: only sessions that ended
    // while this host ran were listed (lost at every host restart).
    const older = '55555555-5555-4555-8555-555555555555';
    const empty = '66666666-6666-4666-8666-666666666666';
    transcript(old, [user('why does the cache miss'), claude('The cache key ignored the locale.')]);
    transcript(older, [user('sketch the login page'), claude('Here is a sketch.')]);
    transcript(live, [user('rename the parser'), claude('Renamed.')]);
    transcript(empty, [jsonEncode({'type': 'summary', 'summary': 'nothing said'})]);
    final f = File('$config${sep}projects${sep}work-app$sep$older.jsonl');
    f.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 3)));
    external.entries = [external.entry(pid: 4242, sessionId: live, cwd: '/work/app', name: 'Parser work')];
    final indexed = SessionManager(
        launcher: fakeLauncher(),
        external: external,
        claudeConfigDir: config,
        searchIndexDir: '${tmp.path}${sep}index')
      // In the test's zone a closure cannot go to another isolate: run it here.
      ..runIndexWork = <R>(FutureOr<R> Function() work) async => await work();
    addTearDown(indexed.dispose);
    await indexed.warmSearchIndex();
    final listed = await indexed.list();
    final stopped = [for (final s in listed) if (s.state == SessionState.stopped) s];
    expect(stopped.map((s) => s.id), [old, older], reason: 'newest first; the running one and an empty one left out');
    expect(stopped.first.name, 'why does the cache miss');
    expect(stopped.first.cwd, '/work/app');
    expect(stopped.first.reason, 'Not running');
    expect(stopped.first.live, isFalse);
    // Opening one works as for a search hit.
    final h = indexed.history(old);
    expect([for (final e in h.events) if (e is AssistantText) e.text], ['The cache key ignored the locale.']);
    // Deleted from the phone: gone from the list.
    await indexed.delete(older);
    expect((await indexed.list()).where((s) => s.id == older), isEmpty);
  });

  test('the index is built in another isolate as the host does it (the work is sendable)', () async {
    // 1.2.0 on the Mac: the closure sent to Isolate.run shared its context with the refresh
    // timer's closure, which holds the manager: "object is unsendable", swallowed, and the
    // index (and Not running's older conversations) never written.
    transcript(old, [user('why does the cache miss'), claude('The cache key ignored the locale.')]);
    final indexDir = '${tmp.path}${sep}index';
    final indexed = SessionManager(
        launcher: fakeLauncher(), external: external, claudeConfigDir: config, searchIndexDir: indexDir);
    addTearDown(indexed.dispose);
    await indexed.warmSearchIndex();
    expect(Directory(indexDir).existsSync() && Directory(indexDir).listSync().isNotEmpty, isTrue,
        reason: 'the index was written by the real isolate');
    final stopped = [for (final s in await indexed.list()) if (s.state == SessionState.stopped) s.id];
    expect(stopped, [old]);
    // A search through the real isolate too.
    final r = await indexed.search('cache');
    expect(r.hits.first.sessionId, old);
  });

  group('index updates run one at a time', () {
    late SessionManager indexed;
    var running = 0;
    var most = 0;
    late Duration hold;

    setUp(() {
      running = 0;
      most = 0;
      hold = const Duration(milliseconds: 200);
      indexed = SessionManager(
          launcher: fakeLauncher(),
          external: external,
          claudeConfigDir: config,
          searchIndexDir: '${tmp.path}${sep}index')
        ..runIndexWork = <R>(FutureOr<R> Function() work) async {
          running++;
          if (running > most) most = running;
          try {
            await Future<void>.delayed(hold);
            return await work();
          } finally {
            running--;
          }
        };
    });
    tearDown(() => indexed.dispose());

    test('a search waits for the start-up build, then searches', () async {
      transcript(old, [user('serial words'), claude('More serial words.')]);
      final warm = indexed.warmSearchIndex();
      final again = indexed.warmSearchIndex(); // reuses the build in flight
      final results = await Future.wait([indexed.search('serial'), indexed.search('words')]);
      await warm;
      await again;
      expect(most, 1);
      expect(results[0].hits, hasLength(2));
      expect(results[1].hits, hasLength(2));
    });

    test('a search that cannot wait any longer reads without writing', () async {
      transcript(old, [user('slow build words')]);
      hold = const Duration(seconds: 2);
      indexed.searchBudget = const Duration(milliseconds: 100);
      final warm = indexed.warmSearchIndex();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      hold = Duration.zero;
      final r = await indexed.search('slow build');
      expect(running, 1, reason: 'the build still runs');
      expect(r.hits.single.snippet, 'slow build words');
      await warm;
      expect(most, 2, reason: 'the read-only search ran beside it');
    });
  });

  test('ids that are not Claude Code session ids never reach the file system', () {
    expect(() => manager.history('..$sep..${sep}secret'), throwsA(isA<NoSuchSession>()));
    expect(() => manager.history('55555555-5555-4555-8555-555555555555'), throwsA(isA<NoSuchSession>()),
        reason: 'a well-formed id without a transcript');
  });
}
