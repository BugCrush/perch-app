// A conversation resumed from another project folder goes on in a new copy of its
// transcript there: the listing's names and a watched session follow the newest copy.
import 'dart:convert';
import 'dart:io';

import 'package:perch_host/src/session_manager.dart';
import 'package:perch_protocol/perch_protocol.dart';
import 'package:test/test.dart';

import 'helpers.dart';

const sid = '44444444-5555-4666-8777-888888888888';
final sep = Platform.pathSeparator;

String user(String uuid, String text) => jsonEncode({
      'type': 'user',
      'uuid': uuid,
      'message': {'role': 'user', 'content': text},
    });

String title(String t) => jsonEncode({'type': 'ai-title', 'aiTitle': t, 'sessionId': sid});

void main() {
  late Directory tmp;
  late Directory work;
  late String config;
  late FakeExternalSessions external;
  late SessionManager manager;

  File copy(String folder, List<String> lines, {DateTime? at}) {
    final d = Directory('$config${sep}projects$sep$folder')..createSync(recursive: true);
    final f = File('${d.path}$sep$sid.jsonl')..writeAsStringSync('${lines.join('\n')}\n');
    if (at != null) f.setLastModifiedSync(at);
    return f;
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('perch_copies_');
    work = Directory('${tmp.path}${sep}work')..createSync();
    config = '${tmp.path}${sep}config';
    external = FakeExternalSessions();
    manager = SessionManager(
      launcher: fakeLauncher(),
      external: external,
      typer: FakeConsoleTyper(),
      claudeConfigDir: config,
    );
    external.entries = [external.entry(pid: 4343, sessionId: sid, cwd: work.path, name: 'work-0f')];
  });

  tearDown(() async {
    await manager.dispose();
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('the listing names a session from the newest copy of its transcript', () async {
    copy('-w-a', [user('u1', 'hello'), title('Old title')], at: DateTime.now().subtract(const Duration(minutes: 5)));
    expect((await manager.list()).single.name, 'Old title');
    copy('-w-b', [user('u1', 'hello'), title('Old title'), title('New title')]);
    manager.transcriptRecheck = Duration.zero;
    expect((await manager.list()).single.name, 'New title');
  });

  test('a watched session follows the newest copy of its transcript', () async {
    manager.transcriptRecheck = const Duration(milliseconds: 50);
    copy('-w-a', [user('u1', 'one')], at: DateTime.now().subtract(const Duration(minutes: 5)));
    await manager.list();
    List<String> texts() => [
          for (final e in manager.history(sid).events)
            if (e is UserMessage) e.text
        ];
    expect(texts(), ['one']);
    final resumed = copy('-w-b', [user('u1', 'one'), user('u2', 'two')]);
    await waitUntil(() => texts().length == 2, timeout: const Duration(seconds: 5));
    resumed.writeAsStringSync('${user('u3', 'three')}\n', mode: FileMode.append);
    await waitUntil(() => texts().length == 3, timeout: const Duration(seconds: 5));
    expect(texts(), ['one', 'two', 'three']);
  });
}
